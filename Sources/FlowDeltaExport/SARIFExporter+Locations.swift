import FlowDeltaCore

/// Where SARIF results, related locations and code-flow steps point.
enum SARIFSites {
    /// A range in one revision's copy of a file.
    struct Site {
        let side: RevisionSide
        let path: String
        let range: SourceRange
    }

    /// The widest a node label is in a message, in terminal columns.
    static let labelWidth = 100

    /// `nodes` with target nodes first, each side in source order, then by ID.
    static func ordered(_ nodes: [FlowNodeDelta], in function: FunctionFlowDelta) -> [FlowNodeDelta] {
        nodes.map { node -> (key: (Int, Int, Int, StableID), node: FlowNodeDelta) in
            let located = node.located
            let start = located?.node.sourceRanges.earliest?.start.utf16Offset ?? Int.max
            return ((located?.side == .target ? 0 : 1, start, located?.node.sourceOrder ?? Int.max, node.id), node)
        }
        .sorted { $0.key < $1.key }
        .map(\.node)
    }

    /// Where `node` is: its first source range, or its function's declaration when it has none, such as an entry.
    static func site(of node: FlowNodeDelta, in function: FunctionFlowDelta) -> Site? {
        guard let (side, flowNode) = node.located, let entity = function.entity(on: side) else { return nil }
        return Site(side: side, path: entity.path, range: flowNode.sourceRanges.earliest ?? entity.range)
    }

    /// Where the result of `function`, which the target has, points: the first of `nodes` in the target; when only
    /// the base has them, the target node that took the place of the first, or the one before it at the end; and
    /// when no node survived, the target declaration.
    static func anchor(of nodes: [FlowNodeDelta], in function: FunctionFlowDelta) -> Site? {
        guard let declaration = function.entityChange.new else { return nil }
        let sites = nodes.lazy.compactMap { site(of: $0, in: function) }
        if let site = sites.first(where: { $0.side == .target }) {
            return site
        }
        return sites.first.flatMap { survivor(near: $0, in: function) }
            ?? Site(side: .target, path: declaration.path, range: declaration.range)
    }

    /// A related location or code-flow step for `node`, described by its state and label, when the target has the
    /// node. Base lines mean nothing in the target revision code scanning shows.
    static func targetLocation(of node: FlowNodeDelta, in function: FunctionFlowDelta) -> SARIF.Location? {
        guard let site = site(of: node, in: function), site.side == .target else { return nil }
        return SARIF.Location(
            physicalLocation: physicalLocation(of: site),
            message: SARIF.Message(text: describe(node))
        )
    }

    /// A result's location at `site` in the target, naming `entity`.
    static func location(of site: Site, entity: SourceEntity) -> SARIF.Location {
        SARIF.Location(physicalLocation: physicalLocation(of: site), logicalLocations: logicalLocations(of: entity))
    }

    /// A result's location for `entity`, a declaration the target removed: the innermost target declaration that
    /// still encloses it, such as its type; else its whole file, when the target keeps the file; else its name
    /// alone, a logical location, which code scanning does not show.
    static func removedLocation(of entity: SourceEntity, context: SARIFContext) -> SARIF.Location {
        if let enclosing = context.enclosingTarget(of: entity) {
            let site = Site(side: .target, path: enclosing.path, range: enclosing.range)
            return location(of: site, entity: entity)
        }
        guard let path = context.targetPath(ofBasePath: entity.path) else {
            return SARIF.Location(logicalLocations: logicalLocations(of: entity))
        }
        return SARIF.Location(
            physicalLocation: SARIF.PhysicalLocation(artifactLocation: artifactLocation(of: path)),
            logicalLocations: logicalLocations(of: entity)
        )
    }

    /// A base site as a result property: `{"message", "uri", "region"}`, the URI and region as a physical location
    /// writes them.
    static func baseProperty(_ message: String, path: String, range: SourceRange) -> FlowDeltaJSONValue {
        .object([
            "message": .string(message),
            "uri": .string(uriReference(path)),
            "region": .object([
                "startLine": .integer(range.start.line + 1),
                "startColumn": .integer(range.start.utf16Column + 1),
                "endLine": .integer(range.end.line + 1),
                "endColumn": .integer(range.end.utf16Column + 1)
            ])
        ])
    }

    /// `node` as a base property, when only the base has it.
    static func baseProperty(of node: FlowNodeDelta, in function: FunctionFlowDelta) -> FlowDeltaJSONValue? {
        guard let site = site(of: node, in: function), site.side == .base else { return nil }
        return baseProperty(describe(node), path: site.path, range: site.range)
    }

    /// `added: label`, or `affected (control + data): label` with the bases that reach the node.
    static func describe(_ node: FlowNodeDelta) -> String {
        guard node.state == .affected else { return "\(node.state.rawValue): \(label(of: node))" }
        let bases = Set(node.causality.map(\.basis.rawValue)).sorted().joined(separator: " + ")
        return "affected (\(bases)): \(label(of: node))"
    }

    /// The node's label on one line, truncated to `labelWidth` columns.
    static func label(of node: FlowNodeDelta) -> String {
        let label = node.located?.node.label ?? ""
        return DisplayWidth.truncate(String(label.map { $0.isNewline ? " " : $0 }), toWidth: labelWidth)
    }

    /// `path` as a relative URI reference: every byte but unreserved characters and `/` percent-encoded, so a
    /// colon, space, `#` or `%` in a path cannot change how it resolves.
    static func uriReference(_ path: String) -> String {
        var reference = ""
        for byte in path.utf8 {
            switch byte {
            case UInt8(ascii: "a") ... UInt8(ascii: "z"), UInt8(ascii: "A") ... UInt8(ascii: "Z"),
                 UInt8(ascii: "0") ... UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"),
                 UInt8(ascii: "~"), UInt8(ascii: "/"):
                reference.unicodeScalars.append(Unicode.Scalar(byte))
            default:
                let hex = String(byte, radix: 16, uppercase: true)
                reference += "%" + (hex.count == 1 ? "0" : "") + hex
            }
        }
        return reference
    }

    /// The target node nearest where `site`, a base site of `function`, was: the first node both sides have that
    /// starts at or after it in the base, else the last that starts before it.
    private static func survivor(near site: Site, in function: FunctionFlowDelta) -> Site? {
        guard let path = function.entityChange.new?.path else { return nil }
        let start = site.range.start.utf16Offset
        let survivors = function.nodes.compactMap { node -> (base: Int, id: String, target: SourceRange)? in
            guard let old = node.old?.sourceRanges.earliest, let new = node.new?.sourceRanges.earliest else {
                return nil
            }
            return (old.start.utf16Offset, node.id.rawValue, new)
        }
        .sorted { ($0.base, $0.id) < ($1.base, $1.id) }
        let survivor = survivors.first { $0.base >= start } ?? survivors.last
        return survivor.map { Site(side: .target, path: path, range: $0.target) }
    }

    private static func logicalLocations(of entity: SourceEntity) -> [SARIF.LogicalLocation] {
        [SARIF.LogicalLocation(
            name: entity.name,
            fullyQualifiedName: entity.qualifiedName,
            kind: logicalKind(of: entity.kind)
        )]
    }

    private static func artifactLocation(of path: String) -> SARIF.ArtifactLocation {
        SARIF.ArtifactLocation(uri: uriReference(path), uriBaseId: "%SRCROOT%")
    }

    private static func physicalLocation(of site: Site) -> SARIF.PhysicalLocation {
        SARIF.PhysicalLocation(artifactLocation: artifactLocation(of: site.path), region: region(of: site.range))
    }

    /// `range` with 1-based lines and columns and an exclusive end column.
    private static func region(of range: SourceRange) -> SARIF.Region {
        SARIF.Region(
            startLine: range.start.line + 1,
            startColumn: range.start.utf16Column + 1,
            endLine: range.end.line + 1,
            endColumn: range.end.utf16Column + 1
        )
    }

    /// The SARIF logical location kind for an entity kind.
    private static func logicalKind(of kind: EntityKind) -> String {
        switch kind {
        case .function, .operatorDeclaration: "function"
        case .method, .initializer, .deinitializer, .subscriptDeclaration: "member"
        case .type, .typeExtension: "type"
        case .topLevelBinding: "variable"
        }
    }
}
