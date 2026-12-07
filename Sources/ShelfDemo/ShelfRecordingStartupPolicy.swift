import Foundation

// H.264 output dimensions must be positive and even. Keep the selected
// aspect ratio, avoid upscaling, and bound oversized Retina inputs.
enum ShelfRecordingStartupPolicy {
    static func isScreenPermissionDenied(domain: String, code: Int) -> Bool {
        domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain" && code == -3801
    }

    static func dimensions(width: Double, height: Double, requestedHeight: Int) -> (width: Int, height: Int)? {
        guard width.isFinite, height.isFinite, width >= 2, height >= 2 else { return nil }
        let heightScale = requestedHeight > 0 ? Double(requestedHeight) / height : 1
        let areaScale = sqrt(8_294_400 / width / height)
        let scale = min(1, heightScale, 4096 / width, 4096 / height, areaScale)
        let w = Int(width * scale) / 2 * 2, h = Int(height * scale) / 2 * 2
        guard w >= 2, h >= 2 else { return nil }
        return (w, h)
    }
}
