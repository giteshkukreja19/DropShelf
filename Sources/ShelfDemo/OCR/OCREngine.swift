import Foundation
import ShelfMediaCore
import CoreGraphics

/// One recognized line of text. `boundingBox` uses Vision's native
/// normalized-bottom-up convention: origin at lower-left of the image,
/// values in 0...1.
struct RecognizedLine: Equatable, Sendable {
    let text: String
    let boundingBox: CGRect
}

/// Pure async Vision wrapper. Designed to be called off the main thread.
enum OCREngine {
    private static let queue = DispatchQueue(label: "DropShelf.OCR.vision", qos: .userInitiated)
    // A queued recognition must not consume Vision resources after its caller cancels.
    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        func check() throws {
            lock.lock(); let value = cancelled; lock.unlock()
            if value { throw CancellationError() }
        }
    }
    static func recognize(image: CGImage) async throws -> [RecognizedLine] {
        try Task.checkCancellation()
        let flag = CancellationFlag()
        let result: [RecognizedLine] = try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[RecognizedLine], Error>) in
            queue.async {
                autoreleasepool {
                do {
                    try flag.check()
                    let recognized = try MediaOperations.recognize(image)
                    try flag.check()
                    let lines = recognized.map { RecognizedLine(text: $0.text, boundingBox: $0.boundingBox) }
                    continuation.resume(returning: lines)
                } catch { continuation.resume(throwing: error) }
                }
            }
        }
        }, onCancel: { flag.cancel() })
        try Task.checkCancellation()
        return result
    }
}
