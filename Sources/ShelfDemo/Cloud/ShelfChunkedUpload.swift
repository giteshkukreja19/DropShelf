import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Session URLs are temporary capabilities. Never persist, log, redirect or attach OAuth credentials to them.
enum ShelfChunkedUpload {
    enum Provider: Sendable { case google, oneDrive }
    static let threshold: Int64 = 10 * 1024 * 1024
    static let chunkSize: Int64 = 5 * 1024 * 1024 // multiple of both 256 KiB and 320 KiB
    struct Failure: LocalizedError { let message: String; var errorDescription: String? { message } }
    struct Reply: Sendable {
        let code: Int
        let body: Data
        let range: String?
        let retryAfter: String?
    }
    enum State: Equatable { case offset(Int64), complete(Data) }
    typealias Transport = @Sendable (URLRequest) async throws -> Reply
    typealias Pause = @Sendable (UInt64) async throws -> Void

    static func validSession(_ url: URL, provider: Provider) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.fragment == nil, url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        switch provider {
        case .google: return host == "www.googleapis.com"
        case .oneDrive:
            return ["1drv.com", "onedrive.com", "sharepoint.com", "storage.live.com"].contains { host == $0 || host.hasSuffix("." + $0) }
        }
    }
    static func state(_ reply: Reply, provider: Provider, total: Int64, probe: Bool) throws -> State {
        if (reply.code == 200 || reply.code == 201) && (provider == .google || !probe) {
            // A final response must include a nonempty provider item identifier.
            guard let obj = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
                  let id = obj["id"] as? String, !id.isEmpty else { throw Failure(message: "Upload completion was not confirmed by the server.") }
            return .complete(reply.body)
        }
        let next: Int64
        switch provider {
        case .google:
            guard reply.code == 308 else { throw Failure(message: "Google upload session returned HTTP \(reply.code).") }
            if let range = reply.range {
                guard range.hasPrefix("bytes=0-"), let last = Int64(range.dropFirst(8)), last >= 0, last < total else { throw Failure(message: "Invalid Google upload range.") }
                next = last + 1
            } else { next = 0 }
        case .oneDrive:
            guard reply.code == 202 || (probe && reply.code == 200),
                  let obj = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
                  let ranges = obj["nextExpectedRanges"] as? [String], ranges.count == 1,
                  let first = ranges.first, first.hasSuffix("-"), let offset = Int64(first.dropLast()) else {
                throw Failure(message: "OneDrive did not return a supported sequential upload range (HTTP \(reply.code)).")
            }
            next = offset
        }
        let alignment: Int64 = provider == .google ? 256 * 1024 : 320 * 1024
        guard next >= 0, next < total, next % alignment == 0 else { throw Failure(message: "Upload session returned an invalid byte offset.") }
        return .offset(next)
    }
    static func retryable(_ code: Int) -> Bool { code == 408 || code == 429 || (500...599).contains(code) || code == 416 }
    static func transient(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .resourceUnavailable].contains(error.code)
    }
    static func delay(_ attempt: Int, retryAfter: String?) throws -> UInt64 {
        // Do not silently retry before a provider's longer rate-limit delay.
        let server: Double
        if let retryAfter {
            if let seconds = Double(retryAfter), seconds.isFinite, seconds >= 0 { server = seconds }
            else {
                let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                guard let date = formatter.date(from: retryAfter) else { throw Failure(message: "Provider requested an unsupported retry delay. Try again later.") }
                server = max(0, date.timeIntervalSinceNow)
            }
        } else { server = 0 }
        guard server <= 60 else { throw Failure(message: "Provider requested a longer retry delay. Try again later.") }
        return UInt64(max(server, Double(1 << min(5, max(0, attempt)))) * 1_000_000_000)
    }
    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
    static func upload(file: URL, size: Int64, sessionURL: URL, provider: Provider,
                       progress: @escaping @Sendable (Int64) async -> Void) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.httpCookieStorage = nil; config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false; config.timeoutIntervalForRequest = 90; config.timeoutIntervalForResource = 180
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await transfer(file: file, size: size, sessionURL: sessionURL, provider: provider, transport: { request in
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw Failure(message: "Invalid upload response.") }
            return Reply(code: response.statusCode, body: data, range: response.value(forHTTPHeaderField: "Range"), retryAfter: response.value(forHTTPHeaderField: "Retry-After"))
        }, progress: progress)
    }
    /// Nonisolated async work: file reads and response parsing do not occupy the UI actor.
    static func transfer(file: URL, size: Int64, sessionURL: URL, provider: Provider, transport: Transport,
                         pause: Pause = { try await Task.sleep(nanoseconds: $0) },
                         progress: @escaping @Sendable (Int64) async -> Void) async throws -> Data {
        guard size > 0, validSession(sessionURL, provider: provider) else { throw Failure(message: "Invalid upload session or file size.") }
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .fileResourceIdentifierKey]
        func metadata() throws -> URLResourceValues { try URL(fileURLWithPath: file.path).resourceValues(forKeys: keys) }
        let original = try metadata()
        guard original.isRegularFile == true, original.fileSize.map(Int64.init) == size else { throw Failure(message: "Source file changed before upload.") }
        let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
        func validateSource() throws {
            let fresh = try metadata()
            let sameID: Bool
            if let old = original.fileResourceIdentifier as? NSObject, let new = fresh.fileResourceIdentifier as? NSObject { sameID = old.isEqual(new) }
            else { sameID = true }
            guard fresh.isRegularFile == true, fresh.fileSize.map(Int64.init) == size, fresh.contentModificationDate == original.contentModificationDate, sameID else { throw Failure(message: "Source file changed during upload. Completion is unconfirmed.") }
        }
        var offset: Int64 = 0, highestAttempted: Int64 = 0, failures = 0, probing = false
        while offset < size {
            try Task.checkCancellation(); try validateSource()
            var request = URLRequest(url: sessionURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
            let end: Int64
            if probing {
                end = offset
                if provider == .google {
                    request.httpMethod = "PUT"; request.setValue("bytes */\(size)", forHTTPHeaderField: "Content-Range"); request.setValue("0", forHTTPHeaderField: "Content-Length"); request.httpBody = Data()
                } else { request.httpMethod = "GET" }
            } else {
                let length = min(chunkSize, size - offset); end = offset + length
                try handle.seek(toOffset: UInt64(offset))
                guard let data = try handle.read(upToCount: Int(length)), data.count == Int(length) else { throw Failure(message: "Source file changed during upload.") }
                try validateSource()
                request.httpMethod = "PUT"; request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                request.setValue(String(length), forHTTPHeaderField: "Content-Length")
                request.setValue("bytes \(offset)-\(end-1)/\(size)", forHTTPHeaderField: "Content-Range")
                request.httpBody = data
                highestAttempted = max(highestAttempted, end)
            }
            let response: Reply
            do { response = try await transport(request) }
            catch {
                try Task.checkCancellation()
                guard transient(error), failures < 4 else { throw Failure(message: "Transfer interrupted; upload completion is unconfirmed. Check your cloud folder before retrying.") }
                try await pause(try delay(failures, retryAfter: nil)); failures += 1; probing = true; continue
            }
            try Task.checkCancellation()
            if retryable(response.code) {
                guard failures < 4 else { throw Failure(message: "Upload retry limit reached (HTTP \(response.code)). Check your cloud folder before retrying.") }
                try await pause(try delay(failures, retryAfter: response.retryAfter)); failures += 1; probing = true; continue
            }
            if response.code == 404 || response.code == 410 { throw Failure(message: "Upload session expired or is no longer available. Check your cloud folder before starting a new upload.") }
            switch try state(response, provider: provider, total: size, probe: probing) {
            case .complete(let data):
                guard highestAttempted == size else { throw Failure(message: "Unexpected early upload completion.") }
                try validateSource(); await progress(size); return data
            case .offset(let next):
                // Only sequential acknowledgements; don't silently skip data or spin forever.
                guard next >= offset, next <= highestAttempted else { throw Failure(message: "Unexpected upload offset; transfer stopped safely.") }
                if next > offset { offset = next; failures = 0; await progress(offset) }
                else if !probing {
                    guard failures < 4 else { throw Failure(message: "Upload made no progress.") }
                    try await pause(try delay(failures, retryAfter: response.retryAfter)); failures += 1
                }
                probing = false
            }
        }
        throw Failure(message: "Upload completion was not confirmed.")
    }
}
