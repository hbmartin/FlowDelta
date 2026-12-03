import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// Swift tries cases in source order, so swapping two overlapping cases changes which one runs, even though neither
/// case's text changed.
final class SwitchCaseReorderTests: XCTestCase {
    func testSwappedOverlappingCasesAreModifiedAndNotNoise() throws {
        func select(_ cases: [String]) -> String {
            "func select(_ value: Int) -> Int {\n    switch value {\n"
                + cases.map { "    \($0)\n" }.joined()
                + "    default: return 0\n    }\n}\n"
        }
        let cases = ["case 1 ... 5: return 1", "case 4 ... 10: return 2"]
        let report = try FlowDeltaAnalyzer().analyze(RewriteSample.swift.comparison(
            old: select(cases),
            new: select(cases.reversed())
        ))
        let function = try XCTUnwrap(report.functionDeltas.first)

        let clauses = function.nodes.filter { $0.new?.label.hasPrefix("case ") == true }
        XCTAssertEqual(clauses.compactMap(\.new?.label).sorted(), ["case 1 ... 5", "case 4 ... 10"])
        for clause in clauses {
            XCTAssertEqual(clause.state, .modified, clause.new?.label ?? "")
            XCTAssertNil(clause.noise, clause.new?.label ?? "")
        }
        XCTAssertNotEqual(FlowNoiseFilter.noiseLevel(of: function), .rewrite)
    }
}
