extension MemberReceiverBindings {
    struct Binding: Sendable {
        let hint: ReceiverTypeHint
        let evidence: Evidence
        let from: Int
        let through: Int
        let scopeStart: Int?
        var scriptScope: Range<Int>?
        var scriptClassDeclaration: ScriptLocalClassID?
        var scriptCallback = ScriptCallbackValue()
        var scriptCallables: Set<StableID> {
            scriptCallback.targets
        }

        var pythonImport: PythonImportBinding?
        var pythonClassObject: String?
        var pythonModuleClass: PythonModuleClass?
        var pythonCallResult: ReceiverTypeHint?
        var pythonCallableEffects: PythonCallableEffects?
        var pythonDeferredCall: PythonDeferredCall?

        var pythonCallAwaits: Bool {
            pythonCallableEffects.map { !$0.kind.exposesResult(awaited: false) } ?? false
        }

        var type: String? {
            hint.type
        }

        func receiver(named name: String, family: MemberFamily) -> MemberReceiver {
            if let imported = hint.pythonImport {
                return .pythonImportedType(imported)
            }
            if let localClass = hint.scriptClass {
                return .scriptLocalClass(localClass, isStatic: false)
            }
            if let localClass = scriptClassDeclaration {
                return .scriptLocalClass(localClass, isStatic: true)
            }
            if let result = hint.rustResult {
                return .rustResult(result)
            }
            if let type {
                return family == .script ? .scriptType(type, isStatic: false) : .type(type)
            }
            switch evidence {
            case .annotated, .known: return .opaque
            case .variable: return .variable(name)
            case .weak: return .weakLocal
            }
        }
    }
}
