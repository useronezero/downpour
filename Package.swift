// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Downpour",
    platforms: [.macOS(.v14)],
    targets: [
        // The engine. No UI, so it can be tested from the command line.
        .target(name: "DownpourCore", dependencies: ["CurlShim", "SealShim"]),
        // A thin layer over the libcurl that comes with macOS, for FTP.
        .target(name: "CurlShim", linkerSettings: [.linkedLibrary("curl")]),
        // TLS without a socket, for the engine's own connections.
        .target(name: "SealShim", linkerSettings: [.linkedFramework("Security")]),
        // A small JavaScript engine, for the puzzles on YouTube's pages. The video engine starts it as a program.
        // This is QuickJS-ng 0.19.0 as it comes, without its tests and documentation (Vendor/quickjs/LICENSE).
        .executableTarget(name: "qjs", path: "Vendor/quickjs", exclude: ["LICENSE"], publicHeadersPath: ".",
                          cSettings: [.define("_GNU_SOURCE"), .define("QJS_BUILD_LIBC"), .define("QUICKJS_NG_BUILD"), .unsafeFlags(["-O2", "-std=gnu11", "-funsigned-char", "-fwrapv", "-w"])]),
        // The Mac app.
        .executableTarget(name: "Downpour", dependencies: ["DownpourCore"]),
        // The tiny helper that browsers launch to talk to the app.
        .executableTarget(name: "DownpourHost"),
        // Command-line front end used by the test suite.
        .executableTarget(name: "downpour-cli", dependencies: ["DownpourCore"]),
        .testTarget(name: "DownpourCoreTests", dependencies: ["DownpourCore"]),
    ]
)
