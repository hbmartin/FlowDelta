@testable import FlowDeltaCore
import XCTest

/// Which calls a changed function's call interference reaches: initializers, declarations, and many functions.
final class ConflictCallTests: XCTestCase {
    private typealias Fixture = ConflictFixture

    /// `Cart.init(items:)`, which the left branch changes.
    private var cartInitializer: Fixture.Function {
        var function = Fixture.straight(
            "init",
            path: Fixture.cartPath,
            container: ["Cart"],
            firstLine: 60,
            statements: ["self.items = items"]
        )
        function.kind = .initializer
        return function
    }

    func testRustPathsAndTurbofishesAreCalls() {
        let calls = ConflictCall.calls(in: "let c = Cart::new(1) + parse::<Vec<u8>>(s) + self.total(x) + Self::make ()")
        XCTAssertEqual(calls.map { "\($0.receiver ?? "-").\($0.name)" }, [
            "Cart.new", "-.parse", "self.total", "Self.make"
        ])
    }

    private func changing(_ function: Fixture.Function) -> RevisionFlowDeltaReport {
        Fixture.report("left", functions: [
            Fixture.delta(function, branch: "left", Fixture.Edit(modified: ["s1": "self.items = items.sorted()"]))
        ])
    }

    /// The right branch's report: it adds `call` to a function `name` of `container` in `path`.
    private func adding(
        _ call: String,
        in name: String = "checkout",
        qualifiedName: String? = nil,
        container: [String] = [],
        path: String = "Sources/Checkout.swift",
        movingTo newContainer: [String]? = nil
    ) -> RevisionFlowDeltaReport {
        let straight = Fixture.straight(name, path: path, container: container, statements: ["prepare()"])
        let caller = Fixture.Function(
            name: name,
            qualifiedName: qualifiedName ?? straight.qualifiedName,
            path: path,
            container: container,
            lines: straight.lines,
            statements: straight.statements,
            edges: straight.edges,
            data: straight.data
        )
        return Fixture.report("right", functions: [
            Fixture.delta(caller, branch: "right", Fixture.Edit(
                added: [Fixture.Addition(id: "b1", label: call, before: "s1")],
                container: newContainer
            ))
        ])
    }

    private func kinds(left: RevisionFlowDeltaReport, right: RevisionFlowDeltaReport) throws -> [FlowConflictKind] {
        try FlowConflictPreview.make(left: left, right: right).findings.map(\.kind)
    }

    // MARK: Initializers

    func testAChangedInitializerMatchesCallsToItsType() throws {
        let result = try FlowConflictPreview.make(
            left: changing(cartInitializer),
            right: adding("let cart = Cart(items: items)")
        )

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(result.findings.map(\.kind), [.callInterference])
        XCTAssertEqual(finding.symbol, "Cart")
        XCTAssertEqual(
            finding.prompt,
            "The left branch changes what `Cart.init()` does, and the right branch adds a call to it in `checkout`: "
                + "`let cart = Cart(items: items)`. Check that the call still gets what it expects."
        )
        XCTAssertEqual(
            try kinds(left: changing(cartInitializer), right: adding("let basket = Basket(items: items)")),
            []
        )
    }

    func testABareInitializerCallMatchesOnlyItsOwnType() throws {
        let left = changing(cartInitializer)

        let superCall = adding("super.init(items: items)", in: "init", container: ["SpecialCart"])
        XCTAssertEqual(try kinds(left: left, right: superCall), [], "`super.init` calls another type's initializer.")

        let otherType = adding("self.init(items: [])", in: "init", container: ["Basket"])
        XCTAssertEqual(try kinds(left: left, right: otherType), [], "`self.init` in `Basket` calls `Basket.init`.")

        let sameType = adding(
            "self.init(items: [])",
            in: "init",
            qualifiedName: "Cart.init(empty:)",
            container: ["Cart"],
            path: Fixture.cartPath
        )
        XCTAssertEqual(try kinds(left: left, right: sameType), [.callInterference])
    }

    func testInitializersNamedByConventionMatchCallsToTheirType() throws {
        var pythonInitializer = Fixture.straight(
            "__init__",
            path: "cart.py",
            container: ["Cart"],
            statements: ["self.items = items"]
        )
        pythonInitializer.kind = .method
        let left = changing(pythonInitializer)

        XCTAssertEqual(try kinds(left: left, right: adding("cart = Cart(items)")), [.callInterference])
        XCTAssertEqual(try kinds(left: left, right: adding("super().__init__(items)")), [])
    }

    func testABareInitializerCallComparesContainersInTheBase() throws {
        // The right branch renames the caller's type, but in the base its `self.init(` calls `Cart.init`.
        let movedCaller = adding(
            "self.init(items: [])",
            in: "init",
            qualifiedName: "Cart.init(empty:)",
            container: ["Cart"],
            path: Fixture.cartPath,
            movingTo: ["Basket"]
        )

        XCTAssertEqual(try kinds(left: changing(cartInitializer), right: movedCaller), [.callInterference])
    }

    func testOnlyALanguagesConstructorNameInsideATypeIsAnInitializer() throws {
        let topLevel = Fixture.straight("init", path: "setup.py", statements: ["configure()"])
        XCTAssertEqual(try kinds(left: changing(topLevel), right: adding("init()")), [.callInterference])
        XCTAssertEqual(try kinds(left: changing(topLevel), right: adding("app.init()")), [.callInterference])

        let method = Fixture.straight("init", path: "cart.py", container: ["Cart"], statements: ["self.ready = True"])
        XCTAssertEqual(try kinds(left: changing(method), right: adding("cart.init()")), [.callInterference])
        XCTAssertEqual(
            try kinds(left: changing(method), right: adding("cart = Cart()")),
            [],
            "A method, not `__init__`."
        )

        let constructor = Fixture.straight("constructor", path: "cart.ts", container: ["Cart"], statements: ["x()"])
        XCTAssertEqual(try kinds(left: changing(constructor), right: adding("const cart = new Cart(items)")), [
            .callInterference
        ])
    }

    // MARK: Declarations

    func testAFunctionWhoseDeclarationAndBehaviorChangeIsDescribedByBoth() throws {
        let changed = Fixture.delta(Fixture.shippingTotal, branch: "left", Fixture.Edit(
            modified: ["s4": "if price > 20"],
            header: ["func", "(", "items", ":", "[Item]", ",", "rate", ":", "Int", ")"]
        ))
        let result = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [changed]),
            right: adding("let total = cart.shippingTotal(items: items)")
        )

        XCTAssertEqual(
            result.findings.first?.prompt,
            "The left branch changes the declaration of `shippingTotal` and what it does, and the right branch adds "
                + "a call to it in `checkout`: `let total = cart.shippingTotal(items: items)`. Check that the call "
                + "matches the new declaration and still gets what it expects."
        )
    }

    func testCallingAFunctionWhoseDeclarationTheOtherBranchChangesIsCallInterference() throws {
        let redeclared = Fixture.delta(Fixture.shippingTotal, branch: "left", Fixture.Edit(
            header: ["func", "(", "items", ":", "[Item]", ",", "rate", ":", "Int", ")"]
        ))
        let result = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [redeclared]),
            right: adding("let total = cart.shippingTotal(items: items)")
        )

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(result.findings.map(\.kind), [.callInterference])
        XCTAssertEqual(
            finding.prompt,
            "The left branch changes the declaration of `shippingTotal`, and the right branch adds a call to it in "
                + "`checkout`: `let total = cart.shippingTotal(items: items)`. Check that the call matches the new "
                + "declaration."
        )
    }

    // MARK: Scale

    func testCallInterferenceAmongManyChangedFunctionsAndCallsPreviewsQuickly() throws {
        let functionCount = 1000
        let statementCount = 3000
        let library = (1 ... functionCount).map { index in
            Fixture.delta(
                Fixture.straight(
                    "f\(index)",
                    path: "Sources/Lib.swift",
                    firstLine: index * 3,
                    statements: ["return 0"]
                ),
                branch: "left",
                Fixture.Edit(modified: ["s1": "return \(index)"])
            )
        }
        let caller = Fixture.straight(
            "run",
            path: "Sources/App.swift",
            statements: (1 ... statementCount).map { "v\($0) = g\($0)(v\($0 - 1))" }
        )
        // Every hundredth statement also calls a changed function, while it exists.
        let modified = Dictionary(uniqueKeysWithValues: (1 ... statementCount).map { index in
            let call = index.isMultiple(of: 100) ? " + f\(index)(1)" : ""
            return ("s\(index)", "v\(index) = g\(index)(v\(index - 1), 2)\(call)")
        })
        let left = Fixture.report("left", functions: library)
        let right = Fixture.report("right", functions: [
            Fixture.delta(caller, branch: "right", Fixture.Edit(modified: modified))
        ])

        var preview: FlowConflictPreview?
        let elapsed = try ContinuousClock().measure {
            preview = try FlowConflictPreview.make(left: left, right: right)
        }

        XCTAssertEqual(preview?.findings.count, functionCount / 100)
        XCTAssertEqual(Set(preview?.findings.map(\.kind) ?? []), [.callInterference])
        XCTAssertLessThan(
            elapsed,
            .seconds(2),
            "\(functionCount) functions and \(statementCount) calls took \(elapsed)."
        )
    }
}
