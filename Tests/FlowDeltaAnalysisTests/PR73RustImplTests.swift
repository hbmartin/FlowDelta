@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
@testable import FlowDeltaParse
import XCTest

/// Rust `impl` blocks for a reference after PR #73: the names of their methods, which leave out the name of the
/// reference's lifetime, and the calls that choose between a type's own impl and the impl for a reference to it.
final class PR73RustImplTests: XCTestCase {
    /// A reference's lifetime is a name the `impl` chooses, so it is no part of the impl's owner or of the names of
    /// its methods; the indirection and its `mut` stay.
    func testAReferenceImplOwnerLeavesOutItsLifetime() throws {
        let entities = try rustEntities("""
        pub struct Vector;
        pub struct Pair<T>(T);
        pub trait Shape { fn area(&self) -> u8; }
        impl<'a> Shape for &'a /* shared */ Vector { fn area(&self) -> u8 { 0 } }
        impl<'a> Shape for &'a mut Pair<u8> { fn area(&self) -> u8 { 1 } }
        impl<'a, 'b> Shape for &'a &'b mut Vector { fn area(&self) -> u8 { 2 } }
        impl Shape for &'static str { fn area(&self) -> u8 { 3 } }
        impl<'a> Shape for Pair<&'a Vector> { fn area(&self) -> u8 { 4 } }
        """)

        XCTAssertEqual(entities.filter { $0.hasPrefix("method") }, [
            "method Shape.area(&self) [Shape] self",
            "method <&Vector as Shape>.area(&self) [&Vector] self",
            "method <&mut Pair<u8> as Shape>.area(&self) [&mut Pair<u8>] self",
            "method <&&mut Vector as Shape>.area(&self) [&&mut Vector] self",
            "method <&'static str as Shape>.area(&self) [&'static str] self",
            // A lifetime among the type's own arguments is part of the type that the impl names.
            "method <Pair<&'a Vector> as Shape>.area(&self) [Pair<&'a Vector>] self"
        ])
    }

    /// Renaming or eliding the lifetime of an `impl` for a reference changes none of its methods.
    func testRenamingOrElidingAReferenceImplLifetimeKeepsItsMethods() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, """
        use std::ops::Add;
        pub struct Vector { x: u8 }
        pub trait Shape { fn area(&self) -> u8; }
        impl<'a> Add for &'a Vector {
            type Output = Vector;
            fn add(self, other: &Vector) -> Vector { Vector { x: self.x + other.x } }
        }
        impl<'a> Shape for &'a mut Vector { fn area(&self) -> u8 { self.x } }
        """, """
        use std::ops::Add;
        pub struct Vector { x: u8 }
        pub trait Shape { fn area(&self) -> u8; }
        impl<'b> Add for &'b Vector {
            type Output = Vector;
            fn add(self, other: &Vector) -> Vector { Vector { x: self.x + other.x } }
        }
        impl Shape for &mut Vector { fn area(&self) -> u8 { self.x } }
        """)])

        let methods = report.entityChanges.filter { ($0.new ?? $0.old)?.kind == .method }.map { change in
            let old = change.old?.qualifiedName ?? "-"
            let new = change.new?.qualifiedName ?? "-"
            return "\(change.kind.rawValue) \(old) => \(new)"
        }.sorted()
        XCTAssertEqual(methods, [
            "unchanged <&Vector as Add>.add(self, other: &Vector) => <&Vector as Add>.add(self, other: &Vector)",
            "unchanged <&mut Vector as Shape>.area(&self) => <&mut Vector as Shape>.area(&self)",
            "unchanged Shape.area(&self) => Shape.area(&self)"
        ])
    }

    /// A type and a reference to it may both implement a trait. A value's method call takes the impl for the type
    /// itself, as it did before both impls shared the type as their container; a path through the type does too.
    func testAValueReceiverTakesTheValueImplBesideReferenceImpls() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Set<T>(Vec<T>);
        impl<T> IntoIterator for Set<T> {
            type Item = T;
            type IntoIter = std::vec::IntoIter<T>;
            fn into_iter(self) -> Self::IntoIter { todo!() }
        }
        impl<'a, T> IntoIterator for &'a Set<T> {
            type Item = &'a T;
            type IntoIter = std::slice::Iter<'a, T>;
            fn into_iter(self) -> Self::IntoIter { todo!() }
        }
        impl<'a, T> IntoIterator for &'a mut Set<T> {
            type Item = &'a mut T;
            type IntoIter = std::slice::IterMut<'a, T>;
            fn into_iter(self) -> Self::IntoIter { todo!() }
        }
        pub fn drain(s: Set<u8>) { s.into_iter(); }
        pub fn bound(owned: Set<u8>) { let s: Set<u8> = owned; s.into_iter(); }
        pub fn path(s: Set<u8>) { Set::into_iter(s); }
        pub fn qualified(s: &Set<u8>) { <&Set<u8> as IntoIterator>::into_iter(s); }
        pub fn borrowed(s: &Set<u8>) { s.into_iter(); }
        pub fn directly_borrowed(s: Set<u8>) { (&s).into_iter(); }
        pub fn locally_borrowed(s: Set<u8>) { let borrowed = &s; borrowed.into_iter(); }
        """)])

        let callers: Set = ["drain", "bound", "path", "qualified", "borrowed", "locally_borrowed", "directly_borrowed"]
        XCTAssertEqual(callEdges(in: report, from: callers), [
            "borrowed -> <&Set as IntoIterator>.into_iter receiver added",
            "bound -> <Set as IntoIterator>.into_iter receiver added",
            "directly_borrowed -> <&Set as IntoIterator>.into_iter receiver added",
            "drain -> <Set as IntoIterator>.into_iter receiver added",
            "locally_borrowed -> <&Set as IntoIterator>.into_iter receiver added",
            "path -> <Set as IntoIterator>.into_iter receiver added",
            "qualified -> <&Set as IntoIterator>.into_iter receiver added"
        ])
    }

    /// `self` and `Self` in an impl for a reference are the reference, so they reach that impl's own items, and
    /// those of the impl for the type itself reach its own.
    func testSelfStaysInItsOwnValueOrReferenceImpl() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Set;
        pub trait Shape { fn area(&self) -> u8; fn unit() -> u8; fn side_len(&self) -> u8; }
        impl Shape for Set {
            fn area(&self) -> u8 { Self::unit() * self.side_len() }
            fn unit() -> u8 { 1 }
            fn side_len(&self) -> u8 { 1 }
        }
        impl<'a> Shape for &'a Set {
            fn area(&self) -> u8 { Self::unit() * self.side_len() }
            fn unit() -> u8 { 2 }
            fn side_len(&self) -> u8 { 2 }
        }
        """)])

        XCTAssertEqual(callEdges(in: report.callGraph), [
            "<&Set as Shape>.area -> <&Set as Shape>.side_len receiver added",
            "<&Set as Shape>.area -> <&Set as Shape>.unit receiver added",
            "<Set as Shape>.area -> <Set as Shape>.side_len receiver added",
            "<Set as Shape>.area -> <Set as Shape>.unit receiver added"
        ])
    }

    /// The type's own impl comes first whatever trait the impl for its reference is of, while two impls for the
    /// type itself stay ambiguous beside one for its reference.
    func testAValueImplComesBeforeAReferenceImplOfAnotherTrait() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Set;
        pub trait Owned { fn seal_all(self); }
        pub trait Shared { fn seal_all(self); }
        pub trait Packed { fn pack_all(self); }
        pub trait Boxed { fn pack_all(self); }
        impl Owned for Set { fn seal_all(self) {} }
        impl Shared for &Set { fn seal_all(self) {} }
        pub struct Number<T>(T);
        pub trait Pick { fn choose(self); }
        impl<T> Pick for Number<T> { fn choose(self) {} }
        impl Pick for &Number<u8> { fn choose(self) {} }
        pub fn specialized(s: Number<u8>) { s.choose(); }
        impl Packed for Set { fn pack_all(self) {} }
        impl Boxed for Set { fn pack_all(self) {} }
        impl Packed for &Set { fn pack_all(self) {} }
        pub fn seal(s: Set) { s.seal_all(); }
        pub fn pack(s: Set) { s.pack_all(); }
        """)])

        XCTAssertEqual(callEdges(in: report, from: ["seal", "pack", "specialized"]), [
            "pack -> ?pack_all - added",
            "seal -> <Set as Owned>.seal_all receiver added",
            "specialized -> <Number as Pick>.choose receiver added"
        ])
    }

    func testEffectiveReceiverAndSelfReturnIndirection() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Set;
        pub trait Owned { fn seal_all(&mut self); }
        pub trait Shared { fn seal_all(self); }
        impl Owned for Set { fn seal_all(&mut self) {} }
        impl Shared for &Set { fn seal_all(self) {} }
        pub trait Keep {
            fn keep(self) -> Self;
            fn mark(self);
            fn check_here(self);
            fn bound_here(self);
        }
        impl Keep for Set {
            fn keep(self) -> Self { self }
            fn mark(self) {}
            fn check_here(self) {}
            fn bound_here(self) {}
        }
        impl Keep for &Set {
            fn keep(self) -> Self { self }
            fn mark(self) {}
            fn check_here(self) { Self::keep(self).mark(); }
            fn bound_here(self) { let kept = Self::keep(self); kept.mark(); }
        }
        pub fn ranked(s: Set) { s.seal_all(); }
        """)])
        let edges = callEdges(in: report.callGraph)
        XCTAssertTrue(edges.contains("ranked -> <&Set as Shared>.seal_all receiver added"))
        XCTAssertTrue(edges.contains("<&Set as Keep>.check_here -> <&Set as Keep>.mark receiver added"))
        XCTAssertTrue(edges.contains("<&Set as Keep>.bound_here -> <&Set as Keep>.mark receiver added"))
        XCTAssertFalse(edges.contains("<&Set as Keep>.check_here -> <Set as Keep>.mark receiver added"))
    }

    func testReceiverlessFunctionsRemainCallableOnlyThroughAPath() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        struct Item;
        trait Other { fn save(); }
        impl Item { fn save(&self) {} }
        impl Other for Item { fn save() {} }
        fn dot(i: Item) { i.save(); }
        fn qualified() { <Item as Other>::save(); }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["dot", "qualified"]), [
            "dot -> Item.save receiver added", "qualified -> <Item as Other>.save receiver added"
        ])
    }

    func testTraitScopeComesBeforeReceiverRanking() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Cart;
        impl Cart { pub fn save(&self) {} }
        pub mod sibling {
            pub trait Other { fn save(self); }
            impl Other for crate::Cart { fn save(self) {} }
        }
        mod decoy { pub trait Other { fn save(self); } }
        pub fn absent(c: Cart) { c.save(); }
        pub fn same_name(c: Cart) { use decoy::Other; c.save(); }
        pub fn named(c: Cart) { use sibling::Other as Visible; c.save(); }
        pub fn anonymous(c: Cart) { use sibling::Other as _; c.save(); }
        pub fn glob(c: Cart) { use sibling::*; c.save(); }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["absent", "same_name", "named", "anonymous", "glob"]), [
            "absent -> Cart.save receiver added",
            "anonymous -> sibling.<Cart as Other>.save receiver added",
            "glob -> sibling.<Cart as Other>.save receiver added",
            "named -> sibling.<Cart as Other>.save receiver added",
            "same_name -> Cart.save receiver added"
        ])
    }

    func testConcreteCommentedAndLifetimeReceiverForms() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Thing;
        pub trait Owned { fn hit(self); }
        impl Thing { pub fn hit(self: &Thing) {} }
        impl Owned for Thing { fn hit(self) {} }
        pub trait Shared { fn seal(self); fn lock(self); }
        pub trait Mutable { fn lock(self); }
        impl Thing { pub fn seal(& /* note */ mut self) {} }
        impl Shared for &Thing { fn seal(self) {} fn lock(self) {} }
        impl Mutable for &mut Thing { fn lock(self) {} }
        pub fn owned(x: Thing) { x.hit(); }
        pub fn borrowed(x: &Thing) { x.hit(); }
        pub fn commented(x: Thing) { x.seal(); }
        pub fn explicit<'a>(x: &'a mut Thing) { let y: &'a mut Thing = x; y.lock(); }
        pub fn elided(x: &mut Thing) { let y: &mut Thing = x; y.lock(); }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["owned", "borrowed", "commented", "explicit", "elided"]), [
            "borrowed -> Thing.hit receiver added",
            "commented -> <&Thing as Shared>.seal receiver added",
            "elided -> <&mut Thing as Mutable>.lock receiver added",
            "explicit -> <&mut Thing as Mutable>.lock receiver added",
            "owned -> <Thing as Owned>.hit receiver added"
        ])
    }

    func testStaticLifetimeChangeIsReported() throws {
        let prefix = "pub struct Set; pub trait Shape { fn area(self); } "
        let old = prefix + "impl Shape for &'static Set { fn area(self) {} }"
        let new = prefix + "impl Shape for &Set { fn area(self) {} }"
        let report = try analyzeMembers([("src/lib.rs", .rust, old, new)])
        let changed = report.entityChanges.filter { ($0.new ?? $0.old)?.kind == .method && $0.kind != .unchanged }
        XCTAssertEqual(changed.count, 2)
        XCTAssertTrue(changed.contains { $0.old?.qualifiedName.contains("'static") == true })
    }

    /// An impl for a reference alone still extends the type it points to (PR #73 fixed this; the test pins it):
    /// a value, a shared and a mutable reference all reach its methods.
    func testAReferenceImplAloneIsStillTaken() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Pair<T>(T);
        pub trait Render { fn render_pick(self); }
        pub trait Reset { fn reset_pick(self); }
        impl<T> Render for &Pair<T> { fn render_pick(self) {} }
        impl<'a, T> Reset for &'a mut Pair<T> { fn reset_pick(self) {} }
        pub fn value(p: Pair<u8>) { p.render_pick(); }
        pub fn shared(p: &Pair<u8>) { p.render_pick(); }
        pub fn exclusive(p: &mut Pair<u8>) { p.reset_pick(); }
        """)])

        XCTAssertEqual(callEdges(in: report, from: ["value", "shared", "exclusive"]), [
            "exclusive -> <&mut Pair as Reset>.reset_pick receiver added",
            "shared -> <&Pair as Render>.render_pick receiver added",
            "value -> <&Pair as Render>.render_pick receiver added"
        ])
    }

    /// Each entity of a `src/lib.rs` with the source, as `kind qualifiedName [container] parameters`.
    private func rustEntities(_ source: String) throws -> [String] {
        let snapshot = SourceSnapshot(
            path: "src/lib.rs",
            revision: RevisionIdentity("r"),
            language: .rust,
            text: source
        )
        return try SourceEntityExtractor().entities(in: SourceSyntaxParser().parse(snapshot)).map { entity in
            let container = (entity.containerPath ?? []).joined(separator: ".")
            let parameters = (entity.parameterNames ?? []).joined(separator: ",")
            return "\(entity.kind) \(entity.qualifiedName) [\(container)]\(parameters.isEmpty ? "" : " \(parameters)")"
        }
    }
}
