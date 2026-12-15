@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Rust `Self::` paths after PR #82: predicates a lookup cannot prove by resolving one trait, but that the call
/// supplies, the caller writes the same way, or the type plainly meets.
final class PR82RustDispatchTests: XCTestCase {
    /// A bound that names the called function's own type parameter anywhere in its subject or its trait is met by
    /// the call that chooses that parameter.
    func testABoundNamingTheCalleesOwnGenericDoesNotBlockASelfPath() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        use std::borrow::Borrow;
        use std::fmt::Debug;
        pub struct Map<K>(Vec<K>);
        impl<K> Map<K> {
            fn get<Q: ?Sized>(&self, q: &Q) -> bool where K: Borrow<Q> { false }
            fn has(&self, k: &K) -> bool { Self::get(self, k) }
            fn to<U>(self) -> Option<U> where K: Into<U> { None }
            fn convert(self) -> Option<u8> { Self::to(self) }
            fn walk<'a, U>(&self, u: &'a U) where &'a U: IntoIterator {}
            fn walked(&self, v: &Vec<u8>) { Self::walk(self, v) }
            fn show<U>(&self, u: Vec<U>) where Vec<U>: Debug {}
            fn shown(&self, v: Vec<u8>) { Self::show(self, v) }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Map.has", "Map.convert", "Map.walked", "Map.shown"]), [
            "Map.convert -> Map.to receiver added",
            "Map.has -> Map.get receiver added",
            "Map.shown -> Map.show receiver added",
            "Map.walked -> Map.walk receiver added"
        ])
    }

    /// A method generic named like a later path segment, or like the associated type a binding sets, is not
    /// named by the bound, which the caller must still meet.
    func testAMethodGenericOutsideATypePositionKeepsTheBound() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod marker { pub trait Mark {} }
        trait Marker { type Item; }
        struct Wrap<T>(T);
        impl<T> Wrap<T> {
            fn qualified<Mark>() where T: crate::marker::Mark {}
            fn associated<Item>() where T: Marker<Item = u8> {}
            fn missing() { Self::qualified::<u8>(); Self::associated::<u8>(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.missing"]), [
            "Wrap.missing -> ?associated - added",
            "Wrap.missing -> ?qualified - added"
        ])
    }
}
