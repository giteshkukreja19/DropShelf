import Foundation
import ShelfMediaCore

/// Serialize optional media workers across OCR and simple conversion jobs.
/// A helper owns heavy allocations only for the duration of its request.
enum ShelfMediaWorkerClient {
    enum Failure: LocalizedError {
        case launch(String), invalidReply, exited(Int32), timedOut
        var errorDescription: String? {
            switch self {
            case .launch(let detail): return "Media worker could not start: \(detail)"
            case .invalidReply: return "Media worker returned an invalid response."
            case .exited(let code): return "Media worker stopped (status \(code))."
            case .timedOut: return "Media worker exceeded its processing limit."
            }
        }
    }
    final class Control: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false
        private var timedOut = false
        func start(_ child: Process) throws {
            lock.lock(); defer { lock.unlock() }
            guard !cancelled else { throw CancellationError() }
            do { try child.run(); process = child }
            catch { throw Failure.launch(error.localizedDescription) }
        }
        func cancel() {
            lock.lock(); defer { lock.unlock() }
            cancelled = true
            if let process, process.isRunning { process.terminate() }
        }
        func timeout() {
            lock.lock(); defer { lock.unlock() }
            guard let process, process.isRunning else { return }
            timedOut = true; process.terminate()
        }
        func check() throws {
            lock.lock(); defer { lock.unlock() }
            if cancelled { throw CancellationError() }
            if timedOut { throw Failure.timedOut }
        }
        func clear() { lock.lock(); defer { lock.unlock() }; process = nil }
    }
    private static let queue = DispatchQueue(label: "DropShelf.MediaWorker.serial", qos: .userInitiated)
    private static var executable: URL? {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else { return nil }
        let url = bundle.appendingPathComponent("Contents/MacOS/DropShelfMediaWorker")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }
    /// nil means no helper is present (SwiftPM development/test execution).
    static func run(_ request: MediaWorkerRequest, control: Control = Control()) throws -> MediaWorkerReply? {
        try queue.sync {
            try control.check()
            guard let executable else { return nil }
            return try execute(request, executable: executable, control: control)
        }
    }
    static func runAsync(_ request: MediaWorkerRequest) async throws -> MediaWorkerReply? {
        let control = Control()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MediaWorkerReply?, Error>) in
                queue.async {
                    do {
                        try control.check()
                        let reply = try ShelfMediaWorkerClient.executable.map { try ShelfMediaWorkerClient.execute(request, executable: $0, control: control) }
                        try control.check()
                        continuation.resume(returning: reply)
                    } catch { continuation.resume(throwing: error) }
                }
            }
        }, onCancel: { control.cancel() })
    }
    // Injectable executable for protocol/cancellation regression tests.
    static func execute(_ request: MediaWorkerRequest, executable: URL, control: Control, timeoutSeconds: Double = 300) throws -> MediaWorkerReply {
        let child = Process()
        child.executableURL = executable
        child.arguments = request.arguments
        child.standardInput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        let output = Pipe()
        child.standardOutput = output
        try control.start(child)
        let watchdog = DispatchWorkItem { control.timeout() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: watchdog)
        defer { watchdog.cancel(); control.clear(); try? output.fileHandleForReading.close() }
        // Drain while the child runs, avoiding a full stdout pipe deadlock.
        var bytes = Data()
        do {
            while let chunk = try output.fileHandleForReading.read(upToCount: 64 * 1024), !chunk.isEmpty {
                if chunk.count > MediaWorkerReply.maximumReplyBytes - bytes.count {
                    throw Failure.invalidReply
                }
                bytes.append(chunk)
            }
        } catch {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
            try control.check()
            throw error
        }
        child.waitUntilExit()
        try control.check()
        guard child.terminationReason == .exit, child.terminationStatus == 0 else { throw Failure.exited(child.terminationStatus) }
        guard let reply = try? JSONDecoder().decode(MediaWorkerReply.self, from: bytes), reply.version == 1 else { throw Failure.invalidReply }
        return reply
    }
}
