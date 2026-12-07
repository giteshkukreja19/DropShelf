import Foundation
import XCTest
#if os(macOS)
import AppKit
#endif
#if canImport(AVFoundation)
import AVFoundation
#endif
@testable import ShelfDemo

final class ShelfCorePolicyTests: XCTestCase {
    func testCloudFolderNamesAndContainment() throws {
        XCTAssertTrue(ShelfCorePolicy.safeCloudFolderComponent("Project files"))
        for name in ["", ".", "..", "../escape", "a/b", "a\\b", "a:b", "a\nb"] {
            XCTAssertFalse(ShelfCorePolicy.safeCloudFolderComponent(name))
        }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = temp.appendingPathComponent("Cloud", isDirectory: true)
        let outside = temp.appendingPathComponent("CloudOther", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        XCTAssertTrue(ShelfCorePolicy.cloudPath(root.appendingPathComponent("file.txt"), isInside: root))
        XCTAssertFalse(ShelfCorePolicy.cloudPath(outside, isInside: root))
        let link = root.appendingPathComponent("outside")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertFalse(ShelfCorePolicy.cloudPath(link, isInside: root))
    }
    func testCloudDestinationUsesBookmarkBeforeSavedPath() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = temp.appendingPathComponent("Cloud", isDirectory: true)
        let saved = root.appendingPathComponent("Saved", isDirectory: true)
        let moved = root.appendingPathComponent("Moved", isDirectory: true)
        let outside = temp.appendingPathComponent("Outside", isDirectory: true)
        for directory in [saved, moved, outside] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: temp) }
        let exists: (URL) -> Bool = { url in
            var dir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && dir.boolValue
        }
        XCTAssertEqual(ShelfCorePolicy.cloudDestination(resolved: moved, saved: saved, root: root, isDirectory: exists), moved)
        XCTAssertEqual(ShelfCorePolicy.cloudDestination(resolved: nil, saved: saved, root: root, isDirectory: exists), saved)
        XCTAssertNil(ShelfCorePolicy.cloudDestination(resolved: outside, saved: saved, root: root, isDirectory: exists))
        try FileManager.default.removeItem(at: moved)
        XCTAssertNil(ShelfCorePolicy.cloudDestination(resolved: moved, saved: saved, root: root, isDirectory: exists))
        XCTAssertNil(ShelfCorePolicy.cloudDestination(resolved: nil, saved: outside, root: root, isDirectory: exists))
    }
    func testByteWeightedBatchProgressAndInvalidSizes() {
        let weights = ShelfCorePolicy.BatchProgress(sizes: [100, 900])
        XCTAssertEqual(weights.fraction(index: 0, within: 1), 0.1, accuracy: 0.00001)
        XCTAssertEqual(weights.fraction(index: 1, within: 0.5), 0.55, accuracy: 0.00001)
        XCTAssertEqual(weights.fraction(index: 1, within: 1), 1)
        XCTAssertEqual(weights.fraction(index: 1, within: .nan), 0.1, accuracy: 0.00001)
        let unknown = ShelfCorePolicy.BatchProgress(sizes: [nil, 0, -5])
        XCTAssertEqual(unknown.fraction(index: 2, within: 1), 1)
        XCTAssertEqual(ShelfCorePolicy.BatchProgress(sizes: []).fraction(index: 0, within: 0), 0)
    }
    func testResourceBudgetAndOptionalPolling() {
        let gib: UInt64 = 1024 * 1024 * 1024
        for cores in [1, 2, 4, 8, 16, 64] {
            XCTAssertTrue((1...2).contains(ShelfCorePolicy.previewConcurrency(activeCores: cores, constrained: false)))
            XCTAssertEqual(ShelfCorePolicy.previewConcurrency(activeCores: cores, constrained: true), 1)
        }
        for memory in [4, 8, 16, 32, 128] {
            for timeline in [false, true] {
                let normal = ShelfCorePolicy.previewCacheMiB(physicalBytes: UInt64(memory) * gib, constrained: false, timeline: timeline)
                let low = ShelfCorePolicy.previewCacheMiB(physicalBytes: UInt64(memory) * gib, constrained: true, timeline: timeline)
                XCTAssertTrue((12...40).contains(normal)); XCTAssertTrue((8...20).contains(low)); XCTAssertLessThanOrEqual(low, normal)
            }
        }
        XCTAssertEqual(ShelfCorePolicy.downloadRefreshInterval(hasPartialFiles: true, constrained: true), 2)
        XCTAssertEqual(ShelfCorePolicy.downloadRefreshInterval(hasPartialFiles: false, constrained: false), 10)
        XCTAssertEqual(ShelfCorePolicy.downloadRefreshInterval(hasPartialFiles: false, constrained: true), 20)
    }
    #if os(macOS)
    @MainActor func testPersistenceKeyIgnoresDecodedPreviewButKeepsMetadata() {
        let item = ShelfItem(type: .file, fileURL: URL(fileURLWithPath: "/tmp/example.pdf"))
        let shelf = Shelf(items: [item])
        var preview = shelf
        preview.items[0] = item.replacingThumbnail(NSImage(size: NSSize(width: 32, height: 32)), isIcon: false)
        XCTAssertEqual(ShelfManager.PersistedShelfKey(shelf), ShelfManager.PersistedShelfKey(preview))
        preview.items[0] = item.replacingFileBytes(512)
        XCTAssertEqual(ShelfManager.PersistedShelfKey(shelf), ShelfManager.PersistedShelfKey(preview))
        preview.name = "Renamed"
        XCTAssertNotEqual(ShelfManager.PersistedShelfKey(shelf), ShelfManager.PersistedShelfKey(preview))
        preview = shelf
        preview.items[0] = item.refreshingRetention(at: item.createdAt.addingTimeInterval(10))
        XCTAssertNotEqual(ShelfManager.PersistedShelfKey(shelf), ShelfManager.PersistedShelfKey(preview))
    }
    #endif
    func testSparkPollingAdaptsWithoutSlowingHover() {
        XCTAssertEqual(ShelfCorePolicy.sparkPollInterval(visible: false, near: true, barVisible: true), 0.5)
        XCTAssertEqual(ShelfCorePolicy.sparkPollInterval(visible: true, near: false, barVisible: false), 0.20)
        XCTAssertEqual(ShelfCorePolicy.sparkPollInterval(visible: true, near: true, barVisible: false), 0.08)
        XCTAssertEqual(ShelfCorePolicy.sparkPollInterval(visible: true, near: false, barVisible: true), 0.08)
    }
    func testAdaptiveBackgroundConcurrency() {
        XCTAssertEqual(ShelfCorePolicy.backgroundConcurrency(activeCores: 2, constrained: false), 1)
        XCTAssertEqual(ShelfCorePolicy.backgroundConcurrency(activeCores: 8, constrained: false), 2)
        XCTAssertEqual(ShelfCorePolicy.backgroundConcurrency(activeCores: 24, constrained: false), 3)
        XCTAssertEqual(ShelfCorePolicy.backgroundConcurrency(activeCores: 24, constrained: true), 1)
        XCTAssertEqual(ShelfCorePolicy.backgroundInterval(normal: 60, constrained: true), 120)
        XCTAssertEqual(ShelfCorePolicy.backgroundInterval(normal: 60, constrained: false), 60)
    }

    func testSilenceRespectsCutsAndExportOrder() {
        let kept:[ShelfCorePolicy.VideoInterval]=[.init(start:5,end:9),.init(start:0,end:3)]
        let speech:[ShelfCorePolicy.VideoInterval]=[.init(start:1,end:7),.init(start:8,end:10)]
        XCTAssertEqual(ShelfCorePolicy.intersectRanges(kept,with:speech),[.init(start:5,end:7),.init(start:8,end:9),.init(start:1,end:3)])
        XCTAssertTrue(ShelfCorePolicy.intersectRanges(kept,with:[]).isEmpty)
    }

    func testCutMiddleAndAllVideoRanges() {
        XCTAssertEqual(ShelfCorePolicy.subtractRange(start:0,end:6.36,cutStart:2,cutEnd:4),[.init(start:0,end:2),.init(start:4,end:6.36)])
        XCTAssertTrue(ShelfCorePolicy.subtractRange(start:0,end:6.36,cutStart:0,cutEnd:6.36).isEmpty)
        XCTAssertTrue(ShelfCorePolicy.rangesOverlap(0,6.36,0,2.61))
        XCTAssertFalse(ShelfCorePolicy.rangesOverlap(0,2,2,4))
    }
    func testReferenceTransferKeepsDuplicatesAtSource() {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID(), e = UUID()
        let moved = ShelfCorePolicy.uniqueTransfers(candidates: [(a,"file:a"),(b,"file:b"),(c,"file:a"),(d,"file:existing"),(e,"file:b")], existing: [(UUID(),"file:existing")])
        XCTAssertEqual(moved, Set([a,b]))
    }
    func testMatchingUsesOriginalTextAndName() {
        XCTAssertTrue(ShelfCorePolicy.matches(query: "  PDF ", name: "resume.pdf", text: nil))
        XCTAssertTrue(ShelfCorePolicy.matches(query: "hallo", name: "snippet", text: "Hallo Welt"))
        XCTAssertFalse(ShelfCorePolicy.matches(query: "unrelated", name: "resume.pdf", text: nil))
        XCTAssertTrue(ShelfCorePolicy.matches(query: " ", name: "resume.pdf", text: nil))
    }
    func testVideoPreviewReservesSpaceForEditingControls() {
        XCTAssertEqual(ShelfCorePolicy.videoPreviewHeight(available: 330), 64)
        XCTAssertEqual(ShelfCorePolicy.videoPreviewHeight(available: 435), 150)
        XCTAssertEqual(ShelfCorePolicy.videoPreviewHeight(available: 600), 235)
        XCTAssertEqual(ShelfCorePolicy.videoPreviewHeight(available: .nan), 64)
    }
    func testVideoPreviewRequiresPlayableFiniteVideo() {
        XCTAssertTrue(ShelfCorePolicy.canPreviewVideo(duration: 30, playable: true, videoTrackCount: 1))
        XCTAssertFalse(ShelfCorePolicy.canPreviewVideo(duration: .infinity, playable: true, videoTrackCount: 1))
        XCTAssertFalse(ShelfCorePolicy.canPreviewVideo(duration: .nan, playable: true, videoTrackCount: 1))
        XCTAssertFalse(ShelfCorePolicy.canPreviewVideo(duration: 0, playable: true, videoTrackCount: 1))
        XCTAssertFalse(ShelfCorePolicy.canPreviewVideo(duration: 30, playable: false, videoTrackCount: 1))
        XCTAssertFalse(ShelfCorePolicy.canPreviewVideo(duration: 30, playable: true, videoTrackCount: 0))
    }
    func testVideoRangesRejectInvalidValues() {
        XCTAssertTrue(ShelfCorePolicy.validRange(start: 1, end: 2, duration: 10))
        XCTAssertFalse(ShelfCorePolicy.validRange(start: 2, end: 2, duration: 10))
        XCTAssertFalse(ShelfCorePolicy.validRange(start: -1, end: 2, duration: 10))
        XCTAssertFalse(ShelfCorePolicy.validRange(start: 0, end: 11, duration: 10))
        XCTAssertFalse(ShelfCorePolicy.validRange(start: .nan, end: 2, duration: 10))
    }
    func testOCRPreservesNumericRowsAndPageBoundary() {
        let text = "--- Page 1 ---\nName    Score\nAlice    90\nBob    80\n\n--- Page 2 ---\nNext paragraph."
        XCTAssertEqual(OCRTextPreparation.prepare(text), text)
    }
    func testRecoveryOrderingForMissingDates() {
        let urls = ["segment10.mp4", "segment2.mp4", "segment1.mp4"].map {
            URL(fileURLWithPath: "/nonexistent-dropshelf-test/" + $0)
        }
        XCTAssertEqual(ShelfCorePolicy.recordingOrder(urls).map { $0.lastPathComponent }, ["segment1.mp4", "segment2.mp4", "segment10.mp4"])
    }
    func testBackgroundPollIntervals() {
        XCTAssertEqual(ShelfCorePolicy.downloadPollInterval(hasPartialFiles: false), 10)
        XCTAssertEqual(ShelfCorePolicy.downloadPollInterval(hasPartialFiles: true), 2)
        XCTAssertEqual(ShelfCorePolicy.missingSweepInterval(shelfVisible: false), 60)
        XCTAssertEqual(ShelfCorePolicy.missingSweepInterval(shelfVisible: true), 10)
    }
    func testTimelineClampsAndRejectsInvalidGeometry() {
        XCTAssertEqual(ShelfCorePolicy.timelineTime(x: 50, width: 100, duration: 20), 10)
        XCTAssertEqual(ShelfCorePolicy.timelineTime(x: -5, width: 100, duration: 20), 0)
        XCTAssertEqual(ShelfCorePolicy.timelineTime(x: 150, width: 100, duration: 20), 20)
        XCTAssertEqual(ShelfCorePolicy.timelineTime(x: 50, width: 0, duration: 20), 0)
        XCTAssertEqual(ShelfCorePolicy.timelineTime(x: .nan, width: 100, duration: 20), 0)
    }
    func testTrimBoundsKeepMinimumGap() {
        let a = ShelfCorePolicy.trimBounds(start: 7, end: 4, duration: 10, adjustingStart: true)
        XCTAssertEqual(a.start, 3.9, accuracy: 0.00001)
        XCTAssertEqual(a.end, 4)
        let b = ShelfCorePolicy.trimBounds(start: 7, end: 3, duration: 10, adjustingStart: false)
        XCTAssertEqual(b.start, 7)
        XCTAssertEqual(b.end, 7.1, accuracy: 0.00001)
        let c = ShelfCorePolicy.trimBounds(start: .nan, end: .infinity, duration: 0.05, adjustingStart: true)
        XCTAssertEqual(c.start, 0)
        XCTAssertEqual(c.end, 0.05)
    }
}

#if canImport(AVFoundation)
final class ShelfEditedCompositionTests: XCTestCase {
    func testContinuousCompositionAndExportRemoveMiddle() async throws {
        guard #available(macOS 15, *) else {throw XCTSkip("Video editor requires macOS 15") }
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:folder)}
        let original=folder.appendingPathComponent("source.mp4"), output=folder.appendingPathComponent("output.mp4")
        let fixture = try XCTUnwrap(Data(base64Encoded:Self.fixture,options:.ignoreUnknownCharacters))
        try fixture.write(to:original)
        let parts=[ShelfRecordingEditor.Part(url:original,start:0,duration:0.8),ShelfRecordingEditor.Part(url:original,start:2.1,duration:0.8)]
        let composition=try await ShelfRecordingEditor.composition(parts)
        XCTAssertEqual(composition.duration.seconds,1.6,accuracy:0.04)
        let tracks=try await composition.loadTracks(withMediaType:.video)
        XCTAssertEqual(tracks.count,1)
        let generator=AVAssetImageGenerator(asset:composition)
        generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
        let red=try await generator.image(at:CMTime(seconds:0.4,preferredTimescale:600)).image
        let blue=try await generator.image(at:CMTime(seconds:1.2,preferredTimescale:600)).image
        let box=CGRect(x:0,y:0,width:16,height:16)
        let a=try XCTUnwrap(ShelfEditRenderer.sample(red,box)), b=try XCTUnwrap(ShelfEditRenderer.sample(blue,box))
        XCTAssertGreaterThan(a[0],a[2]);XCTAssertGreaterThan(b[2],b[0])
        try await ShelfRecordingEditor.export(parts,to:output)
        let result=AVURLAsset(url:output)
        let length=try await result.load(.duration).seconds
        XCTAssertEqual(length,1.6,accuracy:0.08)
        let outputTracks=try await result.loadTracks(withMediaType:.video)
        let track=try XCTUnwrap(outputTracks.first)
        let size=try await track.load(.naturalSize)
        XCTAssertEqual(size.width,320);XCTAssertEqual(size.height,180)
        let exported=AVAssetImageGenerator(asset:result)
        exported.requestedTimeToleranceBefore = .zero; exported.requestedTimeToleranceAfter = .zero
        let last=try await exported.image(at:CMTime(seconds:1.2,preferredTimescale:600)).image
        let pixel=try XCTUnwrap(ShelfEditRenderer.sample(last,box))
        XCTAssertGreaterThan(pixel[2],pixel[0])
        XCTAssertEqual(try Data(contentsOf:original),fixture)
    }
    func testRippleCutAcrossJoinUsesNativeCompositionAndExport() async throws {
        guard #available(macOS 15,*) else{throw XCTSkip("Video editor requires macOS 15")}
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:folder)}
        let url=folder.appendingPathComponent("source.mp4"),dest=folder.appendingPathComponent("edited.mp4")
        let fixture=try XCTUnwrap(Data(base64Encoded:Self.fixture,options:.ignoreUnknownCharacters));try fixture.write(to:url)
        let original=try XCTUnwrap(ShelfRippleTimeline(ranges:[.init(start:0,end:0.8),.init(start:2.1,end:2.9)]))
        var session=ShelfVideoEditSession(duration:3,frameRate:30)
        XCTAssertTrue(session.replace(original))
        session.select(0.6,1.0);XCTAssertTrue(session.removeSelection())
        let edit=session.timeline
        XCTAssertEqual(edit.ranges,[.init(start:0,end:0.6),.init(start:2.3,end:2.9)])
        let parts=edit.ranges.map{ShelfRecordingEditor.Part(url:url,start:$0.start,duration:$0.end-$0.start)}
        let composition=try await ShelfRecordingEditor.composition(parts)
        XCTAssertEqual(composition.duration.seconds,1.2,accuracy:0.05)
        try await ShelfRecordingEditor.export(parts,to:dest)
        let asset=AVURLAsset(url:dest),duration=try await AVURLAsset(url:dest).load(.duration).seconds
        XCTAssertEqual(duration,1.2,accuracy:0.08)
        let generator=AVAssetImageGenerator(asset:asset);generator.requestedTimeToleranceBefore = .zero;generator.requestedTimeToleranceAfter = .zero
        for (time,isRed) in [(0.25,true),(0.9,false)] {
            let frame=try await generator.image(at:CMTime(seconds:time,preferredTimescale:600)).image
            let pixel=try XCTUnwrap(ShelfEditRenderer.sample(frame,CGRect(x:0,y:0,width:16,height:16)))
            if isRed {XCTAssertGreaterThan(pixel[0],pixel[2])} else {XCTAssertGreaterThan(pixel[2],pixel[0])}
        }
        XCTAssertEqual(try Data(contentsOf:url),fixture)
    }
    func testLosslessRefusesNonKeyframeCutRatherThanMovingIt() async throws {
        guard #available(macOS 15,*) else{throw XCTSkip("Video editor requires macOS 15")}
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:folder)}
        let url=folder.appendingPathComponent("source.mp4"),dest=folder.appendingPathComponent("edited.mp4")
        let fixture=try XCTUnwrap(Data(base64Encoded:Self.fixture,options:.ignoreUnknownCharacters));try fixture.write(to:url)
        do {
            try await ShelfRecordingEditor.export([.init(url:url,start:0.15,duration:0.45)],to:dest,preset:AVAssetExportPresetPassthrough)
            XCTFail("Non-keyframe cut must not silently move")
        } catch {XCTAssertFalse(FileManager.default.fileExists(atPath:dest.path))}
        XCTAssertEqual(try Data(contentsOf:url),fixture)
    }
    private static let fixture = """
AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAdvbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAC7gAAQAA
AQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAgAABpp0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAC7gAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAA
AAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAUAAAAC0AAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAu4AAAEAAABAAAAAAYS
bWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAAA8AAAAtABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRl
b0hhbmRsZXIAAAAFvW1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAA
AQAABX1zdGJsAAAAwXN0c2QAAAAAAAAAAQAAALFhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAUAAtABIAAAASAAAAAAA
AAABFUxhdmM2MS4xOS4xMDEgbGlieDI2NAAAAAAAAAAAAAAAGP//AAAAN2F2Y0MBZAAN/+EAGmdkAA2s2UFBn58BEAAAAwAQ
AAADA8DxQplgAQAGaOvjyyLA/fj4AAAAABBwYXNwAAAAAQAAAAEAAAAUYnRydAAAAAAAACUwAAAAAAAAABhzdHRzAAAAAAAA
AAEAAABaAAACAAAAABhzdHNzAAAAAAAAAAIAAAABAAAAPQAAAthjdHRzAAAAAAAAAFkAAAABAAAEAAAAAAEAAAoAAAAAAQAA
BAAAAAABAAAAAAAAAAEAAAIAAAAAAQAACgAAAAABAAAEAAAAAAEAAAAAAAAAAQAAAgAAAAABAAAKAAAAAAEAAAQAAAAAAQAA
AAAAAAABAAACAAAAAAEAAAoAAAAAAQAABAAAAAABAAAAAAAAAAEAAAIAAAAAAQAACgAAAAABAAAEAAAAAAEAAAAAAAAAAQAA
AgAAAAABAAAKAAAAAAEAAAQAAAAAAQAAAAAAAAABAAACAAAAAAEAAAoAAAAAAQAABAAAAAABAAAAAAAAAAEAAAIAAAAAAQAA
CgAAAAABAAAEAAAAAAEAAAAAAAAAAQAAAgAAAAABAAAKAAAAAAEAAAQAAAAAAQAAAAAAAAABAAACAAAAAAEAAAoAAAAAAQAA
BAAAAAABAAAAAAAAAAEAAAIAAAAAAQAACgAAAAABAAAEAAAAAAEAAAAAAAAAAQAAAgAAAAABAAAKAAAAAAEAAAQAAAAAAQAA
AAAAAAABAAACAAAAAAEAAAoAAAAAAQAABAAAAAABAAAAAAAAAAEAAAIAAAAAAQAACgAAAAABAAAEAAAAAAEAAAAAAAAAAQAA
AgAAAAABAAAIAAAAAAIAAAIAAAAAAQAABAAAAAABAAAKAAAAAAEAAAQAAAAAAQAAAAAAAAABAAACAAAAAAEAAAoAAAAAAQAA
BAAAAAABAAAAAAAAAAEAAAIAAAAAAQAACgAAAAABAAAEAAAAAAEAAAAAAAAAAQAAAgAAAAABAAAKAAAAAAEAAAQAAAAAAQAA
AAAAAAABAAACAAAAAAEAAAoAAAAAAQAABAAAAAABAAAAAAAAAAEAAAIAAAAAAQAACgAAAAABAAAEAAAAAAEAAAAAAAAAAQAA
AgAAAAABAAAKAAAAAAEAAAQAAAAAAQAAAAAAAAABAAACAAAAAAEAAAQAAAAAHHN0c2MAAAAAAAAAAQAAAAEAAABaAAAAAQAA
AXxzdHN6AAAAAAAAAAAAAABaAAAC9QAAABAAAAANAAAADQAAAA0AAAAWAAAADwAAAA0AAAANAAAAFgAAAA8AAAANAAAADQAA
ABYAAAAPAAAADQAAAA0AAAAWAAAADwAAAA0AAAANAAAAFgAAAA8AAAANAAAADQAAABYAAAAPAAAADQAAAA0AAABDAAACYgAA
AuMAAAANAAAAFgAAAA8AAAANAAAADQAAABYAAAAPAAAADQAAAA0AAAAWAAAADwAAAA0AAAANAAAAFgAAAA8AAAANAAAADQAA
ABYAAAAPAAAADQAAAA0AAAAWAAAADwAAAA0AAAANAAAAFgAAAA8AAAANAAAARAAAABAAAAANAAAADQAAAA0AAAAWAAAADwAA
AA0AAAANAAAAFgAAAA8AAAANAAAADQAAABYAAAAPAAAADQAAAA0AAAAWAAAADwAAAA0AAAANAAAAFgAAAA8AAAANAAAADQAA
ABYAAAAPAAAADQAAAA0AAAAWAAAAFHN0Y28AAAAAAAAAAQAAB58AAABhdWR0YQAAAFltZXRhAAAAAAAAACFoZGxyAAAAAAAA
AABtZGlyYXBwbAAAAAAAAAAAAAAAACxpbHN0AAAAJKl0b28AAAAcZGF0YQAAAAEAAAAATGF2ZjYxLjcuMTAzAAAACGZyZWUA
AA36bWRhdAAAAq4GBf//qtxF6b3m2Ui3lizYINkj7u94MjY0IC0gY29yZSAxNjQgcjMxMDggMzFlMTlmOSAtIEguMjY0L01Q
RUctNCBBVkMgY29kZWMgLSBDb3B5bGVmdCAyMDAzLTIwMjMgLSBodHRwOi8vd3d3LnZpZGVvbGFuLm9yZy94MjY0Lmh0bWwg
LSBvcHRpb25zOiBjYWJhYz0xIHJlZj0zIGRlYmxvY2s9MTowOjAgYW5hbHlzZT0weDM6MHgxMTMgbWU9aGV4IHN1Ym1lPTcg
cHN5PTEgcHN5X3JkPTEuMDA6MC4wMCBtaXhlZF9yZWY9MSBtZV9yYW5nZT0xNiBjaHJvbWFfbWU9MSB0cmVsbGlzPTEgOHg4
ZGN0PTEgY3FtPTAgZGVhZHpvbmU9MjEsMTEgZmFzdF9wc2tpcD0xIGNocm9tYV9xcF9vZmZzZXQ9LTIgdGhyZWFkcz02IGxv
b2thaGVhZF90aHJlYWRzPTEgc2xpY2VkX3RocmVhZHM9MCBucj0wIGRlY2ltYXRlPTEgaW50ZXJsYWNlZD0wIGJsdXJheV9j
b21wYXQ9MCBjb25zdHJhaW5lZF9pbnRyYT0wIGJmcmFtZXM9MyBiX3B5cmFtaWQ9MiBiX2FkYXB0PTEgYl9iaWFzPTAgZGly
ZWN0PTEgd2VpZ2h0Yj0xIG9wZW5fZ29wPTAgd2VpZ2h0cD0yIGtleWludD0yNTAga2V5aW50X21pbj0yNSBzY2VuZWN1dD00
MCBpbnRyYV9yZWZyZXNoPTAgcmNfbG9va2FoZWFkPTQwIHJjPWNyZiBtYnRyZWU9MSBjcmY9MjMuMCBxY29tcD0wLjYwIHFw
bWluPTAgcXBtYXg9NjkgcXBzdGVwPTQgaXBfcmF0aW89MS40MCBhcT0xOjEuMDAAgAAAAD9liIQAN//+4QP4FM97+Yxq3VFl
phXLkbcSl0zZ85AYj10FcQRgACWU5A2doHlbiD4BKgAAEoDWjTYaqck9bYEAAAAMQZokbEN//qeEAAP8AAAACUGeQniFfwAD
UwAAAAkBnmF0Qn8ABDwAAAAJAZ5jakJ/AAQ9AAAAEkGaaEmoQWiZTAhv//6nhAAD/QAAAAtBnoZFESwr/wADUwAAAAkBnqV0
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
"""
}
#endif
