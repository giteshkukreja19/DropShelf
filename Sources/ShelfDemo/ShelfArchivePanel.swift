import AppKit
import SwiftUI

@MainActor
struct ShelfArchivePanel: View {
    let urls: [URL]
    let operation: ShelfArchiveOperation
    let manager: ShelfManager
    let shelfID: UUID
    let close: () -> Void
    @State private var format: ShelfArchiveFormat = .zip
    @State private var name: String
    @State private var destination: ShelfOutputDestination = .shelf
    @State private var folder: URL?
    @State private var message = ""
    @State private var busy = false
    @State private var choosing = false
    @State private var cancelling = false
    @State private var cancellation: ShelfArchiveCancellation?
    @State private var owner = ShelfWindowReference()

    init(urls: [URL], operation: ShelfArchiveOperation, manager: ShelfManager, shelfID: UUID, close: @escaping () -> Void) {
        self.urls = urls; self.operation = operation; self.manager = manager; self.shelfID = shelfID; self.close = close
        _name = State(initialValue: urls.count == 1 ? urls.first.map(ShelfArchiveFormat.stem) ?? "Archive" : (operation == .extract ? "Extracted Archives" : "Converted Archives"))
    }
    private var valid: Bool { !choosing && !busy && ActionOutputName.isValid(name) && (destination != .folder || folder != nil) }
    private var title: String { operation == .extract ? "Extract Archive" : "Convert Archive" }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            CompactActionHeader(title: title, subtitle: urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) archives", busy: busy, valid: valid,
                                canCancel: !cancelling, close: back, run: start)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if busy {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(cancelling ? "Cancelling…" : (operation == .extract ? "Extracting…" : "Converting…")).font(.caption).foregroundStyle(.secondary)
                            ProgressView().progressViewStyle(.linear).tint(.accentColor)
                        }.padding(8)
                    } else {
                        ActionPanelGroup {
                            if operation == .convert {
                                HStack { Text("Convert to"); Spacer(); ModernSettingsMenu(title: "Format", selection: $format, options: ShelfArchiveFormat.allCases.map { ($0, $0.label) }) }
                                Divider()
                            }
                            ActionOutputNameRow(label: operation == .extract || urls.count > 1 ? "Folder name" : "Output name", name: $name, fileExtension: operation == .convert && urls.count == 1 ? format.rawValue : "")
                            Divider()
                            ActionOutputPicker(label: "Show output in", destination: $destination, folder: folder, choose: chooseFolder)
                        }.disabled(choosing)
                        if urls.contains(where: ShelfArchiveFormat.isContainerOnly) {
                            Text("Package container contents only; no installer or signed XIP expansion is performed.").font(.caption).foregroundStyle(.secondary)
                        }
                        ActionPanelSafety()
                        ActionPanelError(message: message)
                    }
                }.padding(1).fixedSize(horizontal: false, vertical: true).measureToolHeight("body")
            }
        }.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ShelfWindowReader { owner.window = $0 })
        .onDisappear { cancellation?.cancel(); ShelfFolderPicker.cancel(owner: owner.window) }
        .onReceive(NotificationCenter.default.publisher(for: .shelfToolBackRequested)) { event in
            if event.object as? UUID == shelfID { back() }
        }
    }
    private func chooseFolder() {
        guard !busy, !choosing else { return }
        choosing = true
        ShelfFolderPicker.choose(owner: owner.window, initial: folder) { selection in
            choosing = false
            if let selection { folder = selection }
        }
    }
    private func back() {
        if busy { cancelling = true; cancellation?.cancel(); return }
        if choosing { ShelfFolderPicker.cancel(owner: owner.window); return }
        close()
    }
    private func start() {
        guard valid else { return }
        message = ""; busy = true; cancelling = false
        let token = ShelfArchiveCancellation(); cancellation = token
        let inputs = urls, mode = operation, outputFormat = format, outputName = name
        let target = destination, selectedFolder = folder
        Task { @MainActor in
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    let directory = try target.directory(chosen: selectedFolder)
                    do {
                        return try ShelfArchiveConverter.run(urls: inputs, operation: mode, format: outputFormat, name: outputName, folder: directory, cancellation: token)
                    } catch {
                        if target == .shelf { try? FileManager.default.removeItem(at: directory) }
                        throw error
                    }
                }.value
                busy = false; cancellation = nil; cancelling = false
                if target == .shelf && manager.shelf(id: shelfID) != nil {
                    manager.addFiles(urls: result.shelfItems, to: shelfID)
                } else { NSWorkspace.shared.activateFileViewerSelecting([result.committed]) }
                close()
            } catch is CancellationError {
                busy = false; cancellation = nil; cancelling = false
            } catch let failure {
                busy = false; cancellation = nil; cancelling = false; message = failure.localizedDescription
            }
        }
    }
    static func open(items: [ShelfItem], manager: ShelfManager, shelfID: UUID, operation: ShelfArchiveOperation) {
        let urls = items.compactMap(\.fileURL)
        guard urls.count == items.count, ShelfArchiveFormat.eligible(urls), (operation == .convert || ShelfArchiveFormat.canExtract(urls)) else { return }
        ShelfToolRouter.openEmbedded(shelfID: shelfID, urls: urls) { close in
            AnyView(ShelfArchivePanel(urls: urls, operation: operation, manager: manager, shelfID: shelfID, close: close))
        }
    }
}
