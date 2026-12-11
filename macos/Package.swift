// swift-tools-version: 6.0
//
// Layer 1 — the macOS agent. TidegateCore is deliberately dependency-free,
// and everything that needs root sits behind a protocol, so it can be
// unit-tested without root, without pf, and without a daemon running.

import PackageDescription

let package = Package(
    name: "Tidegate",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "TidegateCore"),
        .executableTarget(name: "tidegatectl", dependencies: ["TidegateCore"]),
        .testTarget(
            name: "TidegateCoreTests",
            dependencies: ["TidegateCore"]
        ),
    ]
)
