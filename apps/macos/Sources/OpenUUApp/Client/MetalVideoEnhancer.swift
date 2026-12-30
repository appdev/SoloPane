import CoreImage
import Foundation

/// Client-side GPU sharpness enhancement level.
enum VideoEnhanceLevel: Sendable {
    case off
    case low

    static func resolved(stillSize: CGSize?, displaySize: CGSize, interacting: Bool) -> VideoEnhanceLevel {
        guard !interacting, let stillSize, stillSize.width > 0, stillSize.height > 0,
              displaySize.width > stillSize.width * 1.01,
              displaySize.height > stillSize.height * 1.01 else { return .off }
        return .low
    }
}

/// CoreImage luminance-only sharpen filter builder for `AVSampleBufferDisplayLayer`.
final class MetalVideoEnhancer {
    /// Creates a GPU-accelerated luminance-only `CIFilter` suitable for attaching to `AVSampleBufferDisplayLayer`.
    static func makeLayerSharpenFilter(level: VideoEnhanceLevel) -> CIFilter? {
        guard level == .low, let filter = CIFilter(name: "CISharpenLuminance") else {
            return nil
        }
        filter.setValue(0.25, forKey: kCIInputSharpnessKey)
        filter.setValue(1.2, forKey: kCIInputRadiusKey)
        return filter
    }
}
