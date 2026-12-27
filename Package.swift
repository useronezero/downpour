// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Downpour",
    platforms: [.macOS(.v14)],
    targets: [
        // The engine. No UI, so it can be tested from the command line.
        .target(name: "DownpourCore", dependencies: ["CurlShim"]),
        // A thin layer over the libcurl that comes with macOS, for FTP.
        .target(name: "CurlShim", linkerSettings: [.linkedLibrary("curl")]),
        // The Mac app.
        .executableTarget(name: "Downpour", dependencies: ["DownpourCore"]),
        // The tiny helper that browsers launch to talk to the app.
        .executableTarget(name: "DownpourHost"),
        // Command-line front end used by the test suite.
        .executableTarget(name: "downpour-cli", dependencies: ["DownpourCore"]),
        .testTarget(name: "DownpourCoreTests", dependencies: ["DownpourCore"]),
    ]
)
