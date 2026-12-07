import Foundation
import XCTest
@testable import ShelfDemo

final class ShelfArchiveConverterTests: XCTestCase {
    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    func testCompoundExtensions() {
        let u = URL(fileURLWithPath: "/tmp/Photo.TAR.XZ")
        XCTAssertEqual(ShelfArchiveFormat.suffix(u), "tar.xz")
        XCTAssertEqual(ShelfArchiveFormat.stem(u), "Photo")
        XCTAssertNil(ShelfArchiveFormat.rawName(u))
        XCTAssertEqual(ShelfArchiveFormat.rawName(URL(fileURLWithPath: "/tmp/file.txt.gz")), "file.txt")
    }
    func testZipRoundTripAndNoOverwrite() throws {
        let root = try temporary()
        let payload = root.appendingPathComponent("hello.txt")
        let bytes = Data("Archive test — hello".utf8)
        try bytes.write(to: payload)
        let input = root.appendingPathComponent("input.zip")
        try ShelfArchiveAction.build(urls: [payload], destination: input)
        let original = try Data(contentsOf: input)
        let token = ShelfArchiveCancellation()
        let converted = try ShelfArchiveConverter.run(urls: [input], operation: .convert, format: .tarXz, name: "output", folder: root, cancellation: token)
        XCTAssertTrue(converted.committed.lastPathComponent.hasSuffix(".tar.xz"))
        let extracted = try ShelfArchiveConverter.run(urls: [converted.committed], operation: .extract, format: .zip, name: "extracted", folder: root, cancellation: token)
        XCTAssertEqual(try Data(contentsOf: extracted.committed.appendingPathComponent("hello.txt")), bytes)
        XCTAssertEqual(try Data(contentsOf: input), original)
        let again = try ShelfArchiveConverter.run(urls: [input], operation: .convert, format: .tarXz, name: "output", folder: root, cancellation: token)
        XCTAssertNotEqual(again.committed, converted.committed)
    }
    func testRejectTraversalAndCancel() throws {
        let root = try temporary()
        let malicious = root.appendingPathComponent("bad.zip")
        let encoded = "UEsDBBQAAAAAALNohF1uA8/yBgAAAAYAAAANAAAALi4vZXNjYXBlLnR4dHVuc2FmZVBLAQIUAxQAAAAAALNohF1uA8/yBgAAAAYAAAANAAAAAAAAAAAAAACAAQAAAAAuLi9lc2NhcGUudHh0UEsFBgAAAAABAAEAOwAAADEAAAAAAA=="
        try XCTUnwrap(Data(base64Encoded: encoded)).write(to: malicious)
        XCTAssertThrowsError(try ShelfArchiveConverter.run(urls: [malicious], operation: .extract, format: .zip, name: "extracted", folder: root, cancellation: ShelfArchiveCancellation()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("extracted").path))
        let token = ShelfArchiveCancellation(); token.cancel()
        XCTAssertThrowsError(try ShelfArchiveConverter.run(urls: [malicious], operation: .extract, format: .zip, name: "cancelled", folder: root, cancellation: token))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["bad.zip"])
    }
    func testApplicationBundleRoundTrip() throws {
        let fm = FileManager.default
        let root = try temporary()
        let app = root.appendingPathComponent("Example.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let executable = contents.appendingPathComponent("MacOS/Example")
        try fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let payload = Data("sample bundle payload".utf8)
        try payload.write(to: executable)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        try fm.createSymbolicLink(atPath: contents.appendingPathComponent("ExecutableLink").path, withDestinationPath: "MacOS/Example")
        XCTAssertTrue(ShelfArchiveFormat.eligible([app]))
        XCTAssertFalse(ShelfArchiveFormat.canExtract([app]))
        let packed = try ShelfArchiveConverter.run(urls: [app], operation: .convert, format: .zip, name: "Packed", folder: root, cancellation: ShelfArchiveCancellation())
        let extracted = try ShelfArchiveConverter.run(urls: [packed.committed], operation: .extract, format: .zip, name: "Unpacked", folder: root, cancellation: ShelfArchiveCancellation())
        let newContents = extracted.committed.appendingPathComponent("Example.app/Contents")
        let copied = newContents.appendingPathComponent("MacOS/Example")
        XCTAssertEqual(try Data(contentsOf: copied), payload)
        let attributes = try fm.attributesOfItem(atPath: copied.path)
        XCTAssertNotEqual(((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o111, 0)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: newContents.appendingPathComponent("ExecutableLink").path), "MacOS/Example")
        XCTAssertEqual(try Data(contentsOf: executable), payload)
    }
    func testRejectUnsafeApplicationLink() throws {
        let root = try temporary()
        let app = root.appendingPathComponent("Unsafe.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: app.appendingPathComponent("Escape").path, withDestinationPath: "../outside")
        XCTAssertThrowsError(try ShelfArchiveConverter.run(urls: [app], operation: .convert, format: .zip, name: "UnsafeOutput", folder: root, cancellation: ShelfArchiveCancellation()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("UnsafeOutput.zip").path))
    }
    func testDebianPackagePayload() throws {
        let root = try temporary()
        let input = root.appendingPathComponent("sample.deb")
        // Minimal ar container with gzip control and XZ data members. Never installs.
        let encoded = "ITxhcmNoPgpkZWJpYW4tYmluYXJ5LyAgMCAgICAgICAgICAgMCAgICAgMCAgICAgNjQ0ICAgICA0ICAgICAgICAgYAoyLjAKY29udHJvbC50YXIuZ3ovIDAgICAgICAgICAgIDAgICAgIDAgICAgIDY0NCAgICAgMTUxICAgICAgIGAKH4sICHrNEmsC/2NvbnRyb2wudGFyAO3NQQrCMBCF4axzihwh0lihO2/gyn0IoRZDA5Pp/Q3dCO4Vof+3ecN7i0l1VanFfJPvxhD27D7T+/Pwvvf+MoTROG9+YGsapb80x3SL6RnnPDnNTe09S1vqOrmTvUp6LJqTbtLXWIo1AAAAAAAAAAAAAAAAAID/8QKU9LRMACgAAApkYXRhLnRhci54ei8gICAgMCAgICAgICAgICAgMCAgICAgMCAgICAgNjQ0ICAgICAxNjggICAgICAgYAr9N3pYWgAABObWtEYCACEBFgAAAHQv5aPgJ/8AZl0AOpzKiwkeAV5Q56JGQa+auC31z6uDmEF7DIFxGO7Io1EW3UP96Asyc+PKgrJzuziTCemhZ6iPyr3lD9WSs+Xltje2N2XtoNnnI6iirtMUAtT4fA4nPDEjbFRYtubG+LzIcFljS7wAAAAA6ESvEmxPgmcAAYIBgFAAADXQqCyxxGf7AgAAAAAEWVo="
        try XCTUnwrap(Data(base64Encoded: encoded)).write(to: input)
        let result = try ShelfArchiveConverter.run(urls: [input], operation: .extract, format: .zip, name: "Debian", folder: root, cancellation: ShelfArchiveCancellation())
        XCTAssertEqual(try String(contentsOf: result.committed.appendingPathComponent("Payload/usr/bin/test"), encoding: .utf8), "payload")
        XCTAssertTrue(try String(contentsOf: result.committed.appendingPathComponent("Control/control"), encoding: .utf8).contains("Package: test"))
    }
    func testDiskImageRoundTripWhenRequested() throws {
        guard ProcessInfo.processInfo.environment["DROPSHELF_TEST_DMG"] == "1" else { throw XCTSkip("Opt-in disk image mounting test.") }
        let root = try temporary()
        let app = root.appendingPathComponent("Example.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        try Data("sample".utf8).write(to: app.appendingPathComponent("Sample.txt"))
        let image = try ShelfArchiveConverter.run(urls: [app], operation: .convert, format: .dmg, name: "Example", folder: root, cancellation: ShelfArchiveCancellation())
        let extracted = try ShelfArchiveConverter.run(urls: [image.committed], operation: .extract, format: .zip, name: "Extracted", folder: root, cancellation: ShelfArchiveCancellation())
        XCTAssertEqual(try String(contentsOf: extracted.committed.appendingPathComponent("Example.app/Sample.txt"), encoding: .utf8), "sample")
    }
}
