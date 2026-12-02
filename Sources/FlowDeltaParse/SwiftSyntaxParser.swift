import FlowDeltaCore
import Foundation
#if canImport(OSLog)
    import OSLog
#endif
import SwiftTreeSitter
import TreeSitterGo
import TreeSitterJavaScript
import TreeSitterPython
import TreeSitterSwift
import TreeSitterTSX
import TreeSitterTypeScript

public enum SourceSyntaxParserError: Error, Equatable {
    case parserInitialization
    case nodeLimitExceeded(limit: Int)
    case languageMismatch(expected: SourceLanguage, actual: SourceLanguage)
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
        var nodeCount = 0
        var errorCount = 0
        let normalized = try normalize(
            root,
            fieldName: nil,
            identity: SyntaxIdentityContext(path: snapshot.path, ancestry: []),
            index: index,
            nodeCount: &nodeCount,
            errorCount: &errorCount,
            limit: limits.maximumSyntaxNodesPerFile
        )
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
        }
    }

    private func normalize(
        _ node: Node,
        fieldName: String?,
        identity: SyntaxIdentityContext,
        index: SourceIndex,
        nodeCount: inout Int,
        errorCount: inout Int,
        limit: Int
    ) throws -> SyntaxNode {
        nodeCount += 1
        guard nodeCount <= limit else {
            throw SourceSyntaxParserError.nodeLimitExceeded(limit: limit)
        }
        if node.hasError || node.isMissing {
            errorCount += 1
        }

        var children: [SyntaxNode] = []
        children.reserveCapacity(node.childCount)
        for childIndex in 0 ..< node.childCount {
            guard let child = node.child(at: childIndex) else { continue }
            try children.append(normalize(
                child,
                fieldName: node.fieldNameForChild(at: childIndex),
                identity: identity.appending(childIndex),
                index: index,
                nodeCount: &nodeCount,
                errorCount: &errorCount,
                limit: limit
            ))
        }

        let rawKind = node.nodeType ?? "unknown"
        let rawText = index.substring(node.range)
        // tree-sitter-swift 0.7.3 parses `defer { ... }` as a call expression
        // whose callee is the identifier "defer". Promote that unambiguous
        // grammar gap (and its error-recovery form) into FlowDelta's IR.
        let trimmedText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isDeferCall = rawKind == "call_expression"
            && children.first(where: { $0.kind == "simple_identifier" })?.text == "defer"
        let isRecoveredDefer = rawKind == "ERROR" && trimmedText.hasPrefix("defer")
        let kind = isDeferCall || isRecoveredDefer ? "defer_statement" : rawKind
        let range = index.sourceRange(node.range)
        return SyntaxNode(
            id: StableID(
                namespace: "syntax",
                components: [
                    identity.path,
                    kind,
                    String(range.start.utf16Offset),
                    String(range.end.utf16Offset),
                    fieldName ?? "",
                    identity.ancestry.map(String.init).joined(separator: ".")
                ]
            ),
            kind: kind,
            fieldName: fieldName,
            range: range,
            text: rawText,
            isNamed: node.isNamed,
            isMissing: node.isMissing,
            hasError: node.hasError,
            children: children
        )
    }
}

private struct SyntaxIdentityContext {
    let path: String
    let ancestry: [Int]

    func appending(_ childIndex: Int) -> SyntaxIdentityContext {
        SyntaxIdentityContext(path: path, ancestry: ancestry + [childIndex])
    }
}
