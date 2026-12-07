import XCTest
@testable import ShelfDemo

final class ShelfRebuiltEditorTests:XCTestCase {
    func testRecordedShortVideoCutDoesNotLeaveZeroLengthDisplayFragment() throws {
        var session=ShelfVideoEditSession(duration:0.97,frameRate:30)
        session.select(0.004,0.277)
        XCTAssertEqual(session.selection?.start,0)
        XCTAssertTrue(session.removeSelection())
        XCTAssertEqual(session.timeline.clips.count,1)
        XCTAssertEqual(session.duration,0.97-8.0/30,accuracy:0.00002)
        XCTAssertTrue(session.undo());XCTAssertEqual(session.duration,0.97,accuracy:0.00001)
        session.select(0,0.97);XCTAssertFalse(session.removeSelection());XCTAssertEqual(session.timeline.clips.count,1)
    }
    func testRepeatedEditedCoordinateCutsAndSilenceNeverRestoreSourceCuts() throws {
        var session=ShelfVideoEditSession(duration:6.36,frameRate:25)
        session.select(2.02,2.92);XCTAssertTrue(session.removeSelection())
        let first=session.duration;session.select(4.81,first);XCTAssertTrue(session.removeSelection())
        XCTAssertEqual(session.timeline.clips.count,2)
        XCTAssertEqual(session.duration,4.8,accuracy:0.00002)
        XCTAssertTrue(session.reorder(0,offset:1))
        let old=session.timeline.ranges
        XCTAssertTrue(session.retainAudible([.init(start:0.5,end:5.5)]))
        for range in session.timeline.ranges {XCTAssertTrue(old.contains{$0.start<=range.start && $0.end>=range.end})}
        XCTAssertFalse(session.retainAudible([]))
        XCTAssertTrue(session.undo());XCTAssertEqual(session.timeline.ranges,old)
    }
    func testSplitRedoAndProtectFinalFootage() {
        var session=ShelfVideoEditSession(duration:10,frameRate:30)
        XCTAssertTrue(session.split(at:4));XCTAssertEqual(session.timeline.clips.count,2)
        XCTAssertTrue(session.removeClip(0));XCTAssertEqual(session.duration,6,accuracy:0.00001)
        XCTAssertFalse(session.removeClip(0));XCTAssertTrue(session.undo());XCTAssertEqual(session.duration,10)
        XCTAssertTrue(session.redo());XCTAssertEqual(session.duration,6)
    }
    func testResizeFromUpperLeftKeepsOppositeCorner() {
        let r=ShelfEditRect(x:0.2,y:0.2,width:0.4,height:0.4)
        let n=r.resizedHandle(x:0,y:0,dx:0.1,dy:0.1)
        XCTAssertTrue(n.isValid);XCTAssertEqual(n.x+n.width,0.6,accuracy:0.00001);XCTAssertEqual(n.y+n.height,0.6,accuracy:0.00001)
    }
    func testWideCroppedButtonsAndFlatTrace() throws {
        let w=400,h=126;var rgba=[UInt8](repeating:255,count:w*h*4)
        for y in 0..<h {for x in 0..<w {
            let upper=(x>=24 && x<368 && y<49),lower=(x>=24 && x<368 && y>=55 && y<112)
            let text=upper && x>90 && x<200 && y>12 && y<36 && x%7<3
            let rgb:[UInt8]=text ? [245,245,245] : upper ? [1,122,255] : lower ? [43,68,76] : [30,59,67]
            for c in 0..<3 {rgba[(y*w+x)*4+c]=rgb[c]}
        }}
        let regions=ShelfFlatRegionDetector.detect(rgba,width:w,height:h)
        XCTAssertTrue(regions.contains{$0.rect.y==0 && $0.rect.width>0.8 && $0.rect.height>0.3})
        XCTAssertTrue(regions.contains{$0.rect.y>0.4 && $0.rect.width>0.8 && $0.rect.height>0.3})
        var crop=[UInt8]();for y in 0..<49{crop += rgba[(y*w+24)*4..<(y*w+368)*4]}
        let trace=try XCTUnwrap(ShelfFlatShapeTrace.analyze(crop,width:344,height:49,silhouette:nil))
        XCTAssertEqual(trace.fill,[1,122,255]);XCTAssertGreaterThan(trace.contentCount,500)
        XCTAssertEqual(trace.content[3],0)
    }
    func testTracedContentModelRoundTrips() throws {
        var layer=ShelfEditorLayer();layer.kind = .image;layer.imageSource=layer.rect;layer.useCutoutPixels=true;layer.cutoutPNG=Data([1,2,3]);layer.opacity=0.7
        XCTAssertTrue(layer.valid);XCTAssertEqual(try JSONDecoder().decode(ShelfEditorLayer.self,from:JSONEncoder().encode(layer)),layer)
    }
}

#if canImport(AppKit)
import AppKit
import CoreText
import CoreImage
final class ShelfNativeTextAndTraceTests:XCTestCase {
    func testAppendedTextPreservesOriginalPrefixAndNativeSize() throws {
        let w=480,h=160
        let ctx=try XCTUnwrap(CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(ShelfEditRenderer.color("#007AFF"));ctx.fill(CGRect(x:0,y:0,width:w,height:h))
        var layer=ShelfEditorLayer();layer.text="Permissions";layer.font="System";layer.bold=true;layer.fontSize=32.0/160;layer.color="#FFFFFF";layer.coverColor="#007AFF";layer.fitText=false;layer.smartRepair=true
        let run=ShelfNativeTextLayout.run(layer.text,layer:layer,pointSize:32)
        let x:CGFloat=48,baseline:CGFloat=70
        ctx.textMatrix = .identity;ctx.textPosition=CGPoint(x:x,y:baseline);CTLineDraw(run.line,ctx)
        let original=try XCTUnwrap(ctx.makeImage())
        layer.rect = ShelfEditRect(x:Double(x+run.ink.minX)/Double(w),y:Double(CGFloat(h)-baseline-run.ink.maxY)/Double(h),width:Double(run.ink.width)/Double(w),height:Double(run.ink.height)/Double(h))
        layer.cover=layer.rect.expanded(dx:2.0/Double(w),dy:2.0/Double(h));layer.originalTextStyle=ShelfOriginalTextStyle(layer)
        XCTAssertTrue(try XCTUnwrap(ShelfEditRenderer.composite(original,layers:[layer])) === original)
        var replacement=layer;replacement.text += "s"
        replacement=ShelfNativeTextLayout.expanded(replacement,previous:layer,width:CGFloat(w),height:CGFloat(h))
        XCTAssertGreaterThan(replacement.rect.width,layer.rect.width)
        XCTAssertEqual(replacement.fontSize,layer.fontSize)
        XCTAssertNotNil(ShelfNativeTextLayout.renderableAppend(replacement,width:CGFloat(w),height:CGFloat(h)))
        let output=try XCTUnwrap(ShelfEditRenderer.composite(original,layers:[replacement]))
        XCTAssertEqual(output.width,w);XCTAssertEqual(output.height,h)
        // Compare the original prefix interior, excluding the suffix join's AA pixel.
        let box=CGRect(x:layer.rect.x*Double(w)+1,y:layer.rect.y*Double(h)+1,width:layer.rect.width*Double(w)-3,height:layer.rect.height*Double(h)-2).integral
        XCTAssertEqual(ShelfEditRenderer.sample(output,box,width:Int(box.width),height:Int(box.height)),ShelfEditRenderer.sample(original,box,width:Int(box.width),height:Int(box.height)))
    }
    func testNativeShapeTraceProducesIndependentLayers() throws {
        let ctx=try XCTUnwrap(CGContext(data:nil,width:320,height:120,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(ShelfEditRenderer.color("#1E3B43"));ctx.fill(CGRect(x:0,y:0,width:320,height:120))
        ctx.setFillColor(ShelfEditRenderer.color("#007AFF"));ctx.fill(CGRect(x:20,y:30,width:280,height:60))
        ctx.setFillColor(ShelfEditRenderer.color("#FFFFFF"));ctx.fill(CGRect(x:90,y:52,width:80,height:12))
        let original=try XCTUnwrap(ctx.makeImage());var region=ShelfEditorLayer();region.kind = .image;region.rect = ShelfEditRect(x:20.0/320,y:30.0/120,width:280.0/320,height:60.0/120);region.imageSource=region.rect;region.cover=region.rect;region.coverColor="#1E3B43"
        let layers=try ShelfEditRenderer.traceControl(CIImage(cgImage:original),region:region)
        XCTAssertEqual(layers.count,2);XCTAssertEqual(layers[0].kind,.roundedRectangle);XCTAssertEqual(layers[1].kind,.image);XCTAssertEqual(layers[1].useCutoutPixels,true)
        XCTAssertTrue(layers.allSatisfy(\.valid));let output=try XCTUnwrap(ShelfEditRenderer.composite(original,layers:layers));XCTAssertEqual(output.width,320);XCTAssertEqual(output.height,120)
    }
}
#endif

final class ShelfBasicInteractionRegressionTests:XCTestCase {
    func testGroupTranslationPreservesSpacingAtEdge() throws {
        let a=UUID(),b=UUID()
        let start=[a:ShelfEditRect(x:0.1,y:0.1,width:0.2,height:0.2),b:ShelfEditRect(x:0.65,y:0.5,width:0.2,height:0.2)]
        let moved=ShelfEditRect.translatedGroup(start,dx:0.7,dy:0.7)
        let first=try XCTUnwrap(moved[a]),second=try XCTUnwrap(moved[b])
        XCTAssertEqual(second.x+second.width,1,accuracy:0.000001)
        XCTAssertEqual(second.y+second.height,1,accuracy:0.000001)
        XCTAssertEqual(second.x-first.x,0.55,accuracy:0.000001)
        XCTAssertEqual(second.y-first.y,0.4,accuracy:0.000001)
        XCTAssertEqual(ShelfEditRect.translatedGroup(start,dx:.nan,dy:0),start)
    }
}

#if canImport(AppKit)
extension ShelfNativeTextAndTraceTests {
    func testLockedPostScriptFaceDoesNotChangeWhenRead() {
        let font=CTFontCreateWithName("HelveticaNeue" as CFString,24,nil)
        let face=CTFontCopyPostScriptName(font) as String
        let exact="PS:"+face
        let a=ShelfEditRenderer.nativeFont(exact,bold:false,size:24)
        let b=ShelfEditRenderer.nativeFont(exact,bold:true,size:24)
        XCTAssertEqual(CTFontCopyPostScriptName(a) as String,face)
        XCTAssertEqual(CTFontCopyPostScriptName(b) as String,face)
    }
    func testFittingUsesOriginalInkCalibration() throws {
        var layer=ShelfEditorLayer();layer.text="TEXT";layer.font="System";layer.bold=true;layer.fontSize=0.2
        layer.rect=ShelfEditRect(x:0.2,y:0.3,width:0.25,height:0.08)
        layer.originalTextStyle=ShelfOriginalTextStyle(layer)
        layer.text="TEST"
        let run=ShelfNativeTextLayout.run(layer.text,layer:layer,pointSize:40)
        let reference=ShelfNativeTextLayout.run("TEXT",layer:layer,pointSize:40)
        let metrics=try XCTUnwrap(ShelfNativeTextLayout.requiredInk(layer,width:400,height:200))
        let expected=ceil(run.ink.width*16/reference.ink.height)
        XCTAssertEqual(metrics.width,expected,accuracy:0.000001)
        XCTAssertEqual(layer.fontSize,0.2)
    }
    func testMovedIsolatedLineClearsOldAntialiasedPixels() throws {
        let space=CGColorSpace(name:CGColorSpace.sRGB)!
        let base=try XCTUnwrap(CGContext(data:nil,width:100,height:80,bitsPerComponent:8,bytesPerRow:0,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        base.setFillColor(ShelfEditRenderer.color("#FFFFFF"));base.fill(CGRect(x:0,y:0,width:100,height:80))
        // Source region 20x20, at x=10, top=10. The line includes a partially transparent edge.
        let cut=try XCTUnwrap(CGContext(data:nil,width:20,height:20,bitsPerComponent:8,bytesPerRow:0,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        cut.setFillColor(CGColor(red:0.1,green:0.2,blue:0.8,alpha:0.25));cut.fill(CGRect(x:4,y:8,width:12,height:4))
        cut.setFillColor(CGColor(red:0.1,green:0.2,blue:0.8,alpha:1));cut.fill(CGRect(x:4,y:9,width:12,height:2))
        let bitmap=try XCTUnwrap(cut.makeImage())
        base.draw(bitmap,in:CGRect(x:10,y:50,width:20,height:20))
        let original=try XCTUnwrap(base.makeImage())
        var layer=ShelfEditorLayer();layer.kind = .image;layer.rect=ShelfEditRect(x:0.1,y:0.125,width:0.2,height:0.25)
        layer.imageSource=layer.rect;layer.cover=layer.rect;layer.coverColor="#FFFFFF";layer.color="Original";layer.layerName="Border · Line";layer.useCutoutPixels=true;layer.cutoutPNG=try XCTUnwrap(ShelfEditRenderer.png(bitmap));layer.opacity=1
        XCTAssertTrue(try XCTUnwrap(ShelfEditRenderer.composite(original,layers:[layer])) === original)
        layer.rect=layer.rect.moved(dx:0.5,dy:0)
        let output=try XCTUnwrap(ShelfEditRenderer.composite(original,layers:[layer]))
        let sourceArea=try XCTUnwrap(ShelfEditRenderer.sample(output,CGRect(x:10,y:10,width:20,height:20),width:20,height:20))
        XCTAssertTrue(sourceArea.allSatisfy{$0>=254},"No partially erased line should remain in the original area")
        let target=try XCTUnwrap(ShelfEditRenderer.sample(output,CGRect(x:60,y:10,width:20,height:20),width:20,height:20))
        XCTAssertTrue(target.contains{$0<200})
    }
}
#endif

#if canImport(AppKit)
extension ShelfNativeTextAndTraceTests {
    func testRetainedFlowConsumesAllTextAndDrawsWithinMeasuredHeight() throws {
        var layer=ShelfEditorLayer();layer.text="Longer text with Unicode café 日本語 and emoji 🙂\nSecond line\n";layer.font="System";layer.bold=false;layer.fontSize=0.06;layer.color="Black";layer.flowAlignment="leading"
        let width:CGFloat=180,height:CGFloat=400
        let plan=try XCTUnwrap(ShelfNativeTextLayout.flow(layer,width:400,height:400,boxWidth:width))
        XCTAssertEqual(plan.consumedUTF16,layer.text.utf16.count)
        XCTAssertGreaterThan(plan.lines.count,2)
        let ctx=try XCTUnwrap(CGContext(data:nil,width:Int(width),height:Int(height),bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        XCTAssertTrue(ShelfNativeTextLayout.drawFlow(layer,in:CGRect(x:0,y:0,width:width,height:ceil(plan.height)),width:400,height:400,context:ctx))
        XCTAssertFalse(ShelfNativeTextLayout.drawFlow(layer,in:CGRect(x:0,y:0,width:width,height:plan.height-1),width:400,height:400,context:ctx))
    }
    func testLongerTextCanFlowWithoutChangingFontOrOtherLayers() throws {
        let ctx=try XCTUnwrap(CGContext(data:nil,width:400,height:400,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        let image=try XCTUnwrap(ctx.makeImage())
        var layer=ShelfEditorLayer();layer.rect=ShelfEditRect(x:0.15,y:0.2,width:0.25,height:0.09);layer.text="Short";layer.fontSize=0.06;layer.originalTextStyle=ShelfOriginalTextStyle(layer)
        let old=layer;layer.text="A longer sentence\nAnother line"
        var neighbor=old;neighbor.id=UUID();neighbor.rect.y=0.32
        let result=try XCTUnwrap(ShelfEditRenderer.flowedText(layer,base:image,containers:[old,neighbor]))
        XCTAssertEqual(result.font,old.font);XCTAssertEqual(result.fontSize,old.fontSize);XCTAssertEqual(result.bold,old.bold)
        XCTAssertGreaterThan(result.rect.height,old.rect.height);XCTAssertTrue(result.valid)
        XCTAssertEqual(try JSONDecoder().decode(ShelfEditorLayer.self,from:JSONEncoder().encode(result)),result)
    }
}
#endif

extension ShelfBasicInteractionRegressionTests {
    func testRetainedTextAnchorsAndBounds() throws {
        let rect=ShelfEditRect(x:0.35,y:0.25,width:0.3,height:0.1)
        let centered=try XCTUnwrap(ShelfRetainedTextGeometry.box(rect,width:0.5,height:0.2,alignment:"center"))
        XCTAssertEqual(centered.x+centered.width/2,0.5,accuracy:0.000001)
        let right=try XCTUnwrap(ShelfRetainedTextGeometry.box(rect,width:0.5,height:0.2,alignment:"trailing"))
        XCTAssertEqual(right.x+right.width,0.65,accuracy:0.000001)
        XCTAssertNil(ShelfRetainedTextGeometry.box(rect,width:0.4,height:0.9,alignment:"leading"))
        XCTAssertEqual(ShelfRetainedTextGeometry.widths(rect,alignment:"center",left:0.1,right:0.9,preferred:0.5).first,0.5)
    }
}

#if canImport(AppKit)
extension ShelfNativeTextAndTraceTests {
    func testSharedDraftResolverPreservesFontAndAllowsClear() throws {
        let ctx = try XCTUnwrap(CGContext(data:nil,width:400,height:400,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(ctx.makeImage())
        var layer = ShelfEditorLayer()
        layer.text = "Original"
        layer.fontSize = 0.045
        layer.rect = ShelfEditRect(x:0.15,y:0.15,width:0.32,height:0.09)
        layer.originalTextStyle = ShelfOriginalTextStyle(layer)
        XCTAssertEqual(ShelfEditRenderer.resolvedTextEdit(layer,text:layer.text,base:image,containers:[layer]),layer)
        let cleared = try XCTUnwrap(ShelfEditRenderer.resolvedTextEdit(layer,text:"",base:image,containers:[layer]))
        XCTAssertEqual(cleared.text, "")
        XCTAssertEqual(cleared.rect, layer.rect)
        let wrapped = try XCTUnwrap(ShelfEditRenderer.resolvedTextEdit(layer,text:"A longer text line\nSecond line",base:image,containers:[layer]))
        XCTAssertNotNil(wrapped.flowAlignment)
        XCTAssertEqual(wrapped.font,layer.font)
        XCTAssertEqual(wrapped.fontSize,layer.fontSize)
        XCTAssertGreaterThan(wrapped.rect.height,layer.rect.height)
    }
}
#endif


#if canImport(AppKit)
extension ShelfNativeTextAndTraceTests {
    func testCompleteGraphicDetectionAndMoveDoesNotLeaveDetachedAccent() throws {
        let w=160,h=140
        var pixels=[UInt8](repeating:255,count:w*h*4)
        func set(_ x:Int,_ y:Int,_ rgb:[UInt8]) {
            for c in 0..<3 {pixels[(y*w+x)*4+c]=rgb[c]}
        }
        for y in 0..<30 {for x in 0..<(30-y){set(x,y,[155,0,25])}}
        for y in 8..<26 {let x=34-y;set(x,y,[155,0,25]);set(x+1,y,[248,244,245])}
        // An independent distant element must remain unchanged.
        for y in 10..<18 {for x in 110..<130 {set(x,y,[30,80,220])}}
        let provider=try XCTUnwrap(CGDataProvider(data:Data(pixels) as CFData))
        let original=try XCTUnwrap(CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:w*4,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent))
        let layers=ShelfEditRenderer.flatDesignGraphics(original,excluding:[])
        var corner=try XCTUnwrap(layers.first{ShelfEditRenderer.isCornerGraphic($0) && $0.rect.x<0.1 && $0.rect.y<0.1})
        let patch=try XCTUnwrap(ShelfEditRenderer.graphicSourcePatch(original,layer:corner))
        XCTAssertGreaterThan(patch.coverage.filter{$0>0}.count,465+30)
        XCTAssertEqual(patch.coverage[8*patch.width+27],255)
        corner.rect=corner.rect.moved(dx:0.4,dy:0.5)
        let moved=try XCTUnwrap(ShelfEditRenderer.composite(original,layers:[corner]))
        let source=try XCTUnwrap(ShelfEditRenderer.sample(moved,patch.rect,width:patch.width,height:patch.height))
        XCTAssertTrue(source.allSatisfy{$0>=254},"The original graphic and detached fringe must be erased together")
        let distant=CGRect(x:110,y:10,width:20,height:8)
        XCTAssertEqual(ShelfEditRenderer.sample(moved,distant,width:20,height:8),ShelfEditRenderer.sample(original,distant,width:20,height:8))
        let target=ShelfEditRenderer.pixelBox(moved,corner.rect)
        let movedPixels=try XCTUnwrap(ShelfEditRenderer.sample(moved,target,width:Int(target.width),height:Int(target.height)))
        XCTAssertTrue(movedPixels.contains{$0<100})
        XCTAssertTrue(try XCTUnwrap(ShelfEditRenderer.composite(original,layers:[])) === original)
    }
}
#endif

#if canImport(AppKit)
extension ShelfNativeTextAndTraceTests {
    func testCompositorColorRangeFallbackRetainsDetachedInk() throws {
        let w=50,h=50
        var pixels=[UInt8](repeating:255,count:w*h*4)
        func set(_ x:Int,_ y:Int,_ rgb:[UInt8]) {for c in 0..<3 {pixels[(y*w+x)*4+c]=rgb[c]}}
        for y in 0..<30 {for x in 0..<(30-y) {set(x,y,[155,0,25])}}
        for y in 4..<26 {set(36-y,y,[155,0,25]);set(37-y,y,[250,242,244])}
        set(44,44,[30,80,220])
        let mask=try XCTUnwrap(ShelfSceneRegions.segmentMask(pixels,width:w,height:h,foreground:[155,0,25],background:[255,255,255]))
        for y in 4..<26 {XCTAssertEqual(mask[y*w+36-y],255);XCTAssertEqual(mask[y*w+37-y],255)}
        XCTAssertEqual(mask[44*w+44],0)
        XCTAssertNil(ShelfSceneRegions.segmentMask(pixels,width:w,height:h,foreground:[155,0,25],background:[255,255,255],openLeft:false))
        let rgba=ShelfSceneRegions.segmentRGBA(pixels,mask:mask,foreground:[155,0,25],background:[255,255,255])
        for i in mask.indices {
            XCTAssertEqual(rgba[i*4+3]>0,mask[i]>0)
            if mask[i]>0 {for c in 0..<3 {
                XCTAssertLessThanOrEqual(abs(Int(rgba[i*4+c])+255-Int(rgba[i*4+3])-Int(pixels[i*4+c])),1)
            }}
        }
    }
}
#endif

#if canImport(AppKit)
extension ShelfNativeTextAndTraceTests {
    func testSparseDiagonalBorderDetectedAndMoved() throws {
        let w=240,h=200
        var pixels=[UInt8](repeating:255,count:w*h*4)
        for i in 0..<85 {
            let x=20+i,y=12+i,j=(y*w+x)*4
            pixels[j]=155;pixels[j+1]=0;pixels[j+2]=25
        }
        let provider=try XCTUnwrap(CGDataProvider(data:Data(pixels) as CFData))
        let image=try XCTUnwrap(CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:w*4,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent))
        let layers=ShelfEditRenderer.flatDesignGraphics(image,excluding:[])
        var line=try XCTUnwrap(layers.first{ $0.layerName=="Border · Line" })
        let patch=try XCTUnwrap(ShelfEditRenderer.graphicSourcePatch(image,layer:line))
        XCTAssertEqual(patch.coverage.filter{$0>0}.count,85)
        line.rect=line.rect.moved(dx:0.5,dy:0.45)
        let result=try XCTUnwrap(ShelfEditRenderer.composite(image,layers:[line]))
        let source=try XCTUnwrap(ShelfEditRenderer.sample(result,patch.rect,width:patch.width,height:patch.height))
        XCTAssertTrue(source.allSatisfy{$0>=254})
    }
}
#endif
