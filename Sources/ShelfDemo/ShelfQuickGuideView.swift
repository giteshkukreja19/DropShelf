import SwiftUI

struct ShelfQuickGuideView: View {
    let whatsNew: Bool
    var onFinish: (() -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page = 0
    @State private var showReference = false
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    private let sections: [(String, String)] = [
        ("Welcome to DropShelf", "Collect files in floating shelves. Drag items out to other apps, or right-click to discover actions. Use All features for the full guide."),
        ("Shelf Activation", "Drag a file, shake the pointer during a drag, or use the New Shelf shortcut. Configure activation timing, modifier keys and placement in Shelf Activation."),
        ("Shelf Interaction", "Expand or collapse shelves, dock them at the screen edge, pin important shelves, and customize sorting, sizes, accent colours and visual effects."),
        ("Clipboard Shelf", "Open the unified Clipboard Shelf from the menu or shortcut. OCR text is saved automatically; optional Copy to Shelf collects supported clipboard changes."),
        ("Image Tools", "Select images in a shelf, then open All Actions to resize, compress, convert, stitch, sharpen or remove backgrounds. Originals are preserved."),
        ("PDF & Document Tools", "Select two or more PDFs and choose Merge PDFs. Select one PDF to split, reorder, compress or convert it. Other actions support selected office formats."),
        ("OCR & Translation", "Capture screen text, or extract text from an image. Set translation languages in File & Tools; prepare missing languages before capture."),
        ("Capture Studio", "Configure capture mode and audio, then press Record on the floating toolbar. Pause, resume, restart or discard. Export captions and transcripts when enabled."),
        ("Automation", "Save Custom Actions, set monitored folders and automatic organization rules. Use Instant Actions for quick access to sharing and tools."),
        ("Sharing & Favourites", "Use AirDrop, Messages, Mail, Gmail, WhatsApp and configured cloud folders. Keep frequently used items and locations in favourites."),
        ("Keyboard Cleaning", "Open Instant Actions → Keyboard Cleaning Mode or press the assigned shortcut. Select automatic or manual unlock, then lock. Use the mouse to unlock."),
        ("General & Preferences", "Customize action placement, shortcuts, shelf storage, retention, language, startup, menu bar and Dock visibility. Review updates in About & Updates."),
        ("Permissions", "Allow Accessibility, Screen Recording, microphone and speech permissions only when required. Some features require newer macOS or external document tools.")
    ]
    private let details: [(String, String)] = [
        ("New Shelf / Recent Shelves", "Use the menu bar or assigned New Shelf shortcut to create a shelf. Recent Shelves opens stored shelves again."),
        ("Drag activation, shake sensitivity and modifier key", "Settings → Shelf Activation: choose immediate or delayed drag activation, shake-only, shake sensitivity, modifier key and default placement."),
        ("Expand and collapse", "Settings → Shelf Interaction: choose click, hover, drag or shake behavior and inactivity timers."),
        ("Shelf size, sorting and docking", "Set compact and expanded size, fixed expanded dimensions, sort order, edge docking, automatic placement, close-after-drag and outside-click collapse."),
        ("Shelf appearance and background", "Use Shelf → Customize → Accent to select colour, emoji or no accent. Shelf Interaction controls hover glow and celebration effects. Appearance follows macOS; image background removal is a separate image action."),
        ("Shelf identity and protection", "Name or rename shelves, enable intelligent names, pin shelves to keep them accessible, and use Clear Shelf or Undo where offered."),
        ("Copy to Shelf / OCR history", "Settings → General → Clipboard Shelf controls optional automatic collection and opening on copy. Capture Screen Text stores extracted text and opens the same shelf. Remove items manually or use retention settings."),
        ("Original and translated text", "Use the text item's menu to access original OCR text, copy the content or retry translation. Same-language capture avoids unnecessary translation."),
        ("Resize Images", "Select images → All Actions → Resize Images; set maximum width and height, optional enlargement, clarity and destination."),
        ("Compress Images", "Choose JPEG compression quality and optional sharpening. Smaller files may lose detail; the original is not overwritten."),
        ("Convert Image Format", "Choose PNG, JPEG, HEIC or TIFF, with encoding quality for supported lossy formats."),
        ("Enhance Image Quality", "Choose sharpening strength and output format. Encoding quality affects lossy export, not sharpening. This is local sharpening, not AI reconstruction."),
        ("Remove Background", "On supported macOS versions select transparent or white output. PNG/TIFF preserve transparency; choose optional clarity enhancement."),
        ("Stitch Images / Grid Stitching", "Select several images, choose Stitch Images and set rows, columns, pixel spacing and background colour."),
        ("Remove Image Metadata", "Create an image copy without embedded metadata using the corresponding action."),
        ("Create PDF from Images", "Select images and choose Create PDF. Images become PDF pages; optional image enhancement is available."),
        ("Merge PDFs / Create Combined PDF", "Select multiple PDFs for Merge PDFs; use Create Combined PDF for supported mixed PDF and image selections."),
        ("Split PDF into Pages / Extract or Reorder / Delete Pages", "Select one PDF and choose the relevant page action. Review selected page ranges before exporting."),
        ("Compress PDF / Password Protect PDF / Rotate PDF Pages", "Choose the corresponding PDF action and configure resolution, password or rotation. Preserve the original."),
        ("Convert PDF to Word (.docx)", "Choose Automatic, Editable Word or Preserve appearance in File & Tools. Scanned or complex layouts may lose editability or formatting."),
        ("Convert Word to PDF / Merge Word Documents / Extract Word Text / Extract PDF Text", "Select compatible documents and use the relevant action. Some conversions require LibreOffice."),
        ("Office document conversion", "Use supported Convert Document to PDF, DOCX, TXT or RTF actions. Available formats depend on the selected file and installed conversion tools."),
        ("Presentation tools", "Convert supported presentations to PPTX or ODP, export slides as PNG, extract presentation text or extract embedded images from compatible Office packages."),
        ("Spreadsheet and CSV tools", "Convert supported spreadsheets to XLSX, export the first worksheet as CSV, or convert CSV to JSON."),
        ("General file actions", "Right-click to open with an application, show in Finder, Quick Look, Get Info, rename, batch rename, create ZIP archives, copy paths, copy/move files, duplicate where available or move to Trash."),
        ("Customize Action Menu", "Settings → General → Action menu → Edit. Choose Show in Main Menu, Show in Submenu or Hidden for supported actions, including image enhancement and background removal."),
        ("Capture Screen Text / OCR", "Select a screen region from the menu or assigned shortcut. OCR text is saved in the Clipboard Shelf. Image OCR is also available through supported custom actions."),
        ("Translation language preparation", "Settings → File & Tools: choose source and target languages and prepare missing models. Translation requires a supported macOS version and language pair."),
        ("Screen, window and area recording", "Settings → Capture Studio → Start Recording. Choose capture mode, quality, destination, camera options where available, microphone and system audio."),
        ("Recording controls", "After Continue, press Record on the floating toolbar. Set countdown or manual start. Use stop, pause, resume, restart or discard; confirm destructive actions."),
        ("Live speech recognition and captions", "Enable microphone and speech recognition, select a language and configure live captions, captioned export, TXT/SRT transcripts and save location."),
        ("Video trimming / Remove Silent Parts", "Select a compatible video or use the post-recording silence editor. Review the preview and export a separate copy. Silence removal requires a supported macOS version."),
        ("Custom Actions", "Settings → Custom Actions: save move, copy, open, rename, OCR, archive, resize, convert, compress, stitch and supported PDF presets."),
        ("Instant Actions", "Enable the floating lightning toolbar in Instant Actions. Choose separate General, PDF and Image shortcuts. Hover over the bolt to reveal enabled actions. Drop files on supported sharing destinations. Keyboard Cleaning settings are in Instant Actions; Capture Studio has its own settings page."),
        ("Folder Monitoring / Automatic File Organization", "Configure monitored folders and organization rules. Review outputs and destination folders before moving originals."),
        ("Cloud Sharing / More Sharing", "Configure cloud folders and share through the shelf menu. Gmail Smart Attach is optional in Instant Actions and requires Accessibility permission. It supports one local file; manual attachment remains available."),
        ("Favourite Items / Favourite Locations", "Enable and manage favourites in General; access configured locations through Copy to or Move to and items through the available menu."),
        ("Keyboard Cleaning Mode", "Enable Keyboard Cleaning in Settings → Instant Actions to show its controls and auto/manual unlock. Menu visibility and shortcut editing are in General. Mouse unlock and a safety timeout remain available."),
        ("Keyboard shortcuts", "Settings → General → Keyboard shortcuts → Edit. Customize or disable shortcuts for new shelf, clipboard, capture, recording and cleaning. Conflicting DropShelf shortcuts are rejected."),
        ("Storage, retention, startup and language", "In General, choose shelf data location, expiry, app language and launch at login. Set menu bar icon style and Dock/menu visibility."),
        ("About & Updates", "Check for updates, configure automatic checking, reopen Quick Guide and read What's New for this version.")
    ].filter { ShelfReleasePolicy.videoEditor || $0.0 != "Video trimming / Remove Silent Parts" }
    private let changes: [(String, String)] = [
        ("Capture Studio", "Improved recording controls, camera preview and permission handling."),
        ("Spark", "Customizable quick actions for general files, PDFs and images, with up to four shortcuts."),
        ("Custom Actions", "Save reusable file, image and PDF processing configurations."),
        ("OCR & Translation", "Improved clipboard integration and language preparation."),
        ("Smart Email", "Experimental Gmail attachment assistance with manual fallback."),
        ("Settings", "Refined native appearance and more compact controls."),
        ("Stability", "Improved shelf interactions, file tools and error handling.")
    ]
    private func finish() { if let onFinish { onFinish() } else { dismiss() } }
    private var tour: some View {
        let icons = ["hand.wave", "square.stack", "rectangle.on.rectangle", "clipboard", "photo", "doc.on.doc", "doc.text.viewfinder", "video", "gearshape.2", "star", "keyboard", "externaldrive", "lock.shield"]
        return VStack(spacing: 16) {
            HStack { Text("DropShelf Quick Guide").font(.headline); Spacer(); Button("All features") { showReference = true }; Button("Skip") { finish() }.keyboardShortcut(.cancelAction) }
            ScrollView {
                VStack(spacing: 16) {
                    ShelfGuideDemo(page: page, symbol: icons[page], reduceMotion: reduceMotion)
                    Text(sections[page].0).font(.largeTitle.bold()).multilineTextAlignment(.center)
                    Text(sections[page].1).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }.padding(18).frame(maxWidth: .infinity).id(page)
                    .transition(reduceMotion ? .identity : .opacity)
            }.id(page).frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
            HStack(spacing: 5) { ForEach(sections.indices, id: \.self) { i in Capsule().fill(i == page ? Color.accentColor : Color.secondary.opacity(0.25)).frame(width: i == page ? 18 : 7, height: 7) } }
            Text("\(page + 1) of \(sections.count)").font(.caption).foregroundStyle(.secondary)
            Divider()
            HStack {
                Button("Back") { withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { page -= 1 } }.buttonStyle(ShelfGlassButton()).disabled(page == 0)
                Spacer()
                Button(page == sections.count - 1 ? "Get Started" : "Next") {
                    if page == sections.count - 1 { finish() }
                    else { withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { page += 1 } }
                }.buttonStyle(ShelfGlassButton(prominent: true)).keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 580, height: 440)
    }
    var body: some View {
        if !whatsNew && !showReference { tour } else { reference }
    }
    private var reference: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack { Text(whatsNew ? "What's New in " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.2.14") : "DropShelf Quick Guide").font(.title2.bold()); Spacer(); Button("Done") { finish() }.keyboardShortcut(.cancelAction) }
            if !whatsNew { Button("Back to tour") { showReference = false }; TextField("Search features", text: $search).textFieldStyle(.roundedBorder) }
            else { Text("Changes since 2.2.10").foregroundStyle(.secondary) }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(Array((whatsNew ? changes : sections + details).indices), id: \.self) { i in
                        let entry = (whatsNew ? changes : sections + details)[i]
                        if search.isEmpty || (entry.0 + " " + entry.1).localizedCaseInsensitiveContains(search) {
                        VStack(alignment: .leading, spacing: 5) { Text(entry.0).font(.headline); Text(entry.1).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }.frame(maxWidth: .infinity, alignment: .leading)
                        Divider()
                        }
                    }
                }.padding(.trailing, 8)
            }
        }.padding(22).frame(width: 580, height: 440)
    }
}

/// Small illustrative animations, never invoke real shelf or keyboard operations.
private struct ShelfGuideDemo: View {
    let page: Int
    let symbol: String
    let reduceMotion: Bool
    @State private var moving = false
    var body: some View {
        HStack(spacing: 18) {
            switch page {
            case 1:
                Image(systemName: "doc.fill").font(.system(size: 28)).offset(x: moving ? 42 : 0).opacity(moving ? 0.45 : 1)
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                Image(systemName: "tray.full.fill").font(.system(size: 42)).scaleEffect(moving ? 1.10 : 1)
            case 4:
                ZStack { RoundedRectangle(cornerRadius: 9).fill(Color.accentColor.opacity(moving ? 0.05 : 0.32)).frame(width: 72, height: 56); Image(systemName: "person.crop.square").font(.system(size: 34)) }
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                Image(systemName: "person.crop.square").font(.system(size: 34)).scaleEffect(moving ? 0.82 : 1)
            case 5:
                VStack(spacing: 2) { Image(systemName: "doc.fill"); Image(systemName: "doc.fill") }.font(.system(size: 25)).offset(x: moving ? 30 : 0).opacity(moving ? 0.5 : 1)
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                VStack(spacing: 3) { Image(systemName: "doc.on.doc.fill").font(.system(size: 38)); Text("Merged PDF").font(.caption) }.scaleEffect(moving ? 1.10 : 1)
            case 3, 6:
                Image(systemName: page == 3 ? "doc.on.clipboard" : "text.viewfinder").font(.system(size: 36))
                Image(systemName: "arrow.right").offset(x: moving ? 5 : 0).foregroundStyle(.secondary)
                Image(systemName: "tray.full.fill").font(.system(size: 36)).scaleEffect(moving ? 1.10 : 1)
            default:
                Image(systemName: symbol).font(.system(size: 44, weight: .medium)).scaleEffect(moving ? 1.07 : 1)
            }
        }.foregroundStyle(Color.accentColor).frame(width: 230, height: 76)
            .accessibilityHidden(true)
            .onAppear { if !reduceMotion { withAnimation(.easeInOut(duration: 1.15).repeatCount(3, autoreverses: true)) { moving = true } } }
            .onChange(of: reduceMotion) { reduced in if reduced { moving = false } }
    }
}
