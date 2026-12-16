@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust dot-call scope after PR #91: a module's implicit prelude comes only from the declarations that compile it.
final class PR91RustScopeTests: XCTestCase {
    /// A configuration predicate may disable a module declaration that `#[no_implicit_prelude]` marks, while an
    /// alternate declaration of the same module is the one that compiles. FlowDelta does not evaluate the predicate,
    /// so the gated marker says nothing and the module keeps the implicit prelude, with its `Clone`.
    func testAGatedModuleDeclarationKeepsTheImplicitPreludeOfItsAlternate() throws {
        let gated = [
            "#[cfg(any())]\n#[no_implicit_prelude]\nmod shared {}",
            "#[no_implicit_prelude]\n#[cfg(any())]\nmod shared {}",
            "#[cfg_attr(test, cfg(any()))]\n#[no_implicit_prelude]\nmod shared {}",
            "mod shared {\n    #![no_implicit_prelude]\n    #![cfg(any())]\n}",
            "#[cfg(any())]\nmod shared {\n    #![no_implicit_prelude]\n}"
        ]
        for declaration in gated {
            let report = try analyzeMembers([("src/lib.rs", .rust, "", """
            pub struct Token;
            impl Clone for Token { fn clone(&self) -> Self { Token } }
            \(declaration)
            #[cfg(not(any()))]
            mod shared {
                use crate::Token;
                pub fn copy(t: Token) -> Token { t.clone() }
            }
            """)])
            XCTAssertEqual(
                callEdges(in: report, from: ["shared.copy"]),
                ["shared.copy -> <Token as Clone>.clone receiver added"],
                declaration
            )
        }
    }

    /// A file records no `#[no_implicit_prelude]` marker of a module that a configuration predicate gates, on its
    /// declaration or inside its body, nor of any module inside it. Ungated markers beside them still count.
    func testAFileRecordsNoPreludeMarkerOfAGatedModule() throws {
        let declarations = try XCTUnwrap(RustModules.moduleDeclarations(in: """
        #[cfg(any())]
        #[no_implicit_prelude]
        mod gated;
        #[no_implicit_prelude]
        #[cfg(feature = "x")]
        mod gated_after;
        mod inner_gated {
            #![cfg(any())]
            #![no_implicit_prelude]
        }
        #[cfg(any())]
        mod outer {
            #![no_implicit_prelude]
            #[no_implicit_prelude]
            mod nested {}
        }
        #[no_implicit_prelude]
        mod kept;
        mod open {
            #![no_implicit_prelude]
        }
        """))
        XCTAssertEqual(declarations.prelude, .init(noImplicitPrelude: [["kept"], ["open"]]))
    }
}
