extension MemberIndex {
    package func hasUnshadowedSwiftVoid(for entity: SourceEntity, side: Side) -> Bool {
        let names = typeNames(on: side)
        guard !names.swiftAliasNames.contains("Void"), names.declared[.swift]?.contains("Void") != true else {
            return false
        }

        let origin = scope(of: entity, family: .swift, side: side)
        let protocols = swiftProtocols[side] ?? [:]
        guard let owner = origin.typePath.last else { return true }
        var pending = protocols[owner, default: []].filter {
            Self.typePath(of: $0) == origin.typePath
                && canSee(type: origin.typePath, in: $0.path, from: origin)
        }
        var visited: Set<StableID> = []
        while let current = pending.popLast() {
            guard visited.insert(current.id).inserted else { continue }
            if current.body.children.contains(where: Self.declaresAssociatedVoid) {
                return false
            }
            let declaring = scope(of: current, family: .swift, side: side)
            for inherited in Self.inheritedProtocols(of: current) {
                guard let name = inherited.last else { continue }
                pending += protocols[name, default: []].filter { candidate in
                    let path = Self.typePath(of: candidate)
                    let qualified = [Self.swiftModule(ofPath: candidate.path)].compactMap(\.self) + path
                    return (inherited == qualified || inherited.count == 1 || inherited == path)
                        && canSee(type: path, in: candidate.path, from: declaring)
                }
            }
        }
        return true
    }

    private static func declaresAssociatedVoid(_ node: SyntaxNode) -> Bool {
        if node.kind == "associatedtype_declaration" {
            return node.firstChild(fieldName: "name")?.text == "Void"
        }
        // Conditional protocol members can be active in another build configuration.
        return node.kind == "conditional_compilation_block" && node.children.contains(where: declaresAssociatedVoid)
    }

    private static func inheritedProtocols(of entity: SourceEntity) -> [[String]] {
        guard let header = entity.declarationHeader, let keyword = header.firstIndex(of: "protocol") else { return [] }
        var depth = 0
        var names: [[String]] = []
        var name: [String] = []
        let suffix = header.dropFirst(keyword + 1)
        for token in suffix.prefix(while: { $0 != "where" }) {
            if token == "<" {
                depth += 1
            } else if token == ">" {
                depth -= 1
            } else if depth == 0 {
                if token == "," || token == "&" {
                    names.append(name)
                    name = []
                } else if token != ":", token != "." {
                    name.append(token)
                }
            }
        }
        names.append(name)
        return names
    }
}
