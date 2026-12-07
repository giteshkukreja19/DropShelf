import Foundation
import CryptoKit
import XCTest
@testable import ShelfDemo

final class ShelfEncryptedDatabaseTests: XCTestCase {
    private struct Record: Codable, Equatable { let text: String }
    private enum Simulated: Error { case locked }
    @MainActor private func fixture(_ url: URL, key: SymmetricKey, domain: ShelfDatabaseCrypto.Domain = .shelves) -> ShelfProtectedStore {
        ShelfProtectedStore(legacyURL: url, seal: { data, _ in try ShelfDatabaseCrypto.seal(data, using: key, domain: domain) },
            open: { try ShelfDatabaseCrypto.open($0, using: key, domain: domain) })
    }
    @MainActor private func withDirectory(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir.appendingPathComponent("shelf.json"))
    }
    private func decode(_ data: Data) throws -> Record { try JSONDecoder().decode(Record.self, from: data) }

    @MainActor func testAuthenticatedEncryptionAndDomainSeparation() async throws {
        let key = SymmetricKey(size: .bits256), wrong = SymmetricKey(size: .bits256)
        let data = Data("private clipboard text".utf8)
        let sealed = try ShelfDatabaseCrypto.seal(data, using: key, domain: .shelves)
        XCTAssertEqual(try ShelfDatabaseCrypto.open(sealed, using: key, domain: .shelves), data)
        XCTAssertNotEqual(sealed, try ShelfDatabaseCrypto.seal(data, using: key, domain: .shelves))
        XCTAssertNil(sealed.range(of: data))
        XCTAssertThrowsError(try ShelfDatabaseCrypto.open(sealed, using: wrong, domain: .shelves))
        XCTAssertThrowsError(try ShelfDatabaseCrypto.open(sealed, using: key, domain: .favourites))
        var tampered = sealed; tampered[tampered.count - 1] ^= 1
        XCTAssertThrowsError(try ShelfDatabaseCrypto.open(tampered, using: key, domain: .shelves))
        XCTAssertThrowsError(try ShelfDatabaseCrypto.open(Data(sealed.prefix(10)), using: key, domain: .shelves))
    }
    @MainActor func testLegacyMigrationAndSubsequentSave() async throws {
        try withDirectory { url in
            let store = fixture(url, key: SymmetricKey(size: .bits256))
            let original = Record(text: "first private record")
            let data = try JSONEncoder().encode(original)
            try data.write(to: url)
            XCTAssertEqual(try store.read(decode: decode), original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            let sealed = try Data(contentsOf: store.encryptedURL)
            XCTAssertNil(sealed.range(of: Data(original.text.utf8)))
            let attrs = try FileManager.default.attributesOfItem(atPath: store.encryptedURL.path)
            XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            let updated = Record(text: "new private record")
            try store.write(JSONEncoder().encode(updated))
            XCTAssertEqual(try store.read(decode: decode), updated)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }
    @MainActor func testInterruptedMigrationAndConflictingOldBuild() async throws {
        try withDirectory { url in
            let store = fixture(url, key: SymmetricKey(size: .bits256))
            let original = Record(text: "original")
            let data = try JSONEncoder().encode(original)
            try store.write(data)
            let sealed = try Data(contentsOf: store.encryptedURL)
            // A crash between the encrypted commit and legacy removal is safe.
            try data.write(to: url)
            XCTAssertEqual(try store.read(decode: decode), original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            let divergent = try JSONEncoder().encode(Record(text: "old app changed data"))
            try divergent.write(to: url)
            XCTAssertThrowsError(try store.read(decode: decode))
            XCTAssertThrowsError(try store.write(data))
            XCTAssertEqual(try Data(contentsOf: url), divergent)
            XCTAssertEqual(try Data(contentsOf: store.encryptedURL), sealed)
        }
    }
    @MainActor func testMissingKeyAndCorruptionCannotOverwriteEncryptedFile() async throws {
        try withDirectory { url in
            let store = fixture(url, key: SymmetricKey(size: .bits256))
            let data = try JSONEncoder().encode(Record(text: "protected"))
            try store.write(data)
            let sealed = try Data(contentsOf: store.encryptedURL)
            var creationAttempt = false
            let locked = ShelfProtectedStore(legacyURL: url, seal: { _, allowCreate in creationAttempt = allowCreate; throw Simulated.locked }, open: { _ in throw Simulated.locked })
            XCTAssertThrowsError(try locked.read(decode: decode))
            XCTAssertThrowsError(try locked.write(data))
            XCTAssertFalse(creationAttempt)
            XCTAssertEqual(try Data(contentsOf: store.encryptedURL), sealed)
            var corrupt = sealed; corrupt[corrupt.count - 1] ^= 1
            try corrupt.write(to: store.encryptedURL)
            XCTAssertThrowsError(try store.read(decode: decode))
            XCTAssertThrowsError(try store.write(data))
            XCTAssertEqual(try Data(contentsOf: store.encryptedURL), corrupt)
        }
    }
    @MainActor func testInvalidPlaintextAndFailedEncryptionRetainLegacyFile() async throws {
        try withDirectory { url in
            let store = fixture(url, key: SymmetricKey(size: .bits256))
            let bad = Data("invalid".utf8)
            try bad.write(to: url)
            XCTAssertThrowsError(try store.read(decode: decode))
            XCTAssertEqual(try Data(contentsOf: url), bad)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.encryptedURL.path))
            let valid = try JSONEncoder().encode(Record(text: "valid"))
            try valid.write(to: url)
            let locked = ShelfProtectedStore(legacyURL: url, seal: { _, _ in throw Simulated.locked }, open: { _ in throw Simulated.locked })
            XCTAssertThrowsError(try locked.read(decode: decode))
            XCTAssertEqual(try Data(contentsOf: url), valid)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.encryptedURL.path))
        }
    }
    @MainActor func testRejectSymlinkWithoutChangingItsTarget() async throws {
        try withDirectory { url in
            let target = url.deletingLastPathComponent().appendingPathComponent("target.json")
            let data = try JSONEncoder().encode(Record(text: "target"))
            try data.write(to: target)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
            let store = fixture(url, key: SymmetricKey(size: .bits256))
            XCTAssertThrowsError(try store.read(decode: decode))
            XCTAssertThrowsError(try store.write(data))
            XCTAssertEqual(try Data(contentsOf: target), data)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.encryptedURL.path))
        }
    }
    @MainActor func testUnchangedPrivateSnapshotDoesNotReencrypt() async throws {
        try withDirectory { url in
            let store = fixture(url, key: SymmetricKey(size: .bits256))
            let data = try JSONEncoder().encode(Record(text: "same snapshot"))
            try store.write(data)
            let original = try Data(contentsOf: store.encryptedURL)
            try store.write(data)
            XCTAssertEqual(try Data(contentsOf: store.encryptedURL), original)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.encryptedURL.path)
            try store.write(data)
            let mode = try FileManager.default.attributesOfItem(atPath: store.encryptedURL.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(mode?.intValue, 0o600)
            XCTAssertEqual(try store.read(decode: decode), Record(text: "same snapshot"))
        }
    }
    @MainActor func testUnavailableParentIsNotAnEmptyDatabase() async throws {
        try withDirectory { url in
            let missing = url.deletingLastPathComponent().appendingPathComponent("missing", isDirectory: true).appendingPathComponent("shelf.json")
            let store = fixture(missing, key: SymmetricKey(size: .bits256))
            XCTAssertThrowsError(try store.read(decode: decode))
            XCTAssertThrowsError(try store.write(JSONEncoder().encode(Record(text: "not saved"))))
            XCTAssertFalse(FileManager.default.fileExists(atPath: missing.deletingLastPathComponent().path))
        }
    }

}
