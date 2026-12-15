@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Rust `Self::` paths after PR #82: bounds that compare by identity still match where a caller writes the same
/// requirement as its callee.
final class PR82RustBoundTests: XCTestCase {
    /// A bound on an impl parameter's associated type is met by the same bound on the caller, in the same impl or
    /// another impl of the type, whatever that impl names its parameter.
    func testAnAssociatedTypeBoundMeetsTheSameBound() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        use std::fmt::Debug;
        pub struct Wrap<I>(I);
        impl<I: Iterator> Wrap<I> {
            fn show(&self) where I::Item: Debug {}
            fn run(&self) where I::Item: Debug { Self::show(self) }
        }
        pub struct Pair<I>(I);
        impl<I: Iterator> Pair<I> { fn show(&self) where I::Item: Debug {} }
        impl<I: Iterator> Pair<I> { fn run(&self) where I::Item: Debug { Self::show(self) } }
        impl<J: Iterator> Pair<J> { fn renamed(&self) where J::Item: Debug { Self::show(self) } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run", "Pair.run", "Pair.renamed"]), [
            "Pair.renamed -> Pair.show receiver added",
            "Pair.run -> Pair.show receiver added",
            "Wrap.run -> Wrap.show receiver added"
        ])
    }

    /// The same bound written as a qualified projection of the impl's parameter is met too.
    func testAQualifiedAssociatedTypeBoundMeetsTheSameBound() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        use std::fmt::Debug;
        pub trait Convert<T> { type Output; }
        pub struct Conv<S>(S);
        impl<S: Convert<u8>> Conv<S> {
            fn show(&self) where <S as Convert<u8>>::Output: Debug {}
            fn run(&self) where <S as Convert<u8>>::Output: Debug { Self::show(self) }
        }
        pub struct Wrap<I>(I);
        impl<I: Iterator> Wrap<I> {
            fn show(&self) where <I as Iterator>::Item: Debug {}
            fn run(&self) where <I as Iterator>::Item: Debug { Self::show(self) }
        }
        pub struct Pair<I>(I);
        impl<I: Iterator> Pair<I> { fn show(&self) where <I as Iterator>::Item: Debug {} }
        impl<J: Iterator> Pair<J> { fn run(&self) where <J as Iterator>::Item: Debug { Self::show(self) } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Conv.run", "Wrap.run", "Pair.run"]), [
            "Conv.run -> Conv.show receiver added",
            "Pair.run -> Pair.show receiver added",
            "Wrap.run -> Wrap.show receiver added"
        ])
    }

    /// A bound of another trait on the associated type, or one on another parameter's, or on a projection of another
    /// member, trait, or trait argument, does not meet the callee's.
    func testAnotherAssociatedTypeBoundStillBlocksASelfPath() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        use std::fmt::Debug;
        pub trait Source { type Item; type Other; }
        pub trait Convert<T> { type Output; }
        pub struct Wrap<I>(I);
        impl<I: Iterator> Wrap<I> {
            fn show(&self) where I::Item: Debug {}
            fn run(&self) where I::Item: Clone { Self::show(self) }
        }
        pub struct Pair<I>(I);
        impl<I: Iterator> Pair<I> { fn show(&self) where I::Item: Debug {} }
        impl<I: Iterator> Pair<I> { fn run(&self) where I::Item: Clone { Self::show(self) } }
        pub struct Two<A, B>(A, B);
        impl<A: Iterator, B: Iterator> Two<A, B> {
            fn show(&self) where A::Item: Debug {}
            fn run(&self) where B::Item: Debug { Self::show(self) }
        }
        pub struct Fed<S>(S);
        impl<S: Source + Iterator> Fed<S> {
            fn show(&self) where <S as Source>::Item: Debug {}
            fn member(&self) where <S as Source>::Other: Debug { Self::show(self) }
            fn iterated(&self) where <S as Iterator>::Item: Debug { Self::show(self) }
        }
        pub struct Conv<S>(S);
        impl<S: Convert<u8> + Convert<u16>> Conv<S> {
            fn show(&self) where <S as Convert<u8>>::Output: Debug {}
            fn run(&self) where <S as Convert<u16>>::Output: Debug { Self::show(self) }
        }
        """)])
        let callers: Set = ["Wrap.run", "Pair.run", "Two.run", "Fed.member", "Fed.iterated", "Conv.run"]
        XCTAssertEqual(callEdges(in: report, from: callers), [
            "Conv.run -> ?show - added",
            "Fed.iterated -> ?show - added",
            "Fed.member -> ?show - added",
            "Pair.run -> ?show - added",
            "Two.run -> ?show - added",
            "Wrap.run -> ?show - added"
        ])
    }

    /// An impl for a type of this crate whose module is not among the analyzed files names another impl's function
    /// for the same `crate::` path, or for the same name read through the same imports in the same module.
    func testSelfPathsReachAnotherImplForAnUnanalyzedLocalType() throws {
        let report = try analyzeMembers([("src/mem.rs", .rust, "", """
        use crate::model::User;
        use crate::model::*;
        impl User { fn a() -> u8 { 1 } }
        impl User { fn b() -> u8 { Self::a() } }
        impl Account { fn c() -> u8 { 1 } }
        impl Account { fn d() -> u8 { Self::c() } }
        mod nested {
            use crate::model::User;
            impl User { fn e() -> u8 { Self::a() } }
        }
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains(" -> ") }, [
            "Account.d -> Account.c receiver added",
            "User.b -> User.a receiver added",
            "nested.User.e -> User.a receiver added"
        ])
    }

    /// Different `crate::` paths, or one name read in different modules, still name different unanalyzed types.
    func testUnanalyzedLocalTypesWithDifferentPathsStayDistinct() throws {
        let report = try analyzeMembers([("src/mem.rs", .rust, "", """
        use crate::a::User;
        impl User { fn a() -> u8 { 1 } }
        impl crate::b::User { fn b() -> u8 { Self::a() } }
        mod x {
            use crate::a::*;
            impl Account { pub(crate) fn c() -> u8 { 1 } }
        }
        mod y {
            use crate::b::*;
            impl Account { fn d() -> u8 { Self::c() } }
        }
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains(" -> ") }, [
            "User.b -> ?a - added",
            "y.Account.d -> ?c - added"
        ])
    }

    /// A bound with a lifetime parameter is met by the same bound on the caller, in the same impl or another impl
    /// that names the lifetime differently.
    func testABoundWithALifetimeParameterMeetsTheSameBound() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Deserialize<'de> {}
        pub struct W<'de, T>(&'de T);
        impl<'de, T> W<'de, T> {
            fn helper() where T: Deserialize<'de> {}
            fn run() where T: Deserialize<'de> { Self::helper() }
        }
        impl<'a, T> W<'a, T> { fn other() where T: Deserialize<'a> { Self::helper() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["W.run", "W.other"]), [
            "W.other -> W.helper receiver added",
            "W.run -> W.helper receiver added"
        ])
    }

    /// A bound that requires `'static` is met only by one that supplies `'static`.
    func testAStaticLifetimeBoundRequiresAStaticLifetime() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Foo<'a> {}
        pub struct S<'a, T>(&'a T);
        impl<'a, T> S<'a, T> {
            fn helper() where T: Foo<'static> {}
            fn run() where T: Foo<'a> { Self::helper() }
            fn granted() where T: Foo<'static> { Self::helper() }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["S.run", "S.granted"]), [
            "S.granted -> S.helper receiver added",
            "S.run -> ?helper - added"
        ])
    }
}
