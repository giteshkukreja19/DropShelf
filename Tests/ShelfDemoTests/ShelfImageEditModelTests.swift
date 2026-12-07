import XCTest
@testable import ShelfDemo

final class ShelfImageEditModelTests: XCTestCase {
    func testResizeKeepsOriginAndStaysInCanvas() {
        let r=ShelfEditRect(x:0.4,y:0.25,width:0.2,height:0.3)
        let next=r.resized(dx:1,dy:1)
        XCTAssertEqual(next.x,r.x,accuracy:0.00001); XCTAssertEqual(next.y,r.y,accuracy:0.00001)
        XCTAssertTrue(next.isValid); XCTAssertEqual(next.width,0.6,accuracy:0.00001)
    }

    func testOriginalTextIsPreservedUntilEditedAndAfterUndo() throws {
        var l=ShelfEditorLayer();l.text="ALWAYS";l.cover=l.rect;l.font="Futura";l.originalTextStyle=ShelfOriginalTextStyle(l)
        XCTAssertTrue(l.preservesOriginalTextPixels)
        let original=l
        l.text="NEVER";XCTAssertFalse(l.preservesOriginalTextPixels)
        l=original;l.rect=l.rect.moved(dx:0.1,dy:0.1);XCTAssertFalse(l.preservesOriginalTextPixels)
        l=original;l.bold.toggle();XCTAssertFalse(l.preservesOriginalTextPixels)
        l=original;XCTAssertTrue(l.preservesOriginalTextPixels)
        XCTAssertEqual(try JSONDecoder().decode(ShelfEditorLayer.self,from:JSONEncoder().encode(l)),l)
        l.originalTextStyle=nil;XCTAssertFalse(l.preservesOriginalTextPixels)
    }
    func testRasterLayerRoundTripAndSourceAnchoring() throws {
        var layer=ShelfEditorLayer();layer.kind = .image;layer.imageSource=layer.rect;layer.cover=layer.rect;layer.layerName="Object"
        let original=layer.imageSource
        layer.rect=layer.rect.moved(dx:0.1,dy:0.2)
        XCTAssertEqual(layer.imageSource,original);XCTAssertTrue(layer.valid)
        XCTAssertEqual(try JSONDecoder().decode(ShelfEditorLayer.self,from:JSONEncoder().encode(layer)),layer)
        layer.imageSource=nil;XCTAssertFalse(layer.valid)
    }
    func testCoverStaysInOriginalLocationWhenReplacementMoves() {
        var layer = ShelfEditorLayer()
        layer.cover = layer.rect
        let original = layer.cover
        layer.rect = layer.rect.moved(dx:0.9,dy:0.9)
        XCTAssertEqual(layer.cover,original)
        XCTAssertTrue(layer.rect.isValid)
        XCTAssertEqual(layer.rect.x,0.4,accuracy:0.00001)
    }
    func testGeometryRotationAndFlip() {
        let r=ShelfEditRect(x:0.1,y:0.2,width:0.3,height:0.4)
        let rotated=r.rotated(clockwise:true)
        XCTAssertEqual(rotated.x,0.4,accuracy:0.00001)
        XCTAssertEqual(rotated.y,0.1,accuracy:0.00001)
        let back=rotated.rotated(clockwise:false)
        XCTAssertEqual(back.x,r.x,accuracy:0.00001)
        XCTAssertEqual(back.y,r.y,accuracy:0.00001)
        XCTAssertEqual(r.flipped().x,0.6,accuracy:0.00001)
    }
    func testCropAndBounds() {
        let r=ShelfEditRect(x:0.2,y:0.2,width:0.3,height:0.4)
        let crop=ShelfEditRect(x:0.1,y:0.1,width:0.8,height:0.8)
        let mapped=r.cropped(to:crop)!
        XCTAssertEqual(mapped.x,0.125,accuracy:0.00001)
        XCTAssertEqual(mapped.width,0.375,accuracy:0.00001)
        XCTAssertNil(r.cropped(to:ShelfEditRect(x:0.8,y:0.8,width:0.1,height:0.1)))
        XCTAssertTrue(r.expanded(dx:1,dy:1).isValid)
    }
    func testProjectRoundTripAndRejectDuplicateIDs() throws {
        var l=ShelfEditorLayer();l.text="Edited screenshot";l.cover=l.rect;l.coverColor="#228844"
        let project=ShelfImageEditProject(sourceName:"sample.png",basePNG:Data([1,2,3]),layers:[l])
        XCTAssertTrue(project.valid)
        let encoder=PropertyListEncoder();encoder.outputFormat = .binary
        let decoded=try PropertyListDecoder().decode(ShelfImageEditProject.self,from:encoder.encode(project))
        XCTAssertEqual(decoded.layers,[l]);XCTAssertEqual(decoded.basePNG,project.basePNG)
        var bad=project;bad.layers.append(l);XCTAssertFalse(bad.valid)
        bad=project;bad.layers[0].fontSize = .infinity;XCTAssertFalse(bad.valid)
        bad=project;bad.version=2;XCTAssertFalse(bad.valid)
    }
    func testNewEffectsAndOptionalFieldsRoundTrip() throws {
        var l = ShelfEditorLayer(); l.kind = .pixelate; l.effectStrength = 0.8
        l.smartRepair = true; l.fitText = true
        let data = try JSONEncoder().encode(l)
        XCTAssertEqual(try JSONDecoder().decode(ShelfEditorLayer.self, from:data), l)
        l.effectStrength = 2; XCTAssertFalse(l.valid)
        l.effectStrength = .nan; XCTAssertFalse(l.valid)
    }
    func testLegacyLayerWithoutOptionalFields() throws {
        let l = ShelfEditorLayer()
        let data = try JSONEncoder().encode(l)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        for key in ["smartRepair","fitText","effectStrength"] { fields.removeValue(forKey:key) }
        let legacy = try JSONSerialization.data(withJSONObject:fields)
        XCTAssertEqual(try JSONDecoder().decode(ShelfEditorLayer.self,from:legacy),l)
    }
    func testEditorPreferencesDefaultsAndExplicitDisable() throws {
        let name = "ShelfImageEditorTest-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName:name) }
        XCTAssertEqual(ShelfImageEditorPreferences.enabled(defaults), ShelfReleasePolicy.imageEditor)
        XCTAssertTrue(ShelfImageEditorPreferences.repair(defaults))
        XCTAssertFalse(ShelfImageEditorPreferences.fit(defaults))
        defaults.set(false,forKey:ShelfImageEditorPreferences.enabledKey)
        defaults.set(false,forKey:ShelfImageEditorPreferences.repairKey)
        defaults.set(false,forKey:ShelfImageEditorPreferences.fitKey)
        XCTAssertFalse(ShelfImageEditorPreferences.enabled(defaults))
        XCTAssertFalse(ShelfImageEditorPreferences.repair(defaults))
        XCTAssertFalse(ShelfImageEditorPreferences.fit(defaults))
    }
    func testImageEditorSparkOptIn() throws {
        let name = "ShelfSparkTest-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(InstantActionCategory.image.actions.contains(.imageEditor), ShelfReleasePolicy.imageEditor)
        XCTAssertFalse(InstantActionSelection.selected(.image, defaults: defaults).contains(.imageEditor))
        InstantActionSelection.save([.airDrop, .messages, .mail, .imageEditor], category: .image, defaults: defaults)
        XCTAssertEqual(InstantActionSelection.selected(.image, defaults: defaults), ShelfReleasePolicy.imageEditor ? [.airDrop, .messages, .mail, .imageEditor] : [.airDrop, .messages, .mail])
    }
}

#if canImport(CoreGraphics)
import CoreGraphics
final class ShelfImageRendererRegressionTests: XCTestCase {
    func testSelectingRasterLayerKeepsOriginalAndRemovingTextDoesNotPaintWholeBox() throws {
        let ctx=try XCTUnwrap(CGContext(data:nil,width:160,height:80,bitsPerComponent:8,bytesPerRow:0,space:(CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(red:0.15,green:0.16,blue:0.17,alpha:1));ctx.fill(CGRect(x:0,y:0,width:160,height:80))
        ctx.setFillColor(CGColor(gray:1,alpha:1));ctx.fill(CGRect(x:50,y:34,width:20,height:12))
        let source=try XCTUnwrap(ctx.makeImage())
        let region=ShelfEditRect(x:0.25,y:0.35,width:0.3,height:0.3)
        var l=ShelfEditorLayer();l.kind = .image;l.rect=region;l.imageSource=region;l.cover=region
        XCTAssertTrue(try XCTUnwrap(ShelfEditRenderer.composite(source,layers:[l])) === source)
        var text=ShelfEditorLayer();text.rect=ShelfEditRect(x:0.3125,y:0.425,width:0.125,height:0.15);text.cover=region;text.color="#FFFFFF";text.coverColor="#26292B";text.smartRepair=true;text.originalTextStyle=ShelfOriginalTextStyle(text);text.visible=false
        let edited=try XCTUnwrap(ShelfEditRenderer.composite(source,layers:[text]))
        XCTAssertEqual(edited.width,160);XCTAssertEqual(edited.height,80)
        let unchanged=CGRect(x:10,y:10,width:2,height:2)
        XCTAssertEqual(ShelfEditRenderer.sample(edited,unchanged),ShelfEditRenderer.sample(source,unchanged))
        let center=try XCTUnwrap(ShelfEditRenderer.sample(edited,CGRect(x:57,y:38,width:4,height:4)))
        XCTAssertLessThan(center[0],100)
    }

    func testOriginalPixelsAndFullSizeArePreserved() throws {
        let ctx=try XCTUnwrap(CGContext(data:nil,width:320,height:200,bitsPerComponent:8,bytesPerRow:0,space:(CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray:0.3,alpha:1));ctx.fill(CGRect(x:0,y:0,width:320,height:200))
        let source=try XCTUnwrap(ctx.makeImage())
        var text=ShelfEditorLayer();text.text="Original";text.cover=text.rect;text.originalTextStyle=ShelfOriginalTextStyle(text)
        let selected=try XCTUnwrap(ShelfEditRenderer.composite(source,layers:[text]))
        XCTAssertTrue(selected === source)
        var region=ShelfEditorLayer();region.kind = .image;region.imageSource=region.rect;region.cover=region.rect
        let edited=try XCTUnwrap(ShelfEditRenderer.composite(source,layers:[region,text]))
        XCTAssertEqual(edited.width,source.width);XCTAssertEqual(edited.height,source.height)
    }
}
#endif
