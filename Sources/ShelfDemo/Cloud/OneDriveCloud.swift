import Foundation
import AppKit
import SwiftUI
import Security
import CryptoKit
import Network

private struct OneDriveFailure: LocalizedError { let message: String; init(_ message: String) { self.message = message }; var errorDescription: String? { message } }
private final class OneDriveCallback {
    let listener: NWListener
    let queue = DispatchQueue(label: "dropshelf.onedrive.oauth")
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
            case .failed: result(.failure(OneDriveFailure("Could not start local sign-in callback.")))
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
            let valid = url?.path == "/" && query.first(where: {$0.name == "state"})?.value == state
            let body = valid ? "Return to DropShelf to finish signing in." : "Invalid callback."
            let reply = "HTTP/1.1 \(valid ? "200 OK" : "400 Bad Request")\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            conn.send(content: Data(reply.utf8), completion: .contentProcessed { _ in conn.cancel() })
            guard valid else { return }
            self.listener.cancel()
            if let code = query.first(where: {$0.name == "code"})?.value { result(.success(code)) }
            else { result(.failure(OneDriveFailure("Microsoft sign-in was declined."))) }
        }
    }
}

private final class OneDriveProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: @Sendable (Int64, Int64) -> Void
    init(report: @escaping @Sendable (Int64, Int64) -> Void) { self.report = report }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        report(totalBytesSent, totalBytesExpectedToSend)
    }
}

private struct OneDriveToken: Codable { let access_token: String; let refresh_token: String? }
private struct OneDriveItem: Decodable { let id: String; let webUrl: String?; let parentReference: Parent?; struct Parent: Decodable { let driveId: String? } }
private struct OneDriveUploadSession: Decodable { let uploadUrl: URL }
private struct OneDriveLink: Decodable { struct Link: Decodable { let webUrl: String }; let link: Link }
@MainActor final class OneDriveCloud: ObservableObject {
    static let shared = OneDriveCloud()
    private let client = "6ef3e818-b45e-41f3-a84f-60e48c8cfe2e"
    private let scopes = "User.Read Files.ReadWrite.AppFolder offline_access openid profile"
    private let authority = "https://login.microsoftonline.com/consumers/oauth2/v2.0/"
    private let graph = "https://graph.microsoft.com/v1.0"
    @Published private(set) var connected = false
    @Published private(set) var busy = false
    @Published private(set) var status = "Not connected"
    @Published private(set) var progress: Double = 0
    private(set) var confirmedLinks: [String] = []
    @Published var enabled = UserDefaults.standard.object(forKey: "cloud.onedrive.enabled") as? Bool ?? true { didSet { UserDefaults.standard.set(enabled, forKey: "cloud.onedrive.enabled") } }
    private var token: OneDriveToken?
    private var callback: OneDriveCallback?
    private var operation: Task<Void, Never>?
    private var drainingCancellation = false
    private var timeout: Task<Void, Never>?
    private var generation = UUID()
    private var panel: NSPanel?
    private var query: [String:Any] { [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:(Bundle.main.bundleIdentifier ?? "com.boski.dropshelf") + ".onedrive.v1",kSecAttrAccount as String:"token",kSecAttrSynchronizable as String:false] }
    @Published private(set) var needsKeychainAccess = false
    private var pendingToken: OneDriveToken?
    private init() { restoreCredentials(interactive: false) }
    private func restoreCredentials(interactive: Bool) {
        needsKeychainAccess = false
        if let pending = pendingToken {
            do { try save(pending, interactive: interactive); pendingToken = nil }
            catch { needsKeychainAccess = true }
        } else {
            switch ShelfCloudKeychain.read(query, interactive: interactive) {
            case .data(let data):
                if let t = try? JSONDecoder().decode(OneDriveToken.self, from: data), t.refresh_token != nil { token = t }
                else { token = nil }
            case .missing: token = nil
            case .unavailable: needsKeychainAccess = true
            }
        }
        connected = !needsKeychainAccess && token?.refresh_token != nil
        status = needsKeychainAccess ? "Saved credentials need Keychain access. Authorize to restore your account." : connected ? "Saved account" : "Not connected"
    }
    func retrySavedCredentials() {
        guard !busy, needsKeychainAccess else { return }
        restoreCredentials(interactive: false)
    }
    func authorizeKeychain() {
        guard !busy else { return }
        restoreCredentials(interactive: true)
    }
    private func save(_ t: OneDriveToken, interactive: Bool = true) throws {
        let bytes = try JSONEncoder().encode(t)
        let result = ShelfCloudKeychain.write(bytes, query: query, interactive: interactive)
        guard result == errSecSuccess else {
            needsKeychainAccess = true
            throw OneDriveFailure("Keychain access needed (\(result)). Open Cloud Sharing settings and choose Authorize Keychain.")
        }
        token = t
    }
    private func b64(_ d: Data) -> String { d.base64EncodedString().replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"") }
    private func random() throws -> String { var b = [UInt8](repeating:0,count:32); guard SecRandomCopyBytes(kSecRandomDefault,b.count,&b) == errSecSuccess else { throw OneDriveFailure("Could not generate sign-in verifier.") }; return b64(Data(b)) }
    private func checked(_ r: URLRequest, file: URL? = nil, delegate: URLSessionTaskDelegate? = nil) async throws -> Data {
        try Task.checkCancellation()
        let pair: (Data, URLResponse)
        if let file { pair = try await URLSession.shared.upload(for:r,fromFile:file,delegate:delegate) } else { pair = try await URLSession.shared.data(for:r) }
        try Task.checkCancellation()
        guard let h = pair.1 as? HTTPURLResponse else { throw OneDriveFailure("Invalid Microsoft response.") }
        guard (200...299).contains(h.statusCode) else { throw OneDriveFailure("Microsoft request failed (HTTP \(h.statusCode)). Check permissions or reconnect if authorization expired.") }; return pair.0
    }
    private func exchange(_ fields: [String:String]) async throws -> OneDriveToken {
        var r = URLRequest(url:URL(string:authority + "token")!); r.httpMethod = "POST"; r.setValue("application/x-www-form-urlencoded",forHTTPHeaderField:"Content-Type")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn:"-._~"))
        r.httpBody = Data(fields.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters:allowed) ?? "")" }.joined(separator:"&").utf8)
        return try JSONDecoder().decode(OneDriveToken.self,from:try await checked(r))
    }
    func connect() {
        guard !busy, !connected, !needsKeychainAccess else { return }; busy = true; status = "Waiting for Microsoft sign-in…"; let id = UUID(); generation = id
        do {
            let state = try random(), verifier = try random(), challenge = b64(Data(SHA256.hash(data:Data(verifier.utf8))))
            let cb = try OneDriveCallback(); callback = cb
            cb.start(state:state,ready:{ [weak self] port in Task { @MainActor in
                guard let self, self.generation == id else { return }
                var u = URLComponents(string:self.authority + "authorize")!
                u.queryItems = ["client_id":self.client,"redirect_uri":"http://localhost:\(port)","response_type":"code","response_mode":"query","scope":self.scopes,"state":state,"code_challenge":challenge,"code_challenge_method":"S256","prompt":"select_account"].map { URLQueryItem(name:$0.key,value:$0.value) }
                if let url = u.url, NSWorkspace.shared.open(url) { return }; self.cancel(); self.status = "Could not open browser."
            }},result:{ [weak self, weak cb] result in Task { @MainActor in
                guard let self, self.generation == id, self.busy, self.operation == nil else { return }; self.timeout?.cancel(); self.timeout = nil
                self.operation = Task {
                    do {
                        let code = try result.get(); guard let port = cb?.boundPort else { throw OneDriveFailure("Missing callback port.") }
                        let t = try await self.exchange(["client_id":self.client,"code":code,"code_verifier":verifier,"grant_type":"authorization_code","redirect_uri":"http://localhost:\(port)","scope":self.scopes])
                        guard self.generation == id else { return }; guard t.refresh_token != nil else { throw OneDriveFailure("Microsoft did not return offline authorization.") }
                        _ = try await self.root(t.access_token); guard self.generation == id else { return }; self.pendingToken = t; try self.save(t); self.pendingToken = nil; self.connected = true; self.status = "Connected"
                    } catch { if self.generation == id { self.status = error.localizedDescription } }
                    if self.generation == id { self.busy = false; self.callback = nil; self.operation = nil }
                }
            }})
            timeout = Task { try? await Task.sleep(nanoseconds:180_000_000_000); if !Task.isCancelled && generation == id && busy { cancel(); status = "Sign-in timed out." } }
        } catch { busy = false; status = error.localizedDescription }
    }
    func cancelForShelf() -> Task<Void, Never>? { let pending = operation; cancel(); return pending }
    func cancel() {
        guard busy, !drainingCancellation else { return }
        generation = UUID(); timeout?.cancel(); callback?.cancel(); callback = nil
        let pending = operation
        pending?.cancel()
        panel?.close(); panel = nil
        guard let pending else {
            operation = nil; busy = false; status = "Cancelled. Completed uploads remain in OneDrive."
            return
        }
        drainingCancellation = true
        status = "Cancelling…"
        // Keep this provider reserved until its old operation has stopped.
        // A new sign-in, upload or disconnect must not overlap cancellation.
        Task {
            await pending.value
            operation = nil; drainingCancellation = false; busy = false
            status = "Cancelled. Completed uploads remain in OneDrive."
        }
    }
    func disconnect() { guard !busy else { return }; let s = SecItemDelete(query as CFDictionary); guard s == errSecSuccess || s == errSecItemNotFound else { status = "Keychain removal failed."; return }; token = nil; pendingToken = nil; needsKeychainAccess = false; connected = false; status = "Disconnected" }
    private func access() async throws -> String { guard let refresh = token?.refresh_token else { throw OneDriveFailure("Connect OneDrive first.") }; let t = try await exchange(["client_id":client,"grant_type":"refresh_token","refresh_token":refresh,"scope":scopes]); try Task.checkCancellation(); let merged = OneDriveToken(access_token:t.access_token,refresh_token:t.refresh_token ?? refresh); if merged.refresh_token != refresh {
            pendingToken = merged
            do { try save(merged, interactive: false); pendingToken = nil }
            catch { connected = false; throw error }
        } else { token = merged }; return t.access_token }
    private func request(_ path: String, _ access: String, method: String = "GET") throws -> URLRequest { guard let url = URL(string:graph + path) else { throw OneDriveFailure("Invalid OneDrive path.") }; var r = URLRequest(url:url); r.httpMethod = method; r.setValue("Bearer \(access)",forHTTPHeaderField:"Authorization"); return r }
    private func root(_ access: String) async throws -> OneDriveItem { try JSONDecoder().decode(OneDriveItem.self,from:try await checked(request("/me/drive/special/approot",access))) }
    private func escaped(_ value: String) throws -> String { guard let s = value.addingPercentEncoding(withAllowedCharacters:CharacterSet.alphanumerics.union(CharacterSet(charactersIn:"-._~"))) else { throw OneDriveFailure("Invalid filename.") }; return s }
    func confirmUpload(_ urls: [URL], copyLink: Bool) {
        guard enabled, connected, !busy, !urls.isEmpty else { return }
        let alert = NSAlert(); alert.messageText = copyLink ? "Upload and create OneDrive links?" : "Upload to OneDrive?"; alert.informativeText = copyLink ? "Anyone with a generated link may view the uploaded file. Microsoft may reject sharing under limited permissions. Files remain in your own OneDrive." : "Files are stored privately in your OneDrive app folder. Existing files are not replaced."
        alert.addButton(withTitle:copyLink ? "Upload & Copy Links" : "Upload"); alert.addButton(withTitle:"Cancel"); guard alert.runModal() == .alertFirstButtonReturn else { return }
        upload(urls, copyLink: copyLink)
    }
    func upload(_ urls: [URL], copyLink: Bool, options: ShelfCloudOptions? = nil, shelfResult: ((String, [String], Bool) -> Void)? = nil) {
        guard enabled, connected, !busy, !urls.isEmpty else { return }
        busy = true; progress = 0; confirmedLinks = []; status = "Preparing uploads…"; let id = UUID(); generation = id
        if shelfResult == nil { let window = NSPanel(contentRect:NSRect(x:0,y:0,width:380,height:140),styleMask:[.titled,.utilityWindow],backing:.buffered,defer:false); window.title = "OneDrive Upload"; window.isReleasedWhenClosed = false; ShelfPopupWindowAppearance.apply(to: window); window.contentView = NSHostingView(rootView:OneDriveProgressView(cloud:self).shelfPopupSurface()); window.center(); window.makeKeyAndOrderFront(nil); panel = window }
        operation = Task { [self] in
            var links:[String] = []; var failures:[String] = []; var uploaded = 0
            do {
                let sizes = await ShelfCorePolicy.BatchProgress.measure(urls)
                try Task.checkCancellation(); guard self.generation == id else { return }
                let weights = ShelfCorePolicy.BatchProgress(sizes: sizes)
                let access = try await self.access(); var folder = try await self.root(access)
                if let name = options?.subfolder {
                    var request = try self.request("/me/drive/items/\(try self.escaped(folder.id))/children", access, method:"POST")
                    request.setValue("application/json", forHTTPHeaderField:"Content-Type")
                    request.httpBody = try JSONSerialization.data(withJSONObject:["name":name,"folder":[String:Any](),"@microsoft.graph.conflictBehavior":"rename"])
                    folder = try JSONDecoder().decode(OneDriveItem.self, from:try await self.checked(request))
                }
                let parent = try self.escaped(folder.id)
                for (index,url) in urls.enumerated() {
                    try Task.checkCancellation(); guard self.generation == id else { return }; self.status = "Uploading \(index + 1) of \(urls.count): \(url.lastPathComponent)"
                    var uploadedThisFile = false
                    do {
                        let currentSize = await ShelfCorePolicy.BatchProgress.measure([url]).first ?? nil
                        try Task.checkCancellation(); guard self.generation == id else { return }
                        guard let size = currentSize, size >= 0 else { throw OneDriveFailure("Only regular files are supported.") }
                        let ext = url.pathExtension; let stem = url.deletingPathExtension().lastPathComponent; let name = stem + "-" + String(UUID().uuidString.prefix(12)) + (ext.isEmpty ? "" : "." + ext)
                        let path = "/me/drive/items/\(parent):/\(try self.escaped(String(name))):"
                        let uploadedData: Data
                        if size > 250_000_000 {
                            var start = try self.request(path + "/createUploadSession", access, method: "POST")
                            start.setValue("application/json", forHTTPHeaderField: "Content-Type")
                            start.httpBody = try JSONSerialization.data(withJSONObject: ["item": ["@microsoft.graph.conflictBehavior": "fail", "name": name, "fileSize": size] as [String: Any]])
                            let session: OneDriveUploadSession
                            do { session = try JSONDecoder().decode(OneDriveUploadSession.self, from: try await self.checked(start)) }
                            catch {
                                try Task.checkCancellation()
                                throw OneDriveFailure("Large-file upload session unavailable: \(error.localizedDescription) Existing app-folder permissions were not changed.")
                            }
                            uploadedData = try await ShelfChunkedUpload.upload(file: url, size: size, sessionURL: session.uploadUrl, provider: .oneDrive) { [self] acknowledged in
                                await MainActor.run {
                                    guard self.generation == id, self.busy, self.status.hasPrefix("Uploading \(index + 1) of ") else { return }
                                    self.progress = max(self.progress, weights.fraction(index: index, within: Double(acknowledged) / Double(size)))
                                }
                            }
                        } else {
                            var r = try self.request(path + "/content",access,method:"PUT"); r.setValue("application/octet-stream",forHTTPHeaderField:"Content-Type")
                            let delegate = OneDriveProgressDelegate { [weak self] sent,total in Task { @MainActor in guard let self, self.generation == id, self.busy, self.status.hasPrefix("Uploading \(index + 1) of "), total > 0 else { return }; let next = weights.fraction(index: index, within: Double(sent)/Double(total)); if next > self.progress && (next >= 1 || next - self.progress >= 0.005) { self.progress = next } } }
                            uploadedData = try await self.checked(r,file:url,delegate:delegate)
                        }
                        let item = try JSONDecoder().decode(OneDriveItem.self, from: uploadedData)
                        uploaded += 1; uploadedThisFile = true; try Task.checkCancellation()
                        self.status = "Finalizing sharing…"
                        if options?.type == .invite, let options {
                            for email in options.recipients {
                                try Task.checkCancellation()
                                var invite = try self.request("/me/drive/items/\(try self.escaped(item.id))/invite",access,method:"POST")
                                invite.setValue("application/json",forHTTPHeaderField:"Content-Type")
                                invite.httpBody = try JSONSerialization.data(withJSONObject:["recipients":[["email":email]],"message":options.message,"requireSignIn":true,"sendInvitation":true,"roles":[options.editor ? "write" : "read"]])
                                let response = try await self.checked(invite)
                                guard let object = try JSONSerialization.jsonObject(with: response) as? [String:Any], let values = object["value"] as? [[String:Any]], !values.isEmpty, values.allSatisfy({ $0["error"] == nil && $0["id"] != nil }) else { throw OneDriveFailure("Upload completed, but Microsoft did not confirm the invitation.") }
                            }
                            if let link = item.webUrl { links.append(link) }
                        } else if copyLink {
                            var share = try self.request("/me/drive/items/\(try self.escaped(item.id))/createLink",access,method:"POST"); share.setValue("application/json",forHTTPHeaderField:"Content-Type"); share.httpBody = try JSONSerialization.data(withJSONObject:["type":"view","scope":"anonymous"])
                            do { let link = try JSONDecoder().decode(OneDriveLink.self,from:try await self.checked(share)); links.append(link.link.webUrl) } catch { try Task.checkCancellation(); failures.append(url.lastPathComponent + ": uploaded, sharing failed (\(error.localizedDescription))") }
                        } else if options != nil {
                            if let link = item.webUrl { links.append(link) }
                            else { failures.append(url.lastPathComponent + ": uploaded, but a private file link was not returned.") }
                        }
                    } catch { try Task.checkCancellation(); failures.append(url.lastPathComponent + (uploadedThisFile ? ": uploaded, sharing incomplete — " : ": upload unconfirmed — ") + error.localizedDescription) }
                    self.confirmedLinks = links
                    self.progress = max(self.progress, weights.fraction(index: index, within: 1))
                }
            } catch { failures.append(error.localizedDescription) }
            guard self.generation == id else { return }; self.busy = false; self.operation = nil; self.panel?.close(); self.panel = nil; self.status = "Uploaded \(uploaded) of \(urls.count)"
            if shelfResult == nil && !links.isEmpty { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(links.joined(separator:"\n"),forType:.string) }
            if let shelfResult { shelfResult(self.status + (failures.isEmpty ? "" : "\n" + failures.joined(separator:"\n")), links, failures.isEmpty && uploaded == urls.count); return }
            let result = NSAlert(); result.messageText = self.status; result.informativeText = (copyLink ? "\(links.count) sharing links copied.\n" : "") + failures.joined(separator:"\n"); result.runModal()
        }
    }
}
@MainActor private struct OneDriveProgressView: View {
    @ObservedObject var cloud: OneDriveCloud
    var body: some View { VStack(spacing:12) { Text(cloud.status).lineLimit(2); ProgressView(value:cloud.progress); Button("Cancel") { cloud.cancel() }.buttonStyle(ShelfGlassButton()) }.padding(20).frame(width:380,height:140) }
}
@MainActor struct OneDriveCloudSettings: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var cloud = OneDriveCloud.shared
    @State private var show = false
    var body: some View {
        Button { cloud.retrySavedCredentials(); show = true } label: { ShelfCloudProviderLabel(title: "OneDrive", status: !cloud.enabled ? "Disabled" : cloud.needsKeychainAccess ? "Authorization needed" : cloud.connected ? "Connected" : "Not connected") { OneDriveProviderMark().frame(width: 28, height: 28) } }.buttonStyle(.plain).sheet(isPresented:$show) {
            VStack(spacing:14) {
                HStack { OneDriveProviderMark().frame(width:32,height:32); Text("Microsoft OneDrive") }.font(.title2.weight(.semibold))
                Text("Connect your personal Microsoft account to upload files and share links.").foregroundStyle(.secondary).multilineTextAlignment(.center)
                if cloud.needsKeychainAccess { Button("Authorize Keychain…") { cloud.authorizeKeychain() }.disabled(cloud.busy) }
                HStack { Text(cloud.connected ? "Connected Account" : "Connect Account"); Spacer(); Button(cloud.connected ? "Disconnect OneDrive" : "Connect OneDrive") { if cloud.connected { cloud.disconnect() } else { cloud.connect() } }.disabled(cloud.busy || cloud.needsKeychainAccess) }.padding(12).background(ShelfSettingsPalette.card(colorScheme),in:RoundedRectangle(cornerRadius:11))
                Text("Uploads use your own OneDrive app folder. Sharing depends on Microsoft permissions.").font(.caption).foregroundStyle(.secondary)
                if cloud.status != "Not connected" && !cloud.status.hasPrefix("Uploaded ") { Text(cloud.status).font(.caption).foregroundStyle(.secondary) }
                if cloud.busy { Button("Cancel") { cloud.cancel() }.buttonStyle(ShelfGlassButton()) }
                Spacer(minLength: 8); Divider(); HStack { Button(cloud.enabled ? "Disable" : "Enable") { cloud.enabled.toggle() }.disabled(cloud.busy); Spacer(); Button("Done") { show = false }.buttonStyle(ShelfGlassButton(prominent: true)).keyboardShortcut(.defaultAction) }
            }.padding(20).frame(width:480)
        }
    }
}
