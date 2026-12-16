@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust resolution after PR #95: impls and paths read where each declaration compiles them.
final class PR95RustResolutionTests: XCTestCase {
    /// A binary includes one file as two modules by `#[path]`, and there `super::other::Token` names its library's
    /// type in one module and the binary's own type in the other. The first inclusion implements the binary's
    /// by-value `Fetch` for the library's type, so the call on that type reaches the shared impl before the
    /// inherent `fetch` that borrows, as Cargo does, whatever the other inclusion implements the trait for.
    func testOneInclusionOfASharedFileReachesTheLibraryTypeItNames() throws {
        let report = try analyzeMembers([
            ("pkg/src/lib.rs", .rust, "", """
            pub mod other {
                pub struct Token;
                impl Token { pub fn fetch(&self) {} }
            }
            """),
            ("pkg/src/main.rs", .rust, "", """
            mod a;
            mod b;
            pub trait Fetch { fn fetch(self); }
            fn run(x: pkg::other::Token) { x.fetch() }
            fn main() {}
            """),
            ("pkg/src/a.rs", .rust, "", """
            pub mod other { pub use pkg::other::Token; }
            #[path = "shared.rs"]
            mod imp;
            """),
            ("pkg/src/b.rs", .rust, "", """
            pub mod other { pub struct Token; }
            #[path = "shared.rs"]
            mod imp;
            """),
            ("pkg/src/shared.rs", .rust, "", """
            impl crate::Fetch for super::other::Token { fn fetch(self) {} }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), ["run -> <Token as crate::Fetch>.fetch receiver added"])
    }
}
