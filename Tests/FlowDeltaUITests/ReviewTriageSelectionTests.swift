import AppKit
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// The triage list selects the displayed function's row from the review's first display on, grouped or not.
@MainActor
final class ReviewTriageSelectionTests: XCTestCase {
    func testTheFirstDisplaySelectsTheDisplayedFunctionsRow() throws {
        for grouped in [false, true] {
            let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
            view.reducesMotionOverride = true
            view.setGroupsByConcern(grouped)
            view.display(try makeShippingReport())
            view.layoutSubtreeIfNeeded()

            let row = view.tableView.selectedRow
            let function = try XCTUnwrap(view.currentFunction, "grouped: \(grouped)")
            XCTAssertTrue(view.rows.indices.contains(row), "grouped: \(grouped)")
            XCTAssertEqual(view.rows[row].entity?.function?.id, function.id, "grouped: \(grouped)")
            XCTAssertEqual(view.tableView.selectedRowIndexes, [row], "grouped: \(grouped)")
            let rowView = view.tableView.rowView(atRow: row, makeIfNecessary: true)
            XCTAssertEqual(rowView?.isSelected, true, "grouped: \(grouped): the row draws as selected")
        }
    }
}
