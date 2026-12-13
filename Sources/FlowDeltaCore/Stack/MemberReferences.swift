import Foundation

/// A changed entity's new or dropped read of a member that another changed entity adds, changes or removes, such as
/// a function's new `branch.flowCaseSourceHeader` and the extension that adds that computed property.
package struct MemberReference: Comparable, Hashable, Sendable {
    /// The entity whose body reads the member.
    package let user: StableID
    /// The entity that adds, changes or removes the member.
    package let definer: StableID
    package let member: String
    /// Whether the definer removes the member and the user stops reading it, so the user's change lands first.
    package let isRemoval: Bool
    /// Whether the definer changes only the member's value or body, so the user builds without it: the two are one
    /// concern, but neither has to land first.
    package let isBodyOnly: Bool

    package init(user: StableID, definer: StableID, member: String, isRemoval: Bool = false, isBodyOnly: Bool = false) {
        self.user = user
        self.definer = definer
        self.member = member
        self.isRemoval = isRemoval
        self.isBodyOnly = isBodyOnly
    }

    /// The entity whose change lands first: the definer, or the user when the definer removes the member.
    package var prerequisite: StableID {
        isRemoval ? user : definer
    }

    /// The entity whose change needs the other's.
    package var dependent: StableID {
        isRemoval ? definer : user
    }

    package static func < (lhs: MemberReference, rhs: MemberReference) -> Bool {
        (lhs.user, lhs.definer, lhs.member, (lhs.isRemoval ? 1 : 0) + (lhs.isBodyOnly ? 2 : 0))
            < (rhs.user, rhs.definer, rhs.member, (rhs.isRemoval ? 1 : 0) + (rhs.isBodyOnly ? 2 : 0))
    }
}

/// Finds the member references between a revision's changed entities, which neither the call graph nor bare name
/// references see.
///
/// A member is a method entity, or a declaration in a type's own body that is not an entity of its own: a Swift
/// property or enum case, a TypeScript or JavaScript field, a Python class attribute or a Go struct field or
/// interface method. A plain `self.name = …` or `this.name = …` assignment in a Python or script method declares one
/// too. A function declared inside another callable is not a member.
///
/// An entity **adds** a member it declares only in the target, **removes** one it declares only in the base, and
/// **changes** one whose declaration differs outside its value or body: a method's parameters, results or modifiers,
/// or a property's type. A change to a method's or property's body or value alone is **body-only**: a new read of it
/// builds without it, so it links only through a typed receiver (the first two rules below), and the link joins a
/// concern without ordering a stack plan (`MemberReference.isBodyOnly`).
///
/// An entity **starts reading** a member when its target body reads `.name` through some receiver more often than its
/// base body does, and **stops reading** it when its base body does so: rewriting `x.name` as `y.name` does both. In
/// Python, TypeScript and JavaScript, where a plain assignment such as `self.x = 1` can declare its member, its target
/// is a write, not a read; a compound `self.x += 1` reads too. In Swift and Go an assignment needs the member's
/// declaration, so it reads it. A Swift callable in a type also reads each bare name that it does not bind, as
/// `self.name` (`MemberImplicitReads`), so rewriting one as the other is neither a start nor a stop. A TypeScript or
/// JavaScript destructuring such as `const {width} = frame` reads `frame.width`. Only the receivers of the added (or
/// dropped) reads count. A read links to a definer, other than the reader, that adds or changes the member (for a
/// read that starts) or removes it (for one that stops), when:
/// - the receiver is a type: `self`, `this`, `Self`, `cls` or a Go method's receiver inside that type, the type's
///   name, a Swift `typealias` of it, or a call to the type's constructor or to a callable that the analyzed files
///   declare to return it. A type name that is not the definer's type links nothing.
/// - the receiver is a variable named after the definer's type with a lowercase first letter, such as `cart`.
/// - the receiver is another variable, and the definer's type is the only type in the analyzed files, on either side,
///   that declares a member of that name, which is new by name (or, for a read that stops, gone by name) and not one
///   of `commonNames`.
/// - the read is a Swift implicit member or key path such as `.python` or `\.depth`, and the definer declares it in a
///   type's body (not as a method) of a type the reader is in or names; or, by the rule for another variable, of a
///   type that both sides declare, since a new type's cases may mirror an older type's. An implicit member
///   expression such as `.python` names only an enum case or a `static` or `class` property; a key path names any.
///
/// Types are told apart by their full paths (`MemberIndex.typePath(of:)`), so `FeatureA.State` and `FeatureB.State`
/// are two types, and a method in an `extension FeatureA.State` reads the first. A type name, including the one a
/// variable is named after, means the type of that name nested in or around the reader's type, from the innermost
/// out, then a top-level one, and otherwise the only one (`MemberIndex.resolve(type:in:)`); a name that means several
/// types links nothing. A reader links only to a type it can name there (`MemberIndex.canSee(type:in:from:named:)`):
/// in TypeScript, JavaScript and Python, one in its own file, or one that an import of another file's module names,
/// by the name the reader writes, or that the reader qualifies with the module's namespace; in Go, one in its own
/// package directory; in Swift, any type, except that of a type that several SwiftPM modules declare, its own
/// module's, or else the only one its file imports.
///
/// A subscript result, another call's result, an imported module or package, or a well-known global such as `console`
/// says nothing about the type, so it links nothing. Readers and definers link only within a language, except that
/// TypeScript and JavaScript link to each other. A reader outside test paths (`SourcePathRole.isTest`) never links to a
/// definer in one, and for it a type that only test code declares makes no member name ambiguous; a test reader sees
/// every definer.
package enum MemberReferences {
    /// Member names that standard collections, strings, results, loggers and views share, lowercased, so that a read
    /// through a variable says nothing about which type it reads. Names compare case-insensitively.
    package static let commonNames: Set<String> = [
        "add", "append", "apply", "call", "catch", "children", "clear", "close", "contains", "content", "copy", "count",
        "data", "debug", "delete", "description", "display", "error", "filter", "first", "foreach", "get", "has",
        "id", "includes", "index", "info", "isempty", "items", "join", "key", "keys", "kind", "label", "last", "len",
        "length", "log", "map", "message", "name", "next", "open", "options", "parent", "path", "pop", "push",
        "rawvalue", "read", "reduce", "remove", "reset", "result", "run", "send", "set", "size", "slice", "sort",
        "sorted", "split", "start", "state", "status", "stop", "string", "text", "then", "title", "tostring", "type",
        "update", "value", "values", "warn", "write"
    ]

    /// The links in user, definer, member and direction order.
    package static func references(in files: [FileFlowDelta]) -> [MemberReference] {
        let revision = MemberRevision(files: files)
        var found: Set<MemberReference> = []
        for use in revision.uses {
            for definition in definers(of: use, among: revision.definitions[use.member] ?? [], in: revision) {
                found.insert(MemberReference(
                    user: use.entity,
                    definer: definition.entity,
                    member: use.member,
                    isRemoval: use.isGone,
                    isBodyOnly: definition.change == .body
                ))
            }
        }
        return found.sorted()
    }

    /// The entities a read links to, by the rules above.
    private static func definers(
        of use: MemberUse,
        among definitions: [MemberDefinition],
        in revision: MemberRevision
    ) -> [MemberDefinition] {
        // A reader outside test paths never links to a test definer, and such a definer makes no name ambiguous.
        let available = definitions.filter { definition in
            definition.family == use.family && definition.entity != use.entity
                && (definition.change == .removed) == use.isGone && (use.isTest || !definition.isTest)
        }
        guard !available.isEmpty else { return [] }
        let candidates = available.filter { $0.scriptLocalClass == nil }
        let index = revision.index
        var linked: [MemberDefinition] = []
        for receiver in use.receivers {
            switch receiver {
            case .implicit:
                // An implicit member expression such as `.empty` names a case or a static member; a key path such as
                // `\.depth` names an instance member.
                let named = candidates.filter { definition in
                    !definition.isMethod && definition.change != .body && (definition.isTypeLevel || use.readsKeyPath)
                }
                linked += implicitMatches(named, use: use, index: index)
            case .opaque:
                break
            case .weakLocal:
                if !use.isGone {
                    linked += sole(candidates, use: use, index: index)
                }
            case let .variable(name):
                let instances = use.family == .script ? candidates
                    .filter { $0.scriptAccessLevels.contains(false) } : candidates
                linked += variableMatches(instances, variable: name, use: use, index: index)
            case let .rustResult(result):
                linked += rustResultMatches(result, candidates: candidates, scope: use.scope, index: index)
            default:
                linked += typedMatches(receiver, in: use, candidates: candidates, available: available, index: index)
            }
        }
        return linked
    }

    private static func typedMatches(
        _ receiver: MemberReceiver,
        in use: MemberUse,
        candidates: [MemberDefinition],
        available: [MemberDefinition],
        index: MemberIndex
    ) -> [MemberDefinition] {
        switch receiver {
        case let .scriptLocalClass(local, isStatic):
            return available.filter { $0.scriptLocalClass == local && $0.scriptAccessLevels.contains(isStatic) }
        case let .owner(path):
            return candidates.filter { definition in
                definition.typePath == path
                    && index.canSee(type: path, in: definition.path, from: use.scope)
            }
        case let .propertyType(declaration):
            let owner = declaration.family == .go
                ? index.goMemberOwner(use.member, receiver: declaration.typePath, scope: declaration)
                : declaration.typePath
            return candidates.filter {
                $0.typePath == owner && index.sameUnit(path: $0.path, as: declaration)
                    && (declaration.family != .script || $0.scriptAccessLevels.contains(false))
            }
        case let .pythonImportedType(imported):
            guard let declaration = index.pythonImportedScope(imported, from: use.scope) else { return [] }
            return candidates.filter { $0.typePath == declaration.typePath && $0.path == declaration.path }
        case let .scriptImportedType(declaration, isStatic):
            return candidates.filter {
                $0.typePath == declaration.typePath && index.sameUnit(path: $0.path, as: declaration)
                    && $0.scriptAccessLevels.contains(isStatic)
            }
        case let .scriptType(name, isStatic):
            guard let type = index.resolve(type: name, in: use.scope) else { return [] }
            return candidates.filter {
                $0.typePath == type && $0.scriptAccessLevels.contains(isStatic)
                    && index.canSee(type: type, in: $0.path, from: use.scope, named: name)
            }
        case let .type(name):
            guard let receiverType = index.resolve(type: name, in: use.scope) else { return [] }
            let type = use.family == .go
                ? index.goMemberOwner(use.member, receiver: receiverType, scope: use.scope) : receiverType
            return candidates.filter { definition in
                definition.typePath == type
                    && index.canSee(type: definition.typePath, in: definition.path, from: use.scope, named: name)
            }
        default:
            return []
        }
    }

    private static func rustResultMatches(
        _ result: RustResultType, candidates: [MemberDefinition], scope: MemberScope, index: MemberIndex
    ) -> [MemberDefinition] {
        guard let origin = index.rustResultOrigin(result, from: scope) else { return [] }
        let stem = origin.path.last.map { Array(origin.path.dropLast()) + [RustModules.typeStem($0)] }
        let matches = candidates.filter { index.isRustCrate(origin.crate, at: $0.path, side: scope.side) }
        let exact = matches.filter { $0.typePath == origin.path }
        return exact.isEmpty ? matches.filter { $0.typePath == stem } : exact
    }

    /// The candidates whose type the variable is named after, when that name means their type where the reader is,
    /// or else those of the sole declaring type.
    private static func variableMatches(
        _ candidates: [MemberDefinition],
        variable: String,
        use: MemberUse,
        index: MemberIndex
    ) -> [MemberDefinition] {
        let named = candidates.filter { lowercasingFirst($0.container) == variable }
        guard !named.isEmpty else { return sole(candidates, use: use, index: index) }
        let visible = named.filter { definition in
            definition.typePath == index.resolve(type: definition.container, in: use.scope)
                && index.canSee(
                    type: definition.typePath,
                    in: definition.path,
                    from: use.scope,
                    named: definition.container
                )
        }
        return visible.isEmpty ? sole(candidates, use: use, index: index) : visible
    }

    /// The candidates of the type the reader is in or names, or else those of the sole declaring type, when the base
    /// and the target both declare the definer.
    private static func implicitMatches(
        _ candidates: [MemberDefinition],
        use: MemberUse,
        index: MemberIndex
    ) -> [MemberDefinition] {
        let named = candidates.filter { definition in
            definition.typePath == use.scope.typePath || use.names.contains(definition.container)
                && definition.typePath == index.resolve(type: definition.container, in: use.scope)
        }
        guard !named.isEmpty else { return sole(candidates.filter(\.isModified), use: use, index: index) }
        return named.filter { index.canSee(type: $0.typePath, in: $0.path, from: use.scope) }
    }

    /// The candidates of the only type in the analyzed files that declares a member new (or, for a read that stops,
    /// gone) by name, unless the name is common.
    private static func sole(
        _ candidates: [MemberDefinition],
        use: MemberUse,
        index: MemberIndex
    ) -> [MemberDefinition] {
        guard !MemberIndex.isCommon(use.member),
              let type = index.soleType(of: use.member, isGone: use.isGone, in: use.scope)
        else { return [] }
        return candidates.filter { definition in
            definition.typePath == type && (definition.change == .added || definition.change == .removed)
                && index.canSee(type: type, in: definition.path, from: use.scope)
        }
    }

    /// The name with its first letter lowercased, as a variable named after its type is spelled: `cart` for `Cart`.
    package static func lowercasingFirst(_ name: String) -> String {
        name.prefix(1).lowercased() + name.dropFirst()
    }

    /// Whether the text is a member name: a letter, `_`, `$` or a private `#`, then letters, digits, `_` or `$`.
    package static func identifier(_ text: String) -> String {
        guard text.count >= 2, text.first == "`", text.last == "`" else { return text }
        return String(text.dropFirst().dropLast())
    }

    static func isIdentifier(_ text: String) -> Bool {
        let scalars = text.unicodeScalars
        guard let first = scalars.first,
              first == "_" || first == "$" || first == "#" || CharacterSet.letters.contains(first)
        else { return false }
        return scalars.dropFirst().allSatisfy { $0 == "_" || $0 == "$" || CharacterSet.alphanumerics.contains($0) }
            && (first != "#" || scalars.count > 1)
    }
}
