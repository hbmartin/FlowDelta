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
            fn convert(self) -> Option<u8> where K: Into<u8> { Self::to(self) }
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

    /// A bound whose trait has no single origin, such as `Fn` sugar, a higher-ranked bound, or a trait in a file
    /// outside the analysis, holds when the caller writes it the same way for the same subject in the same module.
    func testABoundWithoutOneOriginHoldsWhenWrittenTheSameWay() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod store;
        use crate::store::Store;
        pub struct Wrap<F>(F);
        impl<F: Fn(u8)> Wrap<F> { fn helper() {} }
        impl<F: Fn(u8)> Wrap<F> { fn run() { Self::helper() } }
        pub struct Ranked<F>(F);
        impl<F> Ranked<F> where F: for<'a> Fn(&'a u8) { fn r_helper() {} }
        impl<F> Ranked<F> where F: for<'a> Fn(&'a u8) { fn r_run() { Self::r_helper() } }
        pub struct Cache<S>(S);
        impl<S: Store> Cache<S> { fn c_helper() {} }
        impl<S: Store> Cache<S> { fn c_run() { Self::c_helper() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run", "Ranked.r_run", "Cache.c_run"]), [
            "Cache.c_run -> Cache.c_helper receiver added",
            "Ranked.r_run -> Ranked.r_helper receiver added",
            "Wrap.run -> Wrap.helper receiver added"
        ])
    }

    /// Text alone does not meet a bound without one origin when it is written differently, read in another
    /// module, or names type parameters the call binds to other types.
    func testABoundWithoutOneOriginStillNeedsTheSameMeaning() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod store;
        mod other;
        pub trait Run<B> { fn run(); }
        pub struct Pick<F>(F);
        impl<F: Fn(u8)> Pick<F> { fn p_helper() {} }
        impl<F: Fn(u16)> Pick<F> { fn p_run() { Self::p_helper() } }
        pub struct Shelf<S>(S);
        mod a {
            use crate::store::Store;
            use crate::Shelf;
            impl<S: Store> Shelf<S> { pub(crate) fn s_helper() {} }
        }
        mod b {
            use crate::other::Store;
            use crate::Shelf;
            impl<S: Store> Shelf<S> { fn s_run() { Self::s_helper() } }
        }
        pub struct Pair<A, B>(A, B);
        impl<A: Fn(B), B> Pair<A, B> { fn q_helper() {} }
        impl<A: Fn(B), B> Run<B> for Pair<A, A> { fn run() { Self::q_helper() } }
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains("_helper") }, [
            "<Pair as Run<B>>.run -> ?q_helper - added",
            "Pick.p_run -> ?p_helper - added",
            "b.Shelf.s_run -> ?s_helper - added"
        ])
    }

    /// `?Sized` relaxes the requirement whatever `Sized` resolves to, since no other trait can be relaxed, even
    /// under a glob of a crate outside the analysis.
    func testARelaxedBoundUnderAnOpaqueGlobStillRelaxesSized() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        use rayon::prelude::*;
        pub struct Wrap<T: ?Sized>(Box<T>);
        impl<T: ?Sized> Wrap<T> { fn helper() {} }
        impl<T: ?Sized> Wrap<T> { fn run() { Self::helper() } }
        impl<T> Wrap<T> { fn sized_run() { Self::helper() } }
        pub struct Strict<T: ?Sized>(Box<T>);
        impl<T> Strict<T> { fn s_helper() {} }
        impl<T: ?Sized> Strict<T> { fn s_run() { Self::s_helper() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run", "Wrap.sized_run", "Strict.s_run"]), [
            "Strict.s_run -> ?s_helper - added",
            "Wrap.run -> Wrap.helper receiver added",
            "Wrap.sized_run -> Wrap.helper receiver added"
        ])
    }

    /// `Self` in an impl for a struct, and a type argument that is a nominal type, a tuple, or an array, meet an
    /// explicit `Sized` bound.
    func testAnExplicitSizedBoundHoldsForSizedTypes() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Wrap<T>(T);
        impl<T> Wrap<T> {
            fn boxed(self) -> Box<Self> where Self: Sized { Box::new(self) }
            fn run(self) { Self::boxed(self); }
        }
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn h() {} }
        impl Holder<String> { fn from_string() { Self::h() } }
        impl Holder<(u8, u8)> { fn from_pair() { Self::h() } }
        impl Holder<[u8; 4]> { fn from_array() { Self::h() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run"]), ["Wrap.run -> Wrap.boxed receiver added"])
        // A caller's name stops at its first parenthesis, so the tuple impl's function reads as `Holder<`.
        XCTAssertEqual(callEdges(to: "h", of: "Holder", in: report), [
            "Holder< -> Holder.h receiver added",
            "Holder<String>.from_string -> Holder.h receiver added",
            "Holder<[u8;4]>.from_array -> Holder.h receiver added"
        ])
    }

    /// `str`, a slice, a trait object, and an alias that may name any of them do not meet a `Sized` bound.
    func testAnExplicitSizedBoundStillRejectsUnsizedTypes() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Shape {}
        pub type Bytes = [u8];
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn h() {} }
        impl Holder<str> { fn from_str() { Self::h() } }
        impl Holder<[u8]> { fn from_slice() { Self::h() } }
        impl Holder<dyn Shape> { fn from_object() { Self::h() } }
        impl Holder<Bytes> { fn from_alias() { Self::h() } }
        """)])
        XCTAssertEqual(callEdges(to: "h", of: "Holder", in: report), [
            "Holder<Bytes>.from_alias -> ?h - added",
            "Holder<[u8]>.from_slice -> ?h - added",
            "Holder<dyn Shape>.from_object -> ?h - added",
            "Holder<str>.from_str -> ?h - added"
        ])
    }

    func testSameWrittenBoundsUseTheirOwnBlockImports() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod left;
        mod right;
        pub struct Wrap<T>(T);
        pub trait Run {
            fn run() -> u8;
            fn read() -> u8 { 27 }
        }
        const _: () = {
            use crate::left::Mark;
            impl<T: Mark> Wrap<T> { fn read() -> u8 { 21 } }
        };
        const _: () = {
            use crate::right::Mark;
            impl<T: Mark> Run for Wrap<T> { fn run() -> u8 { Self::read() } }
        };
        const _: () = {
            use crate::left::Mark;
            impl<T: Mark> Wrap<T> { fn same_bound() -> u8 { Self::read() } }
        };
        """)])
        let edges = callEdges(in: report.callGraph).filter {
            $0.hasPrefix("<Wrap as Run>.run -> ") || $0.hasPrefix("Wrap.same_bound -> ")
        }
        XCTAssertEqual(edges, [
            "<Wrap as Run>.run -> ?read - added",
            "Wrap.same_bound -> Wrap.read receiver added"
        ])
    }

    func testStructSizingFollowsTheSubstitutedTail() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Run { fn pick() -> u8; }
        pub struct Tail<T: ?Sized>(T);
        pub struct Nested<T: ?Sized> { pub first: u8, pub tail: Tail<T> }
        pub struct Holder<T: ?Sized>(Box<T>);
        impl Run for Tail<str> { fn pick() -> u8 { 7 } }
        impl<T: ?Sized> Tail<T> where Self: Sized { fn pick() -> u8 { 4 } }
        impl Tail<str> { fn unsized_self() -> u8 { Self::pick() } }
        impl Tail<u8> { fn sized_self() -> u8 { Self::pick() } }
        pub trait Choose { fn choose() -> u8; }
        impl Choose for Holder<Nested<[u8]>> { fn choose() -> u8 { 9 } }
        impl<T: Sized> Holder<T> { fn choose() -> u8 { 5 } }
        impl Holder<Nested<[u8]>> { fn unsized_argument() -> u8 { Self::choose() } }
        impl Holder<Nested<u8>> { fn sized_argument() -> u8 { Self::choose() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "Tail<str>.unsized_self", "Tail<u8>.sized_self", "Holder<Nested<[u8]>>.unsized_argument",
            "Holder<Nested<u8>>.sized_argument"
        ]), [
            "Holder<Nested<[u8]>>.unsized_argument -> <Holder<Nested<[u8]>> as Choose>.choose receiver added",
            "Holder<Nested<u8>>.sized_argument -> Holder.choose receiver added",
            "Tail<str>.unsized_self -> <Tail<str> as Run>.pick receiver added",
            "Tail<u8>.sized_self -> Tail.pick receiver added"
        ])
    }

    func testDuplicateTailParametersLeaveSizingUncertain() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        struct Tail<T, T>(T);
        struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() {} }
        impl Holder<Tail<u8, str>> { fn broken() { Self::choose() } }
        """)])
        XCTAssertEqual(callEdges(to: "choose", of: "Holder", in: report), [
            "Holder<Tail<u8,str>>.broken -> ?choose - added"
        ])
    }

    /// The edges to `owner`'s function `name`, or to an unresolved callee of that name.
    private func callEdges(to name: String, of owner: String, in report: RevisionFlowDeltaReport) -> [String] {
        callEdges(in: report.callGraph).filter { $0.contains(" -> \(owner).\(name) ") || $0.contains(" -> ?\(name) ") }
    }
}
