import FlowDeltaCore
import Foundation

/// Enriches a call graph with the calls SCIP indexes record, such as those `scip-go` and `rust-analyzer scip`
/// write for Go and Rust.
///
/// An index describes one revision, the target: only nodes the target has are read, and a document is read only
/// when its text in the target is given. A callable symbol's definition locates the innermost node of its file
/// whose range holds it and whose simple name is the symbol's. A reference to a callable symbol is a call when its
/// range is the callee of a call that the target's Go or Rust syntax parses, and its spelling names the symbol or
/// an alias the source establishes; its caller is the innermost node that holds it, and its callee the node its
/// definition located, or else the external node of its name when the definition lies outside the graph's files. A
/// definition in a graph's file that locates no single node makes its calls uncertain, which protects the caller's
/// edges of that name. The calls merge as `IndexedCallMerge` describes, all of them `.index`.
///
/// A document in a language other than Go and Rust has no call syntax to match its references against, and is
/// skipped as unsupported. A document whose callable definitions do not spell their symbols' names at their ranges
/// was indexed from other text, and is skipped as stale. The definitions of a skipped document make their calls
/// uncertain.
public struct SCIPCallGraphEnricher: CallGraphEnriching {
    /// An index's bytes, and the directory of the repository its documents' paths are relative to: empty for the
    /// repository's root.
    public struct Index: Sendable {
        public let data: Data
        public let root: String

        public init(data: Data, root: String = "") {
            self.data = data
            self.root = root
        }
    }

    public struct Enrichment: Sendable {
        public let graph: CallGraph
        /// The documents left unread, by path.
        public let skippedDocuments: [SCIPSkippedDocument]
    }

    private let indexes: [Index]
    private let sources: [String: String]

    /// An enricher that reads `indexes` against `sources`, each target text by its repository-relative path.
    public init(indexes: [Index], sources: [String: String]) {
        self.indexes = indexes
        self.sources = sources
    }

    /// `enrichment(of:)`'s graph. The enricher reads the texts it was given, not `sourceFiles`.
    public func enrich(_ graph: CallGraph, sourceFiles _: [String]) throws -> CallGraph {
        try enrichment(of: graph).graph
    }

    public func enrichment(of graph: CallGraph) throws -> Enrichment {
        let nodes = NodeLocator(graph)
        var skipped: [SCIPSkippedDocument] = []
        var documents: [ReadDocument] = []
        var unavailable: Set<String> = []
        var callSyntax: [String: SCIPCallSyntax] = [:]
        for index in indexes {
            let decoded = try SCIPIndex(decoding: index.data) { nodes.hasFile(Self.path(index.root, $0)) }
            for document in decoded.documents {
                let path = Self.path(index.root, document.relativePath)
                guard SCIPCallSyntax.supports(path: path) else {
                    unavailable.formUnion(document.definedSymbols)
                    skipped.append(SCIPSkippedDocument(path: path, reason: .unsupportedLanguage))
                    continue
                }
                guard let source = sources[path] else {
                    unavailable.formUnion(document.definedSymbols)
                    skipped.append(SCIPSkippedDocument(path: path, reason: .missingSource))
                    continue
                }
                var symbols = SymbolCache()
                let text = SCIPSourceText(source)
                guard let encoding = Self.verifiedEncoding(of: document, in: text, symbols: &symbols) else {
                    unavailable.formUnion(document.definedSymbols)
                    skipped.append(SCIPSkippedDocument(path: path, reason: .stale))
                    continue
                }
                if callSyntax[path] == nil {
                    callSyntax[path] = try SCIPCallSyntax(source: source, path: path)
                }
                guard let syntax = callSyntax[path] else { continue }
                documents.append(ReadDocument(
                    path: path,
                    document: document,
                    text: text,
                    encoding: encoding,
                    syntax: syntax
                ))
            }
        }
        documents.sort { $0.path < $1.path }
        var calls = CallCollector(graph: graph, nodes: nodes, unavailable: unavailable)
        for document in documents {
            calls.readDefinitions(in: document)
        }
        for document in documents {
            calls.readCalls(in: document)
        }
        let merged = IndexedCallMerge.mergeVerifiedTarget(
            calls.verifiedCalls, into: graph, addedNodes: calls.addedNodes, replacingEdges: calls.replacingEdges
        )
        return Enrichment(
            graph: merged,
            skippedDocuments: skipped.sorted { ($0.path, $0.reason.rawValue) < ($1.path, $1.reason.rawValue) }
        )
    }

    /// The repository-relative path of a document's path below `root`.
    static func path(_ root: String, _ relative: String) -> String {
        let trimmedRoot = root.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
        let trimmed = relative.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
        return trimmedRoot.isEmpty ? trimmed : trimmedRoot + "/" + trimmed
    }

    /// The encoding in which every callable definition of `document` spells its symbol's name in `text`: the
    /// document's own, or for one that gives none UTF-8 and then UTF-16; nil when none does.
    private static func verifiedEncoding(
        of document: SCIPDocument, in text: SCIPSourceText, symbols: inout SymbolCache
    ) -> SCIPPositionEncoding? {
        let definitions = document.occurrences.compactMap { occurrence -> (SCIPRange, String)? in
            guard occurrence.roles.contains(.definition), let symbol = symbols.symbol(occurrence.symbol),
                  symbol.isCallable, let name = symbol.name
            else { return nil }
            return (occurrence.range, name)
        }
        let candidates: [SCIPPositionEncoding] = document.positionEncoding == .unspecified
            ? [.utf8, .utf16] : [document.positionEncoding]
        return candidates.first { encoding in
            definitions.allSatisfy { range, name in
                guard let offsets = text.offsets(of: range, encoding: encoding) else { return false }
                let spelled = text.text(offsets)
                return spelled == name || spelled == "r#" + name
            }
        }
    }
}

/// A document of a SCIP index that enrichment left unread.
public struct SCIPSkippedDocument: Hashable, Sendable {
    public enum Reason: String, Hashable, Sendable {
        /// Its callable definitions do not spell their names at their ranges.
        case stale
        /// No text of the document's path was given.
        case missingSource
        /// Its language is neither Go nor Rust, whose call syntax its references must match.
        case unsupportedLanguage
    }

    /// The document's repository-relative path.
    public let path: String
    public let reason: Reason

    public init(path: String, reason: Reason) {
        self.path = path
        self.reason = reason
    }
}

/// A document the enricher reads: its repository-relative path, its target text and the encoding its ranges use.
private struct ReadDocument {
    let path: String
    let document: SCIPDocument
    let text: SCIPSourceText
    let encoding: SCIPPositionEncoding
    let syntax: SCIPCallSyntax
}

private extension SCIPDocument {
    var definedSymbols: [String] {
        occurrences.filter { $0.roles.contains(.definition) }.map(\.symbol)
    }
}

/// Symbols by their string form, each parsed once.
private struct SymbolCache {
    private var parsed: [String: SCIPSymbol?] = [:]

    mutating func symbol(_ text: String) -> SCIPSymbol? {
        if let known = parsed[text] {
            return known
        }
        let symbol = SCIPSymbol(text)
        parsed[text] = symbol
        return symbol
    }
}

/// The internal nodes the target has, by file, and the innermost one that holds an offset.
private struct NodeLocator {
    private struct Located {
        let node: CallGraphNode
        let offsets: Range<Int>
    }

    private let nodesByFile: [String: [Located]]

    init(_ graph: CallGraph) {
        var nodesByFile: [String: [Located]] = [:]
        for node in graph.nodes where !node.external && node.state != .removed {
            guard let path = node.path, let range = node.range else { continue }
            let offsets = range.start.utf16Offset ..< max(range.start.utf16Offset, range.end.utf16Offset)
            nodesByFile[path, default: []].append(Located(node: node, offsets: offsets))
        }
        self.nodesByFile = nodesByFile
    }

    func hasFile(_ path: String) -> Bool {
        nodesByFile[path] != nil
    }

    /// The innermost node of `path` whose range holds `offset`, the first by ID among equally small ones.
    func innermost(in path: String, at offset: Int) -> CallGraphNode? {
        nodesByFile[path]?.filter { $0.offsets.contains(offset) }.min { first, second in
            (first.offsets.count, first.node.id) < (second.offsets.count, second.node.id)
        }?.node
    }
}

/// The calls the read documents record, where their callable symbols are defined, and the external nodes added.
private struct CallCollector {
    let graph: CallGraph
    let nodes: NodeLocator
    private struct SiteKey: Hashable {
        let path: String
        let range: Range<Int>
    }

    let unavailable: Set<String>
    private var sites: [IndexedNamedCall: Set<SiteKey>] = [:]
    private var evidence: [SiteKey: Set<IndexedCall>] = [:]
    private var uncertain: Set<SiteKey> = []
    private var opaque: Set<IndexedNamedCall> = []
    private var locatedNodes: Set<StableID> = []
    private var added: [StableID: CallGraphNode] = [:]
    /// For each callable symbol defined in a read document, the node each of its definitions located, or nil for
    /// a definition that located none.
    private var definitions: [String: Set<StableID?>] = [:]
    private var symbols = SymbolCache()
    private let externalsByName: [String: StableID]

    init(graph: CallGraph, nodes: NodeLocator, unavailable: Set<String>) {
        self.graph = graph
        self.nodes = nodes
        self.unavailable = unavailable
        var externals: [String: StableID] = [:]
        for node in graph.nodes where node.external {
            let name = IndexedCallMerge.simpleName(node.name)
            externals[name] = min(externals[name] ?? node.id, node.id)
        }
        externalsByName = externals
    }

    var addedNodes: [CallGraphNode] {
        added.values.sorted { $0.id < $1.id }
    }

    mutating func readDefinitions(in read: ReadDocument) {
        for occurrence in read.document.occurrences where occurrence.roles.contains(.definition) {
            guard let symbol = symbols.symbol(occurrence.symbol), symbol.isCallable, let name = symbol.name,
                  let offsets = read.text.offsets(of: occurrence.range, encoding: read.encoding)
            else { continue }
            let node = nodes.innermost(in: read.path, at: offsets.lowerBound)
                .flatMap { IndexedCallMerge.simpleName($0.name) == name ? $0.id : nil }
            definitions[occurrence.symbol, default: []].insert(node)
            if let node {
                locatedNodes.insert(node)
            }
        }
    }

    mutating func readCalls(in read: ReadDocument) {
        for (offset, spelling) in read.syntax.opaqueRustNames {
            if let caller = nodes.innermost(in: read.path, at: offset) {
                opaque.insert(IndexedNamedCall(caller: caller.id, name: spelling))
            }
        }
        for site in read.syntax.sites.values {
            if let caller = nodes.innermost(in: read.path, at: site.range.lowerBound) {
                let name = IndexedNamedCall(caller: caller.id, name: site.spelling)
                sites[name, default: []].insert(SiteKey(path: read.path, range: site.range))
            }
        }
        for occurrence in read.document.occurrences where !occurrence.roles.contains(.definition) {
            guard let symbol = symbols.symbol(occurrence.symbol), symbol.isCallable, let name = symbol.name,
                  let offsets = read.text.offsets(of: occurrence.range, encoding: read.encoding),
                  let site = read.syntax.sites[offsets], let caller = nodes.innermost(
                      in: read.path,
                      at: offsets.lowerBound
                  )
            else { continue }
            let key = SiteKey(path: read.path, range: offsets)
            guard site.names(symbol) else {
                uncertain.insert(key)
                continue
            }
            let callee: StableID
            if let located = definitions[occurrence.symbol] {
                guard located.count == 1, let only = located.first, let node = only else {
                    uncertain.insert(key)
                    continue
                }
                callee = node
            } else if unavailable.contains(occurrence.symbol) {
                uncertain.insert(key)
                continue
            } else {
                callee = external(named: name)
            }
            guard callee != caller.id else { continue }
            evidence[key, default: []].insert(IndexedCall(
                caller: caller.id,
                callee: callee,
                resolution: .index,
                calleeName: name
            ))
        }
    }

    private func verifiedCall(at site: SiteKey) -> IndexedCall? {
        guard !uncertain.contains(site), let candidates = evidence[site], candidates.count == 1 else { return nil }
        return candidates.first
    }

    var verifiedCalls: [IndexedCall] {
        evidence.keys.compactMap(verifiedCall(at:))
    }

    var replacingEdges: Set<StableID> {
        let graphNodes = Dictionary(graph.nodes.map { ($0.id, $0) }) { first, _ in first }
        return Set(graph.edges.compactMap { edge in
            guard edge.state != .removed, let callee = graphNodes[edge.callee],
                  callee.external || edge.resolution == .name && locatedNodes.contains(callee.id),
                  !opaque.contains(IndexedNamedCall(caller: edge.caller, name: callee.name)),
                  let matching = sites[IndexedNamedCall(caller: edge.caller, name: callee.name)], !matching.isEmpty,
                  matching.allSatisfy({ verifiedCall(at: $0).map { $0.callee != edge.callee } == true })
            else { return nil }
            return edge.id
        })
    }

    /// The graph's external node of `name`, or one added with the ID the call-graph builder gives it.
    private mutating func external(named name: String) -> StableID {
        if let existing = externalsByName[name] {
            return existing
        }
        let id = StableID(namespace: "external-call-node", components: [name])
        if added[id] == nil {
            added[id] = CallGraphNode(id: id, name: name, state: .retained, external: true)
        }
        return id
    }
}
