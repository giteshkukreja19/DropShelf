import Foundation
import CryptoKit
import XCTest
@testable import ShelfDemo

final class ShelfDataProtectionTests: XCTestCase {
    @MainActor private func protectedStore(_ url: URL, key: SymmetricKey) -> ShelfProtectedStore {
        ShelfProtectedStore(legacyURL: url, seal: { data, _ in try ShelfDatabaseCrypto.seal(data, using: key, domain: .shelves) },
            open: { try ShelfDatabaseCrypto.open($0, using: key, domain: .shelves) })
    }
    @MainActor func testCorruptStoreIsNotOverwritten() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("shelf.json")
        let original = Data("invalid JSON".utf8)
        try original.write(to: url)
        let key = SymmetricKey(size: .bits256)
        let storage = protectedStore(url, key: key)
        let store = ShelfStore(storeURL: url, protectedStore: storage)
        XCTAssertTrue(store.load().shelves.isEmpty)
        XCTAssertTrue(store.readFailure)
        XCTAssertFalse(store.save(shelves: [Shelf()], currentShelfID: nil))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    @MainActor func testUnavailableBookmarkSurvivesRepeatedSaveAndLoad() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("shelf.json")
        let item = ShelfItem(type: .file, savedBookmark: Data([0, 1, 2, 3]), unavailablePath: "/Volumes/Offline/Test.pdf")
        let shelf = Shelf(items: [item], pinned: true)
        let key = SymmetricKey(size: .bits256)
        let storage = protectedStore(url, key: key)
        let store = ShelfStore(storeURL: url, protectedStore: storage)
        XCTAssertTrue(store.load().shelves.isEmpty)
        XCTAssertFalse(store.readFailure)
        XCTAssertTrue(store.save(shelves: [shelf], currentShelfID: shelf.id))
        let loaded = ShelfStore(storeURL: url, protectedStore: storage)
        let first = loaded.load()
        let restored = try XCTUnwrap(first.shelves.first?.items.first)
        XCTAssertEqual(restored.id, item.id)
        XCTAssertEqual(restored.savedBookmark, item.savedBookmark)
        XCTAssertEqual(restored.displayName, "Test.pdf")
        XCTAssertNil(restored.fileURL)
        XCTAssertTrue(loaded.save(shelves: first.shelves, currentShelfID: first.currentShelfID))
        XCTAssertEqual(ShelfStore(storeURL: url, protectedStore: storage).load().shelves.first?.items.first?.savedBookmark, item.savedBookmark)
    }

    func testPrivateAtomicWriteReplacesContentsAndRestrictsMode() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("private.json")
        try Data("old".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        try ShelfWritableStorage.writePrivate(Data("new".utf8), to: url)
        XCTAssertEqual(try Data(contentsOf: url), Data("new".utf8))
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["private.json"])
    }

    func testPrivateWriteFailurePreservesDestinationAndRemovesTemporaryFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destination = dir.appendingPathComponent("existing", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sentinel = destination.appendingPathComponent("original.txt")
        try Data("original".utf8).write(to: sentinel)
        XCTAssertThrowsError(try ShelfWritableStorage.writePrivate(Data("new".utf8), to: destination))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("original".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["existing"])
    }

}
