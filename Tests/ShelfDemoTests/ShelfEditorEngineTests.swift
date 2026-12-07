import XCTest
@testable import ShelfDemo

final class ShelfEditorEngineTests: XCTestCase {
    private func r(_ a:Double,_ b:Double)->ShelfCorePolicy.VideoInterval{.init(start:a,end:b)}
    func testScreenshotRangesAreRippleDeleted() throws {
        let first=try XCTUnwrap(ShelfRippleTimeline(ranges:[r(0,6.36)]))
        let second=try XCTUnwrap(first.removingOutput(from:2.02,to:2.92))
        let third=try XCTUnwrap(second.removingOutput(from:4.81,to:5.46))
        XCTAssertEqual(third.ranges,[r(0,2.02),r(2.92,5.71)])
        XCTAssertEqual(third.duration,4.81)
        let cross=try XCTUnwrap(third.removingOutput(from:1.5,to:3.0))
        XCTAssertEqual(cross.ranges,[r(0,1.5),r(3.9,5.71)])
        XCTAssertEqual(cross.duration,3.31)
        XCTAssertTrue(try XCTUnwrap(cross.removingOutput(from:0,to:3.31)).clips.isEmpty)
    }
    func testExhaustiveSmallIntegerCuts() throws {
        for a in 0..<6 {for b in (a+1)...6 {
            let t=try XCTUnwrap(ShelfRippleTimeline(ranges:[r(0,Double(a)/60_000),r(Double(b)/60_000,8.0/60_000)].filter{$0.end>$0.start}))
            let ref=t.clips.flatMap{Array($0.start..<$0.end)}
            for i in 0..<ref.count {for j in (i+1)...ref.count {
                let out=try XCTUnwrap(t.removingOutput(from:Double(i)/60_000,to:Double(j)/60_000))
                XCTAssertEqual(out.clips.flatMap{Array($0.start..<$0.end)},Array(ref[..<i])+Array(ref[j...]))
            }}
        }}
    }
    func testGlyphMaskAndRegionMattePreserveBackgroundAndInternalPixels() throws {
        let w=80,h=30;var rgba=[UInt8](repeating:255,count:w*h*4)
        for y in 0..<h {for x in 0..<w {
            let ink=x>=12 && x<60 && y>=6 && y<24 && x%8<4
            for c in 0..<3{rgba[(y*w+x)*4+c]=UInt8(ink ? 230:30+y)}
        }}
        let mask=try XCTUnwrap(ShelfGlyphAnalysis.mask(rgba,width:w,height:h,foreground:.init(230,230,230),background:.init(45,45,45),repair:false))
        XCTAssertEqual(mask.bounds,.init(x:16,y:6,width:44,height:18));XCTAssertEqual(mask.coverage[0],0)
        let repair=try XCTUnwrap(ShelfGlyphAnalysis.mask(rgba,width:w,height:h,foreground:.init(230,230,230),background:.init(45,45,45),repair:true))
        XCTAssertEqual(repair.coverage[5*w+16],255);XCTAssertEqual(repair.coverage[0],0)
        let filled=try XCTUnwrap(ShelfGlyphAnalysis.repairedRGBA(rgba,width:w,height:h,mask:repair.coverage,fallback:.init(45,45,45)))
        for i in repair.coverage.indices {
            if repair.coverage[i]==0 {XCTAssertEqual(Array(filled[i*4..<i*4+4]),Array(rgba[i*4..<i*4+4]))}
            else {XCTAssertLessThanOrEqual(abs(Int(filled[i*4])-(30+i/w)),8)}
        }
        var button=[UInt8](repeating:255,count:32*24*4)
        for y in 0..<24 {for x in 0..<32 {for c in 0..<3 {button[(y*32+x)*4+c]=(x>=4 && x<28 && y>=3 && y<21) ? 120:25}}}
        for c in 0..<3{button[(12*32+16)*4+c]=25}
        let alpha=try XCTUnwrap(ShelfRegionMatte.alpha(button,width:32,height:24,background:.init(25,25,25)))
        XCTAssertEqual(alpha[0],0);XCTAssertEqual(alpha[12*32+16],255)
    }
    func testStreamingRMSPreservesAudibleChannel() {
        var audio=ShelfSilenceAnalysis(duration:3)
        audio.ingest((0..<3000).map{Float($0<1000 || $0>=2000 ? 0.2:0)},channels:1,sampleRate:1000,start:0)
        XCTAssertEqual(ShelfSilenceAnalysis.speechRanges(active:audio.activity(threshold:-40),step:0.05,duration:3,minimum:0.5,padding:0),[r(0,1),r(2,3)])
        var stereo=ShelfSilenceAnalysis(duration:1)
        stereo.ingest(Array(repeating:[Float(0),Float(0.1)],count:1000).flatMap{$0},channels:2,sampleRate:1000,start:0)
        XCTAssertTrue(stereo.activity(threshold:-40).allSatisfy{$0})
    }
    func testVectorPropertiesAndAspectRatio() throws {
        var l=ShelfEditorLayer();l.kind = .roundedRectangle;l.opacity=0.8;l.cornerRadius=0.3
        XCTAssertEqual(try JSONDecoder().decode(ShelfEditorLayer.self,from:JSONEncoder().encode(l)),l)
        l.opacity=1.1;XCTAssertFalse(l.valid)
        let rect=ShelfEditRect(x:0.2,y:0.2,width:0.2,height:0.1).resizedProportionally(dx:0.2,dy:0.01)
        XCTAssertTrue(rect.isValid);XCTAssertEqual(rect.width/rect.height,2,accuracy:0.00001)
    }
}
