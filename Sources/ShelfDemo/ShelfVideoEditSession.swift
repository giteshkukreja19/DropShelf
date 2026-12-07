import Foundation

/// Single edited-time coordinate system. Source intervals are read-only export
/// decisions; a pending red selection is not a committed cut.
struct ShelfVideoEditSession {
    private(set) var timeline: ShelfRippleTimeline
    private(set) var selection: ShelfRippleTimeline.OutputSpan?
    private(set) var history: [ShelfRippleTimeline] = []
    private(set) var future: [ShelfRippleTimeline] = []
    var canRedo: Bool { !future.isEmpty }
    let frameRate: Double
    init(duration: Double, frameRate: Double) {
        timeline = ShelfRippleTimeline(ranges: [.init(start:0,end:duration)]) ?? ShelfRippleTimeline(ranges:[])!
        self.frameRate = frameRate.isFinite && frameRate >= 1 && frameRate <= 240 ? frameRate : 30
    }
    var duration: Double { timeline.duration }
    var canUndo: Bool { !history.isEmpty }
    /// Snap to the nominal source frame grid *within each clip*, preserving joins
    /// and exact asset endpoints. VFR media uses an approximate nominal grid.
    func snapped(_ seconds: Double) -> Int64 {
        guard seconds.isFinite, let raw = ShelfRippleTimeline.ticks(min(duration,max(0,seconds))) else {return 0}
        let frame = Double(ShelfRippleTimeline.timescale)/frameRate
        if raw == timeline.length {return raw}
        for (clip,span) in zip(timeline.clips,timeline.spans) where raw >= span.start && raw < span.end {
            let source = clip.start + raw - span.start
            if Double(source-clip.start) < frame/2 {return span.start}
            if Double(clip.end-source) < frame/2 {return span.end}
            let snap = Int64((Double(source)/frame).rounded()*frame + 0.5)
            if Double(snap-clip.start)<frame/2 {return span.start}
            if Double(clip.end-snap)<frame/2 {return span.end}
            return span.start + min(clip.end,max(clip.start,snap))-clip.start
        }
        return min(timeline.length,raw)
    }
    mutating func select(_ a: Double,_ b: Double) {
        guard a.isFinite,b.isFinite else{selection=nil;return}
        let lo=snapped(min(a,b)),hi=snapped(max(a,b))
        selection = hi>lo ? .init(start:lo,end:hi):nil
    }
    mutating func clearSelection(){selection=nil}
    @discardableResult mutating func removeSelection() -> Bool {
        guard let cut=selection,let result=timeline.removingOutput(from:ShelfRippleTimeline.seconds(cut.start),to:ShelfRippleTimeline.seconds(cut.end)) else{return false}
        return replace(result)
    }
    @discardableResult mutating func removeClip(_ index:Int)->Bool {
        guard timeline.spans.indices.contains(index) else{return false}
        let span=timeline.spans[index];selection=span;return removeSelection()
    }
    @discardableResult mutating func reorder(_ index:Int,offset:Int)->Bool {
        var ranges=timeline.ranges;guard ranges.indices.contains(index),ranges.indices.contains(index+offset) else{return false}
        ranges.swapAt(index,index+offset);guard let result=ShelfRippleTimeline(ranges:ranges) else{return false};return replace(result)
    }
    @discardableResult mutating func retainAudible(_ audible:[ShelfCorePolicy.VideoInterval])->Bool {
        let frame=Double(ShelfRippleTimeline.timescale)/frameRate
        var resultRanges:[ShelfCorePolicy.VideoInterval]=[]
        for clip in timeline.clips {
            var parts:[ShelfRippleTimeline.Clip]=[]
            for range in audible {
                guard let a=ShelfRippleTimeline.ticks(range.start),let b=ShelfRippleTimeline.ticks(range.end),a<b else{continue}
                let lo=max(a,clip.start),hi=min(b,clip.end);guard hi>lo else{continue}
                // Preserve speech by rounding outward, but NEVER extend beyond
                // an existing clip into footage the user manually deleted.
                let start=max(clip.start,Int64((floor(Double(lo)/frame)*frame).rounded()))
                let end=min(clip.end,Int64((ceil(Double(hi)/frame)*frame).rounded()))
                if end>start {parts.append(.init(start:start,end:end))}
            }
            var merged:[ShelfRippleTimeline.Clip]=[]
            for part in parts.sorted(by:{$0.start<$1.start}) {
                if let previous=merged.last,part.start<=previous.end {merged[merged.count-1] = .init(start:previous.start,end:max(previous.end,part.end))}
                else{merged.append(part)}
            }
            resultRanges += merged.map{.init(start:ShelfRippleTimeline.seconds($0.start),end:ShelfRippleTimeline.seconds($0.end))}
        }
        guard let result=ShelfRippleTimeline(ranges:resultRanges),!result.clips.isEmpty else{return false}
        return replace(result)
    }
    @discardableResult mutating func replace(_ result:ShelfRippleTimeline)->Bool {
        guard result != timeline, !result.clips.isEmpty else{return false}
        future.removeAll();history.append(timeline);if history.count>30 {history.removeFirst()};timeline=result;selection=nil;return true
    }
    @discardableResult mutating func undo()->Bool {
        guard let previous=history.popLast() else{return false};future.append(timeline);timeline=previous;selection=nil;return true
    }
    @discardableResult mutating func redo()->Bool {
        guard let next=future.popLast() else{return false};history.append(timeline);timeline=next;selection=nil;return true
    }
    @discardableResult mutating func split(at seconds:Double)->Bool {
        let tick=snapped(seconds)
        guard let i=timeline.spans.firstIndex(where:{$0.start<tick && tick<$0.end}) else{return false}
        let clip=timeline.clips[i], span=timeline.spans[i]
        let cut=ShelfRippleTimeline.seconds(clip.start+tick-span.start)
        var ranges=timeline.ranges
        ranges.replaceSubrange(i...i,with:[.init(start:ranges[i].start,end:cut),.init(start:cut,end:ranges[i].end)])
        guard let result=ShelfRippleTimeline(ranges:ranges) else{return false};return replace(result)
    }
}
