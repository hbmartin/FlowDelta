@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Rust `Self::` paths after PR #86: whether a type is `Sized` through what its declarations say, such as a
/// where-clause on the impl's own type, an omitted generic default, a const argument, a gated field, an alias, an
/// associated type, or a declaration in a block.
final class PR86RustSizingTests: XCTestCase {
    func testAWhereClauseOnTheImplsOwnTypeMakesSelfSized() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Full<T: ?Sized>(T);
        impl<T: ?Sized> Full<T> where Self: Sized { fn pick() -> u8 { 4 } }
        impl<T: ?Sized> Full<T> where Full<T>: Sized { fn caller() -> u8 { Self::pick() } }
        impl<T: ?Sized> Full<T> { fn unproven() -> u8 { Self::pick() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Full.caller", "Full.unproven"]), [
            "Full.caller -> Full.pick receiver added",
            "Full.unproven -> ?pick - added"
        ])
    }

    /// An omitted argument takes its parameter's default, which may name an earlier parameter.
    func testAnOmittedArgumentIsSizedFromItsDefault() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() -> u8 { 5 } fn pick() -> u8 { 6 } }
        pub trait Choose { fn choose() -> u8; }
        pub trait Pick { fn pick() -> u8; }
        pub struct Tail<T: ?Sized = u8>(T);
        pub struct Pair<A: ?Sized, B: ?Sized = A>(u8, B);
        pub struct Open<T: ?Sized = str>(T);
        pub struct Counted<const N: usize = 3, T: ?Sized = u8>([u8; N], T);
        impl Choose for Holder<Pair<str>> { fn choose() -> u8 { 8 } }
        impl Pick for Holder<Open> { fn pick() -> u8 { 9 } }
        impl Holder<Tail> { fn defaulted() -> u8 { Self::choose() } }
        impl Holder<Pair<u8>> { fn earlier() -> u8 { Self::choose() } }
        impl Holder<Pair<str>> { fn unsized_earlier() -> u8 { Self::choose() } }
        impl Holder<Open> { fn unsized_default() -> u8 { Self::pick() } }
        impl Holder<Counted> { fn after_const() -> u8 { Self::choose() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "Holder<Tail>.defaulted", "Holder<Pair<u8>>.earlier", "Holder<Pair<str>>.unsized_earlier",
            "Holder<Open>.unsized_default", "Holder<Counted>.after_const"
        ]), [
            "Holder<Counted>.after_const -> Holder.choose receiver added",
            "Holder<Open>.unsized_default -> <Holder<Open> as Pick>.pick receiver added",
            "Holder<Pair<str>>.unsized_earlier -> <Holder<Pair<str>> as Choose>.choose receiver added",
            "Holder<Pair<u8>>.earlier -> Holder.choose receiver added",
            "Holder<Tail>.defaulted -> Holder.choose receiver added"
        ])
    }

    /// A char literal fills a const parameter's slot, and a lifetime fills none.
    func testACharArgumentFillsAConstSlot() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() -> u8 { 5 } }
        pub trait Choose { fn choose() -> u8; }
        pub struct Tail<const C: char, T: ?Sized>(T);
        pub struct Ref<'a, const C: char, T: ?Sized>(&'a u8, T);
        impl Choose for Holder<Tail<'x', str>> { fn choose() -> u8 { 9 } }
        impl Holder<Tail<'x', u8>> { fn sized() -> u8 { Self::choose() } }
        impl Holder<Tail<'x', str>> { fn unsized() -> u8 { Self::choose() } }
        impl Holder<Tail<'\\n', u8>> { fn escaped() -> u8 { Self::choose() } }
        impl Holder<Tail<'\\u{41}', u8>> { fn unicode() -> u8 { Self::choose() } }
        impl Holder<Ref<'static, 'y', u8>> { fn lifetime() -> u8 { Self::choose() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "Holder<Tail<'x',u8>>.sized", "Holder<Tail<'x',str>>.unsized", "Holder<Tail<'\\n',u8>>.escaped",
            "Holder<Tail<'\\u{41}',u8>>.unicode", "Holder<Ref<'static,'y',u8>>.lifetime"
        ]), [
            "Holder<Ref<'static,'y',u8>>.lifetime -> Holder.choose receiver added",
            "Holder<Tail<'\\n',u8>>.escaped -> Holder.choose receiver added",
            "Holder<Tail<'\\u{41}',u8>>.unicode -> Holder.choose receiver added",
            "Holder<Tail<'x',str>>.unsized -> <Holder<Tail<'x',str>> as Choose>.choose receiver added",
            "Holder<Tail<'x',u8>>.sized -> Holder.choose receiver added"
        ])
    }

    /// Only the last field decides a struct's size, so a gated field before an ungated one leaves it known.
    func testAGatedFieldBeforeTheLastLeavesTheTailKnown() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() -> u8 { 5 } }
        pub struct Early { #[cfg(feature = "x")] extra: u8, tail: u8 }
        pub struct Ordered(#[cfg(feature = "x")] u8, pub u16);
        pub struct Late { first: u8, #[cfg(feature = "x")] tail: u8 }
        pub struct Trailing(u8, #[cfg_attr(feature = "x", cfg(test))] u16);
        impl Holder<Early> { fn early() -> u8 { Self::choose() } }
        impl Holder<Ordered> { fn ordered() -> u8 { Self::choose() } }
        impl Holder<Late> { fn late() -> u8 { Self::choose() } }
        impl Holder<Trailing> { fn trailing() -> u8 { Self::choose() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "Holder<Early>.early", "Holder<Ordered>.ordered", "Holder<Late>.late", "Holder<Trailing>.trailing"
        ]), [
            "Holder<Early>.early -> Holder.choose receiver added",
            "Holder<Late>.late -> ?choose - added",
            "Holder<Ordered>.ordered -> Holder.choose receiver added",
            "Holder<Trailing>.trailing -> ?choose - added"
        ])
    }

    /// An alias has its target's size, with its arguments in place of its parameters. An associated type in a trait
    /// or an impl is no alias.
    func testAnAliasHasItsTargetsSize() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", """
            mod inner;
            pub struct Holder<T: ?Sized>(Box<T>);
            impl<T: Sized> Holder<T> { fn choose() -> u8 { 5 } fn pick() -> u8 { 6 } }
            pub trait Pick { fn pick() -> u8; }
            pub struct Tail<T: ?Sized>(T);
            pub type Byte = u8;
            pub type Text = str;
            pub type Wrapped<T> = Tail<T>;
            pub type Defaulted<T = str> = Tail<T>;
            pub trait Named { type Byte: ?Sized; }
            impl Named for u8 { type Byte = str; }
            impl Pick for Holder<Text> { fn pick() -> u8 { 9 } }
            impl Holder<Byte> { fn sized_alias() -> u8 { Self::choose() } }
            impl Holder<Text> { fn unsized_alias() -> u8 { Self::pick() } }
            impl Holder<Wrapped<u8>> { fn generic_alias() -> u8 { Self::choose() } }
            impl Holder<Wrapped<str>> { fn unsized_argument() -> u8 { Self::choose() } }
            impl Holder<Defaulted> { fn unsized_default() -> u8 { Self::choose() } }
            impl Holder<inner::Deep> { fn other_module() -> u8 { Self::choose() } }
            """),
            ("src/inner.rs", .rust, "", """
            use crate::Tail;
            pub type Deep = Tail<Local>;
            pub struct Local(u8);
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: [
            "Holder<Byte>.sized_alias", "Holder<Text>.unsized_alias", "Holder<Wrapped<u8>>.generic_alias",
            "Holder<Wrapped<str>>.unsized_argument", "Holder<Defaulted>.unsized_default",
            "Holder<inner::Deep>.other_module"
        ]), [
            "Holder<Byte>.sized_alias -> Holder.choose receiver added",
            "Holder<Defaulted>.unsized_default -> ?choose - added",
            "Holder<Text>.unsized_alias -> <Holder<Text> as Pick>.pick receiver added",
            "Holder<Wrapped<str>>.unsized_argument -> ?choose - added",
            "Holder<Wrapped<u8>>.generic_alias -> Holder.choose receiver added",
            "Holder<inner::Deep>.other_module -> Holder.choose receiver added"
        ])
    }

    /// An associated type is `Sized` unless the trait that declares it relaxes it. A declaration's tail finds the
    /// trait through the declaration's own bounds, or names it.
    func testAnAssociatedTypeIsSizedUnlessItsTraitRelaxesIt() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        use std::ops::Deref;
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() -> u8 { 5 } }
        pub trait Walk { type Step; type Stride: ?Sized; }
        pub struct Items<I: Iterator>(u8, I::Item);
        pub struct Steps<W>(u8, W::Step) where W: Walk;
        pub struct Strides<W: Walk>(u8, W::Stride);
        pub struct Targets<D: Deref>(u8, D::Target);
        pub type ItemOf<I> = <I as Iterator>::Item;
        impl<I: Iterator> Holder<Items<I>> { fn items() -> u8 { Self::choose() } }
        impl<W: Walk> Holder<Steps<W>> { fn steps() -> u8 { Self::choose() } }
        impl<W: Walk> Holder<Strides<W>> { fn strides() -> u8 { Self::choose() } }
        impl<D: Deref> Holder<Targets<D>> { fn targets() -> u8 { Self::choose() } }
        impl Holder<ItemOf<std::vec::IntoIter<u8>>> { fn qualified() -> u8 { Self::choose() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "Holder<Items<I>>.items", "Holder<Steps<W>>.steps", "Holder<Strides<W>>.strides",
            "Holder<Targets<D>>.targets", "Holder<ItemOf<std::vec::IntoIter<u8>>>.qualified"
        ]), [
            "Holder<ItemOf<std::vec::IntoIter<u8>>>.qualified -> Holder.choose receiver added",
            "Holder<Items<I>>.items -> Holder.choose receiver added",
            "Holder<Steps<W>>.steps -> Holder.choose receiver added",
            "Holder<Strides<W>>.strides -> ?choose - added",
            "Holder<Targets<D>>.targets -> ?choose - added"
        ])
    }

    /// A caller's own generic cannot prove a relaxed associated type `Sized`, unless a binding names a sized type,
    /// so an impl that requires it leaves the trait's function.
    func testACallersGenericProjectionIsSizedByItsDeclaringTrait() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        use std::ops::Deref;
        pub trait Pick { fn pick() -> u8; }
        pub trait Walk { type Stride: ?Sized; }
        pub struct Wrap<I>(I);
        impl<I: Iterator> Wrap<I> where I::Item: Sized { fn take() -> u8 { 4 } }
        impl<I: Iterator> Wrap<I> { fn taker() -> u8 { Self::take() } }
        pub struct Point<D>(D);
        impl<D: Deref> Point<D> where D::Target: Sized { fn pick() -> u8 { 4 } }
        impl<D: Deref> Pick for Point<D> { fn pick() -> u8 { 3 } }
        impl<D: Deref> Point<D> { fn picker() -> u8 { Self::pick() } }
        impl<D: Deref> Point<D> where D: Deref<Target = u8> { fn bound() -> u8 { Self::pick() } }
        pub struct Stride<W>(W);
        impl<W: Walk> Stride<W> where <W as Walk>::Stride: Sized { fn pick() -> u8 { 4 } }
        impl<W: Walk> Pick for Stride<W> { fn pick() -> u8 { 3 } }
        impl<W: Walk> Stride<W> { fn picker() -> u8 { Self::pick() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.taker", "Point.picker", "Point.bound", "Stride.picker"]), [
            "Point.bound -> Point.pick receiver added",
            "Point.picker -> <Point as Pick>.pick receiver added",
            "Stride.picker -> <Stride as Pick>.pick receiver added",
            "Wrap.taker -> Wrap.take receiver added"
        ])
    }

    /// In a trait's own function, `Self::Name` is the trait's associated type, `Sized` unless the trait relaxes it.
    func testATraitsOwnAssociatedTypeIsSizedUnlessItRelaxesIt() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Walk {
            type Step;
            type Stride: ?Sized;
            fn go() -> u8 where Self::Step: Sized { 1 }
            fn caller() -> u8 { Self::go() }
            fn far() -> u8 where Self::Stride: Sized { 2 }
            fn far_caller() -> u8 { Self::far() }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Walk.caller", "Walk.far_caller"]), [
            "Walk.caller -> Walk.go receiver added",
            "Walk.far_caller -> ?far - added"
        ])
    }

    /// A struct, enum, union or alias that a block declares is the one its name means in that block, over one the
    /// module declares, unless an import in an inner block rebinds the name. No other block's declaration hides the
    /// module's.
    func testABlockDeclarationSizesTheTypeItsBlockNames() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() -> u8 { 5 } }
        pub struct Local(str);
        pub struct Plain(u8);
        impl Holder<Plain> { fn plain() -> u8 { Self::choose() } }
        fn outer() -> u8 {
            struct Local(u8);
            struct Wrap(u8, Local);
            impl Holder<Local> { fn local() -> u8 { Self::choose() } }
            impl Holder<Wrap> { fn wrapped() -> u8 { Self::choose() } }
            0
        }
        const _: () = {
            enum Inner { A }
            type Alias = Inner;
            impl Holder<Inner> { fn konst() -> u8 { Self::choose() } }
            impl Holder<Alias> { fn aliased() -> u8 { Self::choose() } }
        };
        fn other() -> u8 {
            struct Plain(u16);
            struct Local(u8);
            {
                struct Local([u8]);
                impl Holder<Local> { fn unsized_local() -> u8 { Self::choose() } }
            }
            {
                use crate::Local as Plain;
                impl Holder<Plain> { fn imported() -> u8 { Self::choose() } }
            }
            0
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "Holder<Plain>.plain", "Holder<Local>.local", "Holder<Wrap>.wrapped", "Holder<Inner>.konst",
            "Holder<Alias>.aliased", "Holder<Local>.unsized_local", "Holder<Plain>.imported"
        ]), [
            "Holder<Alias>.aliased -> Holder.choose receiver added",
            "Holder<Inner>.konst -> Holder.choose receiver added",
            "Holder<Local>.local -> Holder.choose receiver added",
            "Holder<Local>.unsized_local -> ?choose - added",
            "Holder<Plain>.imported -> ?choose - added",
            "Holder<Plain>.plain -> Holder.choose receiver added",
            "Holder<Wrap>.wrapped -> Holder.choose receiver added"
        ])
    }
}
