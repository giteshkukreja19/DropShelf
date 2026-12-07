import Foundation

/// A deterministic edit decision list. Time is expressed as integer ticks, not
/// repeated sums of rounded Double values. Source and output coordinates are
/// deliberately different types at the API boundary.
struct ShelfRippleTimeline: Equatable {
    static let timescale: Int64 = 60_000
    struct Clip: Equatable {
        let start: Int64
        let end: Int64
        var length: Int64 { end - start }
    }
    struct Position: Equatable { let clipIndex: Int; let source: Int64 }
    struct OutputSpan: Equatable { let start: Int64; let end: Int64 }
    let clips: [Clip]
    static func ticks(_ seconds: Double) -> Int64? {
        guard seconds.isFinite, seconds >= 0, seconds <= 1_000_000_000 else { return nil }
        return Int64((seconds * Double(timescale)).rounded())
    }
    static func seconds(_ ticks: Int64) -> Double { Double(ticks) / Double(timescale) }
    init?(ranges: [ShelfCorePolicy.VideoInterval]) {
        var result: [Clip] = []
        for range in ranges {
            guard let a = Self.ticks(range.start), let b = Self.ticks(range.end), b > a else { return nil }
            result.append(.init(start:a,end:b))
        }
        guard result.count <= 100_000 else { return nil }
        // Disallow overlapping source clips. Adjacency and reordered clips are valid.
        let ordered = result.sorted { $0.start < $1.start }
        for pair in zip(ordered,ordered.dropFirst()) where pair.0.end > pair.1.start { return nil }
        self.clips = result
    }
    private init(clips:[Clip]) { self.clips = clips }
    var length: Int64 { clips.reduce(0) { $0 + $1.length } }
    var duration: Double { Self.seconds(length) }
    var ranges: [ShelfCorePolicy.VideoInterval] { clips.map { .init(start:Self.seconds($0.start),end:Self.seconds($0.end)) } }
    var spans: [OutputSpan] {
        var offset:Int64 = 0
        return clips.map { clip in
            defer { offset += clip.length }
            return .init(start:offset,end:offset+clip.length)
        }
    }
    func sourcePosition(atOutput seconds: Double) -> Position? {
        guard let t = Self.ticks(seconds),t < length else {return nil}
        for (index, span) in spans.enumerated() where t >= span.start && t < span.end {
            return .init(clipIndex:index,source:clips[index].start+t-span.start)
        }
        return nil
    }
    /// Ripple delete from the *edited* timeline. A selection can straddle any
    /// number of joins, including clips rearranged out of original source order.
    func removingOutput(from a: Double, to b: Double) -> Self? {
        guard let lo = Self.ticks(a),let hi = Self.ticks(b),lo < hi,hi <= length else {return nil}
        var kept:[Clip] = []
        for (clip,span) in zip(clips,spans) {
            let left = max(lo,span.start),right = min(hi,span.end)
            if left >= right {kept.append(clip);continue}
            let cutA = clip.start + left-span.start,cutB = clip.start + right-span.start
            if cutA > clip.start {kept.append(.init(start:clip.start,end:cutA))}
            if cutB < clip.end {kept.append(.init(start:cutB,end:clip.end))}
        }
        return .init(clips:kept)
    }
    func removingSource(from a: Double,to b: Double) -> Self? {
        guard let lo=Self.ticks(a),let hi=Self.ticks(b),hi>lo else{return nil}
        var kept:[Clip]=[]
        for clip in clips {
            let left=max(lo,clip.start),right=min(hi,clip.end)
            if left>=right {kept.append(clip);continue}
            if left>clip.start {kept.append(.init(start:clip.start,end:left))}
            if right<clip.end {kept.append(.init(start:right,end:clip.end))}
        }
        return .init(clips:kept)
    }
}
