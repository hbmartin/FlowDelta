import XCTest

/// `DeepNesting.onSmallStack` never frees on its small stack what its work captures: freeing a tree recurses once per
/// level, and 5,000 levels overflow a 512 KB stack.
final class DeepNestingSupportTests: XCTestCase {
    func testTheSmallStackNeverFreesATreeItsWorkOwns() throws {
        // The work's closure is the tree's only owner. When the thread let go of the closure only as it exited, it
        // often did so after this call had, freed the tree on its own stack, and crashed. A hundred calls crashed
        // every local run.
        for _ in 0 ..< 100 {
            let children = try DeepNesting.onSmallStack { [body = DeepNesting.nestedCalls()] in body.children.count }
            XCTAssertEqual(children, 2)
        }
    }
}
