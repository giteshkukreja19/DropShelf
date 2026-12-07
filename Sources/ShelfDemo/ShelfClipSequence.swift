import Foundation

/// Non-destructive, ordered multi-source edit decisions in 60kHz ticks.
struct ShelfClipSequence {
    struct Clip: Equatable, Identifiable {
        let id: UUID
        let url: URL
        let start: Int64
        let end: Int64
        let fps: Double
        var length: Int64 { end-start }
        init(id: UUID = UUID(), url: URL, start: Int64, end: Int64, fps: Double) {
            self.id=id; self.url=url; self.start=start; self.end=end
            self.fps=fps.isFinite && fps>=1 && fps<=240 ? fps:30
        }
        func slice(_ a:Int64,_ b:Int64, id:UUID = UUID())->Clip { .init(id:id,url:url,start:a,end:b,fps:fps) }
    }
    private(set) var clips:[Clip]=[]
    private var past:[[Clip]]=[]
    private var future:[[Clip]]=[]
    var referencedURLs: Set<URL> { Set(clips.map(\.url) + past.flatMap { $0.map(\.url) } + future.flatMap { $0.map(\.url) }) }
    var canUndo:Bool {!past.isEmpty}
    var canRedo:Bool {!future.isEmpty}
    var length:Int64 {clips.reduce(0){$0+$1.length}}
    var duration:Double {Self.seconds(length)}
    static func seconds(_ t:Int64)->Double {Double(t)/60000}
    static func ticks(_ s:Double)->Int64 {guard s.isFinite else{return 0};return Int64((min(1e9,max(0,s))*60000).rounded())}
    var starts:[Int64] {var cursor:Int64=0;return clips.map{c in defer{cursor+=c.length};return cursor}}
    func index(_ id:UUID?)->Int? {clips.firstIndex{$0.id==id}}
    func index(at t:Double)->Int? {let tick=Self.ticks(t);return Array(zip(starts,clips)).firstIndex(where:{$0.0 <= tick && tick < $0.0+$0.1.length})}
    func localTick(_ i:Int,_ seconds:Double)->Int64 {
        let c=clips[i], origin=starts[i], raw=min(c.end,max(c.start,c.start+Self.ticks(seconds)-origin))
        if raw==c.start || raw==c.end{return raw}
        let frame=60000/c.fps
        return min(c.end,max(c.start,Int64((Double(raw)/frame).rounded()*frame)))
    }
    @discardableResult mutating func commit(_ next:[Clip])->Bool {
        guard !next.isEmpty,next.count<=10000,next.allSatisfy({$0.start>=0 && $0.end>$0.start}),Set(next.map(\.id)).count==next.count,next != clips else{return false}
        past.append(clips);if past.count>50{past.removeFirst()};future=[];clips=next;return true
    }
    mutating func initialize(_ c:Clip){clips=[c];past=[];future=[]}
    @discardableResult mutating func append(_ new:[Clip])->Bool {commit(clips+new)}
    @discardableResult mutating func delete(_ id:UUID)->Bool {commit(clips.filter{$0.id != id})}
    @discardableResult mutating func duplicate(_ id:UUID)->Bool {guard let i=index(id) else{return false};var next=clips;let c=clips[i];next.insert(c.slice(c.start,c.end),at:i+1);return commit(next)}
    @discardableResult mutating func move(_ id:UUID,to target:UUID)->Bool {guard let a=index(id),let b=index(target),a != b else{return false};var next=clips;let c=next.remove(at:a);next.insert(c,at:min(b,next.count));return commit(next)}
    @discardableResult mutating func split(at t:Double)->Bool {guard let i=index(at:t) else{return false};let c=clips[i],cut=localTick(i,t);guard cut>c.start,cut<c.end else{return false};var next=clips;next.replaceSubrange(i...i,with:[c.slice(c.start,cut,id:c.id),c.slice(cut,c.end)]);return commit(next)}
    @discardableResult mutating func trim(_ id:UUID,leading:Bool,to t:Double)->Bool {guard let i=index(id) else{return false};let c=clips[i],cut=localTick(i,t), minimum=min(c.length,max(1,Int64((60000/c.fps).rounded())));var next=clips;next[i]=leading ? c.slice(min(c.end-minimum,cut),c.end,id:c.id):c.slice(c.start,max(c.start+minimum,cut),id:c.id);return commit(next)}
    @discardableResult mutating func undo()->Bool {guard let previous=past.last,!previous.isEmpty else{return false};past.removeLast();future.append(clips);clips=previous;return true}
    @discardableResult mutating func redo()->Bool {guard let next=future.popLast() else{return false};past.append(clips);clips=next;return true}
}

/// Pure timeline layout: keep pixel positions and source-time sampling independent of UI state.
enum ShelfTimelineLayout {
    static func width(viewport: Double, duration: Double, zoom: Double, baseDuration: Double?) -> Double {
        guard viewport.isFinite, duration.isFinite, duration > 0, zoom.isFinite else { return 1 }
        let base = baseDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? duration
        return max(1, min(120000, max(0, viewport) * max(1, zoom) * duration / base) - 1)
    }
    static func tileCount(width: Double) -> Int {
        guard width.isFinite else { return 1 }
        return max(1, Int(ceil(min(28800, max(0,width)) / 120)))
    }
    static func sampleTick(clip: ShelfClipSequence.Clip, index: Int, count: Int) -> Int64 {
        guard clip.length > 0 else { return clip.start }
        let n = max(1,count), i = min(n-1,max(0,index))
        let raw = Double(clip.start) + Double(clip.length)*(Double(i)+0.5)/Double(n)
        let frame = 60000 / clip.fps
        return min(clip.end-1, max(clip.start, Int64((raw/frame).rounded()*frame)))
    }
    static func rulerStep(duration: Double, width: Double, fps: Double) -> Double {
        guard duration.isFinite, duration > 0, width.isFinite, fps.isFinite, fps > 0 else { return 1 }
        let target = max(1/fps, duration*90/max(1,width))
        let intervals: [Double] = [1.0/240,1.0/120,1.0/60,1.0/30,0.05,0.1,0.2,0.25,0.5,1,2,5,10,15,30,60,120,300,600,1800,3600]
        return intervals.first(where:{$0>=target}) ?? target
    }
}

/// Selection uses library order, not the order in which modifier keys were pressed.
enum ShelfMediaSelection {
    static func select(_ id: UUID, ordered: [UUID], selected: Set<UUID>, anchor: UUID?, extend: Bool, toggle: Bool) -> Set<UUID> {
        guard let i=ordered.firstIndex(of:id) else{return selected}
        if extend,let anchor,let a=ordered.firstIndex(of:anchor) {
            let range=Set(ordered[min(a,i)...max(a,i)])
            return toggle ? selected.union(range):range
        }
        if toggle {var next=selected;if !next.insert(id).inserted{next.remove(id)};return next}
        return [id]
    }
}

enum ShelfSRT {
    struct Cue {let start:Double;let end:Double;let text:String}
    enum ParseError:LocalizedError {case invalid;var errorDescription:String?{"Invalid or overlapping SRT captions."}}
    static func parse(_ input:String,duration:Double)throws->[Cue] {
        let normalized=input.replacingOccurrences(of:"\r\n",with:"\n").replacingOccurrences(of:"\r",with:"\n").replacingOccurrences(of:"\u{feff}",with:"")
        var result:[Cue]=[]
        for block in normalized.components(separatedBy:"\n\n") {
            let lines=block.trimmingCharacters(in:.whitespacesAndNewlines).components(separatedBy:"\n")
            if lines.allSatisfy({$0.isEmpty}){continue}
            guard let i=lines.firstIndex(where:{$0.contains("-->")}) else{throw ParseError.invalid}
            let times=lines[i].components(separatedBy:"-->")
            guard times.count==2,let a=timestamp(times[0]),let b=timestamp(times[1]),a>=0,b>a else{throw ParseError.invalid}
            let text=lines.dropFirst(i+1).joined(separator:"\n").trimmingCharacters(in:.whitespacesAndNewlines)
            guard !text.isEmpty else{throw ParseError.invalid}
            if a<duration{result.append(.init(start:a,end:min(b,duration),text:text))}
        }
        result.sort{$0.start<$1.start}
        for (a,b) in zip(result,result.dropFirst()) where a.end>b.start {throw ParseError.invalid}
        return result
    }
    private static func timestamp(_ s:String)->Double? {
        let t=s.trimmingCharacters(in:.whitespacesAndNewlines).replacingOccurrences(of:",",with:".").components(separatedBy:":")
        guard t.count==3,let h=Int(t[0]),let m=Int(t[1]),let sec=Double(t[2]),h>=0,m>=0,m<60,sec.isFinite,sec>=0,sec<60 else{return nil}
        return Double(h)*3600+Double(m)*60+sec
    }
}
