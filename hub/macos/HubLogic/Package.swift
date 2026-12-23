// swift-tools-version: 6.4
import PackageDescription

// Host tests for the Mac Hub menu app's logic (the menu plan, the refresh gate and the pairing window's
// state). The files are the app's own, linked, so the tests cover what ships. The app itself is built by
// `hub/scripts/build-macos.sh` with swiftc and has no UI tests.
let package = Package(
    name: "HubLogic",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "HubLogic"),
        .testTarget(name: "HubLogicTests", dependencies: ["HubLogic"])
    ],
    swiftLanguageModes: [.v6]
)
