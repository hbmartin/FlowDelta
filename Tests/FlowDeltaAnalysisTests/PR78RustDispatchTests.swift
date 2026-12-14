@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Rust method dispatch after PR #78: the form a `Self` value takes, inherent items first for `Self::` paths, and
/// receivers whose form is unknown or whose method takes `self` through another type.
final class PR78RustDispatchTests: XCTestCase {
    /// A value that `Self::default()` builds is the impl's own type, whatever form `self` takes in the caller; `self`
    /// itself, bare or in parentheses, keeps the caller's form.
    func testASelfValueTakesTheImplOwnersFormAndSelfTakesTheCallers() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        #[derive(Default)]
        pub struct Set;
        pub trait Tr { fn consume(self); }
        pub trait Tr2 { fn consume(self); }
        impl Tr for Set { fn consume(self) {} }
        impl Tr2 for &Set { fn consume(self) {} }
        impl Set {
            pub fn fresh(&self) { Self::default().consume() }
            pub fn mine(&self) { self.consume() }
            pub fn wrapped(&self) { (self).consume() }
        }
        """)])

        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.hasPrefix("Set.") && $0.contains("consume") }, [
            "Set.fresh -> <Set as Tr>.consume receiver added",
            "Set.mine -> <&Set as Tr2>.consume receiver added",
            "Set.wrapped -> <&Set as Tr2>.consume receiver added"
        ])
    }

    /// `Self::helper()` in a trait impl names the type's inherent function before the trait's, as the result that
    /// the call gives its receiver already does; without an inherent one it names the impl's own.
    func testASelfPathTakesTheInherentFunctionBeforeTheTraits() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        struct Item;
        struct Other;
        struct Product;
        struct Decoy;
        impl Product { fn save(&self) {} }
        impl Decoy { fn save(&self) {} }
        impl Item { fn helper() -> Product { Product } }
        trait Shop { fn helper() -> Decoy; fn run(&self); }
        impl Shop for Item {
            fn helper() -> Decoy { Decoy }
            fn run(&self) { Self::helper().save(); }
        }
        impl Shop for Other {
            fn helper() -> Decoy { Decoy }
            fn run(&self) { Self::helper().save(); }
        }
        """)])

        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains(".run -> ") }, [
            "<Item as Shop>.run -> Item.helper receiver added",
            "<Item as Shop>.run -> Product.save receiver added",
            "<Other as Shop>.run -> <Other as Shop>.helper receiver added",
            "<Other as Shop>.run -> Decoy.save receiver added"
        ])
    }
}
