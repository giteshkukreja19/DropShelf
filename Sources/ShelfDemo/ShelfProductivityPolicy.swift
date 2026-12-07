import Foundation

enum ShelfProductivityPolicy {
    // Sample from highest quality downward. Every candidate must satisfy the
    // actual byte cap; no assumption that encoder sizes are monotonic.
    static let qualities: [Double] = [1, 0.95, 0.9, 0.85, 0.8, 0.75, 0.7, 0.65, 0.6, 0.55, 0.5, 0.45, 0.4, 0.35, 0.3, 0.25, 0.2, 0.15, 0.1, 0.05, 0.0]
    static func matches(_ query: String, text: String) -> Bool {
        query.split(whereSeparator: { $0.isWhitespace }).allSatisfy { text.range(of: String($0), options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
    // Exact/prefix title matches precede title-token matches, then detail/aliases.
    static func commandScore(_ query: String, title: String, detail: String) -> Int? {
        let q = normalized(query).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if q.isEmpty { return 0 }
        let name = normalized(title), extra = normalized(detail)
        if name == q { return 400 }
        if name.hasPrefix(q) { return 300 }
        let tokens = q.split(separator: " ").map(String.init)
        if tokens.allSatisfy({ name.contains($0) }) { return 200 }
        let haystack = name + " " + extra
        return tokens.allSatisfy({ haystack.contains($0) }) ? 100 : nil
    }
    static func recent(_ id: String, in existing: [String], limit: Int = 8) -> [String] {
        guard limit > 0 else { return [] }
        var seen = Set<String>()
        return Array(([id] + existing).filter { seen.insert($0).inserted }.prefix(limit))
    }
    static func nextIndex(_ current: Int, delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(count - 1, max(0, min(count - 1, max(0, current)) + delta))
    }
    static func byteLimit(_ input: String) -> Int? {
        guard let kb = Int(input.trimmingCharacters(in: .whitespacesAndNewlines)), (1...1_000_000).contains(kb) else { return nil }
        return kb * 1000
    }
}
