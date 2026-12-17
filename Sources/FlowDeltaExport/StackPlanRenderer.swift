import FlowDeltaCore
import Foundation

/// Renders a stack plan as plain text or JSON.
///
/// The text says that only the source files FlowDelta analyzed are planned, then lists the slices in landing order
/// with their members, whole files and hunks, the cycle a collapsed slice records, and the slices each must or should
/// land after. A slice that holds a file whose analysis failed is labeled `unanalyzed` rather than with its kind.
/// Files that several slices change follow, each with a `git add -p` hint that names the file literally and its
/// hunks labeled by slice, then the plan's diagnostics.
public struct FlowStackPlanRenderer: Sendable {
    public init() {}

    public func text(_ plan: FlowStackPlan) -> String {
        let context = Context(plan: plan)
        let shared = plan.sharedFiles.count
        let alignment = plan.isFileAligned ? "yes" : "no (\(shared) shared file\(shared == 1 ? "" : "s"))"
        var blocks = [[
            "Stack plan for \(plan.base.value)..\(plan.target.value)",
            "Slices: \(plan.slices.count) · Alignment: \(plan.alignment.rawValue) · File-aligned: \(alignment)",
            "Only source files FlowDelta analyzed are planned; commit other changes, such as non-source files, "
                + "yourself."
        ]]
        if plan.slices.isEmpty {
            blocks.append(["No changes to stack."])
        }
        blocks += plan.slices.enumerated().map { index, slice in
            sliceLines(slice, number: index + 1, context: context)
        }
        if !plan.sharedFiles.isEmpty {
            blocks.append(sharedLines(plan, context: context))
        }
        if !plan.diagnostics.isEmpty {
            blocks.append(["Notes:"] + plan.diagnostics.map { "  \($0.message)" })
        }
        return blocks.map { $0.map(TextTable.escapingControlCharacters).joined(separator: "\n") }
            .joined(separator: "\n\n") + "\n"
    }

    /// Pretty-printed JSON with sorted keys, ending in a newline.
    public func json(_ plan: FlowStackPlan) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let rendered = try String(data: encoder.encode(plan), encoding: .utf8) else {
            throw FlowDeltaExportError.stringEncoding
        }
        return rendered + "\n"
    }

    /// Names and landing numbers by ID.
    private struct Context {
        let names: [StableID: String]
        let numbers: [StableID: Int]
        /// Edges by their later slice, in the landing order of their earlier slice.
        let incoming: [StableID: [FlowStackEdge]]

        init(plan: FlowStackPlan) {
            var names: [StableID: String] = [:]
            for member in plan.slices.flatMap(\.members) where names[member.id] == nil {
                names[member.id] = member.qualifiedName
            }
            self.names = names
            let numbers = Dictionary(
                plan.slices.enumerated().map { ($1.id, $0 + 1) },
                uniquingKeysWith: { first, _ in first }
            )
            self.numbers = numbers
            incoming = Dictionary(grouping: plan.edges, by: \.later).mapValues { edges in
                edges.sorted { (numbers[$0.earlier] ?? 0, $0.earlier) < (numbers[$1.earlier] ?? 0, $1.earlier) }
            }
        }

        func name(_ id: StableID) -> String {
            names[id] ?? id.rawValue
        }

        func number(_ id: StableID) -> String {
            numbers[id].map(String.init) ?? id.rawValue
        }

        func slices(_ ids: [StableID]) -> String {
            (ids.count == 1 ? "slice " : "slices ") + ids.map(number).joined(separator: ", ")
        }

        func phrase(_ dependency: FlowStackDependency) -> String {
            let (prerequisite, dependent) = (name(dependency.prerequisite), name(dependency.dependent))
            return switch dependency.reason {
            case .call: "\(dependent) calls \(prerequisite)"
            case .removedCall: "\(prerequisite) stops calling \(dependent), which this slice removes"
            case .reference: "\(dependent) names \(prerequisite)"
            case .member:
                "\(dependent) and \(prerequisite) share a member that one adds, changes or removes and the other uses"
            }
        }
    }

    private func sliceLines(_ slice: FlowStackSlice, number: Int, context: Context) -> [String] {
        var lines = ["\(number). \(slice.title) [\(slice.label)]"]
        if slice.isUnanalyzed == true {
            lines.append(
                "   FlowDelta could not analyze this file: the slice holds its whole change, and no dependency "
                    + "orders it."
            )
        }
        let kinds = slice.members.map { $0.change.rawValue.uppercased() }
        let kindWidth = kinds.map(\.count).max() ?? 0
        let names = slice.members.map { TextTable.escapingControlCharacters($0.qualifiedName) }
        let nameWidth = names.map(\.count).max() ?? 0
        for (member, (kind, name)) in zip(slice.members, zip(kinds, names)) {
            lines.append(
                "   \(pad(kind, kindWidth))  \(pad(name, nameWidth))  \(member.path):\(member.line + 1)"
            )
        }
        if !slice.files.isEmpty {
            lines.append("   Files: " + slice.files.map(describe).joined(separator: ", "))
        }
        if !slice.hunks.isEmpty {
            lines.append("   Hunks:")
            lines += slice.hunks.map { "     \($0.path) \($0.header)" }
        }
        if !slice.cycle.isEmpty {
            lines.append(
                "   Cycle, so its concerns land together: " + slice.cycle.map(context.phrase).joined(separator: "; ")
            )
        }
        for edge in context.incoming[slice.id] ?? [] {
            let strength = edge.strength.rawValue + (edge.isHonored ? "" : ", not honored")
            lines.append(
                "   After \(context.number(edge.earlier)) (\(strength)): "
                    + edge.dependencies.map(context.phrase).joined(separator: "; ")
            )
        }
        return lines
    }

    private func sharedLines(_ plan: FlowStackPlan, context: Context) -> [String] {
        var lines = ["Shared files — split each between its slices with `git add -p`:"]
        let hunks = plan.slices.flatMap(\.hunks) + plan.sharedHunks
        for file in plan.sharedFiles {
            lines.append("  \(file.path) (\(context.slices(file.sliceIDs)))")
            // The `literal` magic keeps Git from reading a name such as `[ab].swift` as a pattern.
            if TextTable.escapingControlCharacters(file.path) == file.path {
                lines.append("    git add -p -- \(ShellQuote.quote(":(literal)" + file.path))")
            }
            // A path is its bytes, so the file at the other spelling of a path keeps its own hunks.
            let inFile = hunks.filter { ExactPath.isSame($0.path, as: file.path) }.sorted {
                ($0.newLines.start, $0.oldLines.start) < ($1.newLines.start, $1.oldLines.start)
            }
            lines += inFile.map { "    \($0.header)  \(context.slices($0.sliceIDs))" }
        }
        return lines
    }

    /// The file's path, with its old path when it was renamed, even to the other spelling of the path, whose accent
    /// is composed the other way.
    private func describe(_ file: FlowStackFile) -> String {
        switch (file.oldPath, file.newPath) {
        case let (old?, nil): "\(old) (removed)"
        case let (nil, new?): "\(new) (added)"
        case let (old?, new?) where !ExactPath.isSame(old, as: new): "\(new) (from \(old))"
        default: file.path
        }
    }

    private func pad(_ text: String, _ width: Int) -> String {
        text + String(repeating: " ", count: max(0, width - text.count))
    }
}

extension FlowStackSlice {
    /// What a plan or script calls the slice: `unanalyzed` when it holds a file whose analysis failed, so its kind
    /// is unknown, and its kind otherwise.
    var label: String {
        isUnanalyzed == true ? "unanalyzed" : kind.rawValue
    }
}
