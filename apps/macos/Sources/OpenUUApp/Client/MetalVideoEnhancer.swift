import CoreImage
import Foundation
import Metal

/// Client-side GPU sharpness / upscaling enhancement level.
enum VideoEnhanceLevel: String, CaseIterable, Sendable {
    case off
    case low
    case medium
    case high

    /// AMD FidelityFX CAS peak parameter tuned for compressed remote desktop text.
    var casPeak: Float {
        switch self {
        case .off: return 0
        case .low: return -0.06
        case .medium: return -0.10
        case .high: return -0.14
        }
    }

    /// Equivalent `CISharpenLuminance` sharpness for `AVSampleBufferDisplayLayer` compositor path.
    var ciSharpness: Double {
        switch self {
        case .off: return 0.0
        case .low: return 0.25
        case .medium: return 0.50
        case .high: return 0.80
        }
    }

    var next: VideoEnhanceLevel {
        switch self {
        case .off: return .low
        case .low: return .medium
        case .medium: return .high
        case .high: return .off
        }
    }
}

/// Reusable Metal compute shader implementing Clamped Catmull-Rom 4x4 upscaling + Luma-only AMD CAS
/// sharpening (zero chroma fringing on 4:2:0 decoded textures), plus a zero-copy CoreImage luminance
/// sharpen filter builder for `AVSampleBufferDisplayLayer`.
final class MetalVideoEnhancer {
    static let metalShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    constant float3 kRec709Luma = float3(0.2126, 0.7152, 0.0722);

    kernel void catmull_rom_upscale(
        texture2d<float, access::sample> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 srcSize = float2(src.get_width(), src.get_height());
        float2 dstSize = float2(dst.get_width(), dst.get_height());
        float2 pos = (float2(gid) + 0.5) * (srcSize / dstSize);
        float2 t1 = floor(pos - 0.5) + 0.5;
        float2 f = pos - t1;
        float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
        float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
        float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
        float2 w3 = f * f * (-0.5 + 0.5 * f);
        float2 w12 = w1 + w2;
        float2 t0 = (t1 - 1.0) / srcSize;
        float2 t3 = (t1 + 2.0) / srcSize;
        float2 t12 = (t1 + w2 / w12) / srcSize;

        float3 c =
            (src.sample(linearSampler, float2(t0.x, t0.y)).rgb * w0.x
                + src.sample(linearSampler, float2(t12.x, t0.y)).rgb * w12.x
                + src.sample(linearSampler, float2(t3.x, t0.y)).rgb * w3.x) * w0.y
          + (src.sample(linearSampler, float2(t0.x, t12.y)).rgb * w0.x
                + src.sample(linearSampler, float2(t12.x, t12.y)).rgb * w12.x
                + src.sample(linearSampler, float2(t3.x, t12.y)).rgb * w3.x) * w12.y
          + (src.sample(linearSampler, float2(t0.x, t3.y)).rgb * w0.x
                + src.sample(linearSampler, float2(t12.x, t3.y)).rgb * w12.x
                + src.sample(linearSampler, float2(t3.x, t3.y)).rgb * w3.x) * w3.y;

        int2 i = int2(floor(t1));
        int2 m = int2(src.get_width() - 1, src.get_height() - 1);
        float3 a = src.read(uint2(clamp(i, int2(0), m))).rgb;
        float3 b = src.read(uint2(clamp(i + int2(1, 0), int2(0), m))).rgb;
        float3 d = src.read(uint2(clamp(i + int2(0, 1), int2(0), m))).rgb;
        float3 e = src.read(uint2(clamp(i + int2(1, 1), int2(0), m))).rgb;
        float3 clamped = clamp(c, min(min(a, b), min(d, e)), max(max(a, b), max(d, e)));
        dst.write(float4(clamped, 1.0), gid);
    }

    kernel void cas_luma_sharpen(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant float &peak [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        int2 m = int2(src.get_width() - 1, src.get_height() - 1);
        int2 p = int2(gid);
        auto lumaAt = [&](int2 q) -> float {
            return dot(src.read(uint2(clamp(q, int2(0), m))).rgb, kRec709Luma);
        };
        float3 rgb = src.read(gid).rgb;
        float e = dot(rgb, kRec709Luma);
        float a = lumaAt(p + int2(-1, -1)), b = lumaAt(p + int2(0, -1)), c = lumaAt(p + int2(1, -1));
        float d = lumaAt(p + int2(-1, 0)), f = lumaAt(p + int2(1, 0));
        float g = lumaAt(p + int2(-1, 1)), h = lumaAt(p + int2(0, 1)), i = lumaAt(p + int2(1, 1));
        float mn = min(min(min(d, e), min(f, b)), h);
        mn += min(mn, min(min(a, c), min(g, i)));
        float mx = max(max(max(d, e), max(f, b)), h);
        mx += max(mx, max(max(a, c), max(g, i)));
        float amp = sqrt(clamp(min(mn, 2.0 - mx) / max(mx, 1e-5), 0.0, 1.0));
        float w = amp * peak;
        float l = (e + w * (b + d + f + h)) / (1.0 + 4.0 * w);
        dst.write(float4(clamp(rgb + (l - e), 0.0, 1.0), 1.0), gid);
    }
    """

    let device: MTLDevice
    let upscalePipeline: MTLComputePipelineState
    let sharpenPipeline: MTLComputePipelineState

    init?(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let device else { return nil }
        guard let lib = try? device.makeLibrary(source: Self.metalShaderSource, options: nil),
              let upFn = lib.makeFunction(name: "catmull_rom_upscale"),
              let shFn = lib.makeFunction(name: "cas_luma_sharpen"),
              let upPipe = try? device.makeComputePipelineState(function: upFn),
              let shPipe = try? device.makeComputePipelineState(function: shFn) else {
            return nil
        }
        self.device = device
        self.upscalePipeline = upPipe
        self.sharpenPipeline = shPipe
    }

    /// Creates a GPU-accelerated luminance-only `CIFilter` suitable for attaching to `AVSampleBufferDisplayLayer`.
    static func makeLayerSharpenFilter(level: VideoEnhanceLevel) -> CIFilter? {
        guard level != .off, let filter = CIFilter(name: "CISharpenLuminance") else {
            return nil
        }
        filter.setValue(level.ciSharpness, forKey: kCIInputSharpnessKey)
        filter.setValue(1.2, forKey: kCIInputRadiusKey)
        return filter
    }
}
