import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo

// ScreenCaptureKit may deliver idle/incomplete frames during stream startup.
// Wait for a real video frame before attaching the native recording writer.
@available(macOS 15.0, *)
final class ShelfRecordingFrameProbe: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var ready = false
    var hasFrame: Bool { lock.lock(); defer { lock.unlock() }; return ready }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !hasFrame, CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer),
              CMSampleBufferGetPresentationTimeStamp(sampleBuffer).isNumeric,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              CVPixelBufferGetWidth(buffer) >= 2, CVPixelBufferGetHeight(buffer) >= 2,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, raw == SCFrameStatus.complete.rawValue else { return }
        lock.lock(); ready = true; lock.unlock()
    }
}
