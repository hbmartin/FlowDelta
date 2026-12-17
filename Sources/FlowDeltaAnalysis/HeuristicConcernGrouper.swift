import FlowDeltaCore
import FlowDeltaParse
import Foundation
#if canImport(OSLog)
    import OSLog
#endif

func checkRegroupCancellation() throws(CancellationError) {
    if Task.isCancelled {
        throw CancellationError()
    }
}

/// Groups a revision's entity changes by concern, using calls, name references, member uses and shared types as
/// evidence.
public struct HeuristicConcernGrouper: Sendable {
    private static let logger = Logger(subsystem: "com.flowdelta", category: "Concerns")
    private let typeScopes: TypeScopeCache
    private let reportFallback: @Sendable (TypeScopeCache.FallbackDiagnostic) -> Void
    private let didGroupConcerns: @Sendable () -> Void

    public init() {
        self.init(parseTarget: { try SourceSyntaxParser().parse($0) })
    }

    init(
        parseTarget: @escaping @Sendable (SourceSnapshot) throws -> SyntaxTree,
        reportFallback: @escaping @Sendable (TypeScopeCache.FallbackDiagnostic) -> Void =
            HeuristicConcernGrouper.logFallback,
        didGroupConcerns: @escaping @Sendable () -> Void = {}
    ) {
        typeScopes = TypeScopeCache(parse: parseTarget)
        self.reportFallback = reportFallback
        self.didGroupConcerns = didGroupConcerns
    }

    /// On task cancellation, returns the report's saved concerns or an empty list.
    public func concerns(for report: RevisionFlowDeltaReport) -> [FlowConcern] {
        (try? regroupedConcerns(for: report)) ?? report.concerns ?? []
    }

    /// Returns the revision's concerns, or an empty list if grouping succeeds with no concerns.
    /// Throws `CancellationError` when a regrouping checkpoint observes task cancellation.
    public func regroupedConcerns(for report: RevisionFlowDeltaReport) throws(CancellationError) -> [FlowConcern] {
        try checkRegroupCancellation()
        let report = FailedAnalysisFiles(files: report.files, diagnostics: report.diagnostics).forRegrouping(report)
        let resolution = try resolvedScopes(for: report)
        try checkRegroupCancellation()
        let members = Self.members(of: report, resolvedScopes: resolution.scopes)
        let regrouped = groupConcerns(for: report, members: members)
        didGroupConcerns()
        try checkRegroupCancellation()
        if !members.isEmpty {
            Self.logger.debug("Grouped \(members.count) changes into \(regrouped.count) concerns")
        }
        resolution.fallbackDiagnostics.forEach(reportFallback)
        return regrouped
    }

    private func resolvedScopes(
        for report: RevisionFlowDeltaReport
    ) throws(CancellationError) -> TypeScopeCache.Resolution {
        guard let saved = report.concernTypeScopes else {
            return try typeScopes.resolve(TypeScopeInputs(files: report.files))
        }
        // Version 1 introduced resolved declaration scopes. Later versions use the same stored shape.
        if let version = report.concernScopeVersion, version >= 1 {
            return TypeScopeCache.Resolution(scopes: saved, fallbackDiagnostics: [])
        }

        // Reports written before scope versioning matched Swift extensions across files by name.
        let inputs = TypeScopeInputs(files: report.files, swiftExtensionsOnly: true)
        return try typeScopes.resolve(inputs, retaining: saved)
    }

    private static func logFallback(_ diagnostic: TypeScopeCache.FallbackDiagnostic) {
        switch diagnostic {
        case .file:
            logger.debug("\(diagnostic.message, privacy: .public)")
        case .summary:
            logger.notice("\(diagnostic.message, privacy: .public)")
        }
    }

    private func groupConcerns(for report: RevisionFlowDeltaReport, members: [Member]) -> [FlowConcern] {
        guard !members.isEmpty else { return [] }
        var groups = UnionFind(count: members.count)
        var links: [FlowConcernLink] = []
        func join(_ first: Int, _ second: Int, _ reason: FlowConcernLinkReason, member: Bool? = nil) {
            if groups.union(first, second) {
                links.append(FlowConcernLink(
                    from: members[first].id, to: members[second].id, reason: reason, isMemberReference: member
                ))
            }
        }
        let behavioral = members.indices.filter { members[$0].kind == .behavioral }

        // 1. Calls between changed entities.
        for (caller, callee) in Self.callLinks(in: report, members: members, behavioral: behavioral) {
            join(caller, callee, .call)
        }
        // 2. A changed entity's new body naming another changed entity.
        for first in behavioral {
            let names = members[first].referencedNames
            for second in behavioral where second != first {
                if let name = members[second].referenceName, names.contains(name) {
                    join(first, second, .reference)
                }
            }
        }
        // 3. A changed entity's new use of a member that another changed entity adds or changes.
        for (user, definer) in Self.memberLinks(in: report, members: members, behavioral: behavioral) {
            join(user, definer, .reference, member: true)
        }
        // 4. Leftover singletons join the first entity in the same file and type.
        for index in behavioral where groups.size(of: index) == 1 {
            let keys = members[index].typeKeys
            guard !keys.isEmpty,
                  let anchor = behavioral.first(where: { $0 != index && !members[$0].typeKeys.isDisjoint(with: keys) })
            else { continue }
            join(anchor, index, .sameType)
        }

        let containerAnchors = Self.containerAnchors(in: members, behavioral: behavioral)
        Self.coalesceSharedMembers(members, behavioral: behavioral, containers: containerAnchors, groups: &groups)
        var concerns = behavioralConcerns(
            members: members, groups: &groups, links: links, behavioral: behavioral, containerAnchors: containerAnchors
        )
        concerns += fixedConcerns(
            members: members, containerAnchors: containerAnchors, claimed: Set(concerns.flatMap(\.memberIDs))
        )
        return concerns
    }

    private static func coalesceSharedMembers(
        _ members: [Member], behavioral: [Int], containers: [Int: Int], groups: inout UnionFind
    ) {
        var anchorByID: [StableID: Int] = [:]
        for index in behavioral {
            if let anchor = anchorByID.updateValue(index, forKey: members[index].id) {
                _ = groups.union(anchor, index)
            }
        }
        for index in containers.keys.sorted() {
            guard let anchor = containers[index], members[anchor].kind == .behavioral else { continue }
            if let earlier = anchorByID.updateValue(anchor, forKey: members[index].id) {
                _ = groups.union(earlier, anchor)
            }
        }
    }

    // MARK: Groups

    private func behavioralConcerns(
        members: [Member],
        groups: inout UnionFind,
        links: [FlowConcernLink],
        behavioral: [Int],
        containerAnchors: [Int: Int]
    ) -> [FlowConcern] {
        var byRoot: [Int: [Int]] = [:]
        for index in behavioral {
            byRoot[groups.find(index), default: []].append(index)
        }
        // A type that changed only inside changed members goes with its first behavioral member.
        var containers: [Int: [Int]] = [:]
        for (index, member) in containerAnchors where members[member].kind == .behavioral {
            containers[groups.find(member), default: []].append(index)
        }
        return byRoot.values.sorted { $0[0] < $1[0] }.map { indices in
            let attached = containers[groups.find(indices[0]), default: []].sorted()
            let all = (indices + attached).sorted()
            var ids: Set<StableID> = []
            let memberIDs = all.map { members[$0].id }.filter { ids.insert($0).inserted }
            let containerLinks = attached.compactMap { container in
                containerAnchors[container].map {
                    FlowConcernLink(from: members[container].id, to: members[$0].id, reason: .container)
                }
            }
            let first = members[all[0]]
            let title = memberIDs.count == 1
                ? "`\(first.name)`"
                : "`\(first.name)` and \(memberIDs.count - 1) related change\(memberIDs.count == 2 ? "" : "s")"
            return FlowConcern(
                id: StableID(
                    namespace: "concern",
                    components: [FlowConcernKind.behavioral.rawValue, first.id.rawValue]
                ),
                kind: .behavioral,
                title: title,
                memberIDs: memberIDs,
                links: Self
                    .distinctLinks(links.filter { ids.contains($0.from) && ids.contains($0.to) } + containerLinks)
            )
        }
    }

    private struct LinkKey: Hashable {
        let from: StableID
        let to: StableID
        let reason: FlowConcernLinkReason
    }

    private static func distinctLinks(_ links: [FlowConcernLink]) -> [FlowConcernLink] {
        var position: [LinkKey: Int] = [:]
        var result: [FlowConcernLink] = []
        for link in links where link.from != link.to {
            let key = LinkKey(from: link.from, to: link.to, reason: link.reason)
            if let index = position[key] {
                if result[index].isMemberReference == true, link.isMemberReference != true {
                    result[index] = link
                }
            } else {
                position[key] = result.count
                result.append(link)
            }
        }
        return result
    }

    private static func containerAnchors(in members: [Member], behavioral: [Int]) -> [Int: Int] {
        var anchors: [Int: Int] = [:]
        for index in members.indices where members[index].kind == .container {
            guard let key = members[index].ownTypeKey else { continue }
            let contains = { (member: Int) in
                members[member].typeKey.map(key.contains) ?? false
            }
            anchors[index] = behavioral.first(where: contains) ?? members.indices.first {
                members[$0].kind != .container && contains($0)
            }
        }
        return anchors
    }

    private func fixedConcerns(
        members: [Member], containerAnchors: [Int: Int], claimed: Set<StableID>
    ) -> [FlowConcern] {
        var refactoring: [Int] = []
        var cosmetic: [Int] = []
        for index in members.indices {
            switch members[index].kind {
            case .refactoring:
                refactoring.append(index)
            case .cosmetic:
                cosmetic.append(index)
            case .container:
                // Attached to a behavioral group above, or else to the group of its first changed member.
                let kind = containerAnchors[index].map { members[$0].kind }
                if kind == .behavioral {
                    continue
                }
                if kind == .cosmetic {
                    cosmetic.append(index)
                } else {
                    refactoring.append(index)
                }
            case .behavioral:
                continue
            }
        }
        var held = claimed
        return [
            (FlowConcernKind.refactoring, "Renames, moves and rewrites", refactoring),
            (.cosmetic, "Formatting and cosmetic changes", cosmetic)
        ].compactMap { kind, title, indices in
            let ids = indices.sorted().map { members[$0].id }.filter { held.insert($0).inserted }
            guard !ids.isEmpty else { return nil }
            return FlowConcern(
                id: StableID(namespace: "concern", components: [kind.rawValue]),
                kind: kind,
                title: title,
                memberIDs: ids,
                links: []
            )
        }
    }

    // MARK: Members

    enum MemberKind: Equatable {
        case behavioral, refactoring, cosmetic
        /// A modified type whose only changes are inside its members.
        case container
    }

    struct Member {
        let change: EntityChange
        let id: StableID
        let name: String
        let kind: MemberKind
        /// The file and type that contain the entity, when it is inside one.
        let typeKey: TypeKey?
        /// The file and type the entity is, when it is a type.
        let ownTypeKey: TypeKey?
        /// The name other bodies refer to the entity by, if they can.
        let referenceName: String?
        let referencedNames: Set<String>

        /// The type keys that put the entity in a type: the type it is in, and the type it is.
        var typeKeys: Set<TypeKey> {
            Set([typeKey, ownTypeKey].compactMap(\.self))
        }
    }

    static func members(of report: RevisionFlowDeltaReport, resolvedScopes: ConcernTypeScopes) -> [Member] {
        var members: [(order: (ExactPath, Int, String), member: Member)] = []
        for file in report.files {
            let functions = FunctionDeltaLookup(file.functionDeltas)
            let entities = file.entityChanges
            for change in entities where change.kind != .unchanged {
                guard let entity = change.new ?? change.old, let id = change.entityID else { continue }
                let kind = classify(change, function: functions.function(for: change), in: entities)
                let isType = entity.kind == .type || entity.kind == .typeExtension
                members.append((
                    (ExactPath(entity.path), entity.range.start.utf16Offset, entity.qualifiedName),
                    Member(
                        change: change,
                        id: id,
                        name: entity.name,
                        kind: kind,
                        typeKey: container(of: entity).map { TypeKey(path: ExactPath(entity.path), type: $0) },
                        ownTypeKey: isType ? TypeKey(path: ExactPath(entity.path), type: entity.qualifiedName) : nil,
                        referenceName: referenceName(of: entity),
                        referencedNames: referencedNames(
                            of: change,
                            isType: isType,
                            in: entities,
                            typeParameters: resolvedScopes[entity.path]?[entity.body.id.rawValue].map(Set.init)
                        )
                    )
                ))
            }
        }
        return members.sorted { $0.order < $1.order }.map(\.member)
    }

    /// The parameter clause of a qualified name, which a pure rename or move leaves unchanged.
    static func signature(of entity: SourceEntity) -> Substring {
        entity.qualifiedName.firstIndex(of: "(").map { entity.qualifiedName[$0...] } ?? ""
    }

    static func classify(
        _ change: EntityChange,
        function: FunctionFlowDelta?,
        in entities: [EntityChange]
    ) -> MemberKind {
        switch change.kind {
        case .moved, .renamed:
            // A rename keeps the signature and the rest of the header; a changed parameter clause, such as a new
            // default value, or a new `async` or modifier is behavior.
            if let old = change.old, let new = change.new, old.body.structuralDigest == new.body.structuralDigest,
               signature(of: old) == signature(of: new), old.hasSameDeclarationHeader(as: new)
            {
                return .refactoring
            }
            return .behavioral
        case .modified:
            return classifyModified(change, function: function, in: entities)
        case .added, .removed, .unchanged:
            return .behavioral
        }
    }

    private static func classifyModified(
        _ change: EntityChange, function: FunctionFlowDelta?, in entities: [EntityChange]
    ) -> MemberKind {
        guard let old = change.old, let new = change.new, old.hasSameDeclarationHeader(as: new) else {
            return .behavioral
        }
        if let function {
            switch FlowNoiseFilter.noiseLevel(of: function) {
            case .formatting?, .optionalSyntax?: return .cosmetic
            case .rewrite?: return .refactoring
            case nil:
                guard function.oldGraph != nil, function.newGraph != nil,
                      function.nodes.allSatisfy({ $0.state == .retained }),
                      function.edges.allSatisfy({ $0.state == .retained }),
                      function.dataFlow?.edges.allSatisfy({ $0.state == .retained }) != false
                else { return .behavioral }
                return FlowNoiseClassifier.hasCosmeticBodyChange(change) ? .cosmetic : .behavioral
            }
        }
        guard old.kind == .type || old.kind == .typeExtension else { return .behavioral }
        if ownTokens(of: old, members: entities.compactMap(\.old)) == ownTokens(
            of: new,
            members: entities.compactMap(\.new)
        ) {
            return .container
        }
        let language = SourceLanguage(path: new.path)
        if language == .typescript || language == .javascript, FlowNoiseClassifier.hasCosmeticBodyChange(change) {
            return .cosmetic
        }
        return .behavioral
    }

    /// The names a change's new body uses. A type's body holds its members, so only its own tokens count.
    private static func referencedNames(
        of change: EntityChange,
        isType: Bool,
        in entities: [EntityChange],
        typeParameters: Set<String>?
    ) -> Set<String> {
        guard let new = change.new, let language = SourceLanguage(path: new.path) else { return [] }
        let inner = isType ? memberRanges(in: new, members: entities.compactMap(\.new)) : []
        let read = BodyTokens(body: new.body, language: language, skipping: inner, typeParameters: typeParameters)
        return references(in: read.tokens, identifiers: read.identifiers, typeIdentifiers: read.typeIdentifiers)
            .subtracting([new.name])
    }

    /// Bare identifiers: not a member after `.` (calls reach those through the call graph), and not an argument
    /// label, keyword argument or assignment target before `:` or `=`. A type annotation before `=` still counts.
    static func references(
        in tokens: [String], identifiers: Set<Int>? = nil, typeIdentifiers: Set<Int> = []
    ) -> Set<String> {
        var names: Set<String> = []
        for (index, token) in tokens.enumerated() {
            guard identifiers?.contains(index) != false, let first = token.unicodeScalars.first,
                  first == "_" || CharacterSet.letters.contains(first),
                  token.unicodeScalars.allSatisfy({ $0 == "_" || CharacterSet.alphanumerics.contains($0) })
            else { continue }
            let previous = index > 0 ? tokens[index - 1] : nil
            let next = index + 1 < tokens.count ? tokens[index + 1] : nil
            if previous == "." ||
                (!typeIdentifiers.contains(index) && (next == ":" || (next == "=" && previous != ":")))
            {
                continue
            }
            names.insert(token)
        }
        return names
    }

    /// The type's tokens outside the entities declared inside it, in source order. The walk keeps its own stack, so
    /// that however deeply the type nests it never runs out of the thread's.
    static func ownTokens(of type: SourceEntity, members: [SourceEntity]) -> [String] {
        let inner = memberRanges(in: type, members: members)
        let rules = SourceLanguage(path: type.path).map { LanguageProfile.profile(for: $0).noise }
        let comments = rules?.commentKinds ?? ["comment"]
        var tokens: [String] = []
        // The nodes still to read, the next one last: each node's children go on in reverse, so that they come off
        // in source order.
        var pending = [type.body]
        while let node = pending.popLast() {
            if comments.contains(node.kind) || inner
                .contains(where: { $0.start <= node.range.start && node.range.end <= $0.end })
            {
                continue
            }
            // A field's initial value can be a literal, so a change inside the quotes is the type's own change.
            if rules?.literalKinds.contains(node.kind) == true {
                tokens += FlowNoiseClassifier.literalToken(of: node).map { [$0] } ?? []
            } else if node.children.isEmpty {
                let token = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
                tokens += token.isEmpty ? [] : [token]
            } else {
                pending += node.children.reversed()
            }
        }
        return tokens
    }

    /// The ranges of the members declared inside the type in its file, whose path has the type's path's bytes.
    private static func memberRanges(in type: SourceEntity, members: [SourceEntity]) -> [SourceRange] {
        members.filter {
            $0.id != type.id && ExactPath.isSame($0.path, as: type.path) && type.range.start <= $0.range.start
                && $0.range.end <= type.range.end
        }.map(\.range)
    }

    /// The type part of `Type.name(parameters)`, or nil for a top-level entity.
    static func container(of entity: SourceEntity) -> String? {
        let head = entity.qualifiedName.prefix { $0 != "(" }
        guard let dot = head.lastIndex(of: ".") else { return nil }
        return String(head[..<dot])
    }

    private static func referenceName(of entity: SourceEntity) -> String? {
        switch entity.kind {
        case .initializer, .deinitializer, .subscriptDeclaration, .operatorDeclaration:
            nil
        default:
            entity.name.count > 1 ? entity.name : nil
        }
    }
}

/// Disjoint sets over `0 ..< count` with path compression and union by size.
struct UnionFind {
    private var parent: [Int]
    private var sizes: [Int]

    init(count: Int) {
        parent = Array(0 ..< count)
        sizes = Array(repeating: 1, count: count)
    }

    mutating func find(_ element: Int) -> Int {
        var root = element
        while parent[root] != root {
            root = parent[root]
        }
        var current = element
        while parent[current] != root {
            (parent[current], current) = (root, parent[current])
        }
        return root
    }

    /// Joins the two sets and reports whether they were separate.
    @discardableResult
    mutating func union(_ first: Int, _ second: Int) -> Bool {
        var (left, right) = (find(first), find(second))
        guard left != right else { return false }
        if sizes[left] < sizes[right] {
            swap(&left, &right)
        }
        parent[right] = left
        sizes[left] += sizes[right]
        return true
    }

    mutating func size(of element: Int) -> Int {
        sizes[find(element)]
    }
}
