/// Associates source entities with the nodes the call graph assigns, including colliding callable signatures.
package struct CallNodeIdentity {
    package let nodeByEntity: [StableID: StableID]
    package let entityByNode: [StableID: StableID]
    private let nodeByChange: [ChangeKey: StableID]

    package func node(for change: EntityChange) -> StableID? {
        nodeByChange[ChangeKey(change)]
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

    private struct Place: Hashable {
        let path: String
        let name: String
        let range: SourceRange
    }

    package init(_ report: RevisionFlowDeltaReport) {
        let graphNodes = report.callGraph?.nodes.filter { !$0.external } ?? []
        let byID = Dictionary(graphNodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let byPlace = Dictionary(grouping: graphNodes.compactMap { node -> (Place, StableID)? in
            guard let path = node.path, let range = node.range else { return nil }
            return (Place(path: path, name: node.name, range: range), node.id)
        }, by: \.0)
        let assignments = byID.isEmpty ? [] : Self.assigned(in: report.files) ?? []
        let counts = Dictionary(grouping: assignments, by: { CallGraphNode.stableID(for: $0.change) })
            .mapValues(\.count)
        var places: [(change: ChangeKey, entity: StableID, place: Place)] = []
        var preferred: [ChangeKey: StableID] = [:]
        for (change, assigned) in assignments {
            guard let entity = change.new ?? change.old else { continue }
            let key = ChangeKey(change)
            let place = Place(path: entity.path, name: entity.qualifiedName, range: entity.range)
            let original = CallGraphNode.stableID(for: change)
            places.append((key, entity.id, place))
            if let expected = byID[assigned], expected.path == place.path,
               expected.name == place.name, expected.range == place.range
            {
                preferred[key] = assigned
            } else if counts[original] == 1, let legacy = byID[original],
                      legacy.range == nil || legacy.range == entity.range,
                      legacy.path == nil || legacy.path == entity.path
            {
                preferred[key] = original
            }
        }

        // Earlier or filtered reports may have assigned different ordinals. Reserve exact matches
        // before using a location to recover an unassigned node.
        let reserved = Set(preferred.values)
        var found: [StableID: StableID] = [:]
        var reverse: [StableID: StableID] = [:]
        var changes: [ChangeKey: StableID] = [:]
        for item in places {
            let matches = byPlace[item.place]?.map(\.1).filter { !reserved.contains($0) } ?? []
            guard let node = preferred[item.change] ?? (matches.count == 1 ? matches.first : nil),
                  reverse[node] == nil
            else { continue }
            if found[item.entity] == nil {
                found[item.entity] = node
            }
            reverse[node] = item.entity
            changes[item.change] = node
        }
        nodeByChange = changes
        nodeByEntity = found
        entityByNode = reverse
    }
}
