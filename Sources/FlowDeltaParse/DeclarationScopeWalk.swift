import FlowDeltaCore

/// Walks a syntax tree in preorder for the entity extractors, passing each node the scope it is declared in.
///
/// The walk keeps its place in each level's children rather than recursing, so no nesting can overflow the thread's
/// stack, and it does not copy nodes onto a stack of its own, so it costs about what a recursive walk does.
enum DeclarationScopeWalk {
    /// Calls `visit` with each node at and below `root` in preorder, the containers of the node's scope and whether
    /// that scope is inside a callable; `visit` returns the scope of the node's children.
    static func walk(
        _ root: SyntaxNode,
        _ visit: (SyntaxNode, [String], Bool) -> (containers: [String], insideCallable: Bool)
    ) {
        var levels = [Level(siblings: [root], containers: [], insideCallable: false)]
        while let top = levels.indices.last {
            let index = levels[top].next
            guard index < levels[top].siblings.count else {
                levels.removeLast()
                continue
            }
            levels[top].next += 1
            let node = levels[top].siblings[index]
            let scope = visit(node, levels[top].containers, levels[top].insideCallable)
            if !node.children.isEmpty {
                levels.append(Level(
                    siblings: node.children,
                    containers: scope.containers,
                    insideCallable: scope.insideCallable
                ))
            }
        }
    }

    /// The children of one node, the next of them to visit, and the scope they are declared in.
    private struct Level {
        let siblings: [SyntaxNode]
        var next = 0
        let containers: [String]
        let insideCallable: Bool

        init(siblings: [SyntaxNode], containers: [String], insideCallable: Bool) {
            self.siblings = siblings
            self.containers = containers
            self.insideCallable = insideCallable
        }
    }
}
