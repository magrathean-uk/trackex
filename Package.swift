// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Trackex",
    platforms: [.iOS("26.4"), .watchOS("26.4"), .macOS(.v26)],
    products: [
        .library(name: "TrackexCore", targets: ["TrackexCore"]),
        .library(name: "TrackexDiagnostics", targets: ["TrackexDiagnostics"]),
        .library(name: "TrackexWatchSync", targets: ["TrackexWatchSync"]),
        .library(name: "TrackexStore", targets: ["TrackexStore"]),
        .library(name: "TrackexTracking", targets: ["TrackexTracking"]),
        .library(name: "TrackexHubClient", targets: ["TrackexHubClient"]),
        .library(name: "TrackexHistory", targets: ["TrackexHistory"]),
        .library(name: "TrackexImport", targets: ["TrackexImport"]),
        .library(name: "TrackexUI", targets: ["TrackexUI"]),
        .executable(name: "TrackexE2E", targets: ["TrackexE2E"])
    ],
    dependencies: [
        .package(path: "magra/app/MagraUI"),
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.9.0"),
        .package(url: "https://github.com/vincentneo/CoreGPX", exact: "0.9.4")
    ],
    targets: [
        .target(name: "TrackexCore"),
        .target(name: "TrackexDiagnostics", dependencies: ["TrackexCore"]),
        .target(name: "TrackexWatchSync", dependencies: ["TrackexCore"]),
        .target(name: "TrackexStore", dependencies: [
            "TrackexCore", .product(name: "GRDB", package: "GRDB.swift")
        ]),
        .target(name: "TrackexTracking", dependencies: ["TrackexCore", "TrackexDiagnostics"]),
        .target(name: "TrackexHubClient", dependencies: ["TrackexCore", "TrackexStore"]),
        .target(name: "TrackexHistory", dependencies: ["TrackexCore", "TrackexStore"]),
        .target(name: "TrackexImport", dependencies: [
            "TrackexCore", "TrackexStore", .product(name: "CoreGPX", package: "CoreGPX")
        ]),
        // MagraUI (the adopted magra kit) supports iOS and macOS only; watchOS uses TrackexUI's token mirror.
        .target(name: "TrackexUI", dependencies: [
            "TrackexCore", .product(name: "MagraUI", package: "MagraUI", condition: .when(platforms: [.iOS, .macOS]))
        ], resources: [.process("Resources")]),
        .executableTarget(name: "TrackexE2E", dependencies: ["TrackexCore", "TrackexStore", "TrackexHubClient"]),
        .testTarget(name: "TrackexCoreTests", dependencies: ["TrackexCore"]),
        .testTarget(name: "TrackexDiagnosticsTests", dependencies: ["TrackexDiagnostics"]),
        .testTarget(name: "TrackexWatchSyncTests", dependencies: ["TrackexWatchSync", "TrackexStore", "TrackexDiagnostics"]),
        .testTarget(name: "TrackexStoreTests", dependencies: ["TrackexStore"]),
        .testTarget(name: "TrackexTrackingTests", dependencies: ["TrackexTracking", "TrackexStore"]),
        .testTarget(name: "TrackexHubClientTests", dependencies: ["TrackexHubClient"]),
        .testTarget(name: "TrackexHistoryTests", dependencies: ["TrackexHistory", "TrackexImport"]),
        // GPX tests read synthetic files relative to #filePath.
        .testTarget(name: "TrackexImportTests", dependencies: ["TrackexImport"], exclude: ["Fixtures/gpx"]),
        .testTarget(name: "TrackexUITests", dependencies: ["TrackexUI"]),
        .testTarget(name: "TrackexE2ETests", dependencies: ["TrackexE2E", "TrackexCore"]),
        // v1.1 map-at-scale benchmark, phone side: skipped unless TRACKEX_V11_DIR is set (scripts/bench-v11-phone.sh).
        .testTarget(name: "TrackexBenchTests", dependencies: ["TrackexCore", "TrackexHubClient", "TrackexHistory", "TrackexUI"])
    ],
    swiftLanguageModes: [.v6]
)
