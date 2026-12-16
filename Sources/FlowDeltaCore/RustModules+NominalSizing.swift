import SwiftTreeSitter

extension RustModules {
    enum NominalSizing: Hashable, Sendable {
        case sized
        /// The type of a struct's last field or an alias's target, the parameters whose arguments it may name,
        /// and the bounds that say which trait declares an associated type it names, such as `I::Item`.
        case tail(String, parameters: [SizingParameter], bounds: Set<ImplBound>)
    }

    /// What a file's declarations that no module path names say about sizes.
    struct SizingFacts: Sendable {
        var aliases: [SizingDeclaration] = []
        /// The structs, enums, unions and aliases that blocks declare, which only their blocks can name.
        var blockTypes: [SizingDeclaration] = []
        var associatedTypes: [TraitAssociatedType] = []
        var traits: [TraitSupertraits] = []
    }

    /// A module's type alias, which no entity records, or a block's type, with what it says about its size.
    struct SizingDeclaration: Hashable, Sendable {
        /// The inline modules the declaration is in, then its name.
        let path: [String]
        let offset: Int
        /// The block the declaration is in, if any.
        var block: Range<Int>?
        let sizing: NominalSizing?
    }

    /// An associated type a trait declares. It is `Sized` unless a `?Sized` bound relaxes it and no other bound
    /// implies `Sized`.
    struct TraitAssociatedType: Hashable, Sendable {
        /// The inline modules the trait is in, then the trait's name.
        let trait: [String]
        let name: String
        /// Whether a `?Sized` bound relaxes it.
        let relaxed: Bool
        /// Its other trait bounds. A standard trait such as `Copy` implies `Sized`, and so does a trait in the
        /// analysis that has such a supertrait. Whether one does depends on what its name resolves to where the
        /// associated type is declared.
        let bounds: [String]
        /// Where the associated type is declared, which is where its bounds' names resolve.
        let offset: Int
        /// The block the trait is in, if any, which no module path names.
        var block: Range<Int>?
    }

    /// A trait's supertraits: the bounds after its name, and those its where clause puts on `Self`.
    struct TraitSupertraits: Hashable, Sendable {
        /// The inline modules the trait is in, then the trait's name.
        let trait: [String]
        /// The supertraits, or nil when a configuration may leave the trait out. Its name then means another trait,
        /// such as the prelude's, so its supertraits prove nothing.
        let supertraits: [String]?
        /// Where the trait is declared, which is where its supertraits' names resolve.
        let offset: Int
        /// The block the trait is in, if any, which no module path names.
        var block: Range<Int>?
    }

    /// Records what a struct, enum, union or alias in a module or a block, or a trait's associated type, says about
    /// its size, and a trait's supertraits, which may imply `Sized`. A `type` item in a trait or an impl is an
    /// associated type, which no path names. A configuration may leave out an item that `gatesItem` says it gates,
    /// and the item's name then means another type, such as the prelude's `String`, so such an item's size is
    /// unknown, and so are such a trait's supertraits and its associated types, which are not recorded.
    static func recordSizing(
        of node: Node,
        in module: [String],
        block: Range<Int>?,
        written: (Node) -> String,
        gatesField: (Node) -> Bool,
        gatesItem: (Node) -> Bool,
        into facts: inout FileFacts
    ) {
        guard let kind = node.nodeType, sizedKinds.contains(kind), let parent = node.parent,
              let name = node.child(byFieldName: "name")
        else { return }
        if kind == "associated_type" {
            guard let trait = parent.parent, !gatesItem(trait) else { return }
            recordAssociatedType(
                node, named: identifier(written(name)), in: module, block: block, written: written, into: &facts
            )
            return
        }
        if kind == "trait_item" {
            facts.sizing.traits.append(TraitSupertraits(
                trait: module + [identifier(written(name))],
                supertraits: gatesItem(node) ? nil : supertraits(of: node, written: written),
                offset: node.range.location,
                block: block
            ))
            return
        }
        let local = parent.nodeType == "block"
        guard local || parent.nodeType == "source_file" || parent.parent?.nodeType == "mod_item" else { return }
        let sizing: NominalSizing? = switch kind {
        case _ where gatesItem(node): nil
        case "struct_item": structSizing(of: node, written: written, configurationGatesField: gatesField)
        case "type_item": aliasSizing(of: node, written: written)
        default: .sized
        }
        var declaration = SizingDeclaration(
            path: module + [identifier(written(name))], offset: node.range.location, sizing: sizing
        )
        if local {
            declaration.block = block
            facts.sizing.blockTypes.append(declaration)
        } else if kind == "type_item" {
            facts.sizing.aliases.append(declaration)
        } else {
            facts.nominalSizing[node.range.location] = sizing
        }
    }

    private static let sizedKinds: Set<String> = [
        "struct_item", "enum_item", "union_item", "type_item", "associated_type", "trait_item"
    ]

    /// The bounds after a trait's name and those its where clause puts on `Self`, other than lifetimes.
    private static func supertraits(of trait: Node, written: (Node) -> String) -> [String] {
        var supertraits: [String] = []
        var bound = trait.child(byFieldName: "bounds")?.namedChild(at: 0)
        while let current = bound {
            if isTraitBound(current) {
                supertraits.append(written(current))
            }
            bound = current.nextNamedSibling
        }
        let predicates = genericBounds(of: trait, written: written).filter { $0.subject == "Self" }
        return supertraits + predicates.map(\.bound).filter { !$0.hasPrefix("'") }.sorted()
    }

    /// Whether a node in a list of bounds names a trait, rather than a lifetime, a `?Sized` that relaxes `Sized`,
    /// or a comment.
    private static func isTraitBound(_ node: Node) -> Bool {
        let kind = node.nodeType ?? ""
        return !["lifetime", "removed_trait_bound"].contains(kind) && !kind.hasSuffix("comment")
    }

    private static func recordAssociatedType(
        _ node: Node,
        named name: String,
        in module: [String],
        block: Range<Int>?,
        written: (Node) -> String,
        into facts: inout FileFacts
    ) {
        guard let trait = node.parent?.parent, trait.nodeType == "trait_item",
              let traitName = trait.child(byFieldName: "name")
        else { return }
        var relaxed = false
        var bounds: [String] = []
        var bound = node.child(byFieldName: "bounds")?.namedChild(at: 0)
        while let current = bound {
            if current.nodeType == "removed_trait_bound" {
                relaxed = true
            } else if isTraitBound(current) {
                bounds.append(written(current))
            }
            bound = current.nextNamedSibling
        }
        facts.sizing.associatedTypes.append(TraitAssociatedType(
            trait: module + [identifier(written(traitName))],
            name: name,
            relaxed: relaxed,
            bounds: bounds,
            offset: node.range.location,
            block: block
        ))
    }

    /// Whether a bound, as written, may name a standard trait that implies `Sized`: `Sized` itself, or one that has
    /// it as a supertrait, such as `Copy` or `Default`, by its bare name or by a path in `std`, `core` or `alloc`. A
    /// module may declare or import its own trait of such a name, so the name must still resolve to the standard
    /// trait.
    static func boundMayImplySized(_ bound: String) -> Bool {
        let segments = pathSegments(bound).map(typeStem)
        guard let name = segments.last, sizedTraits.contains(name) else { return false }
        return segments.count == 1 ? !bound.hasPrefix("::") : ["std", "core", "alloc"].contains(segments[0])
    }

    /// The standard traits that are `Sized` or have it as a supertrait, all in the builtin prelude.
    static let sizedTraits: Set<String> = [
        "Sized", "Clone", "Copy", "Default", "From", "Into", "TryFrom", "TryInto", "FromIterator"
    ]

    /// A type or const parameter, in the order of the arguments that fill it. Lifetimes fill no slot.
    struct SizingParameter: Hashable, Sendable {
        /// A type parameter's name, or nil for a const parameter.
        let name: String?
        /// The type an omitted argument takes, which may name an earlier parameter.
        let defaultType: String?
    }

    /// Only the last field decides a struct's size, so the struct is unknown only when a configuration may leave
    /// out its last field and make an earlier one last.
    static func structSizing(
        of node: Node, written: (Node) -> String, configurationGatesField: (Node) -> Bool
    ) -> NominalSizing? {
        guard !node.hasError else { return nil }
        guard let body = node.child(byFieldName: "body") else { return .sized }
        let ordered = body.nodeType == "ordered_field_declaration_list"
        var field = body.namedChild(at: 0)
        var tail: Node?
        var gatesNext = false
        var gatesTail = false
        while let current = field {
            switch current.nodeType {
            case "field_declaration":
                tail = current.child(byFieldName: "type")
                (gatesTail, gatesNext) = (gatesNext, false)
            case "attribute_item":
                gatesNext = gatesNext || configurationGatesField(current)
            case "visibility_modifier", "line_comment", "block_comment":
                break
            default:
                guard ordered else { return nil }
                tail = current
                (gatesTail, gatesNext) = (gatesNext, false)
            }
            field = current.nextNamedSibling
        }
        guard !gatesTail, !gatesNext else { return nil }
        guard let tail else { return .sized }
        return tailSizing(written(tail), of: node, written: written)
    }

    /// An alias has the size of its target, with its arguments in place of its parameters.
    private static func aliasSizing(of node: Node, written: (Node) -> String) -> NominalSizing? {
        guard !node.hasError, let target = node.child(byFieldName: "type") else { return nil }
        return tailSizing(written(target), of: node, written: written)
    }

    private static func tailSizing(_ tail: String, of node: Node, written: (Node) -> String) -> NominalSizing {
        .tail(
            tail,
            parameters: sizingParameters(of: node, written: written),
            bounds: genericBounds(of: node, written: written)
        )
    }

    private static func sizingParameters(of node: Node, written: (Node) -> String) -> [SizingParameter] {
        var parameters: [SizingParameter] = []
        var next = node.child(byFieldName: "type_parameters")?.namedChild(at: 0)
        while let parameter = next {
            switch parameter.nodeType {
            case "type_parameter":
                parameters.append(SizingParameter(
                    name: parameter.child(byFieldName: "name").map { identifier(written($0)) },
                    defaultType: parameter.child(byFieldName: "default_type").map(written)
                ))
            case "const_parameter":
                parameters.append(SizingParameter(name: nil, defaultType: nil))
            default: break
            }
            next = parameter.nextNamedSibling
        }
        return parameters
    }
}
