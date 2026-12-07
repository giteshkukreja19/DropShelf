import UniformTypeIdentifiers
import Foundation
import AppKit
import SwiftUI
import Security
import CryptoKit
import Network

private struct DriveFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
private struct DesktopConfig: Decodable {
    struct Installed: Decodable { let client_id: String; let client_secret: String }
    let installed: Installed
}
private struct DriveToken: Codable {
    let access_token: String
    let refresh_token: String?
    let expires_in: Double
}
private struct DriveFile: Decodable { let id: String; let webViewLink: String? }
private struct DriveList: Decodable { let files: [DriveFile]; let nextPageToken: String? }

// Loopback OAuth callback; only binds to localhost and accepts the exact state.
private final class DriveCallback {
    let listener: NWListener
    let queue = DispatchQueue(label: "dropshelf.cloud.oauth")
    private(set) var boundPort: UInt16?
    init() throws {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: p)
    }
    func cancel() { listener.cancel() }
    func start(state: String, ready: @escaping (UInt16) -> Void, result: @escaping (Result<String, Error>) -> Void) {
        listener.stateUpdateHandler = { [weak self] status in
            switch status {
            case .ready: if let port = self?.listener.port { self?.boundPort = port.rawValue; ready(port.rawValue) }
            case .failed: result(.failure(DriveFailure("Could not start local sign-in callback.")))
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            conn.start(queue: self.queue)
            self.receive(conn, accumulated: Data(), state: state, result: result)
        }
        listener.start(queue: queue)
    }
    private func receive(_ conn: NWConnection, accumulated: Data, state: String, result: @escaping (Result<String, Error>) -> Void) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, complete, error in
            guard let self else { conn.cancel(); return }
            var bytes = accumulated; bytes.append(data ?? Data())
            guard bytes.count <= 32768, error == nil else { conn.cancel(); return }
            let request = String(decoding: bytes, as: UTF8.self)
            guard request.contains("\r\n\r\n") else {
                if complete { conn.cancel() } else { self.receive(conn, accumulated: bytes, state: state, result: result) }; return
            }
            let parts = request.components(separatedBy: "\r\n").first?.split(separator: " ") ?? []
            let url = parts.count == 3 && parts[0] == "GET" ? URLComponents(string: "http://127.0.0.1" + String(parts[1])) : nil
            let query = url?.queryItems ?? []
            let valid = url?.path == "/oauth/callback" && query.first(where: {$0.name == "state"})?.value == state
            let body = valid ? "Return to DropShelf to finish signing in." : "Invalid callback."
            let reply = "HTTP/1.1 \(valid ? "200 OK" : "400 Bad Request")\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            conn.send(content: Data(reply.utf8), completion: .contentProcessed { _ in conn.cancel() })
            guard valid else { return }
            self.listener.cancel()
            if let code = query.first(where: {$0.name == "code"})?.value { result(.success(code)) }
            else { result(.failure(DriveFailure("Google sign-in was declined."))) }
        }
    }
}

private final class DriveUploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: @Sendable (Int64, Int64) -> Void
    init(report: @escaping @Sendable (Int64, Int64) -> Void) { self.report = report }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        report(totalBytesSent, totalBytesExpectedToSend)
    }
}

@MainActor final class GoogleDriveCloud: ObservableObject {
    static let shared = GoogleDriveCloud()
    @Published private(set) var connected = false
    @Published private(set) var busy = false
    @Published private(set) var configured = false
    @Published private(set) var status = "Not connected"
    @Published private(set) var links: [String] = []
    @Published private(set) var completed = 0
    @Published private(set) var total = 0
    @Published private(set) var fileProgress: Double = 0
    private var progressPanel: NSPanel?
    private var uploadFileIndex = 0
    private var weights = ShelfCorePolicy.BatchProgress(sizes: [])
    var batchProgress: Double { weights.fraction(index: uploadFileIndex, within: fileProgress) }
    @Published var enabled = true { didSet { UserDefaults.standard.set(enabled, forKey: "cloud.google.enabled") } }
    private var callback: DriveCallback?
    private var operation: Task<Void, Never>?
    private var drainingCancellation = false
    private var signInTimeout: Task<Void, Never>?
    private var generation = UUID()
    private var config: DesktopConfig.Installed?
    private var token: DriveToken?
    private let service = (Bundle.main.bundleIdentifier ?? "com.boski.dropshelf") + ".google-drive.v1"
    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:service, kSecAttrAccount as String:account, kSecAttrSynchronizable as String:false]
    }
    @Published private(set) var needsKeychainAccess = false
    private var pendingToken: DriveToken?
    private func store(_ data: Data, _ account: String, interactive: Bool = true) throws {
        let result = ShelfCloudKeychain.write(data, query: query(account), interactive: interactive)
        guard result == errSecSuccess else {
            needsKeychainAccess = true
            throw DriveFailure("Keychain access needed (\(result)). Open Cloud Sharing settings and choose Authorize Keychain.")
        }
    }
    private init() {
        enabled = UserDefaults.standard.object(forKey: "cloud.google.enabled") as? Bool ?? true
        restoreCredentials(interactive: false)
    }
    private func restoreCredentials(interactive: Bool) {
        needsKeychainAccess = false
        switch ShelfCloudKeychain.read(query("configuration"), interactive: interactive) {
        case .data(let bytes):
            if let c = try? JSONDecoder().decode(DesktopConfig.self, from: bytes) { config = c.installed; configured = true }
            else { config = nil; configured = false }
        case .missing: config = nil; configured = false
        case .unavailable: needsKeychainAccess = true
        }
        // Stop after denied/failed config access, rather than showing another prompt.
        if !needsKeychainAccess {
            if let pending = pendingToken {
                do { try store(JSONEncoder().encode(pending), "token", interactive: interactive); token = pending; pendingToken = nil }
                catch { needsKeychainAccess = true }
            } else {
                switch ShelfCloudKeychain.read(query("token"), interactive: interactive) {
                case .data(let bytes):
                    if let t = try? JSONDecoder().decode(DriveToken.self, from: bytes), t.refresh_token != nil { token = t }
                    else { token = nil }
                case .missing: token = nil
                case .unavailable: needsKeychainAccess = true
                }
            }
        }
        connected = !needsKeychainAccess && configured && token?.refresh_token != nil
        status = needsKeychainAccess ? "Saved credentials need Keychain access. Authorize to restore your account." : connected ? "Connected" : configured ? "Ready to connect" : "Not connected"
    }
    func retrySavedCredentials() {
        guard !busy, needsKeychainAccess else { return }
        restoreCredentials(interactive: false)
    }
    func authorizeKeychain() {
        guard !busy else { return }
        restoreCredentials(interactive: true)
    }
    /// Explicit local migration of the desktop client configuration only.
    /// Reauthenticate so the user chooses and authorizes the correct account.
    func reusePreviousConfiguration() {
        guard !busy, !configured, !connected, !needsKeychainAccess else { return }
        var previous = query("configuration"); previous[kSecAttrService as String] = "com.boski.dropshelf.cloud.google-drive.v1"
        guard case .data(let data) = ShelfCloudKeychain.read(previous, interactive: true),
              let c = try? JSONDecoder().decode(DesktopConfig.self, from: data).installed,
              c.client_id.hasSuffix(".apps.googleusercontent.com"), !c.client_secret.isEmpty else {
            status = "Previous configuration unavailable. Import the desktop OAuth JSON instead."; return
        }
        do {
            try store(data, "configuration")
            config = c; configured = true; status = "Ready to connect"
        } catch { status = "Could not save previous configuration. Import the desktop OAuth JSON instead." }
    }
    func importConfiguration() {
        guard !busy, !connected, !needsKeychainAccess else { return }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url); let c = try JSONDecoder().decode(DesktopConfig.self, from: data).installed
            guard c.client_id.hasSuffix(".apps.googleusercontent.com"), !c.client_secret.isEmpty else { throw DriveFailure("Choose Google's Desktop app configuration JSON.") }
            try store(data, "configuration"); config = c; configured = true; status = "Ready to connect"
        } catch { status = "Could not import desktop OAuth configuration." }
    }
    private func random() -> String { var bytes = [UInt8](repeating: 0, count: 32); precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess); return base64(Data(bytes)) }
    private func base64(_ d: Data) -> String { d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
    private func form(_ values: [String:String]) -> Data {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return Data(values.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator:"&").utf8)
    }
    private func checked(_ request: URLRequest, bodyFile: URL? = nil, delegate: URLSessionTaskDelegate? = nil) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let pair: (Data, URLResponse)
        if let bodyFile { pair = try await URLSession.shared.upload(for: request, fromFile: bodyFile, delegate: delegate) } else { pair = try await URLSession.shared.data(for: request) }
        try Task.checkCancellation()
        guard let response = pair.1 as? HTTPURLResponse else { throw DriveFailure("Invalid server response.") }
        guard (200...299).contains(response.statusCode) else { throw DriveFailure("Google request failed (HTTP \(response.statusCode)). Check account access or try again.") }
        return (pair.0, response)
    }
    private func exchange(_ values: [String:String]) async throws -> DriveToken {
        var req = URLRequest(url: URL(string:"https://oauth2.googleapis.com/token")!); req.httpMethod = "POST"; req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField:"Content-Type"); req.httpBody = form(values)
        return try JSONDecoder().decode(DriveToken.self, from: (try await checked(req)).0)
    }
    func connect() {
        guard !busy, !connected, !needsKeychainAccess, let config else { return }
        busy = true; status = "Waiting for Google sign-in…"; let id = UUID(); generation = id
        let state = random(), verifier = random(), challenge = base64(Data(SHA256.hash(data: Data(verifier.utf8))))
        do {
            let cb = try DriveCallback(); callback = cb
            // Callback can arrive only after the listener provides its bound port.
            cb.start(state: state, ready: { [weak self] port in
                Task { @MainActor in
                    guard let self, self.generation == id else { return }
                    let redirect = "http://127.0.0.1:\(port)/oauth/callback"
                    var url = URLComponents(string:"https://accounts.google.com/o/oauth2/v2/auth")!
                    url.queryItems = ["client_id":config.client_id,"redirect_uri":redirect,"response_type":"code","scope":"https://www.googleapis.com/auth/drive.file","access_type":"offline","prompt":"consent select_account","state":state,"code_challenge":challenge,"code_challenge_method":"S256"].map { URLQueryItem(name:$0.key,value:$0.value) }
                    guard let target = url.url, NSWorkspace.shared.open(target) else { self.cancel(); self.status = "Could not open browser"; return }
                }
            }, result: { [weak self, weak cb] result in
                Task { @MainActor in
                    guard let self, self.generation == id, self.busy, self.operation == nil else { return }
                    self.signInTimeout?.cancel(); self.signInTimeout = nil
                    self.operation = Task {
                        do {
                            let code = try result.get()
                            guard let port = cb?.boundPort else { throw DriveFailure("Local sign-in callback unavailable.") }
                            let t = try await self.exchange(["client_id":config.client_id,"client_secret":config.client_secret,"code":code,"code_verifier":verifier,"grant_type":"authorization_code","redirect_uri":"http://127.0.0.1:\(port)/oauth/callback"])
                            guard self.generation == id else { return }
                            guard t.refresh_token != nil else { throw DriveFailure("No refresh token received. Reconnect and grant access.") }
                            self.pendingToken = t
                            try self.store(JSONEncoder().encode(t), "token"); self.pendingToken = nil; self.token = t; self.connected = true; self.status = "Connected"
                        } catch { if self.generation == id { self.status = error.localizedDescription } }
                        if self.generation == id { self.busy = false; self.callback = nil; self.operation = nil }
                    }
                }
            })
            signInTimeout = Task {
                try? await Task.sleep(nanoseconds: 180_000_000_000)
                guard !Task.isCancelled, generation == id, busy, operation == nil else { return }
                cancel(); status = "Sign-in timed out. Please try again."
            }
        } catch { busy = false; status = error.localizedDescription }
    }
    func cancelForShelf() -> Task<Void, Never>? { let pending = operation; cancel(); return pending }
    func cancel() {
        guard busy, !drainingCancellation else { return }
        generation = UUID(); signInTimeout?.cancel(); signInTimeout = nil; callback?.cancel(); callback = nil
        let pending = operation
        pending?.cancel()
        closeUploadPanel()
        guard let pending else {
            operation = nil; busy = false; status = "Cancelled. Completed uploads remain in Drive."
            return
        }
        drainingCancellation = true
        status = "Cancelling…"
        // Keep this provider reserved until its old operation has stopped.
        // A new sign-in, upload or disconnect must not overlap cancellation.
        Task {
            await pending.value
            operation = nil; drainingCancellation = false; busy = false
            status = "Cancelled. Completed uploads remain in Drive."
        }
    }
    func disconnect() {
        guard !busy else { return }
        let result = SecItemDelete(query("token") as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { status = "Keychain removal failed"; return }
        token = nil; pendingToken = nil; needsKeychainAccess = false; connected = false; links = []; status = "Disconnected locally. Revoke access in Google Account if desired."
    }
    private func access() async throws -> String {
        guard let config, let refresh = token?.refresh_token else { throw DriveFailure("Connect Google Drive first.") }
        let t = try await exchange(["client_id":config.client_id,"client_secret":config.client_secret,"refresh_token":refresh,"grant_type":"refresh_token"])
        try Task.checkCancellation(); let merged = DriveToken(access_token:t.access_token,refresh_token:t.refresh_token ?? refresh,expires_in:t.expires_in)
        if merged.refresh_token != refresh {
            pendingToken = merged
            do { try store(JSONEncoder().encode(merged), "token", interactive: false); pendingToken = nil }
            catch { connected = false; throw error }
        }
        token = merged; return merged.access_token
    }
    private func request(_ url: URL, method: String = "GET", access: String, json: [String:Any]? = nil) throws -> URLRequest {
        var r = URLRequest(url:url); r.httpMethod = method; r.setValue("Bearer \(access)", forHTTPHeaderField:"Authorization")
        if let json { r.setValue("application/json", forHTTPHeaderField:"Content-Type"); r.httpBody = try JSONSerialization.data(withJSONObject:json) }; return r
    }
    private func folder(_ access: String) async throws -> String {
        var u = URLComponents(string:"https://www.googleapis.com/drive/v3/files")!
        u.queryItems = [URLQueryItem(name:"q",value:"name = 'DropShelf Uploads' and mimeType = 'application/vnd.google-apps.folder' and trashed = false and 'root' in parents"),URLQueryItem(name:"fields",value:"nextPageToken,files(id)"),URLQueryItem(name:"pageSize",value:"100")]
        repeat {
            let data = try await checked(request(u.url!, access:access)).0
            let list = try JSONDecoder().decode(DriveList.self, from:data)
            if let f = list.files.first { return f.id }
            u.queryItems?.removeAll {$0.name == "pageToken"}; if let next = list.nextPageToken { u.queryItems?.append(URLQueryItem(name:"pageToken",value:next)) } else { break }
        } while true
        let req = try request(URL(string:"https://www.googleapis.com/drive/v3/files?fields=id")!,method:"POST",access:access,json:["name":"DropShelf Uploads","mimeType":"application/vnd.google-apps.folder"])
        return try JSONDecoder().decode(DriveFile.self,from:(try await checked(req)).0).id
    }
    func upload(_ urls: [URL], publicLinks: Bool, copyAutomatically: Bool = false, options: ShelfCloudOptions? = nil, shelfResult: ((String, [String], Bool) -> Void)? = nil) {
        guard connected, enabled, !busy, !urls.isEmpty else { return }
        let id = UUID(); generation = id; busy = true; links = []; completed = 0; total = urls.count; fileProgress = 0; uploadFileIndex = 0; status = "Preparing upload…"
        weights = ShelfCorePolicy.BatchProgress(sizes: Array(repeating: nil, count: urls.count))
        if shelfResult == nil { showUploadPanel() }
        operation = Task { [self] in
            var failures: [String] = []
            do {
                let sizes = await ShelfCorePolicy.BatchProgress.measure(urls)
                try Task.checkCancellation(); guard self.generation == id else { return }
                self.weights = ShelfCorePolicy.BatchProgress(sizes: sizes)
                let access = try await self.access(); var folder = try await self.folder(access)
                if let name = options?.subfolder {
                    let req = try self.request(URL(string:"https://www.googleapis.com/drive/v3/files?fields=id")!, method:"POST", access:access, json:["name":name,"mimeType":"application/vnd.google-apps.folder","parents":[folder]])
                    folder = try JSONDecoder().decode(DriveFile.self, from: (try await self.checked(req)).0).id
                }
                for (index, url) in urls.enumerated() {
                    try Task.checkCancellation(); guard self.generation == id else { return }
                    var uploadedThisFile = false
                    do {
                    let currentSize = await ShelfCorePolicy.BatchProgress.measure([url]).first ?? nil
                    try Task.checkCancellation(); guard self.generation == id else { return }
                    guard let size = currentSize else { throw DriveFailure("Only regular files are supported in this build.") }
                    self.uploadFileIndex = index; self.fileProgress = 0; self.status = "Uploading \(url.lastPathComponent)"
                    var start = try self.request(URL(string:"https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&fields=id,webViewLink")!,method:"POST",access:access,json:["name":url.lastPathComponent,"parents":[folder]])
                    start.setValue(String(size),forHTTPHeaderField:"X-Upload-Content-Length"); start.setValue("application/octet-stream",forHTTPHeaderField:"X-Upload-Content-Type")
                    let response = try await self.checked(start).1
                    guard let location = response.value(forHTTPHeaderField:"Location"), let session = URL(string:location), session.scheme == "https", session.host == "www.googleapis.com" else { throw DriveFailure("Unexpected upload session address.") }
                    let uploadedData: Data
                    if size > ShelfChunkedUpload.threshold {
                        uploadedData = try await ShelfChunkedUpload.upload(file: url, size: size, sessionURL: session, provider: .google) { [self] acknowledged in
                            await MainActor.run {
                                guard self.generation == id, self.busy, self.uploadFileIndex == index, self.status.hasPrefix("Uploading") else { return }
                                self.fileProgress = max(self.fileProgress, Double(acknowledged) / Double(size))
                            }
                        }
                    } else {
                        var put = URLRequest(url:session); put.httpMethod = "PUT"; put.setValue("application/octet-stream",forHTTPHeaderField:"Content-Type"); put.setValue(String(size),forHTTPHeaderField:"Content-Length")
                        let observer = DriveUploadProgressDelegate { [weak self] sent, expected in
                            Task { @MainActor in
                                guard let self, self.generation == id, self.busy, self.uploadFileIndex == index, self.status.hasPrefix("Uploading") else { return }
                                let length = expected > 0 ? expected : Int64(size)
                                if length > 0 {
                                    let next = min(1, Double(sent) / Double(length))
                                    if next > self.fileProgress && (next >= 1 || next - self.fileProgress >= 0.005) { self.fileProgress = next }
                                }
                            }
                        }
                        uploadedData = (try await self.checked(put,bodyFile:url,delegate:observer)).0
                    }
                    let file = try JSONDecoder().decode(DriveFile.self, from: uploadedData)
                    guard self.generation == id else { return }; self.completed += 1; uploadedThisFile = true; self.fileProgress = 1
                    let link = file.webViewLink ?? "https://drive.google.com/open?id=\(file.id)"
                    self.status = "Finalizing sharing…"
                    if options?.type == .invite, let options {
                        for email in options.recipients {
                            try Task.checkCancellation()
                            var endpoint = URLComponents(string:"https://www.googleapis.com/drive/v3/files/\(file.id)/permissions")!
                            endpoint.queryItems = [URLQueryItem(name:"sendNotificationEmail", value:"true")]
                            if !options.message.isEmpty { endpoint.queryItems?.append(URLQueryItem(name:"emailMessage", value:options.message)) }
                            var body: [String:Any] = ["type":"user","role":options.editor ? "writer" : "reader","emailAddress":email]
                            if let expiry = options.expiration { body["expirationTime"] = expiry }
                            _ = try await self.checked(self.request(endpoint.url!, method:"POST", access:access, json:body))
                        }
                    } else if publicLinks {
                        let permission = try self.request(URL(string:"https://www.googleapis.com/drive/v3/files/\(file.id)/permissions")!,method:"POST",access:access,json:["type":"anyone","role":"reader"])
                        _ = try await self.checked(permission)
                    }
                    guard self.generation == id else { return }; self.links.append(link)
                    } catch {
                        try Task.checkCancellation(); guard self.generation == id else { return }
                        failures.append(url.lastPathComponent + (uploadedThisFile ? ": uploaded, sharing incomplete — " : ": upload unconfirmed — ") + error.localizedDescription)
                    }
                    self.uploadFileIndex = index; self.fileProgress = 1
                }
            } catch { failures.append(error.localizedDescription) }
            if self.generation == id {
                self.status = "Uploaded \(self.completed) of \(urls.count)" + (failures.isEmpty ? "" : "\n" + failures.joined(separator: "\n"))
            }
            if self.generation == id {
                self.busy = false; self.operation = nil
                self.closeUploadPanel()
                if copyAutomatically && !self.links.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(self.links.joined(separator: "\n"), forType: .string)
                }
                if let shelfResult {
                    shelfResult(self.status, self.links, failures.isEmpty && self.completed == urls.count && self.links.count == urls.count)
                    return
                }
                let alert = NSAlert()
                alert.messageText = self.status
                alert.informativeText = publicLinks ? "Only links with successfully granted sharing access are listed." : "Uploaded files remain private unless you grant access."
                if copyAutomatically && !self.links.isEmpty { alert.informativeText += "\nSuccessful links copied to the clipboard." }; if !self.links.isEmpty { alert.addButton(withTitle: "Copy Links") }
                alert.addButton(withTitle: "Done")
                NSApp.activate(ignoringOtherApps: true)
                if alert.runModal() == .alertFirstButtonReturn && !self.links.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(self.links.joined(separator: "\n"), forType: .string)
                }
            }
        }
    }
    private func showUploadPanel() {
        closeUploadPanel()
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 170), styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = "DropShelf — Google Drive"
        panel.isReleasedWhenClosed = false
        ShelfPopupWindowAppearance.apply(to: panel)
        panel.contentView = NSHostingView(rootView: DriveUploadProgressView(drive: self).shelfPopupSurface())
        panel.center()
        progressPanel = panel
        panel.makeKeyAndOrderFront(nil)
    }
    private func closeUploadPanel() {
        progressPanel?.orderOut(nil)
        progressPanel = nil
    }
    func chooseFiles() {
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseDirectories = false
        if panel.runModal() == .OK { confirmUpload(panel.urls) }
    }
    func confirmUpload(_ urls: [URL], copyLink: Bool = false) {
        guard connected, enabled, !busy, !urls.isEmpty else { return }
        let alert = NSAlert()
        guard urls.allSatisfy({ (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }) else {
            alert.messageText = "Select regular files to upload"
            alert.informativeText = "Google Drive folder uploads are not supported yet. Compress folders first. No files were uploaded."
            alert.runModal(); return
        }
        alert.messageText = copyLink ? "Upload and copy Google Drive links?" : "Upload to Google Drive?"
        alert.informativeText = copyLink ? "Upload \(urls.count) selected files to your account. Anyone with a generated link can view the corresponding file. Continue only if you want to grant that access." : "Upload \(urls.count) selected files privately to your DropShelf Uploads folder. Original files remain on your Mac."
        alert.addButton(withTitle: copyLink ? "Upload & Copy Links" : "Upload Privately")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        upload(urls, publicLinks: copyLink, copyAutomatically: copyLink)
    }
}

@MainActor private struct DriveUploadProgressView: View {
    @ObservedObject var drive: GoogleDriveCloud
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Google Drive upload").font(.headline)
            Text(drive.status).lineLimit(2)
            ProgressView(value: drive.fileProgress)
            HStack {
                Text("\(Int(drive.fileProgress * 100))% of current file • \(drive.completed)/\(drive.total) uploaded").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { drive.cancel() }.buttonStyle(ShelfGlassButton()).disabled(!drive.busy)
            }
        }.padding(20).frame(width: 400)
    }
}

// Local vector mark; no network requests or new dependencies.
struct DriveBrandMark: View {
    var body: some View {
        Canvas { context, size in
            let scale = min(size.width, size.height) / 48
            func fill(_ points: [(CGFloat, CGFloat)], _ color: Color) {
                var path = Path(); path.move(to: CGPoint(x: points[0].0 * scale, y: points[0].1 * scale))
                for point in points.dropFirst() { path.addLine(to: CGPoint(x: point.0 * scale, y: point.1 * scale)) }
                path.closeSubpath(); context.fill(path, with: .color(color))
            }
            fill([(17,6),(29,6),(42,29),(30,29)], Color(red:1,green:0.76,blue:0.03))
            fill([(17,6),(23,17),(11,39),(5,28)], Color(red:0.12,green:0.65,blue:0.39))
            fill([(17,29),(42,29),(36,40),(11,40)], Color(red:0.26,green:0.52,blue:0.96))
        }.background(Color.white, in: RoundedRectangle(cornerRadius: 7))
        .accessibilityHidden(true)
    }
}

@MainActor struct GoogleDriveCloudSettings: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var drive = GoogleDriveCloud.shared
    @State private var show = false
    private var showStatus: Bool {
        !["Connected", "Not connected", "Ready to connect"].contains(drive.status) && !drive.status.hasPrefix("Uploaded ")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { drive.retrySavedCredentials(); show = true } label: {
                ShelfCloudProviderLabel(title: "Google Drive", status: !drive.enabled ? "Disabled" : drive.needsKeychainAccess ? "Authorization needed" : drive.connected ? "Connected" : "Not connected") {
                    DriveBrandMark().frame(width: 28, height: 28)
                }
            }.buttonStyle(.plain)
        }.sheet(isPresented: $show) {
            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    DriveBrandMark().frame(width: 36, height: 36)
                    Text("Google Drive").font(.title2.weight(.semibold))
                }.padding(.top, 8)
                Text("Connect your Google Drive account to upload files and generate shareable links.").foregroundStyle(.secondary).multilineTextAlignment(.center)
                Link("Learn More…", destination: URL(string: "https://support.google.com/drive/")!)
                if drive.needsKeychainAccess {
                    Button("Authorize Keychain…") { drive.authorizeKeychain() }.disabled(drive.busy)
                } else if !drive.configured {
                    HStack {
                        Button("Use Previous Cloud Setup…") { drive.reusePreviousConfiguration() }.disabled(drive.busy)
                        Button("Import OAuth Desktop JSON…") { drive.importConfiguration() }.disabled(drive.busy)
                    }
                }
                HStack {
                    Text(drive.connected ? "Connected Account" : "Connect Account")
                    Spacer()
                    if drive.connected { Button("Disconnect Google Drive") { drive.disconnect() }.disabled(drive.busy) }
                    else { Button("Connect Google Drive") { drive.connect() }.disabled(!drive.configured || drive.busy || drive.needsKeychainAccess) }
                }.padding(12).background(ShelfSettingsPalette.card(colorScheme), in: RoundedRectangle(cornerRadius: 11))
                Text("Files are uploaded to the DropShelf Uploads folder in your own Google Drive account. Access is limited to files authorized for this app.").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                if showStatus { Text(drive.status).font(.caption).foregroundStyle(.secondary) }
                if drive.busy { ProgressView(); Button("Cancel") { drive.cancel() } }
                Divider()
                HStack {
                    if drive.connected { Button(drive.enabled ? "Disable" : "Enable") { drive.enabled.toggle() }.disabled(drive.busy) }
                    Spacer()
                    Button("Done") { show = false }.buttonStyle(ShelfGlassButton(prominent: true)).keyboardShortcut(.defaultAction)
                }
            }.padding(20).frame(width: 480)
        }
    }
}
