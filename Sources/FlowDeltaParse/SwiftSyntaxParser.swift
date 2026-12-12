import FlowDeltaCore
import Foundation
#if canImport(OSLog)
    import OSLog
#endif
import SwiftTreeSitter
import TreeSitterGo
import TreeSitterJavaScript
import TreeSitterPython
import TreeSitterRust
import TreeSitterSwift
import TreeSitterTSX
import TreeSitterTypeScript

public enum SourceSyntaxParserError: Error, Equatable {
    case parserInitialization
    case nodeLimitExceeded(limit: Int)
    case languageMismatch(expected: SourceLanguage, actual: SourceLanguage)
    /// The file nests syntax nodes deeper than `limit`, `AnalysisLimits.maximumSyntaxDepth`.
    case nestingLimitExceeded(limit: Int)
}

/// The runtime rejected a grammar bundled with the package.
public enum BundledGrammarSetupError: Error, Equatable {
    /// Includes the selected grammar identifier for programmatic handling.
    /// The upstream `detail` is diagnostic text that can change between dependency versions.
    /// Equality compares both values.
    case rejected(grammar: String, detail: String)
}

public typealias SwiftSyntaxParserError = SourceSyntaxParserError

public struct SwiftSyntaxParser: Sendable {
    public init() {}

    public func parse(
        _ snapshot: SourceSnapshot,
        limits: AnalysisLimits = .default
    ) throws -> SyntaxTree {
        guard snapshot.language == .swift else {
            throw SourceSyntaxParserError.languageMismatch(expected: .swift, actual: snapshot.language)
        }
        return try SourceSyntaxParser().parse(snapshot, limits: limits)
    }
}

public struct SourceSyntaxParser: Sendable {
    private static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "Parse")

    public init() {}

    /// Parses `snapshot` into FlowDelta's syntax tree.
    ///
    /// Throws `SourceSyntaxParserError.nodeLimitExceeded` for a file with more nodes than `limits` allows, and
    /// `.nestingLimitExceeded` for one nested deeper than `AnalysisLimits.maximumSyntaxDepth`. Converting the tree
    /// uses no recursion, so even far deeper input fails this way on a thread with a small stack.
    public func parse(
        _ snapshot: SourceSnapshot,
        limits: AnalysisLimits = .default
    ) throws -> SyntaxTree {
        let parser = Parser()
        try configureGrammar(for: snapshot, using: parser.setLanguage)
        guard let mutableTree = parser.parse(snapshot.text), let root = mutableTree.rootNode else {
            throw SourceSyntaxParserError.parserInitialization
        }

        let index = SourceIndex(snapshot.text)
        let profile = LanguageProfile.profile(for: snapshot.language)
        var conversion = SyntaxConversion(
            path: snapshot.path,
            index: index,
            nodeLimit: limits.maximumSyntaxNodesPerFile,
            depthLimit: AnalysisLimits.maximumSyntaxDepth,
            flattenedKinds: profile.flattenedKinds,
            leafKinds: profile.leafKinds
        )
        let normalized = try conversion.convert(root)
        MemberImports.recordModuleFacts(for: snapshot, from: root)
        let nodeCount = conversion.nodeCount
        let errorCount = conversion.errorCount
        Self.logger.debug(
            "Parsed \(snapshot.path, privacy: .public): \(nodeCount) nodes, \(errorCount) error nodes"
        )
        return SyntaxTree(snapshot: snapshot, root: normalized, errorCount: errorCount)
    }

    package func configureGrammar(for snapshot: SourceSnapshot, using setLanguage: (Language) throws -> Void) throws {
        let grammar = grammar(for: snapshot)
        do {
            try setLanguage(grammar.language)
        } catch let error where !(error is CancellationError) {
            throw BundledGrammarSetupError.rejected(grammar: grammar.name, detail: String(describing: error))
        }
    }

    private func grammar(for snapshot: SourceSnapshot) -> (name: String, language: Language) {
        switch snapshot.language {
        case .swift:
            ("swift", Language(language: tree_sitter_swift()))
        case .typescript where snapshot.path.lowercased().hasSuffix(".tsx"):
            ("tsx", Language(language: tree_sitter_tsx()))
        case .typescript:
            ("typescript", Language(language: tree_sitter_typescript()))
        case .javascript:
            ("javascript", Language(language: tree_sitter_javascript()))
        case .python:
            ("python", Language(language: tree_sitter_python()))
        case .go:
            ("go", Language(language: tree_sitter_go()))
        case .rust:
            ("rust", Language(language: tree_sitter_rust()))
        }
    }
}
