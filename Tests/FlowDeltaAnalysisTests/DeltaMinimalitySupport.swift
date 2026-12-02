import FlowDeltaAnalysis
import FlowDeltaCore
import Foundation

/// A delta-minimality case: one file before and after a change, and the smallest flow delta that explains it.
///
/// A case lives in `Fixtures/Minimality/<id>/` as `case.json` beside `old.<ext>` and `new.<ext>`, where `<ext>` is the
/// extension of `path`. Its expectations describe the delta FlowDelta should produce, not the one it produces today;
/// `pending` names the units expected to close the gap.
struct MinimalityCase: Decodable {
    let id: String
    let language: SourceLanguage
    let path: String
    /// One line: what changed and why the expected delta is minimal.
    let summary: String
    /// The commit the files come from, or `synthetic`.
    let source: String
    /// The units expected to make the case pass, such as `A5`. Empty when the case must pass now.
    let pending: [String]
    let entities: [MinimalityEntityExpectation]
    let functions: [MinimalityFunctionExpectation]

    /// The unit that owns entity matching. Entity expectations are enforced unless a case lists it as pending.
    static let entityMatchingUnit = "A2"
}

struct MinimalityEntityExpectation: Decodable {
    /// A base name, a qualified name, a qualified name without its parameter clause, or a Swift selector such as
    /// `GitCLIRevisionProvider.init(executableURL:environment:)`.
    let name: String
    let change: EntityChangeKind
    /// The match tier, or nil to accept any tier.
    let tier: MatchTier?
}

struct MinimalityFunctionExpectation: Decodable {
    /// Names the function delta the way `MinimalityEntityExpectation.name` names an entity.
    let name: String
    /// The noise policy the nodes are read under, as a review would apply it. Show-all when absent.
    let policy: FlowNoisePolicy?
    /// Every node that is not retained. Anything else not retained is spurious.
    let nodes: MinimalityNodeExpectations
    let classifications: [FlowChangeClassification]
    /// `formatting`, `optionalSyntax` or `rewrite`: what `FlowNoiseFilter.noiseLevel(of:)` should report before
    /// any policy applies. Nil when some change is real or nothing changed.
    let noiseLevel: String?
    /// The kind of concern the function's change should be grouped into. Not checked when absent.
    let concern: FlowConcernKind?
}

/// Node labels compare after whitespace collapses to single spaces. A label that ends in `…` matches by prefix.
/// Added and modified nodes compare by their new label, removed nodes by their old label, and affected nodes by
/// their new label and the set of their causality bases.
struct MinimalityNodeExpectations: Decodable {
    var added: [String] = []
    var removed: [String] = []
    var modified: [String] = []
    var affected: [MinimalityAffectedExpectation] = []

    init() {}

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        added = try container.decodeIfPresent([String].self, forKey: .added) ?? []
        removed = try container.decodeIfPresent([String].self, forKey: .removed) ?? []
        modified = try container.decodeIfPresent([String].self, forKey: .modified) ?? []
        affected = try container.decodeIfPresent([MinimalityAffectedExpectation].self, forKey: .affected) ?? []
    }

    private enum CodingKeys: String, CodingKey {
        case added, removed, modified, affected
    }
}

struct MinimalityAffectedExpectation: Decodable {
    let label: String
    /// The bases of the node's causality links, decoded from one basis or a list of them.
    let basis: Set<AffectedBasis>

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        label = try container.decode(String.self, forKey: .label)
        if let single = try? container.decode(AffectedBasis.self, forKey: .basis) {
            basis = [single]
        } else {
            basis = try Set(container.decode([AffectedBasis].self, forKey: .basis))
        }
    }

    private enum CodingKeys: String, CodingKey {
        case label, basis
    }
}

/// A case with its source files.
struct LoadedMinimalityCase {
    let definition: MinimalityCase
    /// The name of the case's directory, which must equal its ID.
    let directoryName: String
    let oldText: String?
    let newText: String?

    var comparison: RevisionComparison {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let language = definition.language
        return RevisionComparison(base: base, target: target, files: [FileComparison(
            old: oldText.map { SourceSnapshot(path: definition.path, revision: base, language: language, text: $0) },
            new: newText.map { SourceSnapshot(path: definition.path, revision: target, language: language, text: $0) }
        )])
    }
}

enum MinimalityCorpus {
    /// Every case, sorted by directory name.
    static func load() throws -> [LoadedMinimalityCase] {
        let root = try directory()
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { !$0.hasPrefix(".") }
            .sorted()
        return try names.map { name in
            let directory = root.appendingPathComponent(name, isDirectory: true)
            let data = try Data(contentsOf: directory.appendingPathComponent("case.json"))
            let definition = try JSONDecoder().decode(MinimalityCase.self, from: data)
            let fileExtension = definition.path.split(separator: ".").last.map(String.init) ?? ""
            func text(_ stem: String) -> String? {
                try? String(contentsOf: directory.appendingPathComponent("\(stem).\(fileExtension)"), encoding: .utf8)
            }
            return LoadedMinimalityCase(
                definition: definition,
                directoryName: name,
                oldText: text("old"),
                newText: text("new")
            )
        }
    }

    private static func directory() throws -> URL {
        if let url = Bundle.module.url(forResource: "Minimality", withExtension: nil, subdirectory: "Fixtures") {
            return url
        }
        guard let resources = Bundle.module.resourceURL else {
            throw FixtureError.missing("Fixtures/Minimality")
        }
        return resources.appendingPathComponent("Fixtures/Minimality", isDirectory: true)
    }
}

/// How a report differs from a case. Entity differences are kept apart because a different unit owns them.
struct MinimalityDiff: Equatable {
    var entities: [String] = []
    var spurious: [String] = []
    var missed: [String] = []

    var isEmpty: Bool {
        entities.isEmpty && spurious.isEmpty && missed.isEmpty
    }

    var lines: [String] {
        entities.map { "entity: \($0)" } + spurious.map { "spurious: \($0)" } + missed.map { "missed: \($0)" }
    }
}

enum MinimalityVerdict: Equatable {
    case pass
    /// A pending case that still differs; the lines are logged, not failed.
    case pending([String])
    case fail([String])
}

enum MinimalityEvaluator {
    /// Whether the case passes, is still pending, or fails, given how its report differs from it.
    static func verdict(for definition: MinimalityCase, diff: MinimalityDiff) -> MinimalityVerdict {
        var failures: [String] = []
        if !definition.pending.contains(MinimalityCase.entityMatchingUnit) {
            failures += diff.entities.map { "entity: \($0)" }
        }
        if definition.pending.isEmpty {
            failures += diff.spurious.map { "spurious: \($0)" } + diff.missed.map { "missed: \($0)" }
        } else if diff.isEmpty {
            failures.append("case \(definition.id) passes; remove pending")
        }
        if !failures.isEmpty {
            return .fail(failures)
        }
        return definition.pending.isEmpty ? .pass : .pending(diff.lines)
    }

    static func evaluate(_ definition: MinimalityCase, report: RevisionFlowDeltaReport) -> MinimalityDiff {
        var diff = MinimalityDiff()
        for expectation in definition.entities {
            if let difference = entityDifference(expectation, changes: report.entityChanges) {
                diff.entities.append(difference)
            }
        }
        for expectation in definition.functions {
            let candidates = report.functionDeltas.filter { isNamed(expectation.name, $0.entityChange) }
            guard candidates.count <= 1 else {
                diff.missed.append("\(expectation.name): \(candidates.count) function deltas match; name one")
                continue
            }
            compare(expectation, function: candidates.first, report: report, into: &diff)
        }
        return diff
    }

    private static func entityDifference(_ expectation: MinimalityEntityExpectation, changes: [EntityChange])
        -> String?
    {
        let candidates = changes.filter { isNamed(expectation.name, $0) }
        let expected = describe(expectation.change, expectation.tier)
        if candidates.count == 1, let change = candidates.first, change.kind == expectation.change,
           expectation.tier == nil || change.confidence?.tier == expectation.tier
        {
            return nil
        }
        let found = candidates.isEmpty ? "nothing" : candidates.map { describe($0.kind, $0.confidence?.tier) }
            .joined(separator: ", ")
        return "\(expectation.name) expected \(expected), found \(found)"
    }

    private static func describe(_ kind: EntityChangeKind, _ tier: MatchTier?) -> String {
        "\(kind.rawValue)/\(tier?.rawValue ?? "–")"
    }

    private static func compare(
        _ expectation: MinimalityFunctionExpectation,
        function: FunctionFlowDelta?,
        report: RevisionFlowDeltaReport,
        into diff: inout MinimalityDiff
    ) {
        let prefix = "\(expectation.name): "
        let shown = function.map { FlowNoiseFilter.apply(expectation.policy ?? .showAll, to: $0).function }
        let nodes = compareNodes(expected: expectation.nodes, observed: shown.map(observedNodes(in:)) ?? [])
        diff.spurious += nodes.spurious.map { prefix + $0 }
        diff.missed += nodes.missed.map { prefix + $0 }

        let actual = Set(function?.classifications ?? [])
        let expected = Set(expectation.classifications)
        diff.spurious += actual.subtracting(expected).map { prefix + "classification \($0.rawValue)" }.sorted()
        diff.missed += expected.subtracting(actual).map { prefix + "classification \($0.rawValue)" }.sorted()

        let noise = function.flatMap(FlowNoiseFilter.noiseLevel(of:)).map(name(of:))
        if noise != expectation.noiseLevel {
            let line = prefix + "noiseLevel \(expectation.noiseLevel ?? "none") (actual \(noise ?? "none"))"
            if expectation.noiseLevel == nil {
                diff.spurious.append(line)
            } else {
                diff.missed.append(line)
            }
        }
        if let concern = expectation.concern {
            let actual = function.flatMap { report.concern(containing: $0.entityChange)?.kind }
            if actual != concern {
                diff.missed.append(prefix + "concern \(concern.rawValue) (actual \(actual?.rawValue ?? "none"))")
            }
        }
    }

    // MARK: Nodes

    struct ObservedNode: Equatable {
        let state: DeltaState
        let label: String
        let basis: Set<AffectedBasis>

        var description: String {
            let suffix = state == .affected ? " [\(basis.map(\.rawValue).sorted().joined(separator: ", "))]" : ""
            return "\(state.rawValue) \"\(label)\"\(suffix)"
        }
    }

    /// The nodes that are not retained, each with the label a case names it by.
    static func observedNodes(in function: FunctionFlowDelta) -> [ObservedNode] {
        function.nodes.compactMap { node -> ObservedNode? in
            guard node.state != .retained,
                  let flowNode = node.state == .removed ? node.old : node.new ?? node.old
            else { return nil }
            return ObservedNode(
                state: node.state,
                label: collapsed(flowNode.label),
                basis: node.state == .affected ? Set(node.causality.map(\.basis)) : []
            )
        }.sorted { ($0.state.rawValue, $0.label) < ($1.state.rawValue, $1.label) }
    }

    /// Pairs each expected node with one observed node. Exact labels pair before prefixes, and longer prefixes
    /// before shorter ones, so a broad prefix cannot take a node a precise label names.
    static func compareNodes(
        expected: MinimalityNodeExpectations,
        observed: [ObservedNode]
    ) -> (spurious: [String], missed: [String]) {
        let wanted = expected.added.map { ObservedNode(state: .added, label: collapsed($0), basis: []) }
            + expected.removed.map { ObservedNode(state: .removed, label: collapsed($0), basis: []) }
            + expected.modified.map { ObservedNode(state: .modified, label: collapsed($0), basis: []) }
            + expected.affected.map { ObservedNode(state: .affected, label: collapsed($0.label), basis: $0.basis) }
        let ordered = wanted.sorted { lhs, rhs in
            let lhsKey = (isPrefix(lhs.label) ? 1 : 0, -lhs.label.count, lhs.state.rawValue, lhs.label)
            let rhsKey = (isPrefix(rhs.label) ? 1 : 0, -rhs.label.count, rhs.state.rawValue, rhs.label)
            return lhsKey < rhsKey
        }
        var remaining = observed
        var missed: [String] = []
        for node in ordered {
            if let index = remaining.firstIndex(where: { candidate in
                candidate.state == node.state && candidate.basis == node.basis && matches(node.label, candidate.label)
            }) {
                remaining.remove(at: index)
            } else {
                missed.append(node.description)
            }
        }
        return (remaining.map(\.description), missed.sorted())
    }

    static func matches(_ pattern: String, _ label: String) -> Bool {
        isPrefix(pattern) ? label.hasPrefix(String(pattern.dropLast())) : label == pattern
    }

    private static func isPrefix(_ pattern: String) -> Bool {
        pattern.hasSuffix("…")
    }

    static func collapsed(_ label: String) -> String {
        label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func name(of level: FlowNoiseLevel) -> String {
        switch level {
        case .formatting: "formatting"
        case .optionalSyntax: "optionalSyntax"
        case .rewrite: "rewrite"
        }
    }

    // MARK: Names

    /// Whether either side of `change` goes by `name`.
    static func isNamed(_ name: String, _ change: EntityChange) -> Bool {
        [change.old, change.new].contains { entity in entity.map { names(of: $0).contains(name) } == true }
    }

    /// The names a case may use for an entity.
    static func names(of entity: SourceEntity) -> Set<String> {
        var result: Set<String> = [entity.name, entity.qualifiedName]
        if let open = entity.qualifiedName.firstIndex(of: "(") {
            result.insert(String(entity.qualifiedName[..<open]))
        }
        if let selector = selector(of: entity.qualifiedName) {
            result.insert(selector)
        }
        return result
    }

    /// A Swift-style selector for a qualified name: `Type.run(_ value: Int,into target: inout [Int])` reads
    /// `Type.run(_:into:)`. Nil when the name has no parameter clause.
    static func selector(of qualifiedName: String) -> String? {
        guard let open = qualifiedName.firstIndex(of: "(") else { return nil }
        var labels: [String] = []
        var depth = 0
        var current = ""
        var previous: Character?
        var closed = false
        for character in qualifiedName[qualifiedName.index(after: open)...] {
            defer { previous = character }
            switch character {
            case "(", "[", "<", "{":
                depth += 1
            case ")" where depth == 0:
                closed = true
            case ">" where previous == "-":
                break
            case ")", "]", ">", "}":
                depth -= 1
            case "," where depth == 0:
                labels.append(current)
                current = ""
                continue
            default:
                break
            }
            if closed {
                break
            }
            current.append(character)
        }
        guard closed else { return nil }
        labels.append(current)
        let parameters = labels.compactMap { parameter -> String? in
            let label = parameter.split(separator: ":", maxSplits: 1).first?
                .split(whereSeparator: \.isWhitespace).first
            return label.map { "\($0):" }
        }
        return "\(qualifiedName[..<open])(\(parameters.joined()))"
    }
}
