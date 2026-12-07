import Foundation

/// Local, versioned protocol. Only paths and operation names cross the
/// process boundary; no decoded image or model is retained by the caller.
public enum MediaWorkerStatus: String, Codable, Sendable {
    case success, sourceMissing, sourceUnreadable, destinationUnwritable, encodingFailed, noText
}
public struct MediaWorkerReply: Codable, Equatable, Sendable {
    public let version: Int
    public let status: MediaWorkerStatus
    public let text: String?
    public let reason: String?
    public init(_ status: MediaWorkerStatus, text: String? = nil, reason: String? = nil) {
        self.version = 1; self.status = status; self.text = text; self.reason = reason
    }
    public static let maximumReplyBytes = 16 * 1024 * 1024
}
public enum MediaWorkerRequest: Equatable, Sendable {
    case ocr(source: URL)
    case image(source: URL, destination: URL, format: String)
    public var arguments: [String] {
        switch self {
        case .ocr(let source): return ["ocr-v1", source.path]
        case .image(let source, let destination, let format): return ["image-v1", source.path, destination.path, format]
        }
    }
    public init?(arguments: [String]) {
        func absolute(_ value: String) -> URL? {
            guard value.hasPrefix("/"), !value.utf8.contains(0) else { return nil }
            return URL(fileURLWithPath: value)
        }
        if arguments.count == 2, arguments[0] == "ocr-v1", let source = absolute(arguments[1]) {
            self = .ocr(source: source)
        } else if arguments.count == 4, arguments[0] == "image-v1", let source = absolute(arguments[1]),
                  let dest = absolute(arguments[2]), ["jpeg", "png"].contains(arguments[3]),
                  source.standardizedFileURL != dest.standardizedFileURL,
                  dest.standardizedFileURL.pathExtension == (arguments[3] == "jpeg" ? "jpg" : "png") {
            self = .image(source: source, destination: dest, format: arguments[3])
        } else { return nil }
    }
}
