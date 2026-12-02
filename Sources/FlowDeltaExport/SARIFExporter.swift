import FlowDeltaCore

/// Writes a report as a SARIF 2.1.0 log for code scanning, such as GitHub's.
///
/// Each function delta gets at most one result once the export's noise policy is applied (`FlowNoiseFilter`, as
/// the other formats apply it): `FD1001` when it adds, removes or modifies nodes, otherwise `FD1002` when nodes are
/// affected. A tangled revision (`RevisionFlowDeltaReport.isTangled`) gets one `FD1003` result, at the first member of
/// its first behavioral concern. Every result is a `note`.
///
/// A function result is located at its first changed node in the target (first affected node for `FD1002`), or at
/// the target declaration when only the base has its changed nodes, with the changed and then the affected nodes as
/// related locations, and one code flow per trigger from the trigger to the nodes it affects. Nodes are in source
/// order, target before base. Related locations, code flows and each flow's steps are capped at
/// `maximumRelatedLocations`, and a result notes how many related locations and code flows it left out. Locations
/// are in the target revision, except where only the base
/// has the node or function, as for a removal; those carry the property `flowDeltaSide: "base"`.
///
/// Lines and columns are 1-based, and columns count UTF-16 code units. File URIs are the report's paths,
/// percent-encoded and relative to `%SRCROOT%`. `partialFingerprints["flowDelta/v1"]` is the FNV-1a hash of
/// `rule|path|qualifiedName`; GitHub's upload adds its own `primaryLocationLineHash`.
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
        var results = shown.functionDeltas.compactMap(result(for:))
        if let tangled = tangledResult(for: report) {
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

    private func result(for function: FunctionFlowDelta) -> SARIF.Result? {
        let ordered = SARIFSites.ordered(function.nodes, in: function)
        let changed = ordered.filter(\.isChanged)
        let affected = ordered.filter { $0.state == .affected }
        guard !changed.isEmpty || !affected.isEmpty else { return nil }
        let rule: Rule = changed.isEmpty ? .affectedByChange : .controlFlowChanged
        guard let site = SARIFSites.anchor(of: changed.isEmpty ? affected : changed, in: function),
              let entity = function.entity(on: site.side)
        else { return nil }

        let bases = Set(affected.flatMap { $0.causality.map(\.basis.rawValue) }).sorted().joined(separator: " + ")
        let context = affected.isEmpty ? "" : " (\(bases) context)"
        let message = switch rule {
        case .controlFlowChanged:
            "Control flow changed in \(function.displayName): \(function.count(of: .added)) added, "
                + "\(function.count(of: .removed)) removed, \(function.count(of: .modified)) modified, "
                + "\(affected.count) affected\(context)."
        case .affectedByChange, .tangledRevision:
            "Statements affected in \(function.displayName): \(affected.count) affected\(context)."
        }
        let related = changed + affected
        let flows = codeFlows(for: affected, ordered: ordered, in: function)
        var properties: [String: FlowDeltaJSONValue] = ["change": .string(function.entityChange.kind.rawValue)]
        if !function.classifications.isEmpty {
            properties["classifications"] = .array(function.classifications.map { .string($0.rawValue) })
        }
        if related.count > maximumRelatedLocations {
            properties["omittedRelatedLocations"] = .integer(related.count - maximumRelatedLocations)
        }
        if flows.count > maximumRelatedLocations {
            properties["omittedCodeFlows"] = .integer(flows.count - maximumRelatedLocations)
        }
        return SARIF.Result(
            ruleId: rule.rawValue,
            ruleIndex: rule.index,
            level: .note,
            message: SARIF.Message(text: message),
            locations: [SARIFSites.location(of: site, entity: entity)],
            relatedLocations: related.prefix(maximumRelatedLocations).enumerated().compactMap { index, node in
                SARIFSites.location(of: node, in: function, id: index + 1)
            },
            codeFlows: flows.isEmpty ? nil : Array(flows.prefix(maximumRelatedLocations)),
            partialFingerprints: rule.fingerprint(path: entity.path, qualifiedName: entity.qualifiedName),
            properties: properties
        )
    }

    /// One flow per trigger of `affected`, in node order, from the trigger to each node it affects.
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
            guard let targets = affectedByTrigger[trigger.id],
                  let start = SARIFSites.location(of: trigger, in: function)
            else { return nil }
            let steps = [start] + targets.prefix(maximumRelatedLocations - 1).compactMap {
                SARIFSites.location(of: $0, in: function)
            }
            let label = SARIFSites.label(of: trigger)
            let count = targets.count == 1 ? "1 node" : "\(targets.count) nodes"
            return SARIF.CodeFlow(
                message: SARIF.Message(text: "\(label) affects \(count)."),
                threadFlows: [SARIF.ThreadFlow(locations: steps.map { SARIF.ThreadFlowLocation(location: $0) })]
            )
        }
    }

    private func tangledResult(for report: RevisionFlowDeltaReport) -> SARIF.Result? {
        guard report.isTangled else { return nil }
        let behavioral = (report.concerns ?? []).filter { $0.kind == .behavioral }
        let changes = Dictionary(
            report.entityChanges.compactMap { change in change.entityID.map { ($0, change) } },
            uniquingKeysWith: { first, _ in first }
        )
        guard let change = behavioral.lazy.flatMap(\.memberIDs).compactMap({ changes[$0] }).first,
              let entity = change.new ?? change.old
        else { return nil }
        let site = SARIFSites.Site(side: change.new == nil ? .base : .target, path: entity.path, range: entity.range)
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
            locations: [SARIFSites.location(of: site, entity: entity)],
            partialFingerprints: Rule.tangledRevision.fingerprint(
                path: entity.path,
                qualifiedName: entity.qualifiedName
            )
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

    func fingerprint(path: String, qualifiedName: String) -> [String: String] {
        [SARIFExporter.fingerprintKey: StableDigest.hex("\(rawValue)|\(path)|\(qualifiedName)")]
    }
}
