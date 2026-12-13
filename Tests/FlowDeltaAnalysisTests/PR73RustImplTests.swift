@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
@testable import FlowDeltaParse
import XCTest

/// Rust `impl` blocks for a reference after PR #73: the names of their methods, which leave out the name of the
/// reference's lifetime.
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
            "method <&str as Shape>.area(&self) [&str] self",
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
