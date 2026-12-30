import CoreImage
import Foundation

/// Client-side GPU sharpness enhancement level.
enum VideoEnhanceLevel: String, CaseIterable, Sendable {
    case off
    case low
    case medium
    case high

    /// `CISharpenLuminance` sharpness for the `AVSampleBufferDisplayLayer` compositor path.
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

/// CoreImage luminance-only sharpen filter builder for `AVSampleBufferDisplayLayer`.
final class MetalVideoEnhancer {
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
