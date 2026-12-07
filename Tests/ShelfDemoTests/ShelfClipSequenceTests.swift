import XCTest
@testable import ShelfDemo

final class ShelfClipSequenceTests: XCTestCase {
    private func clip(_ name:String,_ seconds:Double)->ShelfClipSequence.Clip {
        .init(url:URL(fileURLWithPath:"/tmp/\(name).mp4"),start:0,end:ShelfClipSequence.ticks(seconds),fps:30)
    }
    func testMultipleSourcesAndRippleDelete(){
        var s=ShelfClipSequence();let a=clip("A",3),b=clip("B",2);s.initialize(a)
        XCTAssertTrue(s.append([b]));XCTAssertEqual(s.starts,[0,180000]);XCTAssertTrue(s.delete(a.id));XCTAssertEqual(s.starts,[0]);XCTAssertEqual(s.duration,2);XCTAssertFalse(s.delete(b.id));XCTAssertTrue(s.undo());XCTAssertEqual(s.duration,5);XCTAssertTrue(s.redo());XCTAssertEqual(s.duration,2)
    }
    func testSplitDuplicateReorderTrim(){
        var s=ShelfClipSequence();let a=clip("A",4),b=clip("B",2);s.initialize(a);XCTAssertTrue(s.append([b]));XCTAssertTrue(s.split(at:2));XCTAssertEqual(s.starts,[0,120000,240000]);XCTAssertTrue(s.duplicate(a.id));XCTAssertEqual(s.duration,8);let copy=s.clips[1];XCTAssertNotEqual(copy.id,a.id);XCTAssertTrue(s.move(b.id,to:a.id));XCTAssertEqual(s.clips.first?.url,b.url);XCTAssertTrue(s.trim(b.id,leading:false,to:1));XCTAssertEqual(s.duration,7);XCTAssertEqual(s.starts.first,0)
    }
    func testShortClipNeverBecomesEmpty(){
        var s=ShelfClipSequence();let a=clip("A",0.58);s.initialize(a);XCTAssertTrue(s.split(at:0.2));let second=s.clips[1];XCTAssertTrue(s.trim(second.id,leading:true,to:0.58));XCTAssertGreaterThan(s.clips[1].length,0);XCTAssertEqual(s.starts[1],s.clips[0].length);XCTAssertTrue(s.delete(a.id));XCTAssertEqual(s.starts,[0]);XCTAssertFalse(s.delete(second.id))
    }
    func testTimelineZoomAndRuler(){
        XCTAssertEqual(ShelfTimelineLayout.width(viewport:900,duration:30,zoom:1,baseDuration:nil),899)
        XCTAssertEqual(ShelfTimelineLayout.width(viewport:900,duration:30,zoom:2,baseDuration:30),1799)
        XCTAssertEqual(ShelfTimelineLayout.width(viewport:900,duration:15,zoom:2,baseDuration:30),899)
        XCTAssertEqual(ShelfTimelineLayout.rulerStep(duration:30,width:900,fps:30),5)
        XCTAssertGreaterThanOrEqual(ShelfTimelineLayout.rulerStep(duration:0.24,width:900,fps:30),1.0/30)
        XCTAssertEqual(ShelfTimelineLayout.tileCount(width:1200),10)
        XCTAssertEqual(ShelfTimelineLayout.tileCount(width:2400),20)
        XCTAssertEqual(ShelfTimelineLayout.tileCount(width:0),1)
    }
    func testThumbnailsStayInsideTrimmedSourceRange(){
        let c=clip("A",30).slice(600000,900000)
        let ticks=(0..<20).map{ShelfTimelineLayout.sampleTick(clip:c,index:$0,count:20)}
        XCTAssertTrue(ticks.allSatisfy{$0>=c.start && $0<c.end})
        XCTAssertEqual(ticks,ticks.sorted());XCTAssertGreaterThan(Set(ticks).count,1)
        let tiny=c.slice(c.start,c.start+1)
        XCTAssertEqual(ShelfTimelineLayout.sampleTick(clip:tiny,index:10,count:10),tiny.start)
    }
    func testMediaRangeSelection(){
        let ids=(0..<5).map{_ in UUID()}
        let first=ShelfMediaSelection.select(ids[1],ordered:ids,selected:[],anchor:nil,extend:false,toggle:false)
        XCTAssertEqual(first,[ids[1]])
        let range=ShelfMediaSelection.select(ids[3],ordered:ids,selected:first,anchor:ids[1],extend:true,toggle:false)
        XCTAssertEqual(range,Set(ids[1...3]))
        XCTAssertEqual(ShelfMediaSelection.select(ids[2],ordered:ids,selected:range,anchor:ids[1],extend:false,toggle:true),[ids[1],ids[3]])
    }
    func testSRTImport() throws {
        let text="1\r\n00:00:01,000 --> 00:00:02,000\r\nHello\r\n\r\n2\r\n00:00:03,000 --> 00:00:05,000\r\nWorld"
        let cues=try ShelfSRT.parse(text,duration:4)
        XCTAssertEqual(cues.count,2);XCTAssertEqual(cues[1].end,4);XCTAssertEqual(cues[0].text,"Hello")
        XCTAssertThrowsError(try ShelfSRT.parse("invalid",duration:10))
    }
    func testSplitAtTenSecondsAfterOtherClip(){
        var s=ShelfClipSequence();s.initialize(clip("A",3));XCTAssertTrue(s.append([clip("B",20)]));XCTAssertTrue(s.split(at:10));XCTAssertEqual(s.starts,[0,180000,600000]);XCTAssertEqual(s.duration,23)
    }
}
