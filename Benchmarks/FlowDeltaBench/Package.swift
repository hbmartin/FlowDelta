// swift-tools-version: 6.2

import PackageDescription

/// The benchmark package resolves separately from FlowDelta, so its dependencies never reach the main package or the
/// hosts that embed it. It builds FlowDelta from this checkout by path.
let package = Package(
    name: "FlowDeltaBench",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "flowdelta-bench", targets: ["FlowDeltaBenchCLI"]),
        .library(name: "FlowDeltaBenchKit", targets: ["FlowDeltaBenchKit"])
    ],
    dependencies: [
        .package(name: "FlowDelta", path: "../.."),
        .package(url: "https://github.com/apple/swift-argument-parser.git", "1.5.0" ..< "2.0.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0" ..< "5.0.0")
    ],
    targets: [
        .target(
            name: "FlowDeltaBenchKit",
            dependencies: [
                .product(name: "FlowDeltaAnalysis", package: "FlowDelta"),
                .product(name: "FlowDeltaCore", package: "FlowDelta"),
                .product(name: "FlowDeltaExport", package: "FlowDelta"),
                .product(name: "FlowDeltaGit", package: "FlowDelta"),
                .product(name: "Crypto", package: "swift-crypto")
            ]
        ),
        .target(
            name: "FlowDeltaBenchCommands",
            dependencies: [
                "FlowDeltaBenchKit",
                .product(name: "ArgumentParser", package: "swift-argument-parser")
            ]
        ),
        .executableTarget(name: "FlowDeltaBenchCLI", dependencies: ["FlowDeltaBenchCommands"]),
        .testTarget(
            name: "FlowDeltaBenchTests",
            dependencies: [
                "FlowDeltaBenchCommands",
                "FlowDeltaBenchKit",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "FlowDeltaCore", package: "FlowDelta")
            ]
        )
    ],
    swiftLanguageModes: [.v6]
)
