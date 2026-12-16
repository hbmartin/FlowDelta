@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Whether a Rust associated type is `Sized` after PR #99: each type read where it is written, with the generics of
/// the item that declares them, including const generics, and no others.
final class PR99RustSizingBinderTests: XCTestCase {
    /// A binding in an impl's header, such as `Walk<Stride = Slice>`, names the type `Slice` the header sees, here
    /// the module's unsized struct, which a method's generic of the same name does not hide; rustc runs the trait's
    /// function. A binding in the method's own bounds names the method's generic, which is `Sized`.
    func testABindingIsSizedWhereItIsWritten() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Walk { type Stride: ?Sized; }
        pub struct Wrap<T>(T);
        pub struct Slice([u8]);
        impl<T: Walk> Wrap<T> where <T as Walk>::Stride: Sized { fn pick() -> u8 { 4 } }
        impl<T: Walk> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl<T: Walk + Walk<Stride = Slice>> Wrap<T> { fn run<Slice>() -> u8 { Self::pick() } }
        impl<T: Walk> Wrap<T> { fn generic<Slice>() -> u8 where T: Walk<Stride = Slice> { Self::pick() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run", "Wrap.generic"]), [
            "Wrap.generic -> Wrap.pick receiver added",
            "Wrap.run -> <Wrap as Pick>.pick receiver added"
        ])
    }

    /// `impl Wrap<Token>` fills the candidate's `T` with the module's `Token`, which a method's generic of the same
    /// name does not hide, so the method's binding `Stride = u8` is not on `<Token as Walk>::Stride`, which rustc
    /// normalizes to `str` and so runs the trait's function. Only a bound on the module's `Token` decides its size.
    func testAMethodsGenericIsNoTypeItsImplsHeaderNames() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Walk { type Stride: ?Sized; }
        pub struct Wrap<T>(T);
        pub struct Token;
        impl Walk for Token { type Stride = str; }
        impl<T: Walk> Wrap<T> where <T as Walk>::Stride: Sized { fn pick() -> u8 { 4 } }
        impl<T: Walk> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl Wrap<Token> {
            fn run<Token: Walk + Walk<Stride = u8>>() -> u8 { Self::pick() }
            fn proven<Token: Walk + Walk<Stride = u8>>() -> u8 where crate::Token: Walk + Walk<Stride = str> {
                Self::pick()
            }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap<Token>.run", "Wrap<Token>.proven"]), [
            "Wrap<Token>.proven -> <Wrap as Pick>.pick receiver added",
            "Wrap<Token>.run -> ?pick - added"
        ])
    }

    /// The module's `Token` that `impl Wrap<Token>` fills the candidate's `T` with is no generic of the caller's, even
    /// where a method has a generic of that name, so nothing says `<Token as Walk>::Stride` is unsized. rustc
    /// normalizes it to `u8` through the impl and runs the inherent function; without that impl in the bounds, the
    /// size is unknown, and a bound on the module's `Token` decides it.
    func testANominalOwnerIsNoCallersGenericOfItsName() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Walk { type Stride: ?Sized; }
        pub struct Wrap<T>(T);
        pub struct Token;
        impl Walk for Token { type Stride = u8; }
        impl<T: Walk> Wrap<T> where <T as Walk>::Stride: Sized { fn pick() -> u8 { 4 } }
        impl<T: Walk> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl Wrap<Token> {
            fn run<Token>() -> u8 { Self::pick() }
            fn bound<Token>() -> u8 where crate::Token: Walk + Walk<Stride = u8> { Self::pick() }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap<Token>.run", "Wrap<Token>.bound"]), [
            "Wrap<Token>.bound -> Wrap.pick receiver added",
            "Wrap<Token>.run -> ?pick - added"
        ])
    }

    /// A method's generic `Token: ?Sized` says nothing about the size of the module's `Token` that its impl's type
    /// names, which is `Sized`, and a method's bound `Token: Walk<Stride = u8>` meets no bound on it, as the impl
    /// that sets `Stride = str` makes rustc run the trait's function.
    func testAReceiversArgumentIsSizedAndBoundWhereItsImplNamesIt() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Walk { type Stride: ?Sized; }
        pub struct Token;
        impl Walk for Token { type Stride = str; }
        pub struct Wrap<T: ?Sized>(Box<T>);
        impl<T> Wrap<T> { fn pick() -> u8 { 4 } }
        impl<T: ?Sized> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl Wrap<Token> { fn sized<Token: ?Sized>() -> u8 { Self::pick() } }
        pub struct Pair<T>(T);
        impl<T: Walk<Stride = u8>> Pair<T> { fn pick() -> u8 { 4 } }
        impl<T: Walk> Pick for Pair<T> { fn pick() -> u8 { 3 } }
        impl Pair<Token> { fn bound<Token: Walk<Stride = u8>>() -> u8 { Self::pick() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap<Token>.sized", "Pair<Token>.bound"]), [
            "Pair<Token>.bound -> ?pick - added",
            "Wrap<Token>.sized -> Wrap.pick receiver added"
        ])
    }

    /// `<Key as Has>::Item` over a method's generic `Key` is no member of the struct `Key`, whose impl sets `u8`, so a
    /// binding on `Walk<<Key as Has>::Item>` is on another instance than `Walk<u8>`, which leaves the size unknown;
    /// rustc reads `u16` through the generic's bound and runs the trait's function. Over the struct, the impl
    /// normalizes it to `u8`, and the binding decides.
    func testAProjectionOverAGenericIsNoMemberOfATypeOfItsName() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Has { type Item; }
        pub trait Walk<X> { type Stride: ?Sized; }
        pub struct Wrap<T>(T);
        pub struct Key;
        impl Has for Key { type Item = u8; }
        impl<T: Walk<u8>> Wrap<T> where <T as Walk<u8>>::Stride: Sized { fn pick() -> u8 { 4 } }
        impl<T: Walk<u8>> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl<T: Walk<u8>> Wrap<T> {
            fn run<Key: Has<Item = u16>>() -> u8 where T: Walk<<Key as Has>::Item, Stride = u8> { Self::pick() }
            fn nominal() -> u8 where T: Walk<<Key as Has>::Item, Stride = u8> { Self::pick() }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run", "Wrap.nominal"]), [
            "Wrap.nominal -> Wrap.pick receiver added",
            "Wrap.run -> ?pick - added"
        ])
    }
}
