@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// What a written Rust type or trait name means after PR #86: unprefixed imports of declared modules, standard names
/// that mean the same in every block, primitive spellings that an item or an import shadows, and trailing types whose
/// size the spelling proves.
final class PR86RustNameTests: XCTestCase {
    /// In Rust 2018 an unprefixed import path can start at a module the importing module declares, so `use
    /// store::Store` names the same local trait as `use crate::store::Store`, and an import in a block still stays in
    /// that block.
    func testAnUnprefixedImportOfADeclaredModuleNamesTheLocalTrait() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod store;
        use dep::Other;
        pub struct Mem;
        const _: () = {
            use store::Store;
            impl Store for Mem { fn sibling(&self) -> u8 { 21 } }
            fn inside(m: Mem) -> u8 { m.sibling() }
        };
        fn outside(m: Mem) -> u8 { m.sibling() }
        mod outer {
            mod cache;
            use cache::Cache;
            pub struct Disk;
            impl Cache for Disk { fn load(&self) -> u8 { 31 } }
            fn nested(d: Disk) -> u8 { d.load() }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["inside", "outside", "outer.nested"]), [
            "inside -> <Mem as Store>.sibling receiver added",
            "outer.nested -> outer.<Disk as Cache>.load receiver added",
            "outside -> ?sibling - added"
        ])
    }
}
