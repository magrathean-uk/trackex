// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "MagraUI",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "MagraUI", targets: ["MagraUI"])],
    targets: [
        .target(name: "MagraUI"),
        .executableTarget(name: "MagraSnapshots", dependencies: ["MagraUI"]),
    ]
)
