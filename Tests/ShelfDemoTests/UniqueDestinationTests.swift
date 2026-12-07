import XCTest
@testable import ShelfDemo

final class UniqueDestinationTests: XCTestCase {
    var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("UniqueDestTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: tempDir, withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func test_returns_input_when_no_collision() {
        let candidate = tempDir.appendingPathComponent("foo.jpg")
        XCTAssertEqual(
            UniqueDestination.url(preferred: candidate),
            candidate
        )
    }

    func test_appends_1_when_first_taken() throws {
        let taken = tempDir.appendingPathComponent("foo.jpg")
        try Data().write(to: taken)
        XCTAssertEqual(
            UniqueDestination.url(preferred: taken),
            tempDir.appendingPathComponent("foo (1).jpg")
        )
    }

    func test_increments_until_free() throws {
        for suffix in ["foo.jpg", "foo (1).jpg", "foo (2).jpg"] {
            try Data().write(to: tempDir.appendingPathComponent(suffix))
        }
        let preferred = tempDir.appendingPathComponent("foo.jpg")
        XCTAssertEqual(
            UniqueDestination.url(preferred: preferred),
            tempDir.appendingPathComponent("foo (3).jpg")
        )
    }

    func test_handles_files_with_no_extension() throws {
        let taken = tempDir.appendingPathComponent("README")
        try Data().write(to: taken)
        XCTAssertEqual(
            UniqueDestination.url(preferred: taken),
            tempDir.appendingPathComponent("README (1)")
        )
    }
}

extension UniqueDestinationTests {
    func testActionOutputNameValidationAndExtensions() throws {
        for invalid in ["", "..", ".hidden", "../outside", "a/b", "a:b", "a\\b", "a\nB"] {
            XCTAssertFalse(ActionOutputName.isValid(invalid), invalid)
        }
        XCTAssertTrue(ActionOutputName.isValid("", allowEmpty: true))
        XCTAssertTrue(ActionOutputName.isValid("Report 2026"))
        XCTAssertEqual(ActionOutputName.stem("Report.XLSX", extension: "xlsx"), "Report")
        XCTAssertEqual(ActionOutputName.requested("Report", index: 1, count: 3), "Report-2")
        XCTAssertNil(ActionOutputName.requested("", index: 0, count: 2))
    }
    func testActionOutputNamesDoNotReplaceExistingFiles() throws {
        let original = tempDir.appendingPathComponent("Report.xlsx")
        try Data([1]).write(to: original)
        let next = try ActionOutputName.destination(folder: tempDir, name: "Report.xlsx", fallback: "unused", extension: "xlsx")
        XCTAssertEqual(next.lastPathComponent, "Report (1).xlsx")
        let generated = tempDir.appendingPathComponent("staged.xlsx")
        try Data([2]).write(to: generated)
        let renamed = try ActionOutputName.rename(generated, to: "Report")
        XCTAssertEqual(renamed, next)
        XCTAssertEqual(try Data(contentsOf: original), Data([1]))
        XCTAssertEqual(try Data(contentsOf: renamed), Data([2]))
        XCTAssertThrowsError(try ActionOutputName.rename(renamed, to: "../outside"))
    }
}
