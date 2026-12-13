@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
@testable import FlowDeltaParse
import XCTest

/// Rust result and type origins after PR #73: the results that several declarations of one owner agree on, files that
/// two crates include, types behind a glob or a re-export, renamed and re-exported owners, qualified-self paths,
/// reference `impl`s and files without syntax facts.
final class PR73RustMemberTests: XCTestCase {
    // MARK: Agreeing results

    /// Each `impl From<_> for Cart` declares `from`, and they all name the one type, so the call's result is `Cart`.
    func testSameOwnerFactoriesThatAgreeGiveTheirResult() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct A;
        pub struct B;
        pub struct Cart;
        pub struct Crate;
        impl Cart { pub fn pack_order(&self) {} }
        impl Crate { pub fn seal_lid(&self) {} }
        impl From<A> for Cart { fn from(_: A) -> Self { Cart } }
        impl From<B> for Cart { fn from(_: B) -> Self { Cart } }
        impl From<A> for Crate { fn from(_: A) -> Crate { Crate } }
        impl From<B> for Crate { fn from(_: B) -> Crate { Crate } }
        pub fn chained(a: A) { Cart::from(a).pack_order(); }
        pub fn bound(b: B) { let cart = Cart::from(b); cart.pack_order(); }
        pub fn spelled(a: A) { Crate::from(a).seal_lid(); }
        """)])

        XCTAssertEqual(calls(in: report, from: ["chained", "bound", "spelled"], to: ["pack_order", "seal_lid"]), [
            "bound -> Cart.pack_order receiver src/lib.rs",
            "chained -> Cart.pack_order receiver src/lib.rs",
            "spelled -> Crate.seal_lid receiver src/lib.rs"
        ])
    }

    /// A file that a library and a binary both include declares each callable once per crate, which is one result.
    func testAFactoryInAFileOfTwoCratesGivesItsResult() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "pub mod config;\n"),
            ("src/main.rs", .rust, "", "mod config;\nfn main() {}\n"),
            ("src/config.rs", .rust, "", """
            pub struct Config;
            impl Config {
                pub fn load() -> Config { Config }
                pub fn open() -> Self { Config }
                pub fn apply_settings(&self) {}
            }
            pub fn spelled() { Config::load().apply_settings(); }
            pub fn owned() { let config = Config::open(); config.apply_settings(); }
            """)
        ])

        XCTAssertEqual(calls(in: report, from: ["spelled", "owned"], to: ["apply_settings"]), [
            "owned -> Config.apply_settings receiver src/config.rs",
            "spelled -> Config.apply_settings receiver src/config.rs"
        ])
    }

    /// Two declarations of one owner that name different types say nothing about the call's result, and neither do
    /// two that spell one name where different block-scoped imports give it different meanings.
    func testSameOwnerFactoriesThatDisagreeStayAmbiguous() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct A;
        pub struct B;
        pub struct Shop;
        pub struct Cart;
        pub struct Parcel;
        impl Cart { pub fn pack_order(&self) {} }
        impl Parcel { pub fn pack_order(&self) {} }
        pub trait FromA { fn make(a: A) -> Cart; }
        pub trait FromB { fn make(b: B) -> Parcel; }
        impl FromA for Shop { fn make(_: A) -> Cart { Cart } }
        impl FromB for Shop { fn make(_: B) -> Parcel { Parcel } }
        pub fn chained(a: A) { Shop::make(a).pack_order(); }
        pub fn bound(b: B) { let made = Shop::make(b); made.pack_order(); }
        pub struct Depot;
        pub fn carts() {
            use crate::Cart as Out;
            impl Depot { pub fn stock(_: A) -> Out { Cart } }
        }
        pub fn parcels() {
            use crate::Parcel as Out;
            impl Depot { pub fn stock(_: B) -> Out { Parcel } }
        }
        pub fn scoped(a: A) { Depot::stock(a).pack_order(); }
        """)])

        XCTAssertEqual(calls(in: report, from: ["chained", "bound", "scoped"], to: ["pack_order"]), [
            "bound -> ?pack_order -",
            "chained -> ?pack_order -",
            "scoped -> ?pack_order -"
        ])
    }

    // MARK: Type origins

    /// A file that a library and a binary both include names its types once per crate, which is one type: a
    /// parameter's annotation, a field read and a path all reach it.
    func testATypeNameInAFileOfTwoCratesResolves() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "pub mod config;\n"),
            ("src/main.rs", .rust, "", "mod config;\nfn main() {}\n"),
            ("src/config.rs", .rust, "", """
            pub struct Config { pub retries: u8 }
            impl Config {
                pub fn apply_settings(&self) {}
                pub fn reset_all() {}
            }
            pub fn annotated(settings: &Config) -> u8 { settings.apply_settings(); settings.retries }
            pub fn path() { Config::reset_all(); }
            """)
        ])

        XCTAssertEqual(calls(in: report, from: ["annotated", "path"], to: ["apply_settings", "reset_all"]), [
            "annotated -> Config.apply_settings receiver src/config.rs",
            "path -> Config.reset_all receiver src/config.rs"
        ])
        let index = MemberIndex(files: report.files)
        let scope = MemberScope(path: "src/config.rs", family: .rust, side: .target)
        XCTAssertEqual(
            index.rustTypeOrigin("Config", in: scope), .init(crate: "src/lib.rs", path: ["config", "Config"])
        )
        let reads = MemberReferences.references(in: report.files).filter { $0.member == "retries" }
        XCTAssertEqual(reads.map(\.user), try [changedEntityID("annotated", in: report)])
        XCTAssertEqual(reads.map(\.definer), try [changedEntityID("Config", in: report)])
    }

    /// Two crates of one name that each declare a type at one path are two types, so the name stays unresolved.
    func testATypeOfTwoCratesWithOneNameStaysUnresolved() throws {
        let library = """
        pub struct Cart;
        impl Cart { pub fn pack_order(&self) {} }
        """
        let report = try analyzeMembers([
            ("first/util/src/lib.rs", .rust, "", library),
            ("second/util/src/lib.rs", .rust, "", library),
            ("app/src/lib.rs", .rust, "", "pub fn ship(cart: &util::Cart) { cart.pack_order(); }\n")
        ])

        XCTAssertEqual(calls(in: report, from: ["ship"], to: ["pack_order"]), ["ship -> ?pack_order -"])
        let index = MemberIndex(files: report.files)
        let scope = MemberScope(path: "app/src/lib.rs", family: .rust, side: .target)
        XCTAssertNil(index.rustTypeOrigin("util::Cart", in: scope))
    }

    // MARK: Types behind a glob or a re-export

    /// A factory's result that a glob or a re-export brings into its file is the crate's only type of that name.
    func testAFactoryResultThroughAGlobOrAReexportResolves() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", """
            pub mod models;
            pub mod factory;
            pub mod depot;
            pub use models::Parcel;
            pub fn chained() { factory::make().pack_order(); }
            pub fn bound() { let cart = factory::make(); cart.pack_order(); }
            pub fn reexported() { depot::wrap().seal_lid(); }
            """),
            ("src/models.rs", .rust, "", """
            pub struct Cart;
            impl Cart { pub fn pack_order(&self) {} }
            pub struct Parcel;
            impl Parcel { pub fn seal_lid(&self) {} }
            """),
            ("src/factory.rs", .rust, "", "use crate::models::*;\npub fn make() -> Cart { Cart }\n"),
            ("src/depot.rs", .rust, "", "use crate::Parcel;\npub fn wrap() -> Parcel { Parcel }\n")
        ])

        let callers: Set = ["chained", "bound", "reexported"]
        XCTAssertEqual(calls(in: report, from: callers, to: ["pack_order", "seal_lid"]), [
            "bound -> Cart.pack_order receiver src/models.rs",
            "chained -> Cart.pack_order receiver src/models.rs",
            "reexported -> Parcel.seal_lid receiver src/models.rs"
        ])
    }

    /// A path through a crate that re-exports the type at its root names that crate's only type of the name, for a
    /// constructor, an annotation and a `use`.
    func testAPathToAReexportedTypeResolvesWithinItsCrate() throws {
        let report = try analyzeMembers(Self.reexportingLibrary + [("mylib/tests/api.rs", .rust, "", """
        use mylib::Cart as Basket;
        fn built() { mylib::Cart::default().pack_order(); }
        fn annotated(cart: &mylib::Cart) { cart.pack_order(); }
        fn imported(basket: &Basket) { basket.pack_order(); }
        """)])

        XCTAssertEqual(calls(in: report, from: ["built", "annotated", "imported"], to: ["pack_order"]), [
            "annotated -> Cart.pack_order receiver mylib/src/models.rs",
            "built -> Cart.pack_order receiver mylib/src/models.rs",
            "imported -> Cart.pack_order receiver mylib/src/models.rs"
        ])
        let index = MemberIndex(files: report.files)
        let scope = MemberScope(path: "mylib/tests/api.rs", family: .rust, side: .target)
        XCTAssertEqual(
            index.rustTypeOrigin("mylib::Cart", in: scope), .init(crate: "mylib/src/lib.rs", path: ["models", "Cart"])
        )
    }

    /// An explicit re-export identifies its type even when another module declares the same name.
    func testAReexportDisambiguatesTypesButAnUnknownPathStaysUnresolved() throws {
        let report = try analyzeMembers(Self.reexportingLibrary + [
            ("mylib/src/legacy.rs", .rust, "", "pub struct Cart;\nimpl Cart { pub fn pack_order(&self) {} }\n"),
            ("mylib/tests/api.rs", .rust, "", """
            pub struct Formatter;
            impl Formatter { pub fn pad_left(&self) {} }
            fn built() { mylib::Cart::default().pack_order(); }
            fn foreign(formatter: &std::fmt::Formatter) { formatter.pad_left(); }
            """)
        ])

        XCTAssertEqual(calls(in: report, from: ["built", "foreign"], to: ["pack_order", "pad_left"]), [
            "built -> Cart.pack_order receiver mylib/src/models.rs",
            "foreign -> ?pad_left -"
        ])
    }

    private static let reexportingLibrary: [MemberSource] = [
        ("mylib/src/lib.rs", .rust, "", "mod models;\nmod legacy;\npub use models::Cart;\n"),
        ("mylib/src/models.rs", .rust, "", "pub struct Cart;\nimpl Cart { pub fn pack_order(&self) {} }\n")
    ]

    // MARK: Renamed and re-exported owners

    /// A call through a renamed import of a re-exported type finds the type's factory by the path the import names.
    func testAFactoryThroughARenamedImportOfAReexportGivesItsResult() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "mod shop;\nmod app;\npub use shop::Cart;\n"),
            ("src/shop.rs", .rust, "", """
            pub struct Cart;
            impl Cart {
                pub fn open() -> Self { Cart }
                pub fn pack_order(&self) {}
            }
            """),
            ("src/app.rs", .rust, "", """
            use crate::Cart as Product;
            pub fn chained() { Product::open().pack_order(); }
            pub fn bound() { let product = Product::open(); product.pack_order(); }
            """)
        ])

        XCTAssertEqual(calls(in: report, from: ["chained", "bound"], to: ["pack_order"]), [
            "bound -> Cart.pack_order receiver src/shop.rs",
            "chained -> Cart.pack_order receiver src/shop.rs"
        ])
    }

    /// A path through a module that re-exports the owner finds the factory of the crate's only owner of that name,
    /// also under a renamed import of that path.
    func testAFactoryThroughAModuleThatReexportsItsOwnerGivesItsResult() throws {
        let report = try analyzeMembers(Self.reexportedOwner + [("src/lib.rs", .rust, "", """
        mod models;
        pub mod api;
        use crate::api::User as Account;
        pub fn chained() { crate::api::User::find(1).save_record(); }
        pub fn bound() { let user = api::User::find(2); user.save_record(); }
        pub fn renamed() { Account::find(3).save_record(); }
        """)])

        XCTAssertEqual(calls(in: report, from: ["chained", "bound", "renamed"], to: ["save_record"]), [
            "bound -> User.save_record receiver src/models.rs",
            "chained -> User.save_record receiver src/models.rs",
            "renamed -> User.save_record receiver src/models.rs"
        ])
    }

    /// Explicit exports and local owners identify distinct factories even when other modules reuse the owner name.
    func testAFactoryUsesItsExportedOrDeclaredOwner() throws {
        let report = try analyzeMembers(Self.reexportedOwner + [
            ("src/lib.rs", .rust, "", """
            mod models;
            mod admin;
            mod guest;
            pub mod api;
            pub mod local;
            use local::DefaultUser;
            use serde_like::User as Foreign;
            pub fn exported() { crate::api::User::find(1).save_record(); }
            pub fn declared() { crate::local::User::new().save_record(); }
            pub fn foreign() { Foreign::new().save_record(); }
            pub fn outside() { serde_like::User::new().save_record(); }
            """),
            ("src/admin.rs", .rust, "", """
            pub struct Audit;
            impl Audit { pub fn save_record(&self) {} }
            pub struct User;
            impl User {
                pub fn find(id: u8) -> Audit { Audit }
                pub fn new() -> Audit { Audit }
            }
            """),
            ("src/local.rs", .rust, "", """
            #[derive(Default)]
            pub struct User;
            impl User { pub fn save_record(&self) {} }
            pub trait DefaultUser: Default { fn new() -> Self { Self::default() } }
            impl DefaultUser for User {}
            pub fn local() { User::new().save_record(); }
            """),
            ("src/guest.rs", .rust, "", "use serde_like::User;\npub fn imported() { User::new().save_record(); }\n")
        ])

        let callers: Set = ["declared", "exported", "foreign", "imported", "local", "outside"]
        XCTAssertEqual(calls(in: report, from: callers, to: ["save_record"]), [
            "declared -> User.save_record receiver src/local.rs",
            "exported -> User.save_record receiver src/models.rs",
            "foreign -> ?save_record -",
            "imported -> ?save_record -",
            "local -> User.save_record receiver src/local.rs",
            "outside -> ?save_record -"
        ])
    }

    private static let reexportedOwner: [MemberSource] = [
        ("src/models.rs", .rust, "", """
        pub struct User;
        impl User {
            pub fn find(id: u8) -> User { User }
            pub fn save_record(&self) {}
        }
        """),
        ("src/api.rs", .rust, "", "pub use crate::models::User;\n")
    ]

    // MARK: Qualified-self paths

    /// The path after a qualified-self prefix is relative, so a factory called through an associated type of that
    /// name keeps its declared result, whatever generic arguments the prefix nests.
    func testAFactoryAfterAQualifiedSelfPrefixGivesItsResult() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Cart;
        pub struct Bag<T>(T);
        pub struct Item;
        pub struct Receipt;
        impl Receipt { pub fn print_slip(&self) {} }
        impl Item { pub fn load() -> Receipt { Receipt } }
        pub trait Shop { type Item; }
        impl Shop for Cart { type Item = Item; }
        impl<T> Shop for Bag<T> { type Item = Item; }
        pub fn projected() { <Cart as Shop>::Item::load().print_slip(); }
        pub fn nested() { <Bag<Bag<Cart>> as Shop>::Item::load().print_slip(); }
        """)])

        XCTAssertEqual(calls(in: report, from: ["projected", "nested"], to: ["print_slip"]), [
            "nested -> Receipt.print_slip receiver src/lib.rs",
            "projected -> Receipt.print_slip receiver src/lib.rs"
        ])
    }

    /// An owner's path is absolute only when `::` starts it: a turbofish between segments is part of the path, a
    /// qualified-self prefix is not, and a `>` that closes nothing leaves the path absolute.
    func testAnOwnerPathIsAbsoluteOnlyFromItsStart() throws {
        XCTAssertEqual(try ownerPath(of: "Item", in: "<Cart as Shop>::Item::load()"), "<Cart as Shop>::Item")
        XCTAssertEqual(
            try ownerPath(of: "Item", in: "<Bag<Bag<Cart>> as Shop>::Item::load()"), "<Bag<Bag<Cart>> as Shop>::Item"
        )
        XCTAssertEqual(try ownerPath(of: "Inner", in: "Outer::<u8>::Inner::make()"), "Outer::<u8>::Inner")
        XCTAssertEqual(
            try ownerPath(of: "Inner", in: "crate::Outer::<u8, u16>::Inner::make()"), "crate::Outer::<u8, u16>::Inner"
        )
        XCTAssertEqual(try ownerPath(of: "Type", in: "::std_like::Type::make()"), "::std_like::Type")
        XCTAssertEqual(try ownerPath(of: "Type", in: "limit > ::std_like::Type::make()"), "::std_like::Type")
        XCTAssertEqual(try ownerPath(of: "Type", in: "{ a < b }; c > ::Type::make()"), "::Type")
        XCTAssertEqual(try ownerPath(of: "Type", in: "a < b && c > ::dep::Type::make()"), "::dep::Type")
        XCTAssertEqual(try ownerPath(of: "Type", in: "util::Type::make()"), "util::Type")
    }

    /// The owner path that a reader gives the token `owner` of an expression in a function's body.
    private func ownerPath(of owner: String, in expression: String) throws -> String {
        let snapshot = SourceSnapshot(
            path: "src/lib.rs", revision: RevisionIdentity("r"), language: .rust, text: "fn probe() { \(expression); }"
        )
        let entities = try SourceEntityExtractor().entities(in: SourceSyntaxParser().parse(snapshot))
        let body = try XCTUnwrap(entities.first { $0.name == "probe" }).body
        return try XCTUnwrap(MemberReader.rustExpressionSites(in: body).calls.values
            .first { $0.owner.hasSuffix(owner) })
            .owner
    }

    // MARK: Reference impls

    /// `Self` in an `impl` for a reference is the type it points to, whose factories give their declared results.
    func testSelfInAReferenceImplFindsItsFactoryResult() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Vector;
        pub struct Matrix;
        pub struct Span;
        impl Span { pub fn measure_len(&self) -> u8 { 0 } }
        pub trait Measure {
            fn make() -> Span;
            fn total(self) -> u8;
        }
        impl<'a> Measure for &'a Vector {
            fn make() -> Span { Span }
            fn total(self) -> u8 { Self::make().measure_len() }
        }
        impl Measure for &mut Matrix {
            fn make() -> Span { Span }
            fn total(self) -> u8 { Self::make().measure_len() }
        }
        """)])

        XCTAssertEqual(calls(in: report, from: ["total"], to: ["measure_len"]), [
            "total -> Span.measure_len receiver src/lib.rs",
            "total -> Span.measure_len receiver src/lib.rs"
        ])
    }

    /// A variable named after a type reads the members of that type's reference `impl`s, among the types that
    /// declare a member of the name.
    func testAVariableNamedAfterATypeReachesItsReferenceImpl() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Vector;
        pub struct Matrix;
        pub trait Scale { fn scale_by(self, factor: u8); }
        impl<'a> Scale for &'a Vector { fn scale_by(self, factor: u8) {} }
        impl Scale for &mut Matrix { fn scale_by(self, factor: u8) {} }
        pub fn through_vector(list: Unknown) { each!(vector in list => vector.scale_by(2)); }
        pub fn through_matrix(list: Unknown) { select! { matrix = list.recv() => { matrix.scale_by(3); } } }
        """)])

        let links = MemberReferences.references(in: report.files).filter { $0.member == "scale_by" }
        let expected = try [("through_matrix", "Matrix"), ("through_vector", "Vector")].map { reader, type in
            let method = try XCTUnwrap(report.entityChanges.first { change in
                change.new?.name == "scale_by"
                    && change.new?.resolvedContainerPath.last.map(RustModules.receiverPointee) == type
            }?.entityID, type)
            return try [changedEntityID(reader, in: report), method]
        }
        XCTAssertEqual(Set(links.map { [$0.user, $0.definer] }), Set(expected))
        XCTAssertEqual(links.count, 2)
    }

    // MARK: Files without syntax facts

    /// A Rust file with more syntax than its facts are read from still has one path for each of its types, the one
    /// its crate's `mod` tree gives: its members, its readers and its callables agree, so calls into it resolve.
    func testARustFileWithoutSyntaxFactsKeepsOneTypePath() throws {
        let count = AnalysisLimits.default.maximumSyntaxNodesPerFile + 1
        let common = """
        pub struct Helper;
        impl Helper {
            pub fn new() -> Self { Helper }
            pub fn run_checks(&self) {}
            pub fn again(&self) { Self::new().run_checks(); }
        }
        pub fn typed(helper: &Helper) { helper.run_checks(); }
        pub const TABLE: [u8; \(count)] = [\(String(repeating: "0,", count: count))];
        """
        let sources: [MemberSource] = [
            ("tests/api.rs", .rust, "", "mod common;\nfn check() { common::Helper::new().run_checks(); }\n"),
            ("tests/common/mod.rs", .rust, "", common)
        ]
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let comparison = RevisionComparison(base: base, target: target, files: sources.map { source in
            FileComparison(
                old: SourceSnapshot(path: source.path, revision: base, language: source.language, text: source.old),
                new: SourceSnapshot(path: source.path, revision: target, language: source.language, text: source.new)
            )
        })
        let limits = AnalysisLimits(maximumSyntaxNodesPerFile: 16 * count)
        let report = try FlowDeltaAnalyzer().analyze(comparison, limits: limits)

        let snapshot = try XCTUnwrap(report.files.compactMap(\.comparison.new).first { $0.path == sources[1].path })
        XCTAssertNil(snapshot.rustFacts)
        let index = MemberIndex(files: report.files)
        let method = try XCTUnwrap(report.entityChanges.compactMap(\.new).first { $0.name == "run_checks" })
        XCTAssertEqual(index.indexedTypePath(of: method, side: .target), ["common", "Helper"])
        XCTAssertEqual(index.scope(of: method, family: .rust, side: .target).typePath, ["common", "Helper"])
        XCTAssertEqual(index.typePaths(declaring: "run_checks", family: .rust, side: .target), [["common", "Helper"]])
        XCTAssertEqual(calls(in: report, from: ["again", "typed", "check"], to: ["new", "run_checks"]), [
            "again -> Helper.new receiver tests/common/mod.rs",
            "again -> Helper.run_checks receiver tests/common/mod.rs",
            "check -> Helper.new receiver tests/common/mod.rs",
            "check -> Helper.run_checks receiver tests/common/mod.rs",
            "typed -> Helper.run_checks receiver tests/common/mod.rs"
        ])
    }

    // MARK: Support

    /// Each call from the callers whose short names are listed to a callee whose short name is, as
    /// `caller -> callee resolution path`, where the caller reads as its short name, which no lifetime or reference
    /// of an `impl` is part of, and an external callee as `?name` with no path.
    private func calls(
        in report: RevisionFlowDeltaReport, from callers: Set<String>, to callees: Set<String>
    ) -> [String] {
        guard let graph = report.callGraph else { return [] }
        let nodes = Dictionary(graph.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return graph.edges.compactMap { edge -> String? in
            guard let caller = nodes[edge.caller], let callee = nodes[edge.callee] else { return nil }
            let from = String(caller.name.prefix { $0 != "(" })
            let name = String(callee.name.prefix { $0 != "(" })
            guard let reader = from.split(separator: ".").last, callers.contains(String(reader)),
                  let short = name.split(separator: ".").last, callees.contains(String(short))
            else { return nil }
            let target = callee.external ? "?\(name) -" : "\(name) \(edge.resolution?.rawValue ?? "-")"
            return "\(reader) -> \(target)\(callee.path.map { " " + $0 } ?? "")"
        }.sorted()
    }
}

extension PR73RustMemberTests {
    func testProjectionUsesTheAssociatedTypeInPlaceOfTheLexicalName() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Cart;
        pub struct Item;
        pub struct Account;
        pub struct Wrong;
        pub struct Right;
        impl Wrong { pub fn record(&self) {} }
        impl Right { pub fn record(&self) {} }
        impl Item { pub fn load() -> Wrong { Wrong } }
        impl Account { pub fn load() -> Right { Right } }
        pub trait Shop { type Item; }
        impl Shop for Cart { type Item = Account; }
        pub fn projected() { <Cart as Shop>::Item::load().record(); }
        """)])
        XCTAssertEqual(calls(in: report, from: ["projected"], to: ["record"]), [
            "projected -> Right.record receiver src/lib.rs"
        ])
    }

    func testComparisonsPreserveAnAbsoluteFactoryOwner() throws {
        let report = try analyzeMembers([
            ("crates/ext/src/lib.rs", .rust, "", """
            pub struct Type;
            pub struct External;
            impl Type { pub fn build() -> External { External } }
            impl External { pub fn value(&self) -> i32 { 2 } }
            """),
            ("app/src/lib.rs", .rust, "", """
            mod ext {
                pub struct Type;
                pub struct Local;
                impl Type { pub fn build() -> Local { Local } }
                impl Local { pub fn value(&self) -> i32 { 1 } }
            }
            pub fn compared(x: i32, y: i32) -> bool { x < y && x > ::ext::Type::build().value() }
            """)
        ])
        XCTAssertEqual(calls(in: report, from: ["compared"], to: ["build", "value"]), [
            "compared -> External.value receiver crates/ext/src/lib.rs",
            "compared -> Type.build receiver crates/ext/src/lib.rs"
        ])
    }

    func testAliasesAndGenericResultsDoNotBindToConcreteNamesakes() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod models {
            pub struct User;
            pub struct Item;
            impl User { pub fn make() -> Self { Self } pub fn save(&self) {} }
            impl Item { pub fn save(&self) {} }
        }
        mod other {
            pub struct Account;
            impl Account { pub fn make() -> Self { Self } pub fn save(&self) {} }
        }
        mod api { pub use crate::other::Account as User; }
        mod factory { pub fn identity<Item>(input: Item) -> Item { input } }
        pub fn annotation(item: api::User) { item.save(); }
        pub fn aliased() { api::User::make().save(); }
        pub fn generic(input: other::Account) { factory::identity(input).save(); }
        """)])
        XCTAssertEqual(calls(in: report, from: ["annotation", "aliased", "generic"], to: ["save"]), [
            "aliased -> other.Account.save receiver src/lib.rs",
            "annotation -> other.Account.save receiver src/lib.rs",
            "generic -> ?save -"
        ])
    }

    func testSharedFactoryCannotConflateDistinctCrateResults() throws {
        let roots = "mod shared; pub struct Item; impl Item { pub fn save(&self) {} }"
        let library = "pub struct Cart; impl Cart { pub fn open() -> Self { Self } pub fn save(&self) {} }"
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", roots),
            ("src/main.rs", .rust, "", roots + " fn main() {}"),
            ("src/shared.rs", .rust, "", """
            pub fn factory() -> crate::Item { crate::Item }
            pub fn shared() { crate::shared::factory().save(); }
            pub fn external() { util::Cart::open().save(); }
            """),
            ("first/util/src/lib.rs", .rust, "", library),
            ("second/util/src/lib.rs", .rust, "", library)
        ])
        XCTAssertEqual(calls(in: report, from: ["shared", "external"], to: ["save"]), [
            "external -> ?save -", "shared -> ?save -"
        ])
    }

    func testFactoriesInSeparateFilesCanReturnTheSameCrateType() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", """
            mod first;
            mod second;
            pub struct Cart;
            impl Cart { pub fn save(&self) {} }
            pub fn read() { Cart::from(first::A).save(); }
            """),
            ("src/first.rs", .rust, "", """
            pub struct A;
            impl From<A> for crate::Cart { fn from(_: A) -> crate::Cart { crate::Cart } }
            """),
            ("src/second.rs", .rust, "", """
            pub struct B;
            impl From<B> for crate::Cart { fn from(_: B) -> crate::Cart { crate::Cart } }
            """)
        ])
        XCTAssertEqual(calls(in: report, from: ["read"], to: ["save"]), ["read -> Cart.save receiver src/lib.rs"])
    }
}
