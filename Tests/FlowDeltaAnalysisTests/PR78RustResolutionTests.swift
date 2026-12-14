@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust projections, imports, trait visibility and call results after PR #78.
final class PR78RustResolutionTests: XCTestCase {
    /// A projection that names itself twice branches at every level, so each repeat must end the search rather than
    /// the depth limit, which would leave about 2^31 calls.
    func testRepeatedProjectionsEndTheSearch() throws {
        let edges = try finishing(within: 60) { [self] in
            try callEdges(in: analyzeMembers([("src/lib.rs", .rust, "", """
            pub struct A;
            pub struct B;
            pub struct C;
            pub struct Pair<X, Y>(X, Y);
            impl A { pub fn load() {} }
            impl B { pub fn load() {} }
            impl C { pub fn load() {} }
            pub trait Twice { type Item; }
            impl Twice for A { type Item = <Pair<<A as Twice>::Item, <A as Twice>::Item> as Twice>::Item; }
            impl<T> Twice for Pair<T, T> { type Item = T; }
            pub trait Loop { type Next; }
            impl Loop for B { type Next = <C as Loop>::Next; }
            impl Loop for C { type Next = <B as Loop>::Next; }
            fn branching() { <A as Twice>::Item::load(); }
            fn cycle() { <B as Loop>::Next::load(); }
            """)]), from: ["branching", "cycle"])
        }
        XCTAssertEqual(edges, ["branching -> ?load - added", "cycle -> ?load - added"])
    }

    /// `String`, references, tuples, slices and arrays name the same type in any module, while a local `String`
    /// shadows the prelude's and differing element types, lengths or mutability stay distinct.
    func testProjectionArgumentsCompareStandardAndStructuralTypesAcrossModules() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T>(T);
        pub struct Pair<A, B>(A, B);
        pub struct Ref<'a>(&'a u8);
        pub trait Shop { type Out; }
        pub trait Repeat { type Out; }
        pub struct Strings;
        pub struct Texts;
        pub struct Tuples;
        pub struct Lefts;
        pub struct Rights;
        pub struct Arrays;
        pub struct Slices;
        pub struct Units;
        pub struct Refs;
        pub struct Same;
        impl Strings { pub fn load() {} }
        impl Texts { pub fn load() {} }
        impl Tuples { pub fn load() {} }
        impl Lefts { pub fn load() {} }
        impl Rights { pub fn load() {} }
        impl Arrays { pub fn load() {} }
        impl Slices { pub fn load() {} }
        impl Units { pub fn load() {} }
        impl Refs { pub fn load() {} }
        impl Same { pub fn load() {} }
        mod left { pub struct Item; }
        mod right { pub struct Item; }
        mod shadow { pub struct String; }
        mod defs {
            use crate::*;
            impl Shop for Holder<String> { type Out = Strings; }
            impl Shop for Holder<&'static str> { type Out = Texts; }
            impl Shop for Holder<(u8, u8)> { type Out = Tuples; }
            impl Shop for Holder<(crate::left::Item, u8)> { type Out = Lefts; }
            impl Shop for Holder<(crate::right::Item, u8)> { type Out = Rights; }
            impl Shop for Holder<[u8; 4]> { type Out = Arrays; }
            impl Shop for Holder<&'static [u16]> { type Out = Slices; }
            impl Shop for Holder<()> { type Out = Units; }
            impl<'a> Shop for Holder<Ref<'a>> { type Out = Refs; }
            impl<T> Repeat for Pair<T, T> { type Out = Same; }
        }
        mod reader {
            use crate::{Holder, Pair, Ref, Repeat, Shop};
            use crate::right::Item;
            fn string() { <Holder<String> as Shop>::Out::load(); }
            fn qualified() { <Holder<std::string::String> as Shop>::Out::load(); }
            fn text() { <Holder<&str> as Shop>::Out::load(); }
            fn tuple() { <Holder<(u8, u8)> as Shop>::Out::load(); }
            fn nested() { <Holder<(Item, u8)> as Shop>::Out::load(); }
            fn array() { <Holder<[u8; 4]> as Shop>::Out::load(); }
            fn slice() { <Holder<&'static [u16]> as Shop>::Out::load(); }
            fn unit() { <Holder<()> as Shop>::Out::load(); }
            fn lifetime() { <Holder<Ref<'static>> as Shop>::Out::load(); }
            fn vectors() { <Pair<Vec<u8>, Vec<u8>> as Repeat>::Out::load(); }
            fn tuples() { <Pair<(u8, &str), (u8, &'static str)> as Repeat>::Out::load(); }
            fn mutable() { <Holder<&mut str> as Shop>::Out::load(); }
            fn longer() { <Holder<[u8; 8]> as Shop>::Out::load(); }
            fn wider() { <Holder<(u8, u8, u8)> as Shop>::Out::load(); }
            fn sliced() { <Holder<&'static [u8]> as Shop>::Out::load(); }
            fn mixed() { <Pair<Vec<u8>, Vec<u16>> as Repeat>::Out::load(); }
        }
        mod shadowed {
            use crate::{Holder, Shop};
            use crate::shadow::String;
            fn local() { <Holder<String> as Shop>::Out::load(); }
        }
        """)])
        let edges = callEdges(in: report.callGraph).filter { $0.hasPrefix("reader.") || $0.hasPrefix("shadowed.") }
        XCTAssertEqual(edges, [
            "reader.array -> Arrays.load receiver added",
            "reader.lifetime -> Refs.load receiver added",
            "reader.longer -> ?load - added",
            "reader.mixed -> ?load - added",
            "reader.mutable -> ?load - added",
            "reader.nested -> Rights.load receiver added",
            "reader.qualified -> Strings.load receiver added",
            "reader.slice -> Slices.load receiver added",
            "reader.sliced -> ?load - added",
            "reader.string -> Strings.load receiver added",
            "reader.text -> Texts.load receiver added",
            "reader.tuple -> Tuples.load receiver added",
            "reader.tuples -> Same.load receiver added",
            "reader.unit -> Units.load receiver added",
            "reader.vectors -> Same.load receiver added",
            "reader.wider -> ?load - added",
            "shadowed.local -> ?load - added"
        ])
    }
}

extension PR78RustResolutionTests {
    /// What `work` returns, or a failure when it does not finish within `seconds`. The work runs on its own thread
    /// with a main-thread-sized stack and keeps running if it hangs, so a hang fails this test instead of the run.
    func finishing<Value>(within seconds: Int, _ work: @escaping () throws -> Value) throws -> Value {
        let handoff = BoundedHandoff(work)
        let thread = Thread { handoff.run() }
        thread.stackSize = 8 << 20
        thread.start()
        return try XCTUnwrap(handoff.wait(seconds: seconds), "did not finish within \(seconds) seconds").get()
    }
}

/// Hands work to the worker thread and its outcome back; the semaphore orders every access to the outcome.
private final class BoundedHandoff<Value>: @unchecked Sendable {
    private let work: () throws -> Value
    private var result: Result<Value, any Error>?
    private let finished = DispatchSemaphore(value: 0)

    init(_ work: @escaping () throws -> Value) {
        self.work = work
    }

    func run() {
        result = Result { try work() }
        finished.signal()
    }

    func wait(seconds: Int) -> Result<Value, any Error>? {
        finished.wait(timeout: .now() + .seconds(seconds)) == .success ? result : nil
    }
}
