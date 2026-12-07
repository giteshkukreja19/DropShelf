import Foundation
import ShelfMediaCore
import ImageIO
import UniformTypeIdentifiers

/// Extracts plain text from an image file (JPEG/PNG/HEIC/TIFF/WebP).
enum ImageOCR {
    static func extractText(source: URL) async throws -> String {
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw OCRError.sourceMissing
        }
        try Task.checkCancellation()
        let workerReply: MediaWorkerReply?
        do { workerReply = try await ShelfMediaWorkerClient.runAsync(.ocr(source: source)) }
        catch is CancellationError { throw CancellationError() }
        catch ShelfMediaWorkerClient.Failure.launch(_) { workerReply = nil }
        catch { throw OCRError.recognitionFailed(reason: error.localizedDescription) }
        try Task.checkCancellation()
        if let reply = workerReply {
            switch reply.status {
            case .success:
                guard let text = reply.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw OCRError.noTextFound }
                return text
            case .noText: throw OCRError.noTextFound
            case .sourceMissing, .sourceUnreadable: break // local file permission may differ for the helper
            default: throw OCRError.recognitionFailed(reason: reply.reason ?? "Media worker failed.")
            }
        }
        let decoded: CGImage? = autoreleasepool {
            guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(imageSource, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 8192] as CFDictionary)
        }
        guard let cgImage = decoded else {
            throw OCRError.sourceUnreadable
        }

        try Task.checkCancellation()
        let lines: [RecognizedLine]
        do {
            lines = try await OCREngine.recognize(image: cgImage)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OCRError.recognitionFailed(reason: error.localizedDescription)
        }

        try Task.checkCancellation()
        let joined = lines.map(\.text).joined(separator: "\n")
        guard !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OCRError.noTextFound
        }
        return joined
    }
}
