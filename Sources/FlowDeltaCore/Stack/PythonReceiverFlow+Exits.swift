extension PythonReceiverFlow {
    private final class ExitJoin {
        var cursor = 0
        var overlayNames: Set<String> = []
        var delta: Bindings = [:]
    }

    final class ExitCollector {
        let scope: Range<Int>
        private var journal: [String] = []
        private var entryValues: [String: State?] = [:]
        private var byKind: [ExitKind: ExitJoin] = [:]
        private var order: [ExitKind] = []

        init(scope: Range<Int>) {
            self.scope = scope
        }

        func record(_ name: String, previous: State?) {
            if entryValues[name] == nil {
                entryValues[name] = .some(previous)
            }
            journal.append(name)
        }

        func append(_ exit: AbruptExit, in state: Bindings) {
            let previous = byKind[exit.kind]
            let joined = previous ?? ExitJoin()
            if previous == nil {
                order.append(exit.kind)
                byKind[exit.kind] = joined
            }
            var names = Set(journal[joined.cursor...])
            names.formUnion(joined.overlayNames)
            names.formUnion(exit.delta.keys)
            for name in names {
                let current = exit.delta[name] ?? state[name]
                let baseline = entryValues[name] ?? state[name]
                if let value = joined.delta[name] {
                    joined.delta[name] = PythonReceiverFlow.joined([value, current ?? .unknown])
                } else if current != baseline {
                    let value = current ?? .unknown
                    joined.delta[name] = previous == nil
                        ? value : PythonReceiverFlow.joined([baseline ?? .unknown, value])
                }
            }
            joined.cursor = journal.count
            joined.overlayNames = Set(exit.delta.keys)
        }

        var exits: [AbruptExit] {
            order.compactMap { kind in byKind[kind].map { AbruptExit(kind: kind, delta: $0.delta) } }
        }
    }
}
