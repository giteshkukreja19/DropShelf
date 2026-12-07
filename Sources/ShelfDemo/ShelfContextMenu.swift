import AppKit
import UniformTypeIdentifiers

/// Target object for NSMenuItem actions. Must be retained for the menu's lifetime,
/// so we keep a strong reference on the ShelfMenu container.
@MainActor
final class ShelfItemActions: NSObject {
    let item: ShelfItem
    let selectedItems: [ShelfItem]   // includes `item` when present in selection;
                                     // [item] for non-selection right-clicks
    let shelfID: UUID
    weak var manager: ShelfManager?
    weak var conversionService: ConversionService?
    weak var ocrService: OCRService?

    init(
        item: ShelfItem,
        selectedItems: [ShelfItem],
        shelfID: UUID,
        manager: ShelfManager?,
        conversionService: ConversionService?,
        ocrService: OCRService?
    ) {
        self.item = item
        self.selectedItems = selectedItems
        self.shelfID = shelfID
        self.manager = manager
        self.conversionService = conversionService
        self.ocrService = ocrService
    }

    @objc func extractArchive() {
        guard let manager else { return }
        ShelfArchivePanel.open(items: selectedItems, manager: manager, shelfID: shelfID, operation: .extract)
    }
    @objc func convertArchive() {
        guard let manager else { return }
        ShelfArchivePanel.open(items: selectedItems, manager: manager, shelfID: shelfID, operation: .convert)
    }

    @objc func editImagePreview() {
        guard let manager else { return }
        SmartFileActions.openImageEditor(selectedItems, manager: manager, shelfID: shelfID)
    }
    @objc func playInIsland() {
        guard selectedItems.count == 1, let url = item.fileURL else { return }
        guard ShelfReleasePolicy.dynamicIsland else { return }
        NotchIsland.shared.load(url)
    }

    @objc func trimVideo() { openVideo(captions: false) }
    @objc func addCaptions() { openVideo(captions: true) }
    private func openVideo(captions: Bool) {
        guard #available(macOS 15.0, *) else {return}
        let urls=selectedItems.compactMap(\.fileURL)
        guard urls.count==selectedItems.count, !urls.isEmpty, urls.contains(where:{ShelfTrimWindow.supports($0)}), urls.allSatisfy({ShelfTrimWindow.supports($0) || ((try? $0.resourceValues(forKeys:[.contentTypeKey]).contentType)?.conforms(to:.image)==true)}) else{return}
        ShelfTrimWindow.open(urls, captions: captions) { [weak manager = self.manager, shelfID = self.shelfID] result in
            if let manager, manager.shelf(id: shelfID) != nil { _ = manager.addFile(url: result, to: shelfID) }
            else { NSWorkspace.shared.activateFileViewerSelecting([result]) }
        }
    }

    @objc func organizePDFPages() {
        let urls = selectedItems.compactMap(\.fileURL)
        guard urls.count == selectedItems.count, !urls.isEmpty, urls.allSatisfy({ $0.pathExtension.lowercased() == "pdf" }) else { return }
        ShelfPDFOrganizer.open(urls) { [weak manager = self.manager, shelfID = self.shelfID] results in
            if let manager, manager.shelf(id: shelfID) != nil { for url in results { _ = manager.addFile(url: url, to: shelfID) } }
            else { NSWorkspace.shared.activateFileViewerSelecting(results) }
        }
    }
    @objc func reviewRecognizedText() {
        guard let text = item.textContent else { return }
        ShelfTextReview.open(original: item.translation?.original ?? text, translated: item.translation == nil ? nil : text)
    }
    @objc func editSubtitleFile() {
        guard let url = item.fileURL, url.pathExtension.lowercased() == "srt" else { return }
        do { let text = try String(contentsOf: url, encoding: .utf8); ShelfTextReview.open(original: text, translated: nil, subtitle: true) }
        catch { ShelfDataLocation.alert("Subtitle editor", error.localizedDescription) }
    }
    @objc func toggleFavouriteItem() { ShelfFavouriteItems.toggle(item) }

    @objc func smartAction(_ sender: NSMenuItem) {
        guard let manager else { return }
        SmartFileActions.run(sender, items: selectedItems, manager: manager, shelfID: shelfID)
    }

    @objc func openWith(_ sender: NSMenuItem) {
        guard
            let appURL = sender.representedObject as? URL,
            let fileURL = item.fileURL
        else { return }
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([fileURL], withApplicationAt: appURL, configuration: config)
    }

    @objc func open() {
        guard let fileURL = item.fileURL else { return }
        NSWorkspace.shared.open(fileURL)
    }

    @objc func showInFinder() {
        guard let url = item.fileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc func quickLook() {
        guard let manager else { return }
        let urls = manager.items(of: shelfID).compactMap { $0.fileURL }
        let start = (item.fileURL.flatMap { urls.firstIndex(of: $0) }) ?? 0
        QuickLookController.shared.show(startingAt: start, urls: urls)
    }

    @objc func copySelectedToFolder() { transferSelected(move: false) }
    @objc func moveSelectedToFolder() { transferSelected(move: true) }
    @objc func copySelectedToFavourite(_ sender: NSMenuItem) { if let folder = sender.representedObject as? URL { transferSelected(to: folder, move: false) } }
    @objc func moveSelectedToFavourite(_ sender: NSMenuItem) { if let folder = sender.representedObject as? URL { transferSelected(to: folder, move: true) } }
    private func transferSelected(move: Bool) {
        ShelfFolderPicker.choose(owner: NSApp.keyWindow, initial: nil) { folder in
            if let folder { self.transferSelected(to: folder, move: move) }
        }
    }
    private func transferSelected(to folder: URL, move: Bool) {
        guard let manager else { return }
            var errors: [String] = []
            for item in self.selectedItems {
                guard let source = item.fileURL else { continue }
                let dest = folder.appendingPathComponent(source.lastPathComponent)
                let srcPath = source.resolvingSymlinksInPath().standardizedFileURL.path
                let dstPath = dest.resolvingSymlinksInPath().standardizedFileURL.path
                guard srcPath != dstPath, !dstPath.hasPrefix(srcPath + "/"), !FileManager.default.fileExists(atPath: dest.path) else {
                    errors.append(source.lastPathComponent + ": destination exists or is inside the source"); continue
                }
                do {
                    if move { try manager.renameItem(id: item.id, to: dest, in: self.shelfID) }
                    else { try FileManager.default.copyItem(at: source, to: dest) }
                } catch { errors.append(source.lastPathComponent + ": " + error.localizedDescription) }
            }
            if !errors.isEmpty { ShelfDataLocation.alert("Some items could not be transferred", errors.joined(separator: "\n")) }
    }

    @objc func copyToPasteboard() {
        let pb = NSPasteboard.general
        pb.clearContents()
        if let text = item.textContent {
            pb.writeObjects([text as NSString])
        } else if let url = item.fileURL {
            pb.writeObjects([url as NSURL])
        }
    }

    @objc func retryOCRTranslation() {
        guard let manager else { return }
        let id = item.id, shelf = shelfID
        Task { @MainActor in
            if let notice = await manager.retryTranslation(itemID: id, shelfID: shelf) {
                (NSApp.delegate as? AppDelegate)?.showOCRNotice(notice)
            }
        }
    }

    @objc func copyOriginalOCRText() {
        guard let original = item.translation?.original else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(original, forType: .string)
    }

    @objc func copyTranslatedOCRText() {
        guard let text = item.textContent else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc func share() {
        ShareCoordinator.shared.share(items: selectedItems.isEmpty ? [item] : selectedItems)
    }

    @objc func copyToCloud(_ sender: NSMenuItem) {
        guard let provider = sender.representedObject as? String else { return }
        CloudSharing.shared.copy(items: selectedItems.isEmpty ? [item] : selectedItems, provider: provider, shelfID: shelfID)
    }

    @objc func cleanApplication() {
        guard let manager else { return }
        ShelfCleanupPanel.open(items: selectedItems.isEmpty ? [item] : selectedItems, manager: manager, shelfID: shelfID, cleanApp: true)
    }

    @objc func moveToTrash() {
        guard let manager else { return }
        ShelfCleanupPanel.open(items: selectedItems.isEmpty ? [item] : selectedItems, manager: manager, shelfID: shelfID, cleanApp: false)
    }

    @objc func rename() {
        guard let url = item.fileURL,
              FileManager.default.fileExists(atPath: url.path),
              let manager else { return }
        let current = url.lastPathComponent
        guard let newName = Self.promptRename(current: current, preserveExtension: !item.isDirectory),
              newName != current else { return }
        let newURL = url.deletingLastPathComponent().appendingPathComponent(newName)
        do {
            try manager.renameItem(id: item.id, to: newURL, in: shelfID)
        } catch {
            Self.showRenameError(error)
        }
    }

    @MainActor
    private static func promptRename(current: String, preserveExtension: Bool) -> String? {
        let alert = NSAlert()
        alert.messageText = L("Rename")
        alert.informativeText = L("alert.rename.body")
        alert.alertStyle = .informational
        alert.addButton(withTitle: L("Rename"))
        alert.addButton(withTitle: L("Cancel"))

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 22))
        field.stringValue = current
        // Pre-select the basename (stem) so typing replaces only the name and
        // keeps the extension — matches Finder's rename behavior.
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: current.count)
        alert.accessoryView = field
        // Window must exist for makeFirstResponder; defer the focus request to
        // the next runloop tick.
        DispatchQueue.main.async {
            alert.window.makeFirstResponder(field)
            if let editor = field.currentEditor() {
                let stem = (current as NSString).deletingPathExtension
                editor.selectedRange = NSRange(location: 0, length: stem.count)
            }
        }

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return nil }
        let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", !trimmed.contains("/"), !trimmed.contains(":") else { return nil }
        let ext = (current as NSString).pathExtension
        if preserveExtension, !ext.isEmpty, (trimmed as NSString).pathExtension.isEmpty { return trimmed + "." + ext }
        return trimmed
    }

    @MainActor
    private static func showRenameError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = L("Couldn't rename")
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("OK"))
        alert.runModal()
    }

    @objc func duplicateFile() {
        guard let url = item.fileURL else { return }
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent + " copy"
        var candidate = url.deletingLastPathComponent().appendingPathComponent(stem)
        if !ext.isEmpty { candidate.appendPathExtension(ext) }
        var final = candidate
        var i = 2
        while FileManager.default.fileExists(atPath: final.path) {
            let name = stem + " \(i)"
            var u = url.deletingLastPathComponent().appendingPathComponent(name)
            if !ext.isEmpty { u.appendPathExtension(ext) }
            final = u
            i += 1
        }
        try? FileManager.default.copyItem(at: url, to: final)
    }

    @objc func removeFromShelf() {
        manager?.removeItem(id: item.id, from: shelfID, recordUndo: true)
    }

    // MARK: - Image actions

    @objc func convertTo(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? ConversionTarget else { return }
        guard let service = conversionService else { return }
        for it in selectedItems {
            guard let url = it.fileURL else { continue }
            // Skip items already converting — re-enqueue would just queue
            // a redundant task at the back of the line.
            guard service.progress[it.id] == nil else { continue }
            service.enqueue(
                sourceItemID: it.id,
                shelfID: shelfID,
                source: url,
                target: target
            )
        }
    }

    @objc func makeSearchable(_ sender: NSMenuItem) {
        guard let service = ocrService else { return }
        for it in selectedItems {
            guard let url = it.fileURL else { continue }
            // Skip items already running an OCR task — re-enqueue would just
            // queue a redundant task at the back of the line.
            guard service.progress[it.id] == nil else { continue }
            service.enqueueMakeSearchable(
                sourceItemID: it.id,
                shelfID: shelfID,
                source: url
            )
        }
    }

    @objc func extractText(_ sender: NSMenuItem) {
        guard let service = ocrService else { return }
        for it in selectedItems {
            guard let url = it.fileURL else { continue }
            guard service.progress[it.id] == nil else { continue }
            let isPDF = url.pathExtension.lowercased() == "pdf"
                || (try? url.resourceValues(forKeys: [.contentTypeKey]))?
                    .contentType?.conforms(to: .pdf) == true
            service.enqueueExtractText(
                sourceItemID: it.id,
                shelfID: shelfID,
                source: url,
                isPDF: isPDF
            )
        }
    }

    @objc func captureScreenText() {
        (NSApp.delegate as? AppDelegate)?.captureScreenText(from: shelfID)
    }


}

final class ShelfMenu: NSMenu {
    var actions: ShelfItemActions?
}

enum ShelfContextMenu {
    @MainActor
    static func make(
        for item: ShelfItem,
        selectedItems: [ShelfItem],
        shelfID: UUID,
        manager: ShelfManager?,
        conversionService: ConversionService?,
        ocrService: OCRService?
    ) -> NSMenu {
        let menu = ShelfMenu()
        let actions = ShelfItemActions(
            item: item,
            selectedItems: selectedItems,
            shelfID: shelfID,
            manager: manager,
            conversionService: conversionService,
            ocrService: ocrService
        )
        menu.actions = actions
        let hasFile = item.fileURL != nil

        // Open With
        let openWithItem = NSMenuItem(title: L("Open With"), action: nil, keyEquivalent: "")
        openWithItem.submenu = makeOpenWithMenu(for: item, actions: actions)
        openWithItem.isEnabled = hasFile
        menu.addItem(openWithItem)

        // Show in Finder
        let show = NSMenuItem(
            title: L("Show in Finder"),
            action: #selector(ShelfItemActions.showInFinder),
            keyEquivalent: ""
        )
        show.target = actions
        show.isEnabled = hasFile
        menu.addItem(show)

        // Quick Look
        let ql = NSMenuItem(
            title: L("Quick Look"),
            action: #selector(ShelfItemActions.quickLook),
            keyEquivalent: " "
        )
        ql.keyEquivalentModifierMask = []
        ql.target = actions
        ql.isEnabled = hasFile
        menu.addItem(ql)
        if let url = SmartFileActions.editableImage(selectedItems) {
            let title = url.pathExtension.lowercased() == "dropshelfimage" ? "Open Image Project…" : "Smart Image Editor…"
            let edit = NSMenuItem(title: title, action: #selector(ShelfItemActions.editImagePreview), keyEquivalent: "")
            edit.target = actions; edit.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: nil); menu.addItem(edit)
        }
        if selectedItems.count == 1, ShelfReleasePolicy.islandEnabled(), let url = item.fileURL,
           let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .audio) || type.conforms(to: .movie) {
            let play = NSMenuItem(title: "Play in Dynamic Island", action: #selector(ShelfItemActions.playInIsland), keyEquivalent: "")
            play.target = actions; play.image = NSImage(systemSymbolName: "play.circle", accessibilityDescription: nil); menu.addItem(play)
        }

        if !selectedItems.isEmpty, selectedItems.allSatisfy({ $0.fileURL?.pathExtension.lowercased() == "pdf" }) {
            let entry = NSMenuItem(title: "Organize PDF Pages…", action: #selector(ShelfItemActions.organizePDFPages), keyEquivalent: "")
            entry.target = actions; entry.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil); menu.addItem(entry)
        }
        if selectedItems.count == 1, item.type == .text, item.textContent != nil {
            let entry = NSMenuItem(title: "Review / Export Text…", action: #selector(ShelfItemActions.reviewRecognizedText), keyEquivalent: "")
            entry.target = actions; menu.addItem(entry)
        }
        if selectedItems.count == 1, item.fileURL?.pathExtension.lowercased() == "srt" {
            let entry = NSMenuItem(title: "Edit Subtitles…", action: #selector(ShelfItemActions.editSubtitleFile), keyEquivalent: "")
            entry.target = actions; menu.addItem(entry)
        }
        // Copy
        let copy = NSMenuItem(
            title: L("Copy"),
            action: #selector(ShelfItemActions.copyToPasteboard),
            keyEquivalent: "c"
        )
        copy.target = actions
        menu.addItem(copy)
        if ShelfFavouriteItems.enabled {
            let favourite = NSMenuItem(title: ShelfFavouriteItems.contains(item) ? "Remove from Favourites" : "Add to Favourites", action: #selector(ShelfItemActions.toggleFavouriteItem), keyEquivalent: "")
            favourite.target = actions
            favourite.image = NSImage(systemSymbolName: "star", accessibilityDescription: nil)
            menu.addItem(favourite)
        }
        if item.type == .text && (item.translation != nil || manager?.clipboardShelfID == shelfID) {
            let retry = NSMenuItem(title: "Translate / Retry Text", action: #selector(ShelfItemActions.retryOCRTranslation), keyEquivalent: "")
            retry.target = actions
            menu.addItem(retry)
        }
        if item.translation != nil {
            let translated = NSMenuItem(title: "Copy Translated Text", action: #selector(ShelfItemActions.copyTranslatedOCRText), keyEquivalent: "")
            translated.target = actions
            menu.addItem(translated)
            let original = NSMenuItem(title: "Copy Original OCR Text", action: #selector(ShelfItemActions.copyOriginalOCRText), keyEquivalent: "")
            original.target = actions
            menu.addItem(original)
        }
        if actions.selectedItems.contains(where: { $0.fileURL != nil }) {
            menu.addItem(ShelfFavouriteMenu.make(title: "Copy to…", symbol: "folder", target: actions, selector: #selector(ShelfItemActions.copySelectedToFavourite(_:)), direct: #selector(ShelfItemActions.copySelectedToFolder), enabled: true))
            menu.addItem(ShelfFavouriteMenu.make(title: "Move to…", symbol: "folder.badge.arrow.forward", target: actions, selector: #selector(ShelfItemActions.moveSelectedToFavourite(_:)), direct: #selector(ShelfItemActions.moveSelectedToFolder), enabled: true))
        }

        // Share
        let share = NSMenuItem(
            title: L("Share…"),
            action: #selector(ShelfItemActions.share),
            keyEquivalent: ""
        )
        share.target = actions
        let shareGroup = NSMenuItem(title: L("Share…"), action: nil, keyEquivalent: "")
        shareGroup.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)
        let shareMenu = NSMenu()
        shareMenu.addItem(share)
        shareGroup.submenu = shareMenu
        menu.addItem(shareGroup)
        CloudSharing.addActions(to: menu, target: actions, action: #selector(ShelfItemActions.copyToCloud), enabled: hasFile || actions.selectedItems.contains { $0.fileURL != nil })

        menu.addItem(.separator())

        // Rename — only for items with a real file path. Text snippets and
        // missing files don't get a rename row.
        let canRename = (item.fileURL != nil) && (item.type != .text)
        let rename = NSMenuItem(
            title: L("Rename…"),
            action: #selector(ShelfItemActions.rename),
            keyEquivalent: ""
        )
        rename.target = actions
        rename.isEnabled = canRename
        menu.addItem(rename)

        menu.addItem(.separator())

        let chosen = selectedItems.isEmpty ? [item] : selectedItems
        if ShelfCleanupPanel.canClean(chosen) {
            let clean = NSMenuItem(title: "Clean Application…", action: #selector(ShelfItemActions.cleanApplication), keyEquivalent: "")
            clean.target = actions
            clean.image = NSImage(systemSymbolName: "app.badge.checkmark", accessibilityDescription: nil)
            menu.addItem(clean)
        }
        // Move actual files to the system Bin, not just remove shelf entries.
        let trash = NSMenuItem(
            title: L("Move to Trash"),
            action: #selector(ShelfItemActions.moveToTrash),
            keyEquivalent: ""
        )
        trash.target = actions
        trash.isEnabled = chosen.contains { $0.fileURL != nil }
        trash.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        menu.addItem(trash)

        menu.addItem(.separator())

        // All Actions submenu
        let allActions = NSMenuItem(title: L("All Actions"), action: nil, keyEquivalent: "")
        allActions.submenu = makeAllActionsMenu(
            actions: actions,
            hasFile: hasFile,
            isImage: item.type == .image
        )
        menu.addItem(allActions)
        ShelfActionPreferences.apply(to: menu, submenu: allActions)

        SmartFileActions.cleanMenuLabels(menu)
        return menu
    }

    @MainActor
    private static func makeOpenWithMenu(for item: ShelfItem, actions: ShelfItemActions) -> NSMenu {
        let menu = NSMenu()
        guard let url = item.fileURL else {
            let none = NSMenuItem(title: L("No File"), action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
            return menu
        }

        let defaultApp = NSWorkspace.shared.urlForApplication(toOpen: url)
        let allApps = NSWorkspace.shared.urlsForApplications(toOpen: url)

        if let defaultApp {
            let title = appDisplayName(defaultApp) + L("openwith.default.suffix")
            let mi = NSMenuItem(
                title: title,
                action: #selector(ShelfItemActions.openWith(_:)),
                keyEquivalent: ""
            )
            mi.target = actions
            mi.representedObject = defaultApp
            mi.image = appIcon(defaultApp)
            menu.addItem(mi)
            menu.addItem(.separator())
        }

        let others = allApps.filter { $0 != defaultApp }
            .sorted { appDisplayName($0).localizedCaseInsensitiveCompare(appDisplayName($1)) == .orderedAscending }

        if others.isEmpty && defaultApp == nil {
            let none = NSMenuItem(title: L("No Applications"), action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        } else {
            for appURL in others {
                let mi = NSMenuItem(
                    title: appDisplayName(appURL),
                    action: #selector(ShelfItemActions.openWith(_:)),
                    keyEquivalent: ""
                )
                mi.target = actions
                mi.representedObject = appURL
                mi.image = appIcon(appURL)
                menu.addItem(mi)
            }
        }

        return menu
    }

    @MainActor
    private static func makeAllActionsMenu(
        actions: ShelfItemActions,
        hasFile: Bool,
        isImage: Bool
    ) -> NSMenu {
        let menu = NSMenu()
        SmartFileActions.append(to: menu, items: actions.selectedItems, target: actions, selector: #selector(ShelfItemActions.smartAction(_:)))
        let archiveInputs = actions.selectedItems.compactMap(\.fileURL)
        if archiveInputs.count == actions.selectedItems.count, ShelfArchiveFormat.eligible(archiveInputs) {
            if ShelfArchiveFormat.canExtract(archiveInputs) {
                let extract = NSMenuItem(title: "Extract Archive…", action: #selector(ShelfItemActions.extractArchive), keyEquivalent: "")
                extract.target = actions; extract.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil); menu.addItem(extract)
            }
            let convert = NSMenuItem(title: "Convert Archive…", action: #selector(ShelfItemActions.convertArchive), keyEquivalent: "")
            convert.target = actions; convert.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil); menu.addItem(convert)
        }
        let editURLs=actions.selectedItems.compactMap(\.fileURL)
        if #available(macOS 15.0, *), editURLs.count==actions.selectedItems.count, editURLs.contains(where:{ShelfTrimWindow.supports($0)}), editURLs.allSatisfy({ShelfTrimWindow.supports($0) || ((try? $0.resourceValues(forKeys:[.contentTypeKey]).contentType)?.conforms(to:.image)==true)}) {
            let trim = NSMenuItem(title: "Edit Video…", action: #selector(ShelfItemActions.trimVideo), keyEquivalent: "")
            trim.target = actions; trim.image = NSImage(systemSymbolName: "scissors", accessibilityDescription: nil)
            menu.addItem(trim)
            let caption = NSMenuItem(title: "Add Captions…", action: #selector(ShelfItemActions.addCaptions), keyEquivalent: "")
            caption.target = actions; caption.image = NSImage(systemSymbolName: "captions.bubble", accessibilityDescription: nil); menu.addItem(caption)
        }

        if let submenu = ConversionMenu.makeSubmenu(
            items: actions.selectedItems,
            target: actions,
            action: #selector(ShelfItemActions.convertTo(_:))
        ) {
            let title = actions.selectedItems.count > 1
                ? String(format: L("Convert %lld Items to"), actions.selectedItems.count)
                : L("Convert to")
            let entry = NSMenuItem(
                title: title,
                action: nil,
                keyEquivalent: ""
            )
            entry.image = NSImage(
                systemSymbolName: "arrow.triangle.2.circlepath",
                accessibilityDescription: nil
            )
            entry.submenu = submenu
            menu.addItem(entry)
        }

        let appendedOCR = OCRMenu.appendItems(
            to: menu,
            items: actions.selectedItems,
            target: actions,
            makeSearchableSelector: #selector(ShelfItemActions.makeSearchable(_:)),
            extractTextSelector: #selector(ShelfItemActions.extractText(_:)),
            captureScreenSelector: #selector(ShelfItemActions.captureScreenText)
        )
        if appendedOCR > 0 {
            // No separator — sits in the same logical group as Convert to ▶.
        }

        let open = NSMenuItem(
            title: L("Open"),
            action: #selector(ShelfItemActions.open),
            keyEquivalent: ""
        )
        open.target = actions
        open.isEnabled = hasFile
        menu.addItem(open)

        let duplicate = NSMenuItem(
            title: L("Duplicate"),
            action: #selector(ShelfItemActions.duplicateFile),
            keyEquivalent: ""
        )
        duplicate.target = actions
        duplicate.isEnabled = hasFile
        menu.addItem(duplicate)

        menu.addItem(.separator())

        let remove = NSMenuItem(
            title: L("Remove from Shelf"),
            action: #selector(ShelfItemActions.removeFromShelf),
            keyEquivalent: ""
        )
        remove.target = actions
        menu.addItem(remove)

        return menu
    }

    private static func sectionHeader(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )
        return item
    }

    @MainActor
    private static func addItem(
        to menu: NSMenu,
        title: String,
        selector: Selector,
        symbol: String,
        target: AnyObject
    ) {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = target
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            image.isTemplate = true
            item.image = image
        }
        menu.addItem(item)
    }

    private static func appDisplayName(_ url: URL) -> String {
        if let bundle = Bundle(url: url),
           let name = (bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
                        ?? (bundle.infoDictionary?["CFBundleDisplayName"] as? String)
                        ?? (bundle.infoDictionary?["CFBundleName"] as? String) {
            return name
        }
        return url.deletingPathExtension().lastPathComponent
    }

    private static func appIcon(_ url: URL) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }
}
