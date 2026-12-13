@testable import FlowDeltaCore
import XCTest

/// Where Rust items live: crates by Cargo's layout, modules by path and inline `mod`, and what `use` binds.
final class RustModulesTests: XCTestCase {
    func testCratesFollowCargosLayout() {
        XCTAssertEqual(RustModules.crate(ofPath: "src/lib.rs"), "src/lib.rs")
        XCTAssertEqual(RustModules.crate(ofPath: "src/cart/item.rs"), "src")
        XCTAssertEqual(RustModules.crate(ofPath: "crates/my-core/src/model.rs"), "crates/my-core/src")
        // A binary, an integration test, an example and a bench are crates of their own.
        XCTAssertEqual(RustModules.crate(ofPath: "src/bin/tool.rs"), "src/bin/tool.rs")
        XCTAssertEqual(RustModules.crate(ofPath: "tests/cart.rs"), "tests/cart.rs")
        XCTAssertEqual(RustModules.crate(ofPath: "examples/demo.rs"), "examples/demo.rs")
        XCTAssertEqual(RustModules.crate(ofPath: "scripts/build.rs"), "scripts")
    }

    func testDeclaredTestNamedModulesNeedAnUnconditionalPathToProduction() {
        let sources = [
            "src/lib.rs": """
            mod ordinary;
            #[cfg(test)]
            mod gated;
            """,
            "src/ordinary/mod.rs": "mod tests;",
            "src/ordinary/tests/mod.rs": "pub fn ordinary() {}",
            "src/gated/mod.rs": "mod tests;",
            "src/gated/tests/mod.rs": "pub fn gated() {}",
            "tests/integration.rs": "fn integration() {}"
        ]
        let index = RustModules.Index(snapshots: sources.map {
            SourceSnapshot(path: $0.key, revision: RevisionIdentity("r"), language: .rust, text: $0.value)
        })
        XCTAssertFalse(index.isTest("src/ordinary/tests/mod.rs"))
        XCTAssertTrue(index.isTest("src/gated/tests/mod.rs"))
        XCTAssertTrue(index.isTest("tests/integration.rs"))
    }

    func testCrateNamesComeFromTheirDirectories() {
        XCTAssertEqual(RustModules.crateName(ofCrate: "crates/my-core/src"), "my_core")
        XCTAssertEqual(RustModules.crateName(ofCrate: "engine/src"), "engine")
        XCTAssertNil(RustModules.crateName(ofCrate: "src"))
        XCTAssertNil(RustModules.crateName(ofCrate: "tests/cart.rs"))
    }

    func testModulesFollowFilePaths() {
        XCTAssertEqual(RustModules.module(ofPath: "src/lib.rs"), [])
        XCTAssertEqual(RustModules.module(ofPath: "src/main.rs"), [])
        XCTAssertEqual(RustModules.module(ofPath: "src/cart.rs"), ["cart"])
        XCTAssertEqual(RustModules.module(ofPath: "src/cart/mod.rs"), ["cart"])
        XCTAssertEqual(RustModules.module(ofPath: "src/cart/item.rs"), ["cart", "item"])
        XCTAssertEqual(RustModules.module(ofPath: "crates/core/src/a/b.rs"), ["a", "b"])
        XCTAssertEqual(RustModules.module(ofPath: "tests/cart.rs"), [])
    }

    func testInlineModulesComeFromQualifiedNames() {
        func entity(_ qualifiedName: String, _ name: String, kind: EntityKind = .function, container: [String] = [])
            -> SourceEntity
        {
            let node = SyntaxNode(
                id: StableID(rawValue: "n"),
                kind: "block",
                fieldName: nil,
                range: SourceRange(
                    start: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 1, utf16Column: 1),
                    end: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 1, utf16Column: 1)
                ),
                text: "",
                isNamed: true,
                children: []
            )
            return SourceEntity(
                id: StableID(rawValue: qualifiedName),
                kind: kind,
                name: name,
                qualifiedName: qualifiedName,
                path: "src/cart.rs",
                range: node.range,
                body: node,
                containerPath: container
            )
        }
        XCTAssertEqual(RustModules.module(of: entity("helper(x: u8)", "helper")), ["cart"])
        XCTAssertEqual(RustModules.module(of: entity("tests.helper()", "helper")), ["cart", "tests"])
        XCTAssertEqual(
            RustModules.module(of: entity("tests.Cart.total(&self)", "total", kind: .method, container: ["Cart"])),
            ["cart", "tests"]
        )
        XCTAssertEqual(
            RustModules.module(of: entity("<Cart as Fn(u8)>.call(&self)", "call", kind: .method, container: ["Cart"])),
            ["cart"]
        )
        XCTAssertEqual(RustModules.module(of: entity("a.b.Cart", "Cart", kind: .type)), ["cart", "a", "b"])
    }

    func testConstTypePathsPreserveRawAndEscapedLiterals() {
        let generic = ####"crate::Count::<{ r##"a::<b as c"##.len() }>::run"####
        XCTAssertEqual(RustModules.pathSegments(generic), [
            "crate", ####"Count<{r##"a::<b as c"##.len()}>"####, "run"
        ])

        let qualified = ####"<Count<{ ('\'' as usize) + " a\\b ".len() }> as module::Trait>"####
        let implementation = RustModules.qualifiedTrait(in: qualified)
        XCTAssertEqual(implementation?.owner, ####"Count<{ ('\'' as usize) + " a\\b ".len() }>"####)
        XCTAssertEqual(implementation?.trait, "module::Trait")
        XCTAssertNil(RustModules.qualifiedTrait(in: "<Count<{1>0}>"))
    }

    func testIndirectionKeepsMutabilitySeparateFromThePointee() {
        let spelling = "  &'a mut *const crate::Item<u8>"
        XCTAssertEqual(RustModules.receiverIndirections(spelling), ["&mut", "*const"])
        XCTAssertEqual(RustModules.receiverPointee(spelling), "crate::Item<u8>")
    }

    func testUseDeclarationsBindEachNameAndGlob() {
        let (names, globs) = RustModules.imports(in: """
        use std::fmt;
        pub(crate) use crate::cart::{Cart, item::{self, Item as Line}, total};
        use super::*;
        // use ignored::Name;
        use ::rand as random;
        use self::util::{};
        extern crate serde as json;
        fn f() { let used = 1; }
        use crate::tax::r#match;
        """)

        XCTAssertEqual(names.map { "\($0.local)=\($0.path.joined(separator: "::"))" }, [
            "fmt=std::fmt", "Cart=crate::cart::Cart", "item=crate::cart::item", "Line=crate::cart::item::Item",
            "total=crate::cart::total", "random=rand", "json=serde", "match=crate::tax::match"
        ])
        XCTAssertEqual(globs, [RustModules.Glob(path: ["super"], module: [])])
    }

    func testEachUseBelongsToTheInlineModuleAroundIt() {
        let (names, globs) = RustModules.imports(in: """
        use crate::top;
        extern "C" { fn abs(x: i32) -> i32; }
        fn brace() -> char { let c = '{'; '}' }
        pub(crate) mod outer {
            use super::*;
            fn body<'a>(s: &'a str) { use crate::local; }
            mod inner { use crate::deep::{a, b}; }
            use crate::after;
        }
        use crate::last;
        """)

        XCTAssertEqual(names.map { "\($0.module.joined(separator: ".")):\($0.local)" }, [
            ":top", "outer:local", "outer.inner:a", "outer.inner:b", "outer:after", ":last"
        ])
        XCTAssertEqual(globs, [RustModules.Glob(path: ["super"], module: ["outer"])])
    }

    func testUnderscoreImportsBindNothing() {
        let (names, _) = RustModules.imports(in: "use std::io::Write as _;\nextern crate alloc as _;")
        XCTAssertEqual(names, [])
    }

    func testImportFactsIgnoreLiteralsAndNestedComments() {
        let (names, _) = RustModules.imports(in: """
        const SOURCE: &str = r#"literal " use fake::literal; "#;
        /* outer /* inner */ use fake::comment; */
        use crate::real;
        fn inner() { use crate::another as chosen; }
        """)
        XCTAssertEqual(names.map(\.local), ["real", "chosen"])
        XCTAssertNil(names.first?.scope)
        XCTAssertNotNil(names.last?.scope)
    }

    /// A snapshot caches its facts for good, so a read in a cancelled task still reads them whole.
    func testFactsReadInACancelledTaskAreComplete() async {
        let snapshot = SourceSnapshot(
            path: "src/lib.rs",
            revision: RevisionIdentity("r"),
            language: .rust,
            text: "mod cart;\nuse crate::cart::Cart;\n"
        )
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return snapshot.rustFacts?.imports.map(\.local)
        }
        let read = await cancelled.value
        XCTAssertEqual(read, ["Cart"])
        XCTAssertEqual(snapshot.rustFacts?.imports.map(\.local), ["Cart"])
        XCTAssertEqual(snapshot.rustFacts?.externalModules, [["cart"]])
    }
}
