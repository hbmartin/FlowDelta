/// Associates source entities with the nodes the call graph assigns, including colliding callable signatures.
package struct CallNodeIdentity {
    private let changeByNode: [StableID: EntityChange]
    private let nodeByChange: [ChangeKey: StableID]

    package func node(for change: EntityChange) -> StableID? {
        nodeByChange[ChangeKey(change)]
    }

    package func change(for node: StableID) -> EntityChange? {
        changeByNode[node]
    }

    package static func assigned(
        in files: [FileFlowDelta], shouldStop: () -> Bool = { false }
    ) -> [(change: EntityChange, node: StableID)]? {
        var result: [(EntityChange, StableID)] = []
        var occurrences: [StableID: Int] = [:]
        for file in files {
            for change in file.entityChanges {
                guard !shouldStop() else { return nil }
                guard isCallable(change.old?.kind ?? change.new?.kind),
                      let entity = change.new ?? change.old
                else { continue }
                let original = CallGraphNode.stableID(for: change)
                let ordinal = occurrences[original, default: 0]
                occurrences[original] = ordinal + 1
                if ordinal == 0 {
                    result.append((change, original))
                } else {
                    let namespace = SourceLanguage(path: entity.path).map(MemberFamily.init) == .script
                        ? "script-call-node" : "call-node-collision"
                    let node = StableID(namespace: namespace, components: [original.rawValue, String(ordinal)])
                    result.append((change, node))
                }
            }
        }
        return result
    }

    package static func isCallable(_ kind: EntityKind?) -> Bool {
        switch kind {
        case .function, .method, .initializer, .deinitializer, .subscriptDeclaration, .operatorDeclaration:
            true
        case .type, .typeExtension, .topLevelBinding, nil:
            false
        }
    }

    private struct ChangeKey: Hashable {
        let base: StableID?
        let target: StableID?

        init(_ change: EntityChange) {
            base = change.old?.id
            target = change.new?.id
        }
    }

    /// Where a node is: its file, by the bytes of its path, its name and its range. Functions alike in two files
    /// whose paths differ only in how an accent is composed are in two places.
    private struct Place: Hashable {
        let path: ExactPath
        let name: String
        let range: SourceRange
    }

    package init(_ report: RevisionFlowDeltaReport) {
        let graphNodes = report.callGraph?.nodes.filter { !$0.external } ?? []
        let byID = Dictionary(graphNodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let byPlace = Dictionary(grouping: graphNodes.compactMap { node -> (Place, StableID)? in
            guard let path = node.path, let range = node.range else { return nil }
            return (Place(path: ExactPath(path), name: node.name, range: range), node.id)
        }, by: \.0)
        let assignments = byID.isEmpty ? [] : Self.assigned(in: report.files) ?? []
        let counts = Dictionary(grouping: assignments, by: { CallGraphNode.stableID(for: $0.change) })
            .mapValues(\.count)
        var places: [(key: ChangeKey, change: EntityChange, place: Place)] = []
        var preferred: [ChangeKey: StableID] = [:]
        for (change, assigned) in assignments {
            guard let entity = change.new ?? change.old else { continue }
            let key = ChangeKey(change)
            let place = Place(path: ExactPath(entity.path), name: entity.qualifiedName, range: entity.range)
            let original = CallGraphNode.stableID(for: change)
            places.append((key, change, place))
            if let expected = byID[assigned], expected.path.map(ExactPath.init) == place.path,
               expected.name == place.name, expected.range == place.range
            {
                preferred[key] = assigned
            } else if counts[original] == 1, let legacy = byID[original],
                      legacy.range == nil || legacy.range == entity.range,
                      legacy.path.map({ ExactPath.isSame($0, as: entity.path) }) ?? true
            {
                preferred[key] = original
            }
        }

        // Earlier or filtered reports may have assigned different ordinals. Reserve exact matches
        // before using a location to recover an unassigned node.
        let reserved = Set(preferred.values)
        var reverse: [StableID: EntityChange] = [:]
        var changes: [ChangeKey: StableID] = [:]
        for item in places {
            let matches = byPlace[item.place]?.map(\.1).filter { !reserved.contains($0) } ?? []
            guard let node = preferred[item.key] ?? (matches.count == 1 ? matches.first : nil),
                  reverse[node] == nil
            else { continue }
            reverse[node] = item.change
            changes[item.key] = node
        }
        nodeByChange = changes
        changeByNode = reverse
    }
}
