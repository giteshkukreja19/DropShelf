import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import ShelfDemo

final class ShelfChunkedUploadTests: XCTestCase {
    typealias Upload = ShelfChunkedUpload
    private let google = URL(string: "https://www.googleapis.com/upload?session=opaque")!
    private let oneDrive = URL(string: "https://sn3302.up.1drv.com/up/session")!
    private let total = Upload.chunkSize * 2 + 17
    private func makeFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 0xAB, count: Int(total)).write(to: url)
        return url
    }
    private static func reply(_ status: Int, _ json: String = "", range: String? = nil, delay: String? = nil) -> Upload.Reply {
        .init(code: status, body: Data(json.utf8), range: range, retryAfter: delay)
    }
    private actor Mock {
        enum Step: Sendable { case response(Upload.Reply), disconnect, cancel }
        var steps: [Step]
        var requests: [String] = []
        var acknowledgements: [Int64] = []
        var pauses: [UInt64] = []
        init(_ steps: [Step]) { self.steps = steps }
        func request(_ r: URLRequest) throws -> Upload.Reply {
            XCTAssertNil(r.value(forHTTPHeaderField: "Authorization"))
            XCTAssertLessThanOrEqual(r.httpBody?.count ?? 0, Int(Upload.chunkSize))
            requests.append((r.httpMethod ?? "") + " " + (r.value(forHTTPHeaderField: "Content-Range") ?? ""))
            guard !steps.isEmpty else { throw Upload.Failure(message: "Unexpected request") }
            switch steps.removeFirst() {
            case .response(let reply): return reply
            case .disconnect: throw URLError(.networkConnectionLost)
            case .cancel: throw CancellationError()
            }
        }
        func record(_ offset: Int64) { acknowledgements.append(offset) }
        func wait(_ ns: UInt64) { pauses.append(ns) }
        func snapshot() -> ([String], [Int64], [UInt64]) { (requests, acknowledgements, pauses) }
    }
    func testGoogleResumesAfterLostResponse() async throws {
        let file = try makeFile(); defer { try? FileManager.default.removeItem(at: file) }
        let c = Upload.chunkSize
        let m = Mock([.disconnect, .response(Self.reply(308, range: "bytes=0-\(c-1)")), .response(Self.reply(308, range: "bytes=0-\(2*c-1)")), .response(Self.reply(200, "{\"id\":\"done\"}"))])
        let result = try await Upload.transfer(file: file, size: total, sessionURL: google, provider: .google, transport: { try await m.request($0) }, pause: { await m.wait($0) }, progress: { await m.record($0) })
        XCTAssertEqual(result, Data("{\"id\":\"done\"}".utf8))
        let (requests, progress, pauses) = await m.snapshot()
        XCTAssertEqual(requests, ["PUT bytes 0-\(c-1)/\(total)", "PUT bytes */\(total)", "PUT bytes \(c)-\(2*c-1)/\(total)", "PUT bytes \(2*c)-\(total-1)/\(total)"])
        XCTAssertEqual(progress, [c, 2*c, total]); XCTAssertEqual(pauses, [1_000_000_000])
    }
    func testOneDriveRateLimitAndStatusProbe() async throws {
        let file = try makeFile(); defer { try? FileManager.default.removeItem(at: file) }
        let c = Upload.chunkSize
        let m = Mock([.response(Self.reply(429, delay: "3")), .response(Self.reply(200, "{\"nextExpectedRanges\":[\"0-\"]}")), .response(Self.reply(202, "{\"nextExpectedRanges\":[\"\(c)-\"]}")), .response(Self.reply(202, "{\"nextExpectedRanges\":[\"\(2*c)-\"]}")), .response(Self.reply(201, "{\"id\":\"done\"}"))])
        _ = try await Upload.transfer(file: file, size: total, sessionURL: oneDrive, provider: .oneDrive, transport: { try await m.request($0) }, pause: { await m.wait($0) }, progress: { await m.record($0) })
        let (requests, progress, pauses) = await m.snapshot()
        XCTAssertEqual(requests, ["PUT bytes 0-\(c-1)/\(total)", "GET ", "PUT bytes 0-\(c-1)/\(total)", "PUT bytes \(c)-\(2*c-1)/\(total)", "PUT bytes \(2*c)-\(total-1)/\(total)"])
        XCTAssertEqual(progress, [c, 2*c, total]); XCTAssertEqual(pauses, [3_000_000_000])
    }
    func testRejectsSkippedBytesAndUnexpectedCompletion() async throws {
        let file = try makeFile(); defer { try? FileManager.default.removeItem(at: file) }
        let cases: [[Mock.Step]] = [
            [.disconnect, .response(Self.reply(308, range: "bytes=0-\(2*Upload.chunkSize-1)"))],
            [.response(Self.reply(200, "{\"id\":\"wrong\"}"))],
            [.response(Self.reply(308, range: "bytes=1-7"))],
            [.response(Self.reply(404))]
        ]
        for steps in cases {
            let m = Mock(steps)
            do {
                _ = try await Upload.transfer(file: file, size: total, sessionURL: google, provider: .google, transport: { try await m.request($0) }, pause: { await m.wait($0) }, progress: { await m.record($0) })
                XCTFail("Unexpected success")
            } catch { let (_, progress, _) = await m.snapshot(); XCTAssertTrue(progress.isEmpty) }
        }
    }
    func testRetryLimitAndNoNewSession() async throws {
        let file = try makeFile(); defer { try? FileManager.default.removeItem(at: file) }
        let m = Mock(Array(repeating: .response(Self.reply(503)), count: 5))
        do {
            _ = try await Upload.transfer(file: file, size: total, sessionURL: google, provider: .google, transport: { try await m.request($0) }, pause: { await m.wait($0) }, progress: { await m.record($0) })
            XCTFail("Unexpected success")
        } catch { let (requests, progress, pauses) = await m.snapshot(); XCTAssertEqual(requests.count, 5); XCTAssertTrue(progress.isEmpty); XCTAssertEqual(pauses, [1,2,4,8].map { UInt64($0)*1_000_000_000 }) }
    }
    func testChangedFileStopsBeforeNextChunk() async throws {
        let file = try makeFile(); defer { try? FileManager.default.removeItem(at: file) }
        let c = Upload.chunkSize
        let m = Mock([.response(Self.reply(308, range: "bytes=0-\(c-1)"))])
        do {
            _ = try await Upload.transfer(file: file, size: total, sessionURL: google, provider: .google, transport: { request in
                let reply = try await m.request(request)
                try Data([1]).write(to: file, options: .atomic)
                return reply
            }, pause: { _ in }, progress: { await m.record($0) })
            XCTFail("Unexpected success")
        } catch { let (requests, _, _) = await m.snapshot(); XCTAssertEqual(requests.count, 1) }
    }
    func testCancellationDoesNotRetry() async throws {
        let file = try makeFile(); defer { try? FileManager.default.removeItem(at: file) }
        let m = Mock([.response(Self.reply(503))])
        do {
            _ = try await Upload.transfer(file: file, size: total, sessionURL: oneDrive, provider: .oneDrive, transport: { try await m.request($0) }, pause: { _ in throw CancellationError() }, progress: { await m.record($0) })
            XCTFail("Unexpected success")
        } catch is CancellationError { let (requests, progress, _) = await m.snapshot(); XCTAssertEqual(requests.count, 1); XCTAssertTrue(progress.isEmpty) }
    }
    func testSessionHostAndRangeValidation() throws {
        XCTAssertTrue(Upload.validSession(google, provider: .google)); XCTAssertTrue(Upload.validSession(oneDrive, provider: .oneDrive))
        for value in ["http://sn3302.up.1drv.com/up/x", "https://1drv.com.evil.test/x", "https://name@1drv.com/x", "https://1drv.com:123/x"] {
            XCTAssertFalse(Upload.validSession(URL(string: value)!, provider: .oneDrive))
        }
        XCTAssertFalse(Upload.validSession(oneDrive, provider: .google))
        XCTAssertThrowsError(try Upload.state(Self.reply(202, "{\"nextExpectedRanges\":[\"0-4\",\"8-\"]}"), provider: .oneDrive, total: total, probe: false))
        XCTAssertThrowsError(try Upload.state(Self.reply(202, "{\"nextExpectedRanges\":[\"-1-\"]}"), provider: .oneDrive, total: total, probe: false))
        XCTAssertThrowsError(try Upload.delay(0, retryAfter: "120"))
        XCTAssertEqual(Upload.chunkSize % (320*1024), 0); XCTAssertEqual(Upload.chunkSize % (256*1024), 0)
    }
}
