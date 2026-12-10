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
            if current.body.children.contains(where: {
                $0.kind == "associatedtype_declaration"
                    && $0.firstChild(fieldName: "name").map { MemberReferences.identifier($0.text) } == "Void"
            }) {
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

/// The bodies of a file's Swift protocols and extensions, by the type path each declares, so that whether a method is
/// a protocol's requirement or an extension's member takes one lookup instead of a scan of the file's entities.
struct SwiftMemberContainers: Sendable {
    /// Each type path's bodies, as sorted, disjoint UTF-16 ranges.
    private var protocols: [[String]: [Range<Int>]] = [:]
    private var extensions: [[String]: [Range<Int>]] = [:]

    /// Nil for a file that declares no protocol and no extension.
    init?(entities: [SourceEntity]) {
        for entity in entities {
            if entity.kind == .typeExtension {
                extensions[MemberIndex.typePath(of: entity), default: []].append(entity.body.range.utf16Range)
            } else if entity.kind == .type, entity.declarationHeader?.contains("protocol") == true {
                protocols[MemberIndex.typePath(of: entity), default: []].append(entity.body.range.utf16Range)
            }
        }
        guard !protocols.isEmpty || !extensions.isEmpty else { return nil }
        protocols = protocols.mapValues(Self.union)
        extensions = extensions.mapValues(Self.union)
    }

    /// Whether the method is declared in the body of a protocol of its own type path.
    func isRequirement(_ entity: SourceEntity) -> Bool {
        Self.contains(protocols, entity)
    }

    /// Whether the method is declared in the body of an extension of its own type path.
    func isExtensionMember(_ entity: SourceEntity) -> Bool {
        Self.contains(extensions, entity)
    }

    private static func contains(_ bodies: [[String]: [Range<Int>]], _ entity: SourceEntity) -> Bool {
        guard entity.kind == .method, !entity.resolvedContainerPath.isEmpty,
              let ranges = bodies[MemberIndex.typePath(of: entity)]
        else { return false }
        let offset = entity.range.start.utf16Offset
        var low = 0
        var high = ranges.count
        while low < high {
            let middle = low + (high - low) / 2
            if ranges[middle].lowerBound <= offset {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low > 0 && ranges[low - 1].contains(offset)
    }

    /// The ranges' union, as sorted, disjoint ranges.
    private static func union(_ ranges: [Range<Int>]) -> [Range<Int>] {
        var result: [Range<Int>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = result.last, range.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound ..< max(last.upperBound, range.upperBound)
            } else {
                result.append(range)
            }
        }
        return result
    }
}
