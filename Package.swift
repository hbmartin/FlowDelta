// swift-tools-version: 6.2

import PackageDescription

// The AppKit review (FlowDeltaUI), its reference app and their tests build only on macOS, as do HighlightKit and
// SnapshotTesting, which only they use. Every other library, the flowdelta CLI and their tests also build on Linux.
// The manifest is evaluated on the host, so `os(macOS)` selects the macOS graph.

var products: [Product] = [
    .library(name: "FlowDeltaCore", targets: ["FlowDeltaCore"]),
    .library(name: "FlowDeltaAnalysis", targets: ["FlowDeltaAnalysis"]),
    .library(name: "FlowDeltaGit", targets: ["FlowDeltaGit"]),
    .library(name: "FlowDeltaExport", targets: ["FlowDeltaExport"]),
    .library(name: "FlowDeltaLayout", targets: ["FlowDeltaLayout"]),
    // Reads SCIP indexes, such as scip-go's and rust-analyzer's, into call-graph enrichment; pure Swift.
    .library(name: "FlowDeltaSCIP", targets: ["FlowDeltaSCIP"])
]
#if os(macOS)
    products.append(.library(name: "FlowDeltaUI", targets: ["FlowDeltaUI"]))
#endif
products.append(.executable(name: "flowdelta", targets: ["FlowDeltaCLI"]))
#if os(macOS)
    products.append(.executable(name: "FlowDeltaReference", targets: ["FlowDeltaReference"]))
#endif

var dependencies: [Package.Dependency] = [
    // Upstream deleted the 0.25.0 tag. 0.10.0 is that commit plus additive API; the grammars accept it.
    .package(url: "https://github.com/ChimeHQ/SwiftTreeSitter.git", exact: "0.10.0"),
    // The plain 0.7.3 tag omits generated parser.c. Pin its paired,
    // source-complete 0.7.3 release commit instead.
    .package(
        url: "https://github.com/alex-pinkus/tree-sitter-swift.git",
        exact: "0.7.3-with-generated-files"
    ),
    .package(url: "https://github.com/tree-sitter/tree-sitter-javascript.git", exact: "0.23.1"),
    .package(url: "https://github.com/tree-sitter/tree-sitter-typescript.git", exact: "0.23.2"),
    .package(url: "https://github.com/tree-sitter/tree-sitter-python.git", exact: "0.23.6"),
    // Go 0.25.0 wraps block and case statements in `statement_list`, which `LanguageProfile.flattenedKinds` splices
    // out, and reads `F[T](x)` as an index expression; its manifest lists no scanner, and Go needs none.
    .package(url: "https://github.com/tree-sitter/tree-sitter-go.git", exact: "0.25.0"),
    // Rust 0.24.2's manifest lists its external scanner explicitly, so it builds as a dependency.
    .package(url: "https://github.com/tree-sitter/tree-sitter-rust.git", exact: "0.24.2"),
    // GitX can still select its pre-1.0 release, while the separately resolved
    // IndexStoreDB extension is free to select its required 1.x release.
    .package(url: "https://github.com/apple/swift-argument-parser.git", "0.4.3" ..< "2.0.0")
]
#if os(macOS)
    dependencies += [
        .package(url: "https://github.com/hbmartin/HighlightKit.git", exact: "0.3.0"),
        .package(url: "https://github.com/pointfreeco/swift-snapshot-testing.git", exact: "1.19.7")
    ]
#endif

var targets: [Target] = [
    .target(
        name: "FlowDeltaCore",
        dependencies: [
            .product(name: "SwiftTreeSitter", package: "SwiftTreeSitter"),
            .product(name: "TreeSitterSwift", package: "tree-sitter-swift"),
            .product(name: "TreeSitterJavaScript", package: "tree-sitter-javascript"),
            .product(name: "TreeSitterTypeScript", package: "tree-sitter-typescript"),
            .product(name: "TreeSitterPython", package: "tree-sitter-python"),
            .product(name: "TreeSitterRust", package: "tree-sitter-rust")
        ]
    ),
    .target(
        name: "FlowDeltaParse",
        dependencies: [
            "FlowDeltaCore",
            .product(name: "SwiftTreeSitter", package: "SwiftTreeSitter"),
            .product(name: "TreeSitterSwift", package: "tree-sitter-swift"),
            .product(name: "TreeSitterJavaScript", package: "tree-sitter-javascript"),
            .product(name: "TreeSitterTypeScript", package: "tree-sitter-typescript"),
            .product(name: "TreeSitterPython", package: "tree-sitter-python"),
            .product(name: "TreeSitterGo", package: "tree-sitter-go"),
            .product(name: "TreeSitterRust", package: "tree-sitter-rust")
        ]
    ),
    .target(name: "FlowDeltaMatch", dependencies: ["FlowDeltaCore"]),
    .target(
        name: "FlowDeltaFlow",
        dependencies: ["FlowDeltaCore", "FlowDeltaParse", "FlowDeltaMatch"]
    ),
    .target(
        name: "FlowDeltaAnalysis",
        dependencies: ["FlowDeltaCore", "FlowDeltaParse", "FlowDeltaMatch", "FlowDeltaFlow"]
    ),
    .target(name: "FlowDeltaGit", dependencies: ["FlowDeltaCore"]),
    .target(name: "FlowDeltaExport", dependencies: ["FlowDeltaCore"]),
    .target(name: "FlowDeltaLayout", dependencies: ["FlowDeltaCore"]),
    .target(name: "FlowDeltaSCIP", dependencies: ["FlowDeltaCore", "FlowDeltaParse"]),
    .target(name: "FlowDeltaFileAccess"),
    .target(
        name: "FlowDeltaCommandLine",
        dependencies: [
            "FlowDeltaAnalysis",
            "FlowDeltaCore",
            "FlowDeltaExport",
            "FlowDeltaFileAccess",
            "FlowDeltaGit",
            "FlowDeltaSCIP",
            .product(name: "ArgumentParser", package: "swift-argument-parser")
        ]
    ),
    .executableTarget(name: "FlowDeltaCLI", dependencies: ["FlowDeltaCommandLine"]),
    .testTarget(name: "FlowDeltaCoreTests", dependencies: ["FlowDeltaCore"]),
    .testTarget(
        name: "FlowDeltaAnalysisTests",
        dependencies: [
            "FlowDeltaCore",
            "FlowDeltaParse",
            "FlowDeltaMatch",
            "FlowDeltaFlow",
            "FlowDeltaAnalysis",
            "FlowDeltaLayout"
        ],
        resources: [.copy("Fixtures")]
    ),
    .testTarget(
        name: "FlowDeltaLayoutTests",
        dependencies: ["FlowDeltaCore", "FlowDeltaLayout"]
    ),
    .testTarget(
        name: "FlowDeltaSCIPTests",
        dependencies: ["FlowDeltaCore", "FlowDeltaAnalysis", "FlowDeltaSCIP"],
        resources: [.copy("Fixtures")]
    ),
    .testTarget(
        name: "FlowDeltaGitTests",
        dependencies: ["FlowDeltaCore", "FlowDeltaGit"]
    ),
    .testTarget(
        name: "FlowDeltaExportTests",
        dependencies: ["FlowDeltaCore", "FlowDeltaExport"],
        resources: [.copy("Fixtures")]
    ),
    .testTarget(
        name: "FlowDeltaCLITests",
        dependencies: [
            "FlowDeltaCommandLine",
            "FlowDeltaCore",
            "FlowDeltaExport",
            .product(name: "ArgumentParser", package: "swift-argument-parser")
        ]
    )
]
#if os(macOS)
    targets += [
        .target(
            name: "FlowDeltaUI",
            dependencies: [
                "FlowDeltaCore",
                "FlowDeltaLayout",
                .product(name: "HighlightKit", package: "HighlightKit")
            ]
        ),
        .executableTarget(
            name: "FlowDeltaReference",
            dependencies: [
                "FlowDeltaAnalysis",
                "FlowDeltaCore",
                "FlowDeltaGit",
                "FlowDeltaLayout",
                "FlowDeltaUI"
            ]
        ),
        .testTarget(
            name: "FlowDeltaUITests",
            dependencies: [
                "FlowDeltaAnalysis",
                "FlowDeltaCore",
                "FlowDeltaLayout",
                "FlowDeltaUI",
                .product(name: "SnapshotTesting", package: "swift-snapshot-testing")
            ],
            resources: [.copy("__Snapshots__")]
        )
    ]
#endif

let package = Package(
    name: "FlowDelta",
    platforms: [
        .macOS(.v15)
    ],
    products: products,
    dependencies: dependencies,
    targets: targets,
    swiftLanguageModes: [.v6]
)
