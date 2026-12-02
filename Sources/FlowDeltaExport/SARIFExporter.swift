import FlowDeltaCore

/// Writes a report as a SARIF 2.1.0 log for code scanning, such as GitHub's.
///
/// Each function delta gets at most one result once the export's noise policy is applied (`FlowNoiseFilter`, as
/// the other formats apply it): `FD1001` when it adds, removes or modifies nodes, otherwise `FD1002` when nodes are
/// affected. A tangled revision (`RevisionFlowDeltaReport.isTangled`) gets one `FD1003` result, at the first member of
/// its first behavioral concern. Every result is a `note`.
///
/// Every location is in the target revision, the one code scanning shows. A function result is located at its first
/// changed node in the target (first affected node for `FD1002`); when only the base has its changed nodes, at the
/// target node that took the place of the first of them, or at the target declaration when no node survived. Its
/// related locations are its changed and then its affected nodes in the target, and it has one code flow per
/// trigger, from the trigger to the nodes it affects; a removed trigger's flow starts at those nodes. Nodes are in
/// source order. Related locations, code flows, each flow's steps and base sites are capped at
/// `maximumRelatedLocations`, and a result notes how many related locations, code flows and base sites it left out.
///
/// Base sites, which only the base revision has, are result properties instead, as
/// `{"message", "uri", "region"}` objects: `baseLocations` lists removed nodes, and `baseDeclaration` is the
/// declaration of a removed function. A removed function's result is located at the innermost target declaration
/// that still encloses it, such as its type; else at its whole file (a physical location without a region), when
/// the target keeps the file; else by name alone (a logical location), which GitHub code scanning does not show.
///
/// Lines and columns are 1-based, and columns count UTF-16 code units. File URIs are the report's paths,
/// percent-encoded and relative to `%SRCROOT%`. `partialFingerprints["flowDelta/v1"]` is the FNV-1a hash of
/// `rule|path|qualifiedName`, with `|n` appended for the n-th (from 0) of the report's declarations of that file and
/// qualified name, target declarations in source order before base-only ones, as when a Python module redefines a
/// function. GitHub's upload adds its own `primaryLocationLineHash`.
public struct SARIFExporter: Hashable, Sendable {
    /// The `partialFingerprints` key the exporter writes.
    public static let fingerprintKey = "flowDelta/v1"

    /// The version the log names for FlowDelta, or nil to name none.
    public var toolVersion: String?
    /// The most related locations, code flows and steps per code flow a result lists; at least 1.
    public var maximumRelatedLocations: Int

    public init(toolVersion: String? = nil, maximumRelatedLocations: Int = 25) {
        self.toolVersion = toolVersion
        self.maximumRelatedLocations = max(maximumRelatedLocations, 1)
    }

    /// The SARIF log for `report` as `options.noise` shows it. Other options do not apply.
    public func log(for report: RevisionFlowDeltaReport, options: FlowDeltaExportOptions = .default) -> SARIF.Log {
        let shown = FlowNoiseFilter.apply(options.noise, to: report)
        let context = SARIFContext(report: report)
        var results = shown.functionDeltas.compactMap { result(for: $0, context: context) }
        if let tangled = tangledResult(for: report, context: context) {
            results.append(tangled)
        }
        let driver = SARIF.ToolComponent(
            name: "FlowDelta",
            version: toolVersion,
            informationUri: "https://github.com/hbmartin/FlowDelta",
            rules: Rule.allCases.map(\.descriptor)
        )
        let run = SARIF.Run(
            tool: SARIF.Tool(driver: driver),
            columnKind: .utf16CodeUnits,
            results: results,
            properties: [
                "base": .string(report.base.value),
                "target": .string(report.target.value),
                "noise": .string(options.noise.rawValue)
            ]
        )
        return SARIF.Log(schema: SARIF.schema, version: SARIF.version, runs: [run])
    }

    /// The SARIF log as pretty-printed JSON with sorted keys, ending in a newline.
    public func render(_ report: RevisionFlowDeltaReport, options: FlowDeltaExportOptions = .default) throws -> String {
        try FlowDeltaReportExporter().encode(log(for: report, options: options))
    }

    // MARK: Results

    private func result(for function: FunctionFlowDelta, context: SARIFContext) -> SARIF.Result? {
        let ordered = SARIFSites.ordered(function.nodes, in: function)
        let changed = ordered.filter(\.isChanged)
        let affected = ordered.filter { $0.state == .affected }
        guard !changed.isEmpty || !affected.isEmpty,
              let (side, entity) = SARIFContext.declaration(of: function.entityChange)
        else { return nil }
        let rule: Rule = changed.isEmpty ? .affectedByChange : .controlFlowChanged
        let location: SARIF.Location
        if side == .target {
            guard let site = SARIFSites.anchor(of: changed.isEmpty ? affected : changed, in: function) else {
                return nil
            }
            location = SARIFSites.location(of: site, entity: entity)
        } else {
            location = SARIFSites.removedLocation(of: entity, context: context)
        }

        let bases = Set(affected.flatMap { $0.causality.map(\.basis.rawValue) }).sorted().joined(separator: " + ")
        let basesNote = affected.isEmpty ? "" : " (\(bases) context)"
        let message = switch rule {
        case .controlFlowChanged:
            "Control flow changed in \(function.displayName): \(function.count(of: .added)) added, "
                + "\(function.count(of: .removed)) removed, \(function.count(of: .modified)) modified, "
                + "\(affected.count) affected\(basesNote)."
        case .affectedByChange, .tangledRevision:
            "Statements affected in \(function.displayName): \(affected.count) affected\(basesNote)."
        }
        let related = (changed + affected).compactMap { node in
            SARIFSites.targetLocation(of: node, in: function)
        }
        let flows = codeFlows(for: affected, ordered: ordered, in: function)
        return SARIF.Result(
            ruleId: rule.rawValue,
            ruleIndex: rule.index,
            level: .note,
            message: SARIF.Message(text: message),
            locations: [location],
            relatedLocations: related.isEmpty ? nil : related.prefix(maximumRelatedLocations).enumerated().map {
                var location = $1
                location.id = $0 + 1
                return location
            },
            codeFlows: flows.isEmpty ? nil : Array(flows.prefix(maximumRelatedLocations)),
            partialFingerprints: rule.fingerprint(of: entity, on: side, in: context),
            properties: properties(
                of: function,
                baseSites: (changed + affected).compactMap { SARIFSites.baseProperty(of: $0, in: function) },
                omitted: (related.count - maximumRelatedLocations, flows.count - maximumRelatedLocations)
            )
        )
    }

    /// The result properties of `function`: its change, classifications and base sites, and how many related
    /// locations and code flows (`omitted`) the result left out.
    private func properties(
        of function: FunctionFlowDelta,
        baseSites: [FlowDeltaJSONValue],
        omitted: (relatedLocations: Int, codeFlows: Int)
    ) -> [String: FlowDeltaJSONValue] {
        var properties: [String: FlowDeltaJSONValue] = ["change": .string(function.entityChange.kind.rawValue)]
        if !function.classifications.isEmpty {
            properties["classifications"] = .array(function.classifications.map { .string($0.rawValue) })
        }
        if let declaration = function.entityChange.old, function.entityChange.new == nil {
            properties["baseDeclaration"] = SARIFSites.baseProperty(
                declaration.qualifiedName,
                path: declaration.path,
                range: declaration.range
            )
        }
        if !baseSites.isEmpty {
            properties["baseLocations"] = .array(Array(baseSites.prefix(maximumRelatedLocations)))
        }
        let counts = [
            ("omittedRelatedLocations", omitted.relatedLocations),
            ("omittedCodeFlows", omitted.codeFlows),
            ("omittedBaseLocations", baseSites.count - maximumRelatedLocations)
        ]
        for (key, count) in counts where count > 0 {
            properties[key] = .integer(count)
        }
        return properties
    }

    /// One flow per trigger of `affected`, in node order, from the trigger to each node it affects, over the nodes
    /// the target has.
    private func codeFlows(
        for affected: [FlowNodeDelta],
        ordered: [FlowNodeDelta],
        in function: FunctionFlowDelta
    ) -> [SARIF.CodeFlow] {
        var affectedByTrigger: [StableID: [FlowNodeDelta]] = [:]
        for node in affected {
            for trigger in Set(node.causality.map(\.triggerID)) {
                affectedByTrigger[trigger, default: []].append(node)
            }
        }
        return ordered.compactMap { trigger -> SARIF.CodeFlow? in
            guard let targets = affectedByTrigger[trigger.id] else { return nil }
            let steps = ([trigger] + targets).lazy
                .compactMap { SARIFSites.targetLocation(of: $0, in: function) }
                .prefix(maximumRelatedLocations)
            guard !steps.isEmpty else { return nil }
            let label = SARIFSites.label(of: trigger) + (trigger.new == nil ? " (removed)" : "")
            let count = targets.count == 1 ? "1 node" : "\(targets.count) nodes"
            return SARIF.CodeFlow(
                message: SARIF.Message(text: "\(label) affects \(count)."),
                threadFlows: [SARIF.ThreadFlow(locations: steps.map { SARIF.ThreadFlowLocation(location: $0) })]
            )
        }
    }

    private func tangledResult(for report: RevisionFlowDeltaReport, context: SARIFContext) -> SARIF.Result? {
        guard report.isTangled else { return nil }
        let behavioral = (report.concerns ?? []).filter { $0.kind == .behavioral }
        let changes = Dictionary(
            report.entityChanges.compactMap { change in change.entityID.map { ($0, change) } },
            uniquingKeysWith: { first, _ in first }
        )
        guard let change = behavioral.lazy.flatMap(\.memberIDs).compactMap({ changes[$0] }).first,
              let (side, entity) = SARIFContext.declaration(of: change)
        else { return nil }
        let location = side == .target
            ? SARIFSites.location(
                of: SARIFSites.Site(side: side, path: entity.path, range: entity.range),
                entity: entity
            )
            : SARIFSites.removedLocation(of: entity, context: context)
        let titles = behavioral.prefix(5).map(\.title).joined(separator: "; ")
            + (behavioral.count > 5 ? "; and \(behavioral.count - 5) more" : "")
        return SARIF.Result(
            ruleId: Rule.tangledRevision.rawValue,
            ruleIndex: Rule.tangledRevision.index,
            level: .note,
            message: SARIF.Message(
                text: "Tangled revision: \(behavioral.count) behavioral concerns (\(titles)). "
                    + "They are easier to review apart."
            ),
            locations: [location],
            partialFingerprints: Rule.tangledRevision.fingerprint(of: entity, on: side, in: context)
        )
    }
}

/// The rules a SARIF export reports, in the order of the driver's `rules`.
private enum Rule: String, CaseIterable {
    case controlFlowChanged = "FD1001"
    case affectedByChange = "FD1002"
    case tangledRevision = "FD1003"

    var index: Int {
        Self.allCases.firstIndex(of: self) ?? -1
    }

    var descriptor: SARIF.ReportingDescriptor {
        let (name, short, full) = switch self {
        case .controlFlowChanged: (
                "ControlFlowChanged",
                "Control flow changed",
                "Statements were added to, removed from or changed in the function's control-flow graph."
            )
        case .affectedByChange: (
                "AffectedByChange",
                "Statements affected by a change",
                "Statements whose own text did not change now run under a changed decision or read a changed "
                    + "definition."
            )
        case .tangledRevision: (
                "TangledRevision",
                "Tangled revision",
                "The revision mixes two or more behavioral concerns, which are easier to review as separate changes."
            )
        }
        return SARIF.ReportingDescriptor(
            id: rawValue,
            name: name,
            shortDescription: SARIF.MultiformatMessageString(text: short),
            fullDescription: SARIF.MultiformatMessageString(text: full),
            defaultConfiguration: SARIF.ReportingConfiguration(level: .note)
        )
    }

    /// `rule|path|qualifiedName` of `entity` hashed, with `|ordinal` appended when other declarations of its file
    /// and qualified name come before it.
    func fingerprint(of entity: SourceEntity, on side: RevisionSide, in context: SARIFContext) -> [String: String] {
        let ordinal = context.ordinal(of: entity, on: side)
        let key = "\(rawValue)|\(entity.path)|\(entity.qualifiedName)" + (ordinal == 0 ? "" : "|\(ordinal)")
        return [SARIFExporter.fingerprintKey: StableDigest.hex(key)]
    }
}
