import Foundation

public enum EntityKind: String, Codable, CaseIterable, Sendable {
    case function
    case method
    case initializer
    case deinitializer
    case subscriptDeclaration
    case operatorDeclaration
    case type
    case typeExtension
    case topLevelBinding
}

public struct SourceEntity: Codable, Hashable, Sendable, Identifiable {
    public let id: StableID
    public let kind: EntityKind
    public let name: String
    public let qualifiedName: String
    public let path: String
    public let range: SourceRange
    public let body: SyntaxNode
    /// The callable's receiver, parameter and named-result names, read from its syntax. Nil when the extractor
    /// does not read them for the language, and in 0.2 reports; data flow then parses `qualifiedName`.
    public let parameterNames: [String]?
    /// The callable's named results, which a bare `return` reads, such as Go's `(n int, err error)`. Nil when the
    /// callable has none or the extractor does not read them for the language.
    public let resultNames: [String]?
    /// The declaration's tokens outside its name, body and comments, such as `async def ( x = 1 ) :`: keywords,
    /// modifiers, parameters, results and inheritance. A rename keeps them. Empty when the declaration is its own
    /// body, and nil in reports made before 0.3.2.
    public let declarationHeader: [String]?
    /// The names of the declarations that contain this one, outermost first, such as `["Outer", "Inner"]` for a
    /// method of `Outer.Inner` or `["Service"]` for a Go method with a `*Service` receiver. Nil in reports made
    /// before 0.4; `resolvedContainerPath` then reads the qualified name.
    public let containerPath: [String]?
    /// True when a script method has its own static modifier. Absent in older reports.
    package let scriptIsStatic: Bool?
    /// True for script members declared inside a callable, whose qualified name can repeat in the same file.
    package let scriptLocalMethod: Bool?

    public init(
        id: StableID,
        kind: EntityKind,
        name: String,
        qualifiedName: String,
        path: String,
        range: SourceRange,
        body: SyntaxNode,
        parameterNames: [String]? = nil,
        resultNames: [String]? = nil,
        declarationHeader: [String]? = nil,
        containerPath: [String]? = nil
    ) {
        self.init(
            id: id,
            kind: kind,
            name: name,
            qualifiedName: qualifiedName,
            path: path,
            range: range,
            body: body,
            parameterNames: parameterNames,
            resultNames: resultNames,
            declarationHeader: declarationHeader,
            containerPath: containerPath,
            scriptIsStatic: nil
        )
    }

    package init(
        id: StableID,
        kind: EntityKind,
        name: String,
        qualifiedName: String,
        path: String,
        range: SourceRange,
        body: SyntaxNode,
        parameterNames: [String]?,
        resultNames: [String]?,
        declarationHeader: [String]?,
        containerPath: [String]?,
        scriptIsStatic: Bool?,
        scriptLocalMethod: Bool? = nil
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.qualifiedName = qualifiedName
        self.path = path
        self.range = range
        self.body = body
        self.parameterNames = parameterNames
        self.resultNames = resultNames
        self.declarationHeader = declarationHeader
        self.containerPath = containerPath
        self.scriptIsStatic = scriptIsStatic
        self.scriptLocalMethod = scriptLocalMethod
    }

    /// The container path, or for reports made before 0.4 the qualified name's dot-separated prefix before the
    /// base name. A derived path splits a dotted extension name such as `Outer.Inner` into its parts.
    public var resolvedContainerPath: [String] {
        containerPath ?? Self.derivedContainerPath(qualifiedName: qualifiedName, name: name)
    }

    private static func derivedContainerPath(qualifiedName: String, name: String) -> [String] {
        let head = qualifiedName.firstIndex(of: "(").map { qualifiedName[..<$0] } ?? Substring(qualifiedName)
        let prefix: Substring = if head == name {
            ""
        } else if head.hasSuffix("." + name) {
            head.dropLast(name.count + 1)
        } else {
            head.lastIndex(of: ".").map { head[..<$0] } ?? ""
        }
        guard !prefix.isEmpty else { return [] }
        return topLevelComponents(of: prefix).map { component in
            // A Go receiver reads `*Map[K, V]` in the qualified name and `Map` in the container path, and a Rust
            // trait impl's `<Cart as Display>` reads `Cart`.
            if component.hasPrefix("<"), let range = component.range(of: " as ") {
                return String(component[component.index(after: component.startIndex) ..< range.lowerBound])
            }
            var type = component.drop { $0 == "*" || $0 == "(" }
            if let bracket = type.firstIndex(of: "[") {
                type = type[..<bracket]
            }
            return String(type)
        }
    }

    /// The dot-separated parts of a name, leaving dots inside type arguments such as `[K, pkg.V]` alone.
    private static func topLevelComponents(of name: Substring) -> [Substring] {
        var components: [Substring] = []
        var depth = 0
        var start = name.startIndex
        for index in name.indices {
            switch name[index] {
            case "[", "<":
                depth += 1
            case "]", ">":
                depth = max(depth - 1, 0)
            case "." where depth == 0:
                components.append(name[start ..< index])
                start = name.index(after: index)
            default:
                break
            }
        }
        components.append(name[start...])
        return components
    }

    /// Whether `other` declares the same header, or either header is unknown.
    public func hasSameDeclarationHeader(as other: SourceEntity) -> Bool {
        guard let declarationHeader, let otherHeader = other.declarationHeader else { return true }
        return declarationHeader == otherHeader
    }
}

/// How an entity or syntax match was found. The entity tiers run in the order they are declared; `gumTree` maps
/// syntax nodes inside matched entities.
public enum MatchTier: String, Codable, CaseIterable, Sendable {
    case exactName
    /// The same kind, file, container and name with a different parameter clause. Added in 0.4.
    case signature
    case structuralHash
    case fuzzyTokens
    case gumTree
}

public struct MatchConfidence: Codable, Hashable, Sendable {
    public let tier: MatchTier
    public let score: Double

    public init(tier: MatchTier, score: Double) {
        precondition((0 ... 1).contains(score))
        self.tier = tier
        self.score = score
    }
}

public struct EntityMatch: Codable, Hashable, Sendable {
    public let old: SourceEntity
    public let new: SourceEntity
    public let confidence: MatchConfidence

    public init(old: SourceEntity, new: SourceEntity, confidence: MatchConfidence) {
        self.old = old
        self.new = new
        self.confidence = confidence
    }
}

public enum EntityChangeKind: String, Codable, CaseIterable, Sendable {
    case added
    case removed
    case modified
    case moved
    case renamed
    case unchanged
}

public struct EntityChange: Codable, Hashable, Sendable {
    public let kind: EntityChangeKind
    public let old: SourceEntity?
    public let new: SourceEntity?
    public let confidence: MatchConfidence?

    public init(
        kind: EntityChangeKind,
        old: SourceEntity?,
        new: SourceEntity?,
        confidence: MatchConfidence?
    ) {
        self.kind = kind
        self.old = old
        self.new = new
        self.confidence = confidence
    }
}
