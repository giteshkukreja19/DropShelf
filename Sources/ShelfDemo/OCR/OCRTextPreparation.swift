import Foundation

/// A conservative soft-wrap repair. Original OCR text is never modified in storage.
enum OCRTextPreparation {
    static func languageMatches(_ a: String, _ b: String) -> Bool {
        let x = Locale.Language(identifier: a), y = Locale.Language(identifier: b)
        guard let code = x.languageCode, code == y.languageCode else { return false }
        if let xs = x.script, let ys = y.script { return xs == ys }
        return true
    }

    static func paragraphs(_ raw: String) -> [String] {
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        var result: [String] = [], current = ""
        func flush() { if !current.isEmpty { result.append(current); current = "" } }
        func structural(_ value: String) -> Bool {
            value.hasPrefix("--- Page ") || value.range(of: #"\S[ ]{2,}\S"#, options: .regularExpression) != nil || value.contains("\t") || value.range(of: #"^\s*(?:[-*•●▪]\s+|\d+[.)]\s+|[A-Za-z][.)]\s+)"#, options: .regularExpression) != nil || value.hasPrefix("    ") || value.contains(" | ")
        }
        func cjk(_ c: Character?) -> Bool {
            guard let v = c?.unicodeScalars.first?.value else { return false }
            return (0x3400...0x9fff).contains(v) || (0x3040...0x30ff).contains(v)
        }
        for rawLine in lines {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { flush(); if result.last != "" { result.append("") }; continue }
            if structural(rawLine) { flush(); result.append(rawLine); continue }
            // A stray OCR bullet attached to a word is not a list marker.
            if !current.isEmpty, line.hasPrefix("•"), let next = line.dropFirst().first, next.isASCII, next.isUppercase { line.removeFirst() }
            if current.isEmpty { current = line; continue }
            if let last = current.last, ".!?。！？।॥".contains(last) { flush(); current = line; continue }
            current += (cjk(current.last) && cjk(line.first) ? "" : " ") + line
        }
        flush(); while result.last == "" { result.removeLast() }; return result
    }
    static func prepare(_ raw: String) -> String { paragraphs(raw).joined(separator: "\n") }

    static func translationChunks(_ text: String, limit: Int = 1800) -> [String] {
        let limit = max(1, limit)
        var remaining = text[...], chunks: [String] = []
        while !remaining.isEmpty {
            let end = remaining.index(remaining.startIndex, offsetBy: limit, limitedBy: remaining.endIndex) ?? remaining.endIndex
            var cut = end
            if end != remaining.endIndex {
                let prefix = remaining[..<end]
                if let boundary = prefix.lastIndex(where: { $0.isWhitespace || ".!?。！？।॥".contains($0) }) {
                    let next = remaining.index(after: boundary)
                    if prefix.distance(from: prefix.startIndex, to: next) >= max(1, limit / 2) { cut = next }
                }
            }
            chunks.append(String(remaining[..<cut]))
            remaining = remaining[cut...]
        }
        return chunks
    }
}
