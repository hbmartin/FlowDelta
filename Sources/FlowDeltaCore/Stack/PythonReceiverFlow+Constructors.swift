/// The source identity of a lexical Python class declaration.
struct PythonModuleClass: Hashable, Sendable {
    let path: String
    let offset: Int
}

package struct PythonReceiverImport: Hashable, Sendable {
    indirect enum Origin: Hashable, Sendable {
        case module(String, nestedIn: String?)
        case localClass(PythonModuleClass)
        case alternatives(Set<PythonReceiverImport>)
        /// What an undecorated method of the receiver's class returns, as in `Pool().acquire()`.
        case methodResult(PythonReceiverImport, method: String)
    }

    let origin: Origin
    let typePath: [String]
    package var classOnly = false
    var awaited = false

    package var isLocalClass: Bool {
        if case .localClass = origin {
            return true
        }
        return false
    }

    init(module: String, typePath: [String], nestedIn: String? = nil) {
        origin = .module(module, nestedIn: nestedIn)
        self.typePath = typePath
    }

    init(localClass: PythonModuleClass, typePath: [String]) {
        origin = .localClass(localClass)
        self.typePath = typePath
        classOnly = true
    }

    init(alternatives: Set<PythonReceiverImport>) {
        origin = .alternatives(alternatives)
        typePath = []
    }

    init(resultOf method: String, on receiver: PythonReceiverImport) {
        origin = .methodResult(receiver, method: method)
        typePath = []
    }
}

extension PythonReceiverFlow {
    static func constructor(
        _ type: String, binding: (String) -> MemberReceiverBindings.Binding?
    ) -> ReceiverTypeHint {
        let parts = type.split(separator: ".").map(String.init)
        guard let root = parts.first else { return ReceiverTypeHint() }
        guard let local = binding(root) else {
            return parts.last?.first?.isUppercase == true ? ReceiverTypeHint(type: type) : ReceiverTypeHint()
        }
        if let declaration = local.pythonModuleClass {
            return ReceiverTypeHint(pythonImport: PythonReceiverImport(localClass: declaration, typePath: parts))
        }
        if let type = local.pythonClassObject, parts.count == 1 {
            return ReceiverTypeHint(type: type)
        }
        guard let origin = local.pythonImport else { return ReceiverTypeHint() }
        let tail = Array(parts.dropFirst())
        let imported: PythonReceiverImport
        switch origin {
        case let .alternatives(origins):
            return constructorAlternatives(type, binding: local, origins: origins)
        case let .symbol(module, member):
            if tail.isEmpty {
                imported = PythonReceiverImport(module: module, typePath: [member])
            } else {
                let separator = module.hasSuffix(".") ? "" : "."
                imported = PythonReceiverImport(
                    module: module + separator + member,
                    typePath: tail,
                    nestedIn: module
                )
            }
        case let .namespace(module):
            guard !tail.isEmpty else { return ReceiverTypeHint() }
            imported = PythonReceiverImport(module: module, typePath: tail)
        case let .package(modules):
            let path = parts.joined(separator: ".")
            guard !modules.contains(path),
                  let module = modules.filter({ path.hasPrefix($0 + ".") }).max(by: { $0.count < $1.count })
            else { return ReceiverTypeHint() }
            let symbol = path.dropFirst(module.count + 1).split(separator: ".").map(String.init)
            imported = PythonReceiverImport(module: module, typePath: symbol)
        }
        return ReceiverTypeHint(pythonImport: imported)
    }

    private static func constructorAlternatives(
        _ type: String,
        binding: MemberReceiverBindings.Binding,
        origins: Set<MemberReceiverBindings.PythonImportBinding>
    ) -> ReceiverTypeHint {
        let candidates = origins.compactMap { alternative in
            var binding = binding
            binding.pythonImport = alternative
            return constructor(type) { _ in binding }.pythonImport
        }
        guard candidates.count == origins.count else { return ReceiverTypeHint() }
        return ReceiverTypeHint(pythonImport: PythonReceiverImport(alternatives: Set(candidates)))
    }
}
