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

    /// Where `function`'s result points: the first of `nodes` in the target, else the target declaration, else the
    /// first of `nodes` in the base.
    static func anchor(of nodes: [FlowNodeDelta], in function: FunctionFlowDelta) -> Site? {
        let sites = nodes.lazy.compactMap { site(of: $0, in: function) }
        return sites.first { $0.side == .target }
            ?? function.entityChange.new.map { Site(side: .target, path: $0.path, range: $0.range) }
            ?? sites.first
    }

    /// A related location or code-flow step for `node`, described by its state and label.
    static func location(of node: FlowNodeDelta, in function: FunctionFlowDelta, id: Int? = nil) -> SARIF.Location? {
        site(of: node, in: function).map { site in
            SARIF.Location(
                id: id,
                physicalLocation: physicalLocation(of: site),
                message: SARIF.Message(text: describe(node)),
                properties: properties(of: site)
            )
        }
    }

    /// A result's location at `site`, naming `entity`.
    static func location(of site: Site, entity: SourceEntity) -> SARIF.Location {
        SARIF.Location(
            physicalLocation: physicalLocation(of: site),
            logicalLocations: [SARIF.LogicalLocation(
                name: entity.name,
                fullyQualifiedName: entity.qualifiedName,
                kind: logicalKind(of: entity.kind)
            )],
            properties: properties(of: site)
        )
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

    private static func physicalLocation(of site: Site) -> SARIF.PhysicalLocation {
        SARIF.PhysicalLocation(
            artifactLocation: SARIF.ArtifactLocation(uri: uriReference(site.path), uriBaseId: "%SRCROOT%"),
            region: SARIF.Region(
                startLine: site.range.start.line + 1,
                startColumn: site.range.start.utf16Column + 1,
                endLine: site.range.end.line + 1,
                endColumn: site.range.end.utf16Column + 1
            )
        )
    }

    private static func properties(of site: Site) -> [String: FlowDeltaJSONValue]? {
        site.side == .base ? ["flowDeltaSide": .string(RevisionSide.base.rawValue)] : nil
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
