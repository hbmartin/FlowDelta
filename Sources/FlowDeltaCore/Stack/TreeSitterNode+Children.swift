import SwiftTreeSitter

extension Node {
    /// Every child, named or not, in order. A tree cursor steps to a sibling in constant time, while indexing a child
    /// scans its earlier siblings, which is quadratic in the flat child lists that error recovery can leave.
    var cursorChildren: [Node] {
        let cursor = treeCursor
        guard cursor.goToFirstChild() else { return [] }
        var children: [Node] = []
        repeat {
            if let child = cursor.currentNode {
                children.append(child)
            }
        } while cursor.gotoNextSibling()
        return children
    }
}
