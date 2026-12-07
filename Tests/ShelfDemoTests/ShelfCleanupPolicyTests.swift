import Foundation
import XCTest
@testable import ShelfDemo

final class ShelfCleanupPolicyTests: XCTestCase {
    func testExactCandidatesAndBoundaries() {
        let root = URL(fileURLWithPath: "/Users/example/Library")
        let paths = ShelfCleanupPolicy.relatedPaths(library: root, id: "com.example.app", names: ["Example", "../outside", "Microsoft"])
        XCTAssertTrue(paths.contains { $0.0.path == root.path + "/Caches/com.example.app" })
        XCTAssertTrue(paths.contains { $0.0.path == root.path + "/Application Support/Example" })
        XCTAssertFalse(paths.contains { $0.0.path.contains("Microsoft") || $0.0.path.contains("outside") || $0.0.path.contains("Group Containers") })
        XCTAssertTrue(ShelfCleanupPolicy.relatedPaths(library: root, id: "com.example/unsafe", names: []).isEmpty)
        XCTAssertFalse(ShelfCleanupPolicy.bundleID("com..example"))
        XCTAssertTrue(ShelfCleanupPolicy.overlaps(["/a/Foo", "/a/foo/child"]))
        XCTAssertFalse(ShelfCleanupPolicy.overlaps(["/a/Foo", "/a/Foobar"]))
        XCTAssertFalse(ShelfCleanupPolicy.overlaps(["/a/Foo"]))
    }
    func testFilesystemIdentityAndSymlinkProtection() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("test.txt")
        try Data(repeating: 1, count: 123).write(to: file)
        let old = try XCTUnwrap(ShelfCleanupPolicy.identity(file))
        XCTAssertTrue(ShelfCleanupPolicy.safe(file, protected: []))
        XCTAssertFalse(ShelfCleanupPolicy.safe(file, protected: [root]))
        XCTAssertFalse(ShelfCleanupPolicy.safe(root, protected: [file]))
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertFalse(ShelfCleanupPolicy.safe(link, protected: []))
        var budget = 5
        XCTAssertEqual(ShelfCleanupPolicy.size(root, budget: &budget), 123)
        var tiny = 0
        XCTAssertNil(ShelfCleanupPolicy.size(root, budget: &tiny))
        let replacement = root.appendingPathComponent("replacement")
        try Data([2]).write(to: replacement)
        try fm.removeItem(at: file)
        try fm.moveItem(at: replacement, to: file)
        XCTAssertNotEqual(ShelfCleanupPolicy.identity(file), old)
    }
    func testRelatedFamilyMatchesAreBounded() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let caches = root.appendingPathComponent("Caches")
        let reports = root.appendingPathComponent("Application Support/CrashReporter")
        try fm.createDirectory(at: caches, withIntermediateDirectories: true)
        try fm.createDirectory(at: reports, withIntermediateDirectories: true)
        for name in ["com.example.app.helper", "com.example.application", "other.com.example.app"] {
            try Data().write(to: caches.appendingPathComponent(name))
        }
        let report = "Example_\(UUID().uuidString).plist"
        try Data().write(to: reports.appendingPathComponent(report))
        let matches = ShelfCleanupPolicy.familyPaths(library: root, id: "com.example.app", names: ["Example"])
        XCTAssertEqual(Set(matches.map { $0.0.lastPathComponent }), Set(["com.example.app.helper", report]))
        XCTAssertTrue(matches.allSatisfy { $0.1.contains("verify ownership") })
        XCTAssertTrue(ShelfCleanupPolicy.familyPaths(library: root, id: "com.example.app", names: [], limit: 0).isEmpty)
    }
    func testPackageSizeIncludesFrameworkVersionsAndHiddenFiles() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let app = root.appendingPathComponent("Example.app")
        let framework = app.appendingPathComponent("Contents/Frameworks/Example.framework")
        let version = framework.appendingPathComponent("Versions/A")
        try fm.createDirectory(at: version, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 1024 * 1024).write(to: version.appendingPathComponent("Example"))
        try Data(repeating: 2, count: 33).write(to: app.appendingPathComponent(".hidden"))
        try fm.createSymbolicLink(atPath: framework.appendingPathComponent("Versions/Current").path, withDestinationPath: "A")
        try fm.createSymbolicLink(atPath: framework.appendingPathComponent("Example").path, withDestinationPath: "Versions/Current/Example")
        var budget = 100
        XCTAssertEqual(ShelfCleanupPolicy.size(app, budget: &budget), 1024 * 1024 + 33)
        budget = 2
        XCTAssertNil(ShelfCleanupPolicy.size(app, budget: &budget))
    }
    func testNestedProductAndReportsExcludeOtherProducts() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        for name in ["Application Support/Google/Chrome", "Application Support/Google/Drive", "Application Support/Google/Chrome Beta", "Logs/DiagnosticReports", "Preferences"] {
            try fm.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let reportNames = ["Google Chrome_2026-12-06-001234_Mac.ips", "Google Chrome Helper (Renderer)_2026-12-06-001234_Mac.ips", "Google Chrome Beta_2026-12-06-001234_Mac.ips", "Google Chrome_ordinary.ips", "Other_2026-12-06-001234_Mac.ips"]
        for name in reportNames { try Data().write(to: root.appendingPathComponent("Logs/DiagnosticReports/" + name)) }
        for name in ["com.google.Chrome.for.testing.plist", "com.google.Chrome.app.abcdefgh.plist"] { try Data().write(to: root.appendingPathComponent("Preferences/" + name)) }
        let nested = ShelfCleanupPolicy.nestedPaths(library: root, id: "com.google.Chrome", names: ["Google Chrome"])
        XCTAssertEqual(nested.map { $0.0.lastPathComponent }, ["Chrome"])
        let reports = ShelfCleanupPolicy.diagnosticPaths(library: root, names: ["Google Chrome"])
        XCTAssertEqual(Set(reports.map { $0.0.lastPathComponent }), Set(reportNames.prefix(2)))
        let family = ShelfCleanupPolicy.familyPaths(library: root, id: "com.google.Chrome", names: ["Google Chrome"])
        XCTAssertEqual(family.map { $0.0.lastPathComponent }, ["com.google.Chrome.app.abcdefgh.plist"])
        let shared = ShelfCleanupPolicy.sharedPaths(homeLibrary: root, systemLibrary: URL(fileURLWithPath: "/Library"), id: "com.google.Chrome")
        XCTAssertEqual(shared.count, 3)
        XCTAssertTrue(shared.allSatisfy { $0.1.contains("manual review") })
        XCTAssertTrue(ShelfCleanupPolicy.sharedPaths(homeLibrary: root, systemLibrary: root, id: "com.google.Chrome.beta").isEmpty)
    }
    func testGroupAndEmbeddedDiscoveryAreReviewOnly() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let app = root.appendingPathComponent("Example.app")
        let ext = app.appendingPathComponent("Contents/PlugIns/Share.appex/Contents")
        try fm.createDirectory(at: ext, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.example.app.Share"], format: .xml, options: 0)
        try plist.write(to: ext.appendingPathComponent("Info.plist"))
        XCTAssertEqual(Set(ShelfCleanupPolicy.embeddedBundles(app: app, id: "com.example.app").keys), ["com.example.app.Share"])
        let groups = ShelfCleanupPolicy.groupPaths(library: root, groups: ["group.com.example.shared", "../invalid", "group.com.example.shared"])
        XCTAssertEqual(groups.count, 2)
        XCTAssertTrue(groups.allSatisfy { !ShelfCleanupPolicy.removableReason($0.1, application: false, cleanApp: true) })
        for reason in ["Name match — verify ownership", "Related identifier — verify ownership", "Vendor/product match — verify ownership", "Launch agent — protected", "Embedded extension com.example.app.Share", "Shared Google updater — manual review"] {
            XCTAssertFalse(ShelfCleanupPolicy.removableReason(reason, application: false, cleanApp: true))
        }
        XCTAssertTrue(ShelfCleanupPolicy.removableReason("Bundle identifier match", application: false, cleanApp: true))
        XCTAssertTrue(ShelfCleanupPolicy.removableReason("Application bundle", application: true, cleanApp: true))
    }
    func testDeepSearchBoundariesAndHiddenConfiguration() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let library = root.appendingPathComponent("Library")
        let files = ["Library/Application Support/vendor/tools/Example", "Library/Application Support/vendor/tools/ExampleOther", "Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments/com.example.app.sfl4", "Documents/Example", ".config/Example", ".example"]
        for name in files { try fm.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
        let paths = ShelfCleanupPolicy.extraPaths(library: library, home: root, id: "com.example.app", names: ["Example"]).map { $0.0.path }
        XCTAssertTrue(paths.contains(root.appendingPathComponent(files[0]).path))
        XCTAssertTrue(paths.contains(root.appendingPathComponent(files[2]).path))
        XCTAssertTrue(paths.contains(root.appendingPathComponent(files[4]).path))
        XCTAssertTrue(paths.contains(root.appendingPathComponent(files[5]).path))
        XCTAssertFalse(paths.contains(root.appendingPathComponent(files[1]).path))
        XCTAssertFalse(paths.contains(root.appendingPathComponent(files[3]).path))
    }
    func testDeepSearchRealFilesAndSymlinkBoundaries() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let library = root.appendingPathComponent("Library", isDirectory: true)
        let cache = library.appendingPathComponent("Caches", isDirectory: true)
        let support = library.appendingPathComponent("Application Support/vendor/tools", isDirectory: true)
        let recent = library.appendingPathComponent("Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments", isDirectory: true)
        let hidden = root.appendingPathComponent(".config", isDirectory: true)
        let outside = root.appendingPathComponent("Documents", isDirectory: true)
        for dir in [cache, support, recent, hidden, outside] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let expected = [support.appendingPathComponent("Example"), recent.appendingPathComponent("com.example.app.sfl4"), hidden.appendingPathComponent("Example")]
        for url in expected { try Data([1]).write(to: url) }
        try Data([2]).write(to: outside.appendingPathComponent("Example"))
        try Data([2]).write(to: recent.appendingPathComponent("com.example.app.beta.sfl4"))
        try fm.createSymbolicLink(at: cache.appendingPathComponent("Example"), withDestinationURL: outside.appendingPathComponent("Example"))
        try fm.createSymbolicLink(at: cache.appendingPathComponent("linked"), withDestinationURL: outside)
        let matches = ShelfCleanupPolicy.extraPaths(library: library, home: root, id: "com.example.app", names: ["Example"])
        XCTAssertEqual(Set(matches.map { $0.0.path }), Set(expected.map { $0.path }))
        XCTAssertTrue(matches.allSatisfy { !ShelfCleanupPolicy.removableReason($0.1, application: false, cleanApp: true) })
        XCTAssertEqual(matches.count, expected.count)
        XCTAssertTrue(ShelfCleanupPolicy.extraPaths(library: library, home: root, id: "com.example.app", names: ["Example"], limit: 0).isEmpty)
    }
    func testMeasurementReportsPartialAndCountsHardLinksOnce() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("file")
        try Data(repeating: 9, count: 8192).write(to: file)
        try fm.linkItem(at: file, to: root.appendingPathComponent("hard"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: file)
        var budget = 20
        let full = ShelfCleanupPolicy.measurement(root, budget: &budget)
        XCTAssertTrue(full.complete)
        XCTAssertEqual(full.logical, 8192)
        XCTAssertGreaterThanOrEqual(full.allocated, 0)
        budget = 1
        let partial = ShelfCleanupPolicy.measurement(root, budget: &budget)
        XCTAssertFalse(partial.complete)
        XCTAssertLessThanOrEqual(partial.logical, full.logical)
    }
    func testManualReviewPathsDoNotIncludeOtherProductsOrGroups() {
        let root = URL(fileURLWithPath: "/Users/example/Library")
        XCTAssertTrue(ShelfCleanupPolicy.manualProductPath(root.appendingPathComponent("Application Support/Code"), library: root, id: "com.microsoft.VSCode"))
        XCTAssertFalse(ShelfCleanupPolicy.manualProductPath(root.appendingPathComponent("Application Support/Code - Insiders"), library: root, id: "com.microsoft.VSCode"))
        XCTAssertFalse(ShelfCleanupPolicy.manualProductPath(root.appendingPathComponent("Caches/Google/Chrome"), library: root, id: "com.google.Chrome.beta"))
        XCTAssertFalse(ShelfCleanupPolicy.manualProductPath(root.appendingPathComponent("Caches/com.google.GoogleUpdater"), library: root, id: "com.google.Chrome"))
        XCTAssertFalse(ShelfCleanupPolicy.manualProductPath(root.appendingPathComponent("Group Containers/group.com.example.app"), library: root, id: "com.example.app"))
        XCTAssertTrue(ShelfCleanupPolicy.manualExtensionPath(root.appendingPathComponent("Containers/com.example.app.Share"), library: root, parentID: "com.example.app", childID: "com.example.app.Share"))
        XCTAssertFalse(ShelfCleanupPolicy.manualExtensionPath(root.appendingPathComponent("Containers/com.example.app.beta"), library: root, parentID: "com.example.app", childID: "com.example.app.beta"))
        XCTAssertFalse(ShelfCleanupPolicy.manualExtensionPath(root.appendingPathComponent("Group Containers/com.example.app.Share"), library: root, parentID: "com.example.app", childID: "com.example.app.Share"))
        XCTAssertFalse(ShelfCleanupPolicy.manualExtensionPath(root.appendingPathComponent("Containers/com.example.other.Share"), library: root, parentID: "com.example.app", childID: "com.example.other.Share"))
        XCTAssertTrue(ShelfCleanupPolicy.isManualReview("Manual review · Signed embedded extension"))
        XCTAssertFalse(ShelfCleanupPolicy.isManualReview("Shared app group — protected"))
    }
    func testRecentDocumentExactIdentifierOnly() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["com.example.app.sfl4", "com.example.app.beta.sfl4", "com.example.other.sfl4"] { try Data([1]).write(to: folder.appendingPathComponent(name)) }
        XCTAssertEqual(ShelfCleanupPolicy.recentDocumentPaths(library: root, id: "com.example.App").map { $0.0.lastPathComponent }, ["com.example.app.sfl4"])
    }

    func testBulkSelectionIncludesManualReviewButNeverProtected() {
        let identity = ShelfCleanupPolicy.Identity(device: 1, inode: 1, kind: "directory")
        func row(_ name: String, _ reason: String, _ locked: Bool) -> ShelfCleanupPolicy.Candidate {
            .init(url: URL(fileURLWithPath: "/tmp/" + name), identity: identity, reason: reason, bytes: 0, allocated: 0, sizeComplete: true, application: name == "Example.app", reviewOnly: locked)
        }
        let app = row("Example.app", "Application bundle", false)
        let extensionData = row("extension", "Manual review · Signed embedded extension", false)
        let group = row("group", "Shared app group — protected", true)
        let eligible = ShelfCleanupPolicy.selectableIDs([app, extensionData, group])
        XCTAssertEqual(eligible, [app.id, extensionData.id])
        XCTAssertFalse(ShelfCleanupPolicy.allSelected([app.id], eligible: eligible))
        XCTAssertEqual(ShelfCleanupPolicy.toggleAll([app.id], eligible: eligible), eligible)
        XCTAssertTrue(ShelfCleanupPolicy.allSelected(eligible, eligible: eligible))
        XCTAssertTrue(ShelfCleanupPolicy.toggleAll(eligible, eligible: eligible).isEmpty)
        XCTAssertFalse(ShelfCleanupPolicy.allSelected([], eligible: []))
        XCTAssertTrue(ShelfCleanupPolicy.toggleAll([group.id], eligible: []).isEmpty)
    }
    func testApplicationSelectionIsNotRegularFileSelection() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Example.app", isDirectory: true)
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        XCTAssertEqual(try app.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile, false)
        XCTAssertTrue(ShelfCleanupPolicy.isApplicationSelection([app], itemCount: 1))
        XCTAssertFalse(ShelfCleanupPolicy.isApplicationSelection([app], itemCount: 2))
        XCTAssertFalse(ShelfCleanupPolicy.isApplicationSelection([app, app], itemCount: 2))
        XCTAssertFalse(ShelfCleanupPolicy.isApplicationSelection([root.appendingPathComponent("file.pdf")], itemCount: 1))
        XCTAssertFalse(ShelfCleanupPolicy.isApplicationSelection([URL(string: "https://example.com/Example.app")!], itemCount: 1))
    }
    func testNewAppAndDuplicateRegistrationPermitBundleOnly() {
        let home = URL(fileURLWithPath: "/Users/example")
        let app = URL(fileURLWithPath: "/Applications/Android Studio.app")
        XCTAssertEqual(ShelfCleanupPolicy.appScope(app: app, registered: [], home: home), .bundleOnly)
        XCTAssertEqual(ShelfCleanupPolicy.appScope(app: app, registered: [app.path, "/Volumes/Installer/Android Studio.app"], home: home), .bundleOnly)
        XCTAssertEqual(ShelfCleanupPolicy.appScope(app: app, registered: [app.path], home: home), .relatedFiles)
        for value in ["/Volumes/Installer/Android Studio.app", "/Users/example/Downloads/Android Studio.app", "/Applications/Other.app/Contents/Android Studio.app"] {
            XCTAssertEqual(ShelfCleanupPolicy.appScope(app: URL(fileURLWithPath: value), registered: [], home: home), .rejected)
        }
        let mounted = URL(fileURLWithPath: "/Volumes/Installer/Android Studio.app")
        XCTAssertEqual(ShelfCleanupPolicy.appScope(app: mounted, registered: [mounted.path], home: home), .rejected)
    }
    func testAndroidStudioVersionedPathsExcludeSDKAndOtherProducts() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let good = ["Logs/Google/AndroidStudio2026.2.3", "Caches/Google/AndroidStudio2025.1", "Application Support/Google/AndroidStudio2026.2"]
        let other = ["Logs/Google/AndroidStudioPreview2026.2", "Logs/Google/AndroidStudio2026.2-backup", "Application Support/Google/Chrome", "Android/sdk", "Group Containers/AndroidStudio2026.2"]
        for path in good + other { try fm.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true) }
        let id = "com.google.android.studio"
        XCTAssertEqual(Set(ShelfCleanupPolicy.androidStudioPaths(library: root, id: id).map { $0.0.resolvingSymlinksInPath().standardizedFileURL.path }), Set(good.map { root.appendingPathComponent($0).resolvingSymlinksInPath().standardizedFileURL.path }))
        XCTAssertTrue(good.allSatisfy { ShelfCleanupPolicy.manualProductPath(root.appendingPathComponent($0), library: root, id: id) })
        XCTAssertTrue(other.allSatisfy { !ShelfCleanupPolicy.manualProductPath(root.appendingPathComponent($0), library: root, id: id) })
        XCTAssertTrue(ShelfCleanupPolicy.androidStudioPaths(library: root, id: id + ".beta").isEmpty)
        XCTAssertTrue(ShelfCleanupPolicy.androidStudioPaths(library: root, id: id, limit: 0).isEmpty)
    }
}
