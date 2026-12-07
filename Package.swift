// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ShelfDemo",
    defaultLocalization: "en",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.4"),
    ],
    targets: [
        .target(name: "ShelfMediaCore", path: "Sources/ShelfMediaCore"),
        .executableTarget(name: "DropShelfMediaWorker", dependencies: ["ShelfMediaCore"], path: "Sources/DropShelfMediaWorker"),
        .target(name: "CompositorSelection", path: "Sources/CompositorSelection", publicHeadersPath: "include"),
        .target(name: "ArchiveBridge", path: "Sources/ArchiveBridge", publicHeadersPath: "include"),
        .executableTarget(
            name: "ShelfDemo",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle"),
                "CompositorSelection",
                "ArchiveBridge",
                "ShelfMediaCore",
            ],
            path: "Sources/ShelfDemo",
            // The .icns is consumed only by the packaged .app bundle (copied
            // by scripts/build-dmg.sh). Excluding it here keeps SwiftPM
            // quiet and avoids embedding it in the SPM module's bundle.
            exclude: ["Resources/AppIcon.icns"],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: [.define("DROPSHELF_PUBLIC_RELEASE")]
        ),
        .testTarget(
            name: "ShelfDemoTests",
            dependencies: ["ShelfDemo", "ShelfMediaCore"],
            path: "Tests/ShelfDemoTests"
        ),
    ]
)
