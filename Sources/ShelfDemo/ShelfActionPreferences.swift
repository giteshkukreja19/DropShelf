import AppKit
import SwiftUI

@MainActor
enum ShelfActionPreferences {
    static let groups: [(String, [String])] = [
        ("General Actions", ["Get Info", "Rename…", "Batch Rename…", "Create ZIP Archive…", "Copy Path", "Copy to…", "Move to…", "Move to Trash", "Clean Application…", "Duplicate"]),
        ("Archive Actions", ["Extract Archive…", "Convert Archive…"]),
        ("Video Actions", ["Edit Video…", "Add Captions…", "Remove Silent Parts…"]),
        ("Image Actions", ["Resize Images…", "Convert Image Format…", "Compress Images…", "Remove Image Metadata", "Stitch Images…", "Create PDF…", "Enhance Image Quality…", "Remove Background…"]),
        ("Document Actions", ["Merge PDFs…", "Split PDF into Pages…", "Extract / Reorder PDF Pages…", "Delete PDF Pages…", "Compress PDF…", "Password Protect PDF…", "Convert PDF to Word (.docx)…", "Convert Word to PDF…", "Create Combined PDF…", "Merge Word Documents…", "Rotate PDF Pages 90°…", "Extract PDF Text…", "Extract Word Text…", "Convert Document to PDF…", "Export Slides as PNG…", "Extract Presentation Text…", "Extract Embedded Images…", "Convert Presentation to ODP…", "Convert Document to TXT…", "Convert Document to RTF…", "Convert First Worksheet to CSV…", "Convert CSV to JSON…", "Convert Spreadsheet to XLSX…", "Convert Document to DOCX…", "Convert Presentation to PPTX…", "Convert JSON Table to CSV…", "Convert TSV to JSON…", "Convert CSV to TSV…", "Convert TSV to CSV…", "Export PDF Pages as PNG…", "Export PDF Pages as JPEG…", "Convert Document to HTML…", "Convert Document to ODT…", "Convert Document to EPUB…", "Convert Spreadsheet to ODS…", "Convert Spreadsheet to XLS…", "Convert JSON to XML…", "Convert JSON to YAML…", "Convert JSON Table to SQL…", "Convert JSON Table to XLSX…"])
    ].filter { ShelfReleasePolicy.videoEditor || $0.0 != "Video Actions" }
    static func key(_ name: String) -> String { "shelf.actionPlacement." + name }
    static func defaultValue(_ name: String) -> String {
        ["Copy to…", "Move to…", "Move to Trash", "Clean Application…", "Extract Archive…", "Convert Archive…", "Edit Video…", "Add Captions…"].contains(name) ? "main" : "sub"
    }
    static func value(_ name: String) -> String {
        let defaults = UserDefaults.standard
        if name == "Edit Video…", let value = defaults.string(forKey: key(name)) ?? defaults.string(forKey: key("Trim Video…")) { return value }
        return defaults.string(forKey: key(name)) ?? defaultValue(name)
    }
    static func apply(to menu: NSMenu, submenu entry: NSMenuItem) {
        guard let sub = entry.submenu else { return }
        for (_, names) in groups {
            for name in names {
                let matches = { (item: NSMenuItem) in
                    if let raw = item.representedObject as? String, UUID(uuidString: raw) != nil { return false }
                    let label = SmartFileActions.cleanActionLabel(item.title)
                    return label == SmartFileActions.cleanActionLabel(name) || label == SmartFileActions.cleanActionLabel(L(name))
                }
                let rootItems = menu.items.filter(matches)
                let subItems = sub.items.filter(matches)
                for item in rootItems + subItems {
                    let placement = value(name)
                    if placement == "hidden" { item.menu?.removeItem(item) }
                    else if placement == "main", item.menu === sub {
                        sub.removeItem(item)
                        menu.insertItem(item, at: menu.items.firstIndex(of: entry) ?? menu.items.count)
                    } else if placement == "sub", item.menu === menu {
                        menu.removeItem(item); sub.addItem(item)
                    }
                }
            }
        }
        for target in [menu, sub] {
            let headings = Set(["General Actions", "Document Actions", "Image Actions", "More File Actions", "Custom Actions"])
            for item in target.items.reversed() where headings.contains(item.title) && item.action == nil && item.submenu == nil && !item.isEnabled {
                guard let i = target.items.firstIndex(of: item) else { continue }
                if i == target.items.count - 1 || target.items[i + 1].isSeparatorItem || headings.contains(target.items[i + 1].title) { target.removeItem(item) }
            }
            for item in target.items.reversed() where item.isSeparatorItem {
                guard let index = target.items.firstIndex(of: item) else { continue }
                if index == 0 || index == target.items.count - 1 || target.items[index + 1].isSeparatorItem { target.removeItem(item) }
            }
        }
    }
}

struct ShelfActionPreferencesView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var placements: [String: String] = [:]
    @State private var query = ""
    @State private var category = "All"
    @State private var restore = false
    @Environment(\.colorScheme) private var colorScheme
    private let options = [("main", "Main"), ("sub", "Submenu"), ("hidden", "Hide")]
    private func placement(_ name: String) -> String { placements[name] ?? ShelfActionPreferences.value(name) }
    private func set(_ name: String, _ value: String) { set([name], value) }
    private func set(_ names: [String], _ value: String) {
        var updated = placements
        for name in names where placement(name) != value {
            updated[name] = value
            UserDefaults.standard.set(value, forKey: ShelfActionPreferences.key(name))
        }
        placements = updated
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Customize Action Menu").font(.title2.bold())
            Text("Choose where each action appears.").font(.caption).foregroundStyle(.secondary)
            ShelfNativeSearchField(text: $query, placeholder: "Search actions").frame(height: 26)
            HStack { Text("Category"); Spacer(); ModernSettingsMenu(title: "Category", selection: $category, options: (["All"] + ShelfActionPreferences.groups.map { $0.0 }).map { ($0, $0) }) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(ShelfActionPreferences.groups.indices, id: \.self) { index in
                        let group = ShelfActionPreferences.groups[index]
                        let names = group.1.filter { query.isEmpty || SmartFileActions.cleanActionLabel($0).localizedCaseInsensitiveContains(query) }
                        if (category == "All" || category == group.0) && !names.isEmpty {
                            HStack { Text(group.0).font(.headline); Spacer(); ShelfSettingsActionMenu(title: "Set shown actions", commands: options.map { option in ShelfSettingsCommand(title: option.1) { set(names, option.0) } }) }
                            VStack(spacing: 0) {
                                ForEach(names, id: \.self) { name in
                                    HStack(spacing: 8) {
                                        Text(SmartFileActions.cleanActionLabel(name)).fixedSize(horizontal: false, vertical: true); Spacer(minLength: 4)
                                        HStack(spacing: 2) {
                                            ForEach(options.indices, id: \.self) { i in
                                                let selected = placement(name) == options[i].0
                                                Button { set(name, options[i].0) } label: {
                                                    Text(options[i].1).font(.system(size: 11, weight: selected ? .semibold : .regular))
                                                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                                                        .frame(maxWidth: .infinity).frame(height: 24)
                                                        .background(selected ? Color.primary.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                                }.buttonStyle(.plain).accessibilityLabel(Text(SmartFileActions.cleanActionLabel(name) + ": " + options[i].1))
                                                    .accessibilityAddTraits(selected ? .isSelected : [])
                                            }
                                        }.padding(3).frame(width: 190)
                                            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    }.padding(.horizontal, 10).padding(.vertical, 6)
                                    if name != names.last { Divider().padding(.horizontal, 10) }
                                }
                            }.background(ShelfSettingsPalette.card(colorScheme), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        }
                    }
                }
            }
            Divider()
            HStack { Button("Restore Defaults") { restore = true }.buttonStyle(ShelfSmallButton()); Spacer(); Button("Done") { dismiss() }.buttonStyle(ShelfSmallButton(prominent: true)).keyboardShortcut(.defaultAction) }
        }.padding(18).frame(width: 600, height: 520)
        .alert("Restore all action placements?", isPresented: $restore) { Button("Cancel", role: .cancel) {}; Button("Restore", role: .destructive) { for (_, names) in ShelfActionPreferences.groups { for name in names { UserDefaults.standard.removeObject(forKey: ShelfActionPreferences.key(name)) } }; placements = [:] } }
    }
}
