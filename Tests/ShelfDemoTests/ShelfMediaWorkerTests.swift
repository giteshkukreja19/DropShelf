import Foundation
import XCTest
import ShelfMediaCore
@testable import ShelfDemo

final class ShelfMediaWorkerTests: XCTestCase {
    private var request: MediaWorkerRequest { .ocr(source: URL(fileURLWithPath: "/tmp/a space.png")) }
    func testProtocolRoundTrip() throws {
        XCTAssertEqual(MediaWorkerRequest(arguments: request.arguments), request)
        let reply = MediaWorkerReply(.success, text: "Hello\n世界")
        XCTAssertEqual(try JSONDecoder().decode(MediaWorkerReply.self, from: JSONEncoder().encode(reply)), reply)
    }
    func testRejectsInvalidRequests() {
        XCTAssertNil(MediaWorkerRequest(arguments: ["ocr-v1", "relative.png"]))
        XCTAssertNil(MediaWorkerRequest(arguments: ["ocr-v2", "/tmp/a.png"]))
        XCTAssertNil(MediaWorkerRequest(arguments: ["image-v1", "/tmp/a.png", "/tmp/a.png", "png"]))
        XCTAssertNil(MediaWorkerRequest(arguments: ["image-v1", "/tmp/a.png", "/tmp/b.mp4", "mp4"]))
        XCTAssertNil(MediaWorkerRequest(arguments: ["image-v1", "/tmp/a.png", "/tmp/b.png", "jpeg"]))
    }
    private func withExecutable(_ body: String, _ action: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("fake-worker")
        try ("#!/bin/sh\n" + body + "\n").write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        try action(script)
    }
    func testProcessReplyAndExit() throws {
        try withExecutable("printf '%s' '{\"version\":1,\"status\":\"success\",\"text\":\"Hello\"}'") { script in
            let reply = try ShelfMediaWorkerClient.execute(request, executable: script, control: .init(), timeoutSeconds: 3)
            XCTAssertEqual(reply, .init(.success, text: "Hello"))
        }
    }
    func testInvalidAndCrashedReply() throws {
        try withExecutable("printf 'not-json'") { script in
            XCTAssertThrowsError(try ShelfMediaWorkerClient.execute(request, executable: script, control: .init(), timeoutSeconds: 3)) { error in
                guard case ShelfMediaWorkerClient.Failure.invalidReply = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
        try withExecutable("exit 42") { script in
            XCTAssertThrowsError(try ShelfMediaWorkerClient.execute(request, executable: script, control: .init(), timeoutSeconds: 3)) { error in
                guard case ShelfMediaWorkerClient.Failure.exited(42) = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
    }
    func testCancellationBeforeLaunch() throws {
        let control = ShelfMediaWorkerClient.Control(); control.cancel()
        try withExecutable("exit 42") { script in
            XCTAssertThrowsError(try ShelfMediaWorkerClient.execute(request, executable: script, control: control, timeoutSeconds: 3)) { error in
                XCTAssertTrue(error is CancellationError)
            }
        }
    }
    func testCancellationDuringWork() throws {
        let control = ShelfMediaWorkerClient.Control()
        try withExecutable("exec /bin/sleep 20") { script in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { control.cancel() }
            XCTAssertThrowsError(try ShelfMediaWorkerClient.execute(request, executable: script, control: control, timeoutSeconds: 3)) { error in
                XCTAssertTrue(error is CancellationError)
            }
        }
    }
    func testTimeoutTerminatesChild() throws {
        try withExecutable("exec /bin/sleep 20") { script in
            XCTAssertThrowsError(try ShelfMediaWorkerClient.execute(request, executable: script, control: .init(), timeoutSeconds: 0.2)) { error in
                guard case ShelfMediaWorkerClient.Failure.timedOut = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
    }
}
