extension MemberTypeNames {
    /// Where a type's names resolve: its module, and the file, inline module and offset of its reader.
    struct RustTypeLocation: Hashable {
        let module: RustModules.Module
        let lookup: RustLookup?
    }

    /// A type as a comparison reads it: its spelling where its names resolve, the types a substitution fills its
    /// names with, and the generic parameters in scope there.
    struct RustTypeArgument {
        var spelling: String
        let location: RustTypeLocation
        var bindings: [String: Self] = [:]
        var parameters: Set<String> = []
        /// The reader's scope, where a trait the argument names resolves; an impl found by a projection has none.
        var scope: MemberScope?
        /// The item that declares `parameters`, which may be written at several locations; without one, the
        /// parameters are those of `location` alone.
        var binder: RustBinder?

        func nested(_ spelling: String) -> Self {
            var nested = self
            nested.spelling = spelling
            return nested
        }

        /// Whether a parameter of this argument's and one of the other's, of the same name, are the same parameter.
        func sharesParameters(with other: Self) -> Bool {
            binder == nil && other.binder == nil ? location == other.location : binder == other.binder
        }

        /// Whether `name` here and `otherName` in the other's scope are the same type or const parameter, or nil
        /// when neither is a parameter. A parameter is the same only as the parameter of its name that the same item
        /// declares, never an item of its name.
        func sameParameter(_ name: String, as otherName: String, of other: Self) -> Bool? {
            guard parameters.contains(name) || other.parameters.contains(otherName) else { return nil }
            return name == otherName && sharesParameters(with: other) && parameters.contains(name)
                && other.parameters.contains(otherName)
        }

        /// Whether a path in this argument's scope starts at a type parameter or a name the argument binds.
        func isParameterRooted(_ path: String) -> Bool {
            guard let first = RustModules.pathSegments(path).first, !path.hasPrefix("::") else { return false }
            return bindings[RustModules.typeStem(first)] != nil || parameters.contains(RustModules.typeStem(first))
        }
    }

    /// Keep the argument syntax and its lookup together when a projection returns a type from another impl.
    struct ScopedRustOwner {
        let owner: RustModules.Module?
        let source: RustTypeArgument
        /// The block whose own item the source names. The index records such an item at its module's path, but it is
        /// no other block's or the module's type of its name.
        var block: RustDeclaringBlock?

        var arguments: [RustTypeArgument] {
            let last = owner?.path.last ?? RustModules.pathSegments(source.spelling).last
            return last.map { MemberTypeNames.rustArguments(in: $0).map(source.nested) } ?? []
        }
    }

    /// A block that declares a type, by its file and range.
    struct RustDeclaringBlock: Hashable {
        let file: String
        let range: Range<Int>
    }

    struct RustArgumentKey: Hashable {
        let spelling: String
        let location: RustTypeLocation
        let parameters: Set<String>
        let substitutions: [String: Int]
    }

    /// One lookup owns its visit stack, completed results and work budget. Interning gives a bound argument a
    /// scalar identity even when multiple binders refer to it.
    final class RustProjectionSearch {
        let requiresKnownIdentity: Bool
        private var keys: [RustArgumentKey: Int] = [:]
        var active: Set<Int> = []
        var completed: [Int: [ScopedRustOwner]] = [:]
        var backEdges = 0
        private var remaining = 4096
        private(set) var exhausted = false

        init(requiresKnownIdentity: Bool = false) {
            self.requiresKnownIdentity = requiresKnownIdentity
        }

        func step() -> Bool {
            guard remaining > 0 else {
                exhausted = true
                return false
            }
            remaining -= 1
            return true
        }

        func key(for argument: RustTypeArgument, depth: Int) -> Int? {
            guard depth < 64, step() else { return nil }
            if let bound = argument.bindings[RustModules.identifier(argument.spelling)] {
                return key(for: bound, depth: depth + 1)
            }
            let names = Set(argument.spelling.split {
                !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "#"
            }.map { RustModules.identifier(String($0)) })
            var substitutions: [String: Int] = [:]
            for name in names.intersection(argument.bindings.keys).sorted() {
                guard let bound = argument.bindings[name], let key = key(for: bound, depth: depth + 1)
                else { return nil }
                substitutions[name] = key
            }
            let key = RustArgumentKey(
                spelling: argument.spelling,
                location: argument.location,
                parameters: names.intersection(argument.parameters),
                substitutions: substitutions
            )
            if let interned = keys[key] {
                return interned
            }
            let next = keys.count
            keys[key] = next
            return next
        }
    }
}
