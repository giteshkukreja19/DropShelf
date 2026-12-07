import Foundation
import XCTest
@testable import ShelfDemo

final class ShelfVideoWorkspaceTests: XCTestCase {
    func testWorkspaceLeaseAndPreservation() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        var live: ShelfVideoWorkspace? = try ShelfVideoWorkspace(root: root)
        let folder = try XCTUnwrap(live?.folder)
        let clip = try XCTUnwrap(live?.output("mp4"))
        try Data([1, 2, 3]).write(to: clip)
        XCTAssertTrue(live?.owns(clip) == true)
        let unknown = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: unknown, withIntermediateDirectories: false)
        ShelfVideoWorkspace.cleanAbandoned(root: root, grace: 0)
        XCTAssertTrue(fm.fileExists(atPath: clip.path), "Live lease must prevent cleanup")
        live = nil
        ShelfVideoWorkspace.cleanAbandoned(root: root, grace: 0)
        XCTAssertFalse(fm.fileExists(atPath: folder.path))
        XCTAssertTrue(fm.fileExists(atPath: unknown.path))
        var preserved: ShelfVideoWorkspace? = try ShelfVideoWorkspace(root: root)
        let preservedFolder = try XCTUnwrap(preserved?.folder)
        preserved?.finish(preserve: true)
        preserved = nil
        ShelfVideoWorkspace.cleanAbandoned(root: root, grace: 0)
        XCTAssertTrue(fm.fileExists(atPath: preservedFolder.path))
    }
    func testOnlyUnreferencedOwnedRecoveryFilesEligible() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        func asset(_ name: String = UUID().uuidString) throws -> URL {
            let url = folder.appendingPathComponent(name + ".mp4")
            try Data([1]).write(to: url); return url
        }
        let stale = try asset(), current = try asset(), unknown = try asset(), nonGenerated = try asset("original")
        let link = folder.appendingPathComponent(UUID().uuidString + ".mp4")
        try fm.createSymbolicLink(at: link, withDestinationURL: unknown)
        let candidates = ShelfVideoRecoveryCleanup.unused(owned: [stale, current, nonGenerated, link], referenced: [current], folder: folder)
        XCTAssertEqual(candidates, [stale]); XCTAssertTrue(fm.fileExists(atPath: unknown.path))
    }
    func testUndoAndRedoReferencesRemainProtected() {
        let a = ShelfClipSequence.Clip(url: URL(fileURLWithPath: "/tmp/a.mp4"), start: 0, end: 60000, fps: 30)
        let b = ShelfClipSequence.Clip(url: URL(fileURLWithPath: "/tmp/b.mp4"), start: 0, end: 60000, fps: 30)
        var sequence = ShelfClipSequence(); sequence.initialize(a)
        XCTAssertTrue(sequence.commit([b])); XCTAssertEqual(sequence.referencedURLs, [a.url, b.url])
        XCTAssertTrue(sequence.undo()); XCTAssertEqual(sequence.referencedURLs, [a.url, b.url])
        XCTAssertTrue(sequence.redo()); XCTAssertEqual(sequence.referencedURLs, [a.url, b.url])
    }
}
