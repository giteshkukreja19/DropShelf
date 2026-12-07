from pathlib import Path
p = Path("Sources/ShelfDemo/SettingsView.swift")
s = p.read_text()
if 'pdf.wordMode' not in s:
    anchor = '    @AppStorage("shelf.closeAfterDrag")'
    assert s.count(anchor) == 1, "Settings declaration not found"
    s = s.replace(anchor, '    @AppStorage("pdf.wordMode") private var pdfWordMode = "automatic"\n' + anchor)
    anchor = '            Toggle("Close shelf after dragging out", isOn: $closeAfterDrag)'
    assert s.count(anchor) == 1, "Settings toggle not found"
    s = s.replace(anchor, anchor + '\n            Picker("PDF to Word mode", selection: $pdfWordMode) {\n                Text("Automatic").tag("automatic")\n                Text("Editable Word").tag("editable")\n                Text("Preserve appearance").tag("appearance")\n            }\n            Text("Automatic preserves scanned pages as images. Editable mode uses OCR for scans; formatting may be lost.")\n                .font(.caption)\n                .foregroundStyle(.secondary)')
    p.write_text(s)
print("PDF to Word settings ready")
