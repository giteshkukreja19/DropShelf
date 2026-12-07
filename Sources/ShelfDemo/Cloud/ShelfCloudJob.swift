import AppKit
import SwiftUI

struct ShelfCloudOptions: Sendable {
    enum LinkType: String, CaseIterable, Sendable {
        case privateLink = "Private Link", publicLink = "Public Link", invite = "Email Invite"
    }
    var type: LinkType = .privateLink
    var recipients: [String] = []
    var message = ""
    var editor = false
    var subfolder: String?
    var expiration: String?
    var zip = false
}

private struct ShelfCloudArchiveError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private enum ShelfCloudArchive {
    static func prepare(_ urls: [URL]) throws -> (URL, URL) {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("DropShelf-Cloud-" + UUID().uuidString, isDirectory: true)
        let staging = work.appendingPathComponent("Files", isDirectory: true)
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
            for url in urls {
                try Task.checkCancellation()
                let source = url.resolvingSymlinksInPath().standardizedFileURL.path
                guard !work.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(source + "/") else { throw ShelfCloudArchiveError("Cannot archive a folder containing the temporary upload directory.") }
                let target = UniqueDestination.url(preferred: staging.appendingPathComponent(url.lastPathComponent))
                try fm.copyItem(at: url, to: target)
            }
            let output = work.appendingPathComponent(urls.count == 1 ? urls[0].deletingPathExtension().lastPathComponent + ".zip" : "DropShelf Upload.zip")
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            p.arguments = ["-c", "-k", "--sequesterRsrc", staging.path, output.path]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try p.run()
            while p.isRunning {
                if Task.isCancelled { p.terminate(); p.waitUntilExit(); throw CancellationError() }
                Thread.sleep(forTimeInterval: 0.1)
            }
            guard p.terminationStatus == 0, fm.fileExists(atPath: output.path) else { throw ShelfCloudArchiveError("Could not create ZIP archive.") }
            try Task.checkCancellation()
            try fm.removeItem(at: staging)
            return (output, work)
        } catch { try? fm.removeItem(at: work); throw error }
    }
}

/// One job owns the originating shelf, options and result until the user dismisses it.
@MainActor final class ShelfCloudJob: ObservableObject {
    static let shared = ShelfCloudJob()
    enum Phase: Equatable { case idle, consent, preparing, uploading, result }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var shelfID: UUID?
    @Published private(set) var provider = ""
    @Published private(set) var urls: [URL] = []
    @Published private(set) var message = ""
    @Published private(set) var links: [String] = []
    @Published private(set) var files: [URL] = []
    @Published private(set) var success = false
    @Published private(set) var copied = false
    private(set) var options = ShelfCloudOptions()
    private var archiveTask: Task<(URL, URL), Error>?
    private var temporary: URL?
    private var generation = UUID()
    var running: Bool { phase == .preparing || phase == .uploading }
    var cancelling: Bool { message.hasPrefix("Cancelling") }
    var canStart: Bool { !running && phase != .consent }
    func isPresenting(_ id: UUID) -> Bool { shelfID == id && phase != .idle }
    func shelfDisappeared(_ id: UUID) {
        guard shelfID == id else { return }
        if running { cancel() } else { dismiss() }
    }
    var sharing: Bool { provider.hasSuffix("Link") }
    var isICloud: Bool { provider == "iCloud Direct" }
    var title: String { provider.hasPrefix("Google") ? "Google Drive" : provider.hasPrefix("OneDrive") ? "OneDrive" : "iCloud Drive" }
    var actionTitle: String { sharing ? "Copy \(title) Link" : "Upload to \(title)" }
    func prepare(shelfID: UUID, provider: String, urls: [URL]) {
        guard canStart, !urls.isEmpty else { return }
        self.shelfID = shelfID; self.provider = provider; self.urls = urls
        generation = UUID(); options = ShelfCloudOptions()
        message = ""; links = []; files = []; success = false; copied = false
        phase = .consent
        ShelfToolRouter.openEmbedded(shelfID: shelfID, urls: urls, usesCloudGeometry: true, onReject: { [weak self] in self?.dismiss() }) { close in
            AnyView(ShelfCloudConfiguration(job: self, shelfID: shelfID, close: close))
        }
    }
    func start(_ options: ShelfCloudOptions) {
        guard phase == .consent, !urls.isEmpty else { return }
        self.options = options
        if let shelfID { NotificationCenter.default.post(name: .shelfCloudCompactRequested, object: shelfID) }
        let id = generation, originals = urls
        if options.zip {
            phase = .preparing
            let worker = Task.detached(priority: .utility) { try ShelfCloudArchive.prepare(originals) }
            archiveTask = worker
            Task {
                do {
                    let (file, folder) = try await worker.value
                    guard self.generation == id, !worker.isCancelled else {
                        try? FileManager.default.removeItem(at: folder)
                        if self.generation == id { self.finish("Cancelled.", [], false) }; return
                    }
                    self.archiveTask = nil; self.temporary = folder; self.upload([file])
                } catch { if self.generation == id { self.archiveTask = nil; self.finish(worker.isCancelled ? "Cancelled." : error.localizedDescription, [], false) } }
            }
        } else { upload(originals) }
    }
    private func upload(_ uploadURLs: [URL]) {
        phase = .uploading; message = ""
        let id = generation
        let callback: (String, [String], Bool) -> Void = { [weak self] text, links, ok in
            guard let self, self.generation == id else { return }; self.finish(text, links, ok)
        }
        if provider.hasPrefix("Google") {
            let drive = GoogleDriveCloud.shared
            guard drive.connected, drive.enabled, !drive.busy else { finish("Google Drive is unavailable or busy.", [], false); return }
            drive.upload(uploadURLs, publicLinks: options.type == .publicLink, copyAutomatically: false, options: options, shelfResult: callback)
        } else if provider.hasPrefix("OneDrive") {
            let drive = OneDriveCloud.shared
            guard drive.connected, drive.enabled, !drive.busy else { finish("OneDrive is unavailable or busy.", [], false); return }
            drive.upload(uploadURLs, copyLink: options.type == .publicLink, options: options, shelfResult: callback)
        } else {
            let drive = ICloudDrive.shared
            guard drive.configured, drive.enabled, !drive.busy else { finish("iCloud Drive is unavailable or busy.", [], false); return }
            drive.upload(uploadURLs, options: options) { [weak self] text, files, ok in
                guard let self, self.generation == id else { return }
                self.files = files; self.finish(text, [], ok)
            }
        }
    }
    private func finish(_ text: String, _ links: [String], _ ok: Bool) {
        message = text; self.links = links; success = ok
        if ok && sharing && options.type != .invite && !links.isEmpty { copyLinks() }
        if let temporary { try? FileManager.default.removeItem(at: temporary) }; temporary = nil
        phase = .result
    }
    func copyLinks() {
        guard !links.isEmpty else { return }
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(links.joined(separator: "\n"), forType: .string)
    }
    func cancel() {
        if cancelling { return }
        if phase == .preparing { archiveTask?.cancel(); message = "Cancelling…"; return }
        guard phase == .uploading else { dismiss(); return }
        if isICloud { ICloudDrive.shared.cancelCopy(); message = "Cancelling after the current copy…"; return }
        message = "Cancelling…"
        generation = UUID()
        let id = generation
        let google = provider.hasPrefix("Google")
        let confirmedLinks = google ? GoogleDriveCloud.shared.links : OneDriveCloud.shared.confirmedLinks
        let pending = google ? GoogleDriveCloud.shared.cancelForShelf() : OneDriveCloud.shared.cancelForShelf()
        Task { [weak self] in
            await pending?.value
            guard let self, self.generation == id else { return }
            self.finish("Cancelled. Completed uploads remain in your account.", confirmedLinks, false)
        }
    }
    func dismiss() { guard !running else { return }; phase = .idle; shelfID = nil; urls = []; links = []; files = [] }
    func open() {
        if !files.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(files) }
        else if let link = links.first, let url = URL(string: link), url.scheme == "https" { NSWorkspace.shared.open(url) }
    }
}

@MainActor private struct ShelfCloudConfiguration: View {
    @ObservedObject var job: ShelfCloudJob
    let shelfID: UUID
    let close: () -> Void
    @State private var type: ShelfCloudOptions.LinkType = .privateLink
    @State private var email = ""
    @State private var note = ""
    @State private var editor = false
    @State private var zip = false
    @State private var destination = "Default"
    @State private var folderName = ""
    private var trimmedFolder: String { folderName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validFolder: Bool { destination != "Custom" || (!trimmedFolder.isEmpty && trimmedFolder.count <= 100 && trimmedFolder != "." && trimmedFolder != ".." && trimmedFolder.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)) == nil) }
    @State private var expiryDays = 0
    private var recipients: [String] {
        email.components(separatedBy: CharacterSet(charactersIn: ",; \t\n")).filter { !$0.isEmpty }
    }
    private var valid: Bool {
        validFolder && (!job.sharing || type != .invite || (!recipients.isEmpty && recipients.count <= 20 && note.count <= 500 && recipients.allSatisfy { $0.range(of: #"^[^@\s]+@[^@\s.]+(?:\.[^@\s.]+)+$"#, options: .regularExpression) != nil }))
    }
    var body: some View {
        Group {
            if job.running || job.phase == .result {
                if job.phase == .preparing || job.phase == .result {
                    ShelfCloudProgressContent(title: job.cancelling ? "Cancelling…" : job.phase == .preparing ? "Preparing…" : "Finalizing…", detail: job.message.isEmpty && job.phase == .preparing ? "Creating ZIP archive" : job.message, progress: nil, cancel: job.cancel, canCancel: job.running && !job.cancelling)
                } else if job.provider.hasPrefix("Google") {
                    ShelfGoogleProgress(job: job)
                } else if job.provider.hasPrefix("OneDrive") {
                    ShelfOneDriveProgress(job: job)
                } else {
                    ShelfICloudProgress(job: job)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                CompactActionHeader(title: job.actionTitle, subtitle: job.urls.count == 1 ? (job.urls.first?.lastPathComponent ?? "File") : "\(job.urls.count) items selected", busy: false, valid: valid && job.phase == .consent, canCancel: true, close: back, run: start)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ActionPanelGroup {
                            HStack { Text("Destination"); Spacer(); ModernSettingsMenu(title: "Destination", selection: $destination, options: [("Default","Default"),("Configured folder","Configured folder"),("Custom","Custom")]) }.help("Default creates a dated subfolder; Configured folder uses your saved location; Custom creates a named subfolder.")
                            if destination == "Custom" {
                                Divider()
                                HStack { Text("Folder name"); Spacer(); TextField("Name", text: $folderName).textFieldStyle(.roundedBorder).frame(maxWidth: 180) }
                                if !validFolder && !folderName.isEmpty { Text("Use a folder name without path separators or special characters.").font(.caption).foregroundStyle(.secondary) }
                            }
                        }

                        if job.sharing {
                            ActionPanelGroup {
                                HStack { Text("Link Type"); Spacer(); ModernSettingsMenu(title: "Link Type", selection: $type, options: ShelfCloudOptions.LinkType.allCases.map { ($0,$0.rawValue) }) }
                                if type == .invite {
                                    Divider()
                                    HStack { Text("Email"); Spacer(); TextField("Email addresses", text: $email).textFieldStyle(.roundedBorder).frame(maxWidth: 180) }
                                    HStack(alignment: .top) { Text("Optional message"); Spacer(); TextEditor(text: $note).font(.body).frame(width: 180, height: 58).scrollContentBackground(.hidden).background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7)) }
                                    HStack { Text("Access"); Spacer(); ModernSettingsMenu(title: "Access", selection: $editor, options: [(false,"Viewer"),(true,"Editor")]) }
                                    Text("The provider will send invitations to the specified recipients if sharing succeeds.").font(.caption).foregroundStyle(.secondary)
                                    if job.provider.hasPrefix("OneDrive") { Text("Microsoft may require additional sharing permission. The app will not widen access automatically.").font(.caption).foregroundStyle(.secondary) }
                                } else {
                                    Text(type == .publicLink ? "Anyone with the link can view the uploaded files." : "No new sharing permissions are granted. Existing folder access still applies.").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        ActionPanelGroup {
                            if job.sharing && type == .invite && job.provider.hasPrefix("Google") {
                                HStack { Text("Expiration"); Spacer(); ModernSettingsMenu(title: "Expiration", selection: $expiryDays, options: [(0,"Never"),(1,"1 day"),(7,"7 days"),(30,"30 days")]) }
                                Text("Temporary access depends on your Google account policy.").font(.caption).foregroundStyle(.secondary)
                                Divider()
                            } else if job.sharing && type == .privateLink {
                                HStack { Text("Expiration"); Spacer(); Text("Existing access").foregroundStyle(.secondary) }
                                    .help("Private links do not grant new permissions. Existing access follows the provider's sharing settings.")
                                Divider()

                            }
                            HStack {
                                Text("Create ZIP archive")
                                Spacer(minLength: 8)
                                Toggle("Create ZIP archive", isOn: $zip).labelsHidden().toggleStyle(.switch).controlSize(.small)
                            }
                        }
                    }.padding(1).fixedSize(horizontal: false, vertical: true).measureToolHeight("body")
                    .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: .infinity, alignment: .top)
                }.padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: job.phase) { phase in if phase == .result { close() } }
            .onReceive(NotificationCenter.default.publisher(for: .shelfToolBackRequested)) { event in if event.object as? UUID == shelfID { back() } }
    }
    private func back() { if job.running { job.cancel() } else { job.dismiss(); close() } }
    private func start() {
        guard valid else { return }
        var options = ShelfCloudOptions(); options.type = job.sharing ? type : .privateLink; options.zip = zip
        if options.type == .invite { options.recipients = recipients; options.message = note; options.editor = editor }
        if destination == "Default" { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH.mm.ss"; options.subfolder = "Upload " + f.string(from: Date()) + "-" + String(UUID().uuidString.prefix(6)) }
        else if destination == "Custom" { options.subfolder = trimmedFolder }
        if expiryDays > 0 && options.type == .invite && job.provider.hasPrefix("Google") { options.expiration = ISO8601DateFormatter().string(from: Date().addingTimeInterval(Double(expiryDays) * 86400)) }
        job.start(options)
    }
}

@MainActor private struct ShelfCloudProgressContent: View {
    let title: String
    let detail: String
    let progress: Double?
    let cancel: () -> Void
    let canCancel: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 12)
            Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                .lineLimit(1)
            ShelfCloudProgressBar(progress: progress, reduceMotion: reduceMotion)
                .frame(maxWidth: ShelfCloudBarGeometry.width)
                .frame(height: ShelfCloudBarGeometry.height)
                .padding(.top, 12)
                .accessibilityLabel(Text(title))
                .accessibilityValue(Text(progress.map { "\(Int(($0.isFinite ? min(1, max(0, $0)) : 0) * 100))%" } ?? detail))
                .help(detail)
            Spacer(minLength: 12)
            Button("Cancel", action: cancel).buttonStyle(ShelfCloudResultButton())
                .keyboardShortcut(.cancelAction).disabled(!canCancel)
                .padding(.bottom, 16)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            ShelfWindowDragHandle().frame(height: 10)
        }
    }
}
/// Both states share the very same track, height, clipping and alignment.
/// Animation exists only while indeterminate and motion is allowed.
struct ShelfCloudProgressBar: View {
    let progress: Double?
    let reduceMotion: Bool

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.13))
                if let progress {
                    let fill = ShelfCloudBarGeometry.determinate(progress, width: geometry.size.width)
                    Capsule().fill(Color.blue).frame(width: fill)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: fill)
                } else if reduceMotion {
                    Capsule().fill(Color.blue)
                        .frame(width: geometry.size.width * 0.25)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                        let segment = ShelfCloudBarGeometry.indeterminate(time: context.date.timeIntervalSinceReferenceDate, width: geometry.size.width)
                        Capsule().fill(Color.blue)
                            .frame(width: segment.width)
                            .offset(x: segment.offset)
                    }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: ShelfCloudBarGeometry.height)
    }
}
@MainActor private struct ShelfGoogleProgress: View {
    @ObservedObject var job: ShelfCloudJob
    @ObservedObject private var drive = GoogleDriveCloud.shared
    var body: some View {
        let uploading = drive.status.hasPrefix("Uploading")
        let finishing = drive.status.hasPrefix("Finalizing")
        ShelfCloudProgressContent(title: job.cancelling ? "Cancelling…" : finishing ? "Finalizing…" : uploading ? "Uploading…" : "Preparing…", detail: job.message.isEmpty ? drive.status : job.message, progress: uploading ? drive.batchProgress : nil, cancel: job.cancel, canCancel: job.running && !job.cancelling)
    }
}
@MainActor private struct ShelfOneDriveProgress: View {
    @ObservedObject var job: ShelfCloudJob
    @ObservedObject private var drive = OneDriveCloud.shared
    var body: some View {
        let uploading = drive.status.hasPrefix("Uploading")
        let finishing = drive.status.hasPrefix("Finalizing")
        ShelfCloudProgressContent(title: job.cancelling ? "Cancelling…" : finishing ? "Finalizing…" : uploading ? "Uploading…" : "Preparing…", detail: job.message.isEmpty ? drive.status : job.message, progress: uploading ? drive.progress : nil, cancel: job.cancel, canCancel: job.running && !job.cancelling)
    }
}
@MainActor private struct ShelfICloudProgress: View {
    @ObservedObject var job: ShelfCloudJob
    @ObservedObject private var drive = ICloudDrive.shared
    var body: some View {
        ShelfCloudProgressContent(title: job.cancelling ? "Cancelling…" : "Copying…", detail: job.message.isEmpty ? "macOS handles cloud sync" : job.message, progress: job.cancelling ? nil : Double(drive.copiedCount) / Double(max(1, drive.copyTotal)), cancel: job.cancel, canCancel: job.running && !job.cancelling)
    }
}

private struct ShelfCloudResultButton: ButtonStyle {
    var primary = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 11, weight: .semibold)).lineLimit(1)
            .foregroundStyle(Color.accentColor).padding(.horizontal, 7).padding(.vertical, 5)
            .background(Color.accentColor.opacity(primary ? 0.15 : 0), in: Capsule())
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}

@MainActor private struct ShelfCloudCard: View {
    @ObservedObject var job: ShelfCloudJob
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: job.success ? (job.isICloud ? "folder.badge.checkmark" : "checkmark.circle.fill") : "exclamationmark.circle.fill")
                    .foregroundStyle(job.success ? Color.green : Color.orange)
                Text(!job.success ? "Check upload" : job.isICloud ? "Copied to iCloud" : job.options.type == .invite ? "Invitation sent" : "Upload completed").font(.system(size: 12, weight: .semibold)).lineLimit(1)
            }
            Text(job.copied ? "Link copied to clipboard" : job.message).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2).help(job.message)
            HStack(spacing: 2) {
                Spacer(minLength: 0)
                Button("Dismiss") { job.dismiss() }.buttonStyle(ShelfCloudResultButton())
                if !job.links.isEmpty {
                    Button("Copy Link") { job.copyLinks() }.buttonStyle(ShelfCloudResultButton(primary: true))
                        .help("Copy the generated link again")
                }
                if !job.links.isEmpty || !job.files.isEmpty { Button("Open") { job.open() }.buttonStyle(ShelfCloudResultButton(primary: job.links.isEmpty)) }
            }
        }.padding(8).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Result stays attached to the originating shelf, including when it moves.
/// A small window is used only to avoid the native shelf's clipping bounds.
@MainActor struct ShelfCloudResultAnchor: NSViewRepresentable {
    let shelfID: UUID
    @ObservedObject private var job = ShelfCloudJob.shared
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.anchor = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.show = job.shelfID == shelfID && job.phase == .result
        coordinator.refresh()
    }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.stop() }
    @MainActor final class Coordinator {
        weak var anchor: NSView?
        private weak var source: NSWindow?
        private var panel: NSPanel?
        private var observers: [NSObjectProtocol] = []
        private var positioning = false
        var show = false
        func refresh() {
            guard show else { stop(); return }
            if observers.isEmpty {
                let center = NotificationCenter.default
                let names: [Notification.Name] = [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                    NSWindow.didChangeScreenNotification, NSWindow.didMiniaturizeNotification,
                    NSWindow.didDeminiaturizeNotification, NSWindow.didChangeOcclusionStateNotification]
                for name in names {
                    observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] event in
                        MainActor.assumeIsolated {
                            guard let self, let parent = self.anchor?.window, let changed = event.object as? NSWindow, changed === parent else { return }
                            self.position()
                        }
                    })
                }
                observers.append(center.addObserver(forName: .shelfCloudResultPositionRequested, object: nil, queue: .main) { [weak self] event in
                    MainActor.assumeIsolated {
                        guard event.object as? UUID == ShelfCloudJob.shared.shelfID else { return }
                        self?.position()
                    }
                })
            }
            position()
        }
        private func position() {
            guard !positioning else { return }; positioning = true; defer { positioning = false }
            guard show, let parent = anchor?.window, parent.isVisible, !parent.isMiniaturized, let screen = parent.screen?.visibleFrame else { panel?.orderOut(nil); return }
            if let id = ShelfCloudJob.shared.shelfID, ShelfToolRouter.activeShelves.contains(id) { panel?.orderOut(nil); return }
            let frame = ShelfCloudGeometry.resultFrame(shelf: parent.frame, visible: screen)
            if panel == nil {
                let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true
                p.isReleasedWhenClosed = false; p.hidesOnDeactivate = false
                let root = NSView(frame: NSRect(origin: .zero, size: frame.size))
                root.wantsLayer = true; root.layer?.cornerRadius = 20; root.layer?.cornerCurve = .continuous; root.layer?.masksToBounds = true
                let glass = NSVisualEffectView(frame: root.bounds)
                glass.material = .sidebar; glass.blendingMode = .behindWindow; glass.state = .active
                glass.autoresizingMask = [.width, .height]; root.addSubview(glass)
                let host = NSHostingView(rootView: ShelfCloudCard(job: .shared).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.primary.opacity(0.035)))
                host.sizingOptions = []; host.frame = root.bounds; host.autoresizingMask = [.width, .height]
                root.addSubview(host); p.contentView = root
                panel = p
            }
            guard let panel else { return }
            if source !== parent { source?.removeChildWindow(panel); parent.addChildWindow(panel, ordered: .above); source = parent }
            if panel.frame != frame { panel.setFrame(frame, display: true) }
            if !panel.isVisible {
                let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                panel.alphaValue = reduceMotion ? 1 : 0
                panel.orderFrontRegardless()
                if !reduceMotion { NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    panel.animator().alphaValue = 1
                } }
            }
        }
        func stop() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }; observers.removeAll()
            if let panel { source?.removeChildWindow(panel); panel.orderOut(nil) }
            source = nil; panel = nil
        }
    }
}

@MainActor struct OneDriveProviderMark: View {
    var body: some View {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.OneDrive") {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().scaledToFit()
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 7).fill(Color.white)
                GeometryReader { geo in
                    ZStack {
                        Circle().fill(Color(red: 0.04, green: 0.38, blue: 0.78)).frame(width: geo.size.width * 0.49).offset(x: geo.size.width * -0.12, y: geo.size.height * -0.12)
                        Circle().fill(Color(red: 0.12, green: 0.58, blue: 0.92)).frame(width: geo.size.width * 0.43).offset(x: geo.size.width * 0.17, y: geo.size.height * -0.02)
                        Capsule().fill(Color(red: 0.13, green: 0.70, blue: 0.96)).frame(width: geo.size.width * 0.78, height: geo.size.height * 0.30).offset(y: geo.size.height * 0.16)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }
}
