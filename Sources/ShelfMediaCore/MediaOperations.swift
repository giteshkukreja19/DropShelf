import Foundation
import CoreGraphics
import ImageIO
import Vision
import UniformTypeIdentifiers

public struct MediaRecognizedLine: Equatable, Sendable {
    public let text: String
    public let boundingBox: CGRect
}

/// The exact same recognition and encoding policy is used by the worker and
/// in-process development/permission fallback. No reduced quality settings.
public enum MediaOperations {
    public static func recognize(_ image: CGImage) throws -> [MediaRecognizedLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            return MediaRecognizedLine(text: candidate.string, boundingBox: observation.boundingBox)
        }
    }
    public static func perform(_ request: MediaWorkerRequest) -> MediaWorkerReply {
        autoreleasepool {
            switch request {
            case .ocr(let source): return extract(source)
            case .image(let source, let destination, let format):
                return encode(source: source, destination: destination, format: format)
            }
        }
    }
    private static func extract(_ source: URL) -> MediaWorkerReply {
        guard FileManager.default.fileExists(atPath: source.path) else { return .init(.sourceMissing) }
        guard let input = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(input, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 8192
              ] as CFDictionary) else { return .init(.sourceUnreadable) }
        do {
            let text = try recognize(image).map(\.text).joined(separator: "\n")
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .init(.noText) : .init(.success, text: text)
        } catch { return .init(.encodingFailed, reason: error.localizedDescription) }
    }
    private struct PixelSize: Equatable {
        let width: Int; let height: Int
        var safe: Bool { width > 0 && height > 0 && width <= 16000 && height <= 16000 && width <= 40_000_000 / height }
    }
    private static func orientedSize(_ source: CGImageSource) -> PixelSize? {
        guard let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              w > 0, h > 0 else { return nil }
        let o = (p[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return [5, 6, 7, 8].contains(o) ? PixelSize(width: h, height: w) : PixelSize(width: w, height: h)
    }
    private static func encode(source: URL, destination: URL, format: String) -> MediaWorkerReply {
        let fm = FileManager.default
        guard ["jpeg", "png"].contains(format) else { return .init(.encodingFailed, reason: "Unsupported image format.") }
        guard fm.fileExists(atPath: source.path) else { return .init(.sourceMissing) }
        // Only a new staging file may be written. The parent alone commits it.
        guard source.standardizedFileURL != destination.standardizedFileURL,
              !fm.fileExists(atPath: destination.path), (try? fm.destinationOfSymbolicLink(atPath: destination.path)) == nil else {
            return .init(.destinationUnwritable)
        }
        guard let input = CGImageSourceCreateWithURL(source as CFURL, nil) else { return .init(.sourceUnreadable) }
        guard CGImageSourceGetCount(input) == 1 else { return .init(.encodingFailed, reason: "Animated or multipage images require a dedicated converter.") }
        guard let size = orientedSize(input), size.safe else { return .init(.encodingFailed, reason: "Image dimensions exceed the safe rendering limit or cannot be read.") }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: max(size.width, size.height)]
        guard let image = CGImageSourceCreateThumbnailAtIndex(input, 0, options as CFDictionary), image.width == size.width, image.height == size.height else { return .init(.sourceUnreadable) }
        let type = format == "jpeg" ? UTType.jpeg.identifier : UTType.png.identifier
        let properties: CFDictionary? = format == "jpeg" ? [kCGImageDestinationLossyCompressionQuality: CGFloat(0.9)] as CFDictionary : nil
        guard let encoder = CGImageDestinationCreateWithURL(destination as CFURL, type as CFString, 1, nil) else { return .init(.destinationUnwritable) }
        CGImageDestinationAddImage(encoder, image, properties)
        guard CGImageDestinationFinalize(encoder) else { return .init(.encodingFailed, reason: "image encoder failed") }
        guard let verification = CGImageSourceCreateWithURL(destination as CFURL, nil),
              CGImageSourceGetCount(verification) == 1,
              CGImageSourceGetType(verification).map({ $0 as String }) == Optional(type),
              orientedSize(verification) == size else { return .init(.encodingFailed, reason: "Output type or dimensions could not be verified.") }
        return .init(.success)
    }
}
