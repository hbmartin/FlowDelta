@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// How Rust calls resolve: modules by file path and inline `mod`, `use` and glob imports, `Self` and type paths,
/// receivers typed by `let`, parameters and constructors, and crates by Cargo's layout.
final class RustReviewResolutionTests: XCTestCase {
    func testRustParameterFallbackReadsAttributedReceiverAndTraitPath() throws {
        let snapshot = SourceSnapshot(
            path: "src/lib.rs",
            revision: RevisionIdentity("r"),
            language: .rust,
            text: """
            impl Callback<fn(u8) -> u8> for Handler {
                fn set<'a>(&'a mut self, #[cfg_attr(test, allow(unused))] value: u8) {}
            }
            """
        )
        let analyzed = try SourceAnalyzer().analyze(snapshot)
        let method = try XCTUnwrap(analyzed.entities.first { $0.name == "set" })
        let parameters = try XCTUnwrap(CallParameters(of: method, language: .rust))
        guard case let .receiverCounted(count, takesReceiver) = parameters else {
            return XCTFail("Expected a Rust method parameter count")
        }
        XCTAssertEqual(count, 1)
        XCTAssertTrue(takesReceiver)
    }

    func testRustCrateRootsAndDirectoryBinaryKeepTheirOwnCalls() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "fn helper() {} pub fn from_lib() { helper(); }"),
            ("src/main.rs", .rust, "", "fn helper() {} fn from_main() { helper(); } fn main() {}"),
            ("src/bin/tool/main.rs", .rust, "", "mod worker; fn main() { worker::run(); }"),
            ("src/bin/tool/worker.rs", .rust, "", "pub fn run() {}")
        ])
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let paths = graph.edges.compactMap { edge -> String? in
            guard edge.resolution == .direct, let caller = nodes[edge.caller],
                  let from = caller.path, let to = nodes[edge.callee]?.path
            else { return nil }
            return "\(from) -> \(to)"
        }.sorted()
        XCTAssertEqual(paths, [
            "src/bin/tool/main.rs -> src/bin/tool/worker.rs", "src/lib.rs -> src/lib.rs", "src/main.rs -> src/main.rs"
        ])
    }

    func testRustScopeAndQualifiedTypesDriveTheTarget() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod a { pub fn work() {} pub struct Item; impl Item { pub fn step(&self) {} } }
        mod b { pub fn work() {} pub struct Item; impl Item { pub fn step(&self) {} } }
        use crate::a as first;
        use crate::a::Item as Alias;
        fn work() {}
        fn scoped(value: &Alias) {
            { use first::work; work(); }
            work();
            value.step();
            crate::b::Item::step(&b::Item);
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["scoped"]), [
            "scoped -> a.Item.step receiver added", "scoped -> a.work direct added",
            "scoped -> b.Item.step receiver added", "scoped -> work direct added"
        ])
    }

    func testRustMemberLookupUsesTheMostLocalModuleAlias() throws {
        let source = """
        mod model { pub struct Item<T>(T); }
        mod other { pub struct Item<T>(T); }
        mod consumer {
            use super::model as current;
            fn read() {
                { use super::other as current; let inner: current::Item<u8>; }
                let outer: current::Item<u8>;
            }
        }
        """
        let report = try analyzeMembers([("src/lib.rs", .rust, "", source)])
        let index = MemberIndex(files: report.files)
        let reader = try XCTUnwrap(report.entityChanges.compactMap(\.new).first { $0.name == "read" })
        let scope = MemberScope(of: reader, family: .rust, side: .target)
        let inner = try XCTUnwrap(reader.body.descendants.first { $0.text == "inner" })
        let outer = try XCTUnwrap(reader.body.descendants.first { $0.text == "outer" })
        XCTAssertEqual(
            index.resolve(type: "current::Item<u8>", in: scope.atRustOffset(inner.range.start.utf16Offset)),
            ["other", "Item<u8>"]
        )
        XCTAssertEqual(
            index.resolve(type: "current::Item<u8>", in: scope.atRustOffset(outer.range.start.utf16Offset)),
            ["model", "Item<u8>"]
        )
    }

    func testRustConflictPreviewUsesTheResolvedTargetForSameNamedFunctions() throws {
        let base = """
        mod alpha { pub fn work() -> u8 { 1 } }
        mod beta { pub fn work() -> u8 { 2 } }
        fn run() -> u8 { 0 }
        """
        let left = try analyzeMembers([(
            "src/lib.rs",
            .rust,
            base,
            base.replacingOccurrences(of: "{ 1 }", with: "{ 3 }")
        )])
        let callsAlpha = try analyzeMembers([("src/lib.rs", .rust, base, base.replacingOccurrences(
            of: "{ 0 }", with: "{ alpha::work() }"
        ))])
        let callsBeta = try analyzeMembers([("src/lib.rs", .rust, base, base.replacingOccurrences(
            of: "{ 0 }", with: "{ beta::work() }"
        ))])
        XCTAssertEqual(
            try FlowConflictPreview.make(left: left, right: callsAlpha).findings.map(\.kind),
            [.callInterference]
        )
        XCTAssertTrue(try FlowConflictPreview.make(left: left, right: callsBeta).findings.isEmpty)
    }

    func testRustDeclaredReturnTypesAndTraitQualificationDriveDispatch() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        struct Host;
        struct Builder;
        struct Other;
        trait Rate { fn measure(&self); }
        impl Host {
            fn new_builder() -> Builder { Builder }
            fn measure(&self) {}
        }
        impl Other { fn new_builder() -> Other { Other } }
        impl Rate for Host { fn measure(&self) {} }
        impl Builder { fn measure(&self) {} }
        fn run(host: &Host) {
            host.measure();
            <Host as Rate>::measure(host);
            let tool = Host::new_builder();
            tool.measure();
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), [
            "run -> <Host as Rate>.measure receiver added", "run -> Builder.measure receiver added",
            "run -> Host.measure receiver added", "run -> Host.new_builder receiver added"
        ])
    }

    func testCallsResolveThroughModulesUsesAndTypePaths() throws {
        let report = try analyzeMembers([
            ("src/util.rs", .rust, "", "pub fn helper() -> u8 { 1 }\npub fn other() {}\n"),
            ("src/cart.rs", .rust, "", """
            use crate::util::{helper, other as renamed};
            pub struct Cart { total: u8 }
            impl Cart {
                pub fn new() -> Self { Cart { total: helper() } }
                pub fn add(&mut self, n: u8) { self.bump(n); Self::log(); renamed(); }
                fn bump(&mut self, n: u8) { self.total += n; }
                fn log() {}
            }
            pub fn run(seed: &mut Cart) {
                let mut cart = Cart::new();
                cart.add(1);
                seed.bump(2);
                crate::util::other();
            }
            pub fn by_path(cart: Cart) { Cart::add(&mut cart, 3); }
            """)
        ])

        // A type path calls the type's callable as a member call does, so it resolves by receiver.
        XCTAssertEqual(callEdges(in: report, from: ["Cart.new", "Cart.add", "run", "by_path"]), [
            "Cart.add -> Cart.bump receiver added",
            "Cart.add -> Cart.log receiver added",
            "Cart.add -> other direct added",
            "Cart.new -> helper direct added",
            "by_path -> Cart.add receiver added",
            "run -> Cart.add receiver added",
            "run -> Cart.bump receiver added",
            "run -> Cart.new receiver added",
            "run -> other direct added"
        ])
    }

    /// Each spelling a receiver's type can take: a declared type (a generic, a pointer or an array element), a
    /// struct literal, a tuple struct, a turbofish call, a function's or associated function's declared result,
    /// `Self` and scoped paths. A name bound without a type, by `if let` or a destructuring or match pattern,
    /// shadows outer names and types nothing.
    func testReceiversAreTypedByEachSpellingTheirSyntaxGives() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Cart { total: u8 }
        pub struct Other { total: u8 }
        pub struct Wrapper(u8);
        pub struct Pair<T> { v: T }
        pub struct Point { x: u8, y: u8 }
        pub enum Shape { Circle(u8), Square(u8) }
        impl Cart {
            pub fn new() -> Self { Cart { total: 0 } }
            pub fn build() -> Self { Cart { total: 1 } }
            pub fn add(&mut self, n: u8) { self.total += n; }
            pub fn fresh() -> u8 { Self::new().total }
        }
        impl Other { pub fn add(&mut self, n: u8) { self.total += n; } }
        impl Wrapper { pub fn add(&mut self, n: u8) { self.0 += n; } }
        impl<T> Pair<T> {
            pub fn new(v: T) -> Self { Pair { v } }
            pub fn add(&mut self, n: u8) {}
        }
        pub fn make() -> Cart { Cart::new() }
        pub fn pick<T>() -> Cart { Cart::new() }
        pub fn explicit() { let mut c: Cart = make(); c.add(1); }
        pub fn generic(v: u8) { let mut c: Pair<u8> = Pair { v }; c.add(1); }
        pub fn boxed() { let mut c: Box<Cart> = Box::new(make()); c.add(1); }
        pub fn array(xs: [Cart; 2]) { for mut c in xs { c.add(1); } }
        pub fn literal() { let mut c = Cart { total: 0 }; c.add(1); }
        pub fn turbofish() { let mut c = pick::<u8>(); c.add(1); }
        pub fn tuple() { let mut c = Wrapper(1); c.add(1); }
        pub fn built() { let mut c = Cart::build(); c.add(1); }
        pub fn generic_path() { let mut c = Pair::<u8>::new(1); c.add(1); }
        pub fn scoped_path() { let mut c = crate::Cart::new(); c.add(1); }
        pub fn qualified(mut c: Other) { let mut c = <Cart as Default>::default(); c.add(1); }
        pub fn parenthesized(mut c: Other) { let mut c = (make)(); c.add(1); }
        pub fn conditional(mut c: Other, o: Option<Cart>) { if let Some(mut c) = o { c.add(1); } }
        pub fn destructure(mut x: Other, p: Point) { let Point { x, y } = p; x.add(y); }
        pub fn arms(mut r: Other, s: Shape) { match s { Shape::Circle(r) => r.add(1), _ => {} } }
        pub fn reads() -> u8 { Cart::new().total }
        pub fn built_read() -> u8 { Cart::build().total }
        pub fn module_read() -> u8 { util::unknown().total }
        pub fn macro_paths() { println!("{}", Cart::new().total); assert!(crate::make().total == 0); }
        """)])

        let callers: Set = [
            "explicit", "generic", "boxed", "array", "literal", "turbofish", "tuple", "built", "generic_path",
            "scoped_path", "qualified", "parenthesized", "conditional", "destructure", "arms", "macro_paths"
        ]
        // Each untyped binding shadows the `Other` parameter of the same name, so its call stays unresolved.
        XCTAssertEqual(callEdges(in: report, from: callers).filter { $0.contains("add ") }, [
            "arms -> ?add - added",
            "array -> Cart.add receiver added",
            "boxed -> Cart.add receiver added",
            "built -> Cart.add receiver added",
            "conditional -> ?add - added",
            "destructure -> ?add - added",
            "explicit -> Cart.add receiver added",
            "generic -> Pair.add receiver added",
            "generic_path -> Pair.add receiver added",
            "literal -> Cart.add receiver added",
            "parenthesized -> ?add - added",
            "qualified -> ?add - added",
            "scoped_path -> Cart.add receiver added",
            "tuple -> Wrapper.add receiver added",
            "turbofish -> Cart.add receiver added"
        ])
        // An associated call's result is its owner for a constructor, and its declared result otherwise, `Self`
        // read as the owner.
        let totals = MemberReferences.references(in: report.files).filter { $0.member == "total" }
        for user in try ["reads", "built_read"].map({ try changedEntityID($0, in: report) })
            + [changedEntityID("fresh", in: "Cart", of: report)]
        {
            XCTAssertEqual(totals.filter { $0.user == user }.count, 1)
        }
        // A module function the analyzed files declare no result for types nothing, and two types declare `total`,
        // so the read links to neither.
        let moduleRead = try changedEntityID("module_read", in: report)
        XCTAssertFalse(totals.contains { $0.user == moduleRead })
    }

    /// `self::` and imported-module paths resolve by module, a scoped `impl` type names its methods' container, and
    /// a local of unknown type calls the only method of the name the crate declares.
    func testSelfPathsImportedModulesAndUniqueMethods() throws {
        let report = try analyzeMembers([
            ("src/util.rs", .rust, "", "pub fn helper() {}\n"),
            ("src/lib.rs", .rust, "", """
            mod util;
            use crate::util;
            use crate::util as tools;
            pub struct Cart;
            impl crate::Cart { pub fn checkout(&self) {} }
            pub fn make() -> Cart { Cart }
            pub fn self_path() -> Cart { self::make() }
            pub fn via_use() { util::helper(); tools::helper(); }
            pub fn hinted(o: Option<Cart>) { if let Some(c) = o { c.checkout(); } }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["self_path", "via_use", "hinted"]), [
            "hinted -> Cart.checkout name added",
            "self_path -> make direct added",
            "via_use -> helper direct added"
        ])
    }

    func testInlineModulesSeeTheirParentOnlyThroughSuperAndGlobs() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub fn helper() {}
        mod tests {
            use super::*;
            fn uses_glob() { helper(); }
        }
        mod plain {
            fn sees_nothing() { helper(); }
            fn through_super() { super::helper(); }
            fn through_crate() { crate::helper(); }
        }
        """)])

        let callers: Set = ["tests.uses_glob", "plain.sees_nothing", "plain.through_super", "plain.through_crate"]
        XCTAssertEqual(callEdges(in: report, from: callers), [
            "plain.sees_nothing -> ?helper - added",
            "plain.through_crate -> helper direct added",
            "plain.through_super -> helper direct added",
            "tests.uses_glob -> helper direct added"
        ])
    }

    func testTraitImplMethodsResolveThroughTheirType() throws {
        let report = try analyzeMembers([("src/shape.rs", .rust, "", """
        pub trait Shape { fn area(&self) -> f64; }
        pub struct Circle { r: f64 }
        pub struct Square { s: f64 }
        impl Shape for Circle { fn area(&self) -> f64 { self.r } }
        impl Shape for Square { fn area(&self) -> f64 { self.s } }
        pub fn measure(c: &Circle, boxed: Box<Square>, shapes: Vec<Circle>) -> f64 {
            let mut total = c.area() + boxed.area();
            for shape in shapes.iter() { total += shape.area(); }
            total
        }
        """)])

        XCTAssertEqual(callEdges(in: report, from: ["measure"]), [
            "measure -> <Circle as Shape>.area receiver added",
            "measure -> <Square as Shape>.area receiver added",
            "measure -> ?iter - added"
        ])
    }

    func testCratesSeeEachOtherOnlyThroughTheirNames() throws {
        let report = try analyzeMembers([
            ("crates/my-core/src/lib.rs", .rust, "", "pub fn shared() {}\n"),
            ("crates/app/src/main.rs", .rust, "", """
            use my_core::shared as imported;
            fn main() { imported(); }
            fn qualified() { my_core::shared(); }
            fn unrelated() { shared(); }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["main", "qualified", "unrelated"]), [
            "main -> shared direct added",
            "qualified -> shared direct added",
            "unrelated -> ?shared - added"
        ])
    }

    func testMacroArgumentsCallAndArityKeepsMethodsApartFromPaths() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Counter;
        impl Counter {
            pub fn step(&self, by: u8) -> u8 { by }
        }
        pub fn total() -> u8 { 0 }
        pub fn report(c: Counter) {
            println!("{} {}", total(), c.step(1));
            Counter::step(&c, 1, 2);
        }
        """)])

        XCTAssertEqual(callEdges(in: report, from: ["report"]), [
            "report -> ?step - added",
            "report -> Counter.step receiver added",
            "report -> total direct added"
        ])
    }
}
