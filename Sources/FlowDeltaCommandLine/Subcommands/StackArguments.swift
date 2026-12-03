@preconcurrency import ArgumentParser
import FlowDeltaCore
import FlowDeltaExport

/// A slice that `stack --merge` or `--move` names: its number in the plan `stack` lists without edits, or a concern
/// ID from the plan's JSON.
enum StackSliceReference: Hashable, CustomStringConvertible {
    case number(Int)
    case concern(StableID)

    /// A number of ASCII digits is a slice number, counting from 1; anything else is a concern ID.
    init?(_ text: Substring) {
        guard !text.isEmpty else { return nil }
        if text.allSatisfy(\.isASCIIDigit) {
            guard let number = Int(text), number >= 1 else { return nil }
            self = .number(number)
        } else {
            self = .concern(StableID(rawValue: String(text)))
        }
    }

    var description: String {
        switch self {
        case let .number(number): "slice \(number)"
        case let .concern(id): "concern \(id.rawValue)"
        }
    }

    /// The concerns the slice holds in `plan`. Throws when the plan has no such slice, or the slice holds no
    /// concern, as a file without changed entities does.
    func concernIDs(in plan: FlowStackPlan) throws -> [StableID] {
        switch self {
        case let .concern(id):
            return [id]
        case let .number(number):
            guard number <= plan.slices.count else {
                let count = plan.slices.count
                throw FeatureLookupError(message: "There is no slice \(number): the plan has \(count) slice"
                    + (count == 1 ? "." : "s."))
            }
            let ids = plan.slices[number - 1].concernIDs
            guard !ids.isEmpty else {
                throw FeatureLookupError(
                    message: "Slice \(number) holds changes outside any concern, so it can neither merge nor take moves."
                )
            }
            return ids
        }
    }

    /// The concern a move of `member` into the slice joins, after the edits `editing` made. A numbered slice gives
    /// the first of its concerns in `plan`, which has no edits, that is still live, followed to the concern that now
    /// holds it; a concern ID is passed on for the move to follow. Throws when earlier moves emptied every concern of
    /// a numbered slice.
    func moveDestination(
        in plan: FlowStackPlan,
        after editing: FlowConcernEditing,
        for member: String
    ) throws -> StableID {
        let ids = try concernIDs(in: plan)
        guard case let .number(number) = self else { return ids[0] }
        guard let live = ids.lazy.compactMap(editing.currentID(of:)).first else {
            throw FeatureLookupError(
                message: "Earlier moves left slice \(number) without changes, so it cannot take \(member)."
            )
        }
        return live
    }
}

/// One `stack --merge` value: two or more slices, separated by commas.
struct StackMergeArgument: ExpressibleByArgument, Hashable {
    let slices: [StackSliceReference]

    init?(argument: String) {
        let parts = argument.split(separator: ",", omittingEmptySubsequences: false).map(StackSliceReference.init)
        guard parts.count >= 2, parts.allSatisfy({ $0 != nil }) else { return nil }
        slices = parts.compactMap(\.self)
    }
}

/// One `stack --move` value: a changed entity, by qualified name or ID, then `:` and the slice to move it to, by
/// number or concern ID. A name or ID may hold colons, as Swift's argument labels and every ID do, so the slice is
/// either a concern ID at the end (`<namespace>:<digest>:<digest>`, its namespace ending in `concern`) or else the
/// digits after the last `:`.
struct StackMoveArgument: ExpressibleByArgument, Hashable {
    let member: String
    let slice: StackSliceReference

    init?(argument: String) {
        let parts = argument.split(separator: ":", omittingEmptySubsequences: false)
        let sliceParts = parts.count >= 4 && parts[parts.count - 3].hasSuffix("concern") ? 3 : 1
        let member = parts.dropLast(sliceParts).joined(separator: ":")
        let text = parts.suffix(sliceParts).joined(separator: ":")
        guard parts.count > sliceParts, !member.isEmpty, !text.isEmpty,
              sliceParts == 3 || text.allSatisfy(\.isASCIIDigit),
              let slice = StackSliceReference(Substring(text))
        else { return nil }
        self.member = member
        self.slice = slice
    }

    /// The ID of the changed entity ``member`` names among `plan`'s members: exactly by qualified name or ID, or else
    /// by the qualified name without its parameter clause or by its last part. Throws when no member or several
    /// match, listing the candidates.
    func memberID(in plan: FlowStackPlan) throws -> StableID {
        var members: [StableID: FlowStackMember] = [:]
        for member in plan.slices.flatMap(\.members) where members[member.id] == nil {
            members[member.id] = member
        }
        let sorted = members.values.sorted { ($0.path, $0.line, $0.id) < ($1.path, $1.line, $1.id) }
        var matches = sorted.filter { $0.id.rawValue == member || $0.qualifiedName == member }
        if matches.isEmpty {
            matches = sorted.filter { Self.shortNames(of: $0.qualifiedName).contains(member) }
        }
        guard matches.count == 1 else {
            throw FeatureLookupError(
                message: matches.isEmpty
                    ? "No changed entity is named \(member)."
                    : "\(member) names \(matches.count) changed entities:",
                details: matches.map { "\($0.qualifiedName) in \($0.path):\($0.line + 1) (\($0.id.rawValue))" }
            )
        }
        return matches[0].id
    }

    /// The names a qualified name also answers to: without its parameter clause, and the last part of either.
    private static func shortNames(of qualifiedName: String) -> Set<String> {
        let bare = qualifiedName.firstIndex(of: "(").map { String(qualifiedName[..<$0]) } ?? qualifiedName
        return [bare, lastPart(of: bare), lastPart(of: qualifiedName)]
    }

    /// The text after the last `.` outside a parameter clause.
    private static func lastPart(of name: String) -> String {
        let head = name.firstIndex(of: "(").map { name[..<$0] } ?? name[...]
        guard let dot = head.lastIndex(of: ".") else { return name }
        return String(name[name.index(after: dot)...])
    }
}

/// How `stack` divides changed files between slices, as `--alignment` names it.
enum StackAlignmentArgument: String, CaseIterable, ExpressibleByArgument {
    case files
    case hunks
    case mixed

    var alignment: FlowStackAlignment {
        switch self {
        case .files: .files
        case .hunks: .hunks
        case .mixed: .mixed
        }
    }

    var defaultValueDescription: String {
        rawValue
    }
}

/// The tool a `stack --script` creates branches with.
enum StackScriptArgument: String, CaseIterable, ExpressibleByArgument {
    case git
    case graphite

    var flavor: FlowStackScriptFlavor {
        switch self {
        case .git: .git
        case .graphite: .graphite
        }
    }
}

extension Character {
    /// Whether this is one of the digits 0 to 9, as slice numbers and line numbers are written.
    var isASCIIDigit: Bool {
        isASCII && isNumber
    }
}
