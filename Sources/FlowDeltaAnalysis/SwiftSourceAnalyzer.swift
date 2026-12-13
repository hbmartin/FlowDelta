import FlowDeltaCore
import FlowDeltaFlow
import FlowDeltaParse
import Foundation
#if canImport(OSLog)
    import OSLog
#endif

public struct SourceFileAnalysis: Sendable, Hashable {
    public let tree: SyntaxTree
    public let entities: [SourceEntity]
    public let graphs: [StableID: ControlFlowGraph]
    public let dataGraphs: [StableID: DataFlowGraph]
    public let diagnostics: [AnalysisDiagnostic]

    public init(
        tree: SyntaxTree,
        entities: [SourceEntity],
        graphs: [StableID: ControlFlowGraph],
        dataGraphs: [StableID: DataFlowGraph] = [:],
        diagnostics: [AnalysisDiagnostic]
    ) {
        self.tree = tree
        self.entities = entities
        self.graphs = graphs
        self.dataGraphs = dataGraphs
        self.diagnostics = diagnostics
    }
}

public typealias SwiftFileAnalysis = SourceFileAnalysis

public struct SwiftSourceAnalyzer: Sendable {
    public init() {}

    /// `SourceAnalyzer.analyze` for a Swift snapshot, which also runs on a thread with a deep stack. Throws
    /// `SourceSyntaxParserError.languageMismatch` for a snapshot in another language.
    public func analyze(
        _ snapshot: SourceSnapshot,
        limits: AnalysisLimits = .default
    ) throws -> SwiftFileAnalysis {
        guard snapshot.language == .swift else {
            throw SourceSyntaxParserError.languageMismatch(expected: .swift, actual: snapshot.language)
        }
        return try SourceAnalyzer().analyze(snapshot, limits: limits)
    }
}

public struct SourceAnalyzer: Sendable {
    private static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "Analysis")
    private let parser: SourceSyntaxParser
    private let extractor: SourceEntityExtractor
    private let flowBuilder: SourceControlFlowBuilder
    private let defUseBuilder: DefUseBuilder

    public init() {
        parser = SourceSyntaxParser()
        extractor = SourceEntityExtractor()
        flowBuilder = SourceControlFlowBuilder()
        defUseBuilder = DefUseBuilder()
    }

    /// Parses a snapshot, extracts its entities and builds flow graphs for every callable. A revision analysis
    /// builds graphs only for the callables that changed; this builds them all.
    ///
    /// A callable with more body syntax nodes than `limits.maximumSyntaxNodesPerEntity`, or a graph over a flow
    /// limit, is skipped with a `.resourceLimit` warning.
    ///
    /// The analysis runs on a thread with a deep stack, `DeepStack.run`, and blocks the calling thread until it
    /// ends, so a file nested as deep as `AnalysisLimits.maximumSyntaxDepth` analyzes on any calling thread.
    public func analyze(
        _ snapshot: SourceSnapshot,
        limits: AnalysisLimits = .default
    ) throws -> SourceFileAnalysis {
        try DeepStack.run { try analyzeOnThisThread(snapshot, limits: limits) }
    }

    /// `analyze` on the calling thread.
    private func analyzeOnThisThread(_ snapshot: SourceSnapshot, limits: AnalysisLimits) throws -> SourceFileAnalysis {
        let parsed = try parse(snapshot, limits: limits)
        var graphs: [StableID: ControlFlowGraph] = [:]
        var dataGraphs: [StableID: DataFlowGraph] = [:]
        var diagnostics = parsed.diagnostics
        for entity in parsed.entities where Self.buildsFlow(for: entity) {
            try Task.checkCancellation()
            let size = Self.syntaxNodeCount(of: entity.body)
            guard size <= limits.maximumSyntaxNodesPerEntity else {
                diagnostics.append(AnalysisDiagnostic(
                    severity: .warning,
                    code: .resourceLimit,
                    message: "Skipped flow graph for \(entity.qualifiedName): \(size) body syntax nodes exceed the limit of \(limits.maximumSyntaxNodesPerEntity).",
                    path: entity.path,
                    range: entity.range
                ))
                continue
            }
            let flow = try flow(for: entity, language: snapshot.language, limits: limits, rustFacts: snapshot.rustFacts)
            if let graph = flow.graph {
                graphs[entity.id] = graph
                dataGraphs[entity.id] = flow.dataGraph
            }
            if let diagnostic = flow.diagnostic {
                diagnostics.append(diagnostic)
            }
        }
        Self.logger.debug("Completed source analysis for \(snapshot.path, privacy: .public)")
        return SourceFileAnalysis(
            tree: parsed.tree,
            entities: parsed.entities,
            graphs: graphs,
            dataGraphs: dataGraphs,
            diagnostics: diagnostics
        )
    }

    /// Parses a snapshot and extracts its entities without building any flow graph. The analysis has no graphs;
    /// its diagnostics report a partial parse.
    func parse(_ snapshot: SourceSnapshot, limits: AnalysisLimits) throws -> SourceFileAnalysis {
        let tree = try parser.parse(snapshot, limits: limits)
        let entities = extractor.entities(in: tree)
        var diagnostics: [AnalysisDiagnostic] = []
        if tree.errorCount > 0 {
            diagnostics.append(AnalysisDiagnostic(
                severity: .warning,
                code: .partialParse,
                message: "\(snapshot.language.displayName) parsed with \(tree.errorCount) recoverable syntax error node(s).",
                path: snapshot.path
            ))
        }
        return SourceFileAnalysis(tree: tree, entities: entities, graphs: [:], diagnostics: diagnostics)
    }

    /// The number of nodes in the subtree at `root`, counting `root`.
    static func syntaxNodeCount(of root: SyntaxNode) -> Int {
        var count = 0
        var pending = [root]
        while let node = pending.popLast() {
            count += 1
            pending.append(contentsOf: node.children)
        }
        return count
    }

    /// Whether `entity` gets flow graphs: a callable with a body rather than a bare signature.
    static func buildsFlow(for entity: SourceEntity) -> Bool {
        supportsFlow(entity.kind) && entity.body.kind != "method_signature"
    }

    /// Builds an entity's control flow graph and the def-use graph over it. A graph over a flow limit is skipped
    /// with a `.resourceLimit` warning instead.
    func flow(
        for entity: SourceEntity,
        language: SourceLanguage,
        limits: AnalysisLimits,
        rustFacts: RustModules.FileFacts? = nil
    ) throws -> EntityFlow {
        do {
            let graph = try flowBuilder.build(for: entity, language: language, limits: limits, rustFacts: rustFacts)
            let dataGraph = defUseBuilder.build(for: entity, graph: graph, language: language)
            return EntityFlow(graph: graph, dataGraph: dataGraph, diagnostic: nil)
        } catch let error as ControlFlowBuilderError {
            return EntityFlow(graph: nil, dataGraph: nil, diagnostic: AnalysisDiagnostic(
                severity: .warning,
                code: .resourceLimit,
                message: "Skipped flow graph for \(entity.qualifiedName): \(String(describing: error)).",
                path: entity.path,
                range: entity.range
            ))
        }
    }

    /// Whether entities of this kind are callables, which have flow graphs and function deltas.
    static func supportsFlow(_ kind: EntityKind?) -> Bool {
        switch kind {
        case .function, .method, .initializer, .deinitializer, .subscriptDeclaration, .operatorDeclaration:
            true
        case .type, .typeExtension, .topLevelBinding, nil:
            false
        }
    }
}

/// An entity's flow graphs, or the diagnostic that explains why it has none.
struct EntityFlow: Sendable {
    let graph: ControlFlowGraph?
    let dataGraph: DataFlowGraph?
    let diagnostic: AnalysisDiagnostic?
}
