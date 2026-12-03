@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Swift members read through implicit `self`, and the names a body binds, which are never such reads.
final class MemberReferenceImplicitTests: XCTestCase {
    func testASwiftBodyBindsEveryPatternParameterAndLocalDeclaration() throws {
        let source = """
        struct Panel {
            func draw(scale s: Int) -> Int {
                let (a, b) = (1, 2)
                if let width { print(width) }
                guard let z = maybe else { return 0 }
                for item in items { _ = item }
                let f = { (x: Int) in x + $0 }
                let g = { [weak self, w = width] y in y }
                do { try run() } catch { print(error) }
                switch value { case .some(let v): break; case let .pair(p, q): break; default: break }
                if case let .some(r) = opt {}
                while let n = next() {}
                func helper(k: Int) {}
                outer: for _ in 0..<1 { break outer }
                return foo(width: width, s) + (h: height).h + Canvas().x
            }
        }

        """
        let draw = try entity("draw", in: [("a.swift", .swift, "", source)])

        let bound = MemberImplicitReads.boundNames(of: draw, language: .swift)

        let expected: Set = [
            "scale", "s", "a", "b", "width", "z", "item", "f", "x", "$0", "g", "w", "y", "error", "v", "p", "q", "r",
            "n", "helper", "k", "newValue", "oldValue"
        ]
        XCTAssertEqual(expected.subtracting(bound), [])
        let reads: Set = [
            "draw", "print", "maybe", "items", "run", "value", "some", "pair", "opt", "next", "outer", "foo", "height",
            "h", "Canvas"
        ]
        XCTAssertEqual(reads.intersection(bound), [])
    }

    func testInitializerAndSubscriptParametersAreBound() throws {
        let source = """
        struct Panel {
            init(width: Int) { self.width = width }
            subscript(index: Int) -> Int { get { index } set { store = newValue } }
        }

        """
        let sources: [MemberSource] = [("a.swift", .swift, "", source)]

        XCTAssertTrue(try MemberImplicitReads.boundNames(of: entity("init", in: sources), language: .swift)
            .contains("width"))
        let subscriptNames = try MemberImplicitReads.boundNames(of: entity("subscript", in: sources), language: .swift)
        XCTAssertTrue(subscriptNames.isSuperset(of: ["index", "newValue"]))
        XCTAssertFalse(subscriptNames.contains("store"))
    }

    func testOtherLanguagesBindOnlyTheirHeaderAndParameters() throws {
        let sources: [MemberSource] = [
            (
                "a.ts",
                .typescript,
                "",
                "function total(items, scale) {\n  const sum = items.length;\n  return sum;\n}\n"
            ),
            ("b.py", .python, "", "def total(items, scale):\n    sum = len(items)\n    return sum\n"),
            (
                "c.go",
                .go,
                "",
                "package p\n\nfunc Total(items []int, scale int) int {\n\tsum := len(items)\n\treturn sum\n}\n"
            )
        ]
        for (source, name) in zip(sources, ["total", "total", "Total"]) {
            let bound = try MemberImplicitReads.boundNames(of: entity(name, in: [source]), language: source.language)
            XCTAssertTrue(bound.isSuperset(of: ["items", "scale"]), source.path)
            XCTAssertFalse(bound.contains("sum"), source.path)
        }
    }

    // MARK: Support

    /// The target side's entity with the name, in fixture files analyzed as added.
    private func entity(_ name: String, in sources: [MemberSource]) throws -> SourceEntity {
        let report = try analyzeMembers(sources)
        return try XCTUnwrap(report.entityChanges.lazy.compactMap(\.new).first { $0.name == name }, name)
    }
}
