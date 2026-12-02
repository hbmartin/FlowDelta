import AppKit
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// The presentation and slice controls map their segments to presentations and directions through one table, so the
/// enums' raw values never stand in for segment positions.
@MainActor
final class ReviewSegmentMappingTests: XCTestCase {
    func testEachPresentationHasOneLabeledSegment() {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))

        XCTAssertEqual(view.modeControl.segmentCount, FlowReviewPresentation.allCases.count)
        XCTAssertEqual(Set(FlowReviewPresentation.allCases.map(\.segmentIndex)).count, 3)
        for presentation in FlowReviewPresentation.allCases {
            XCTAssertEqual(FlowReviewPresentation(segmentIndex: presentation.segmentIndex), presentation)
            XCTAssertEqual(view.modeControl.label(forSegment: presentation.segmentIndex), presentation.segmentLabel)
        }
        let beforeAfter = FlowReviewPresentation.beforeAfter.segmentIndex
        XCTAssertEqual(view.modeControl.label(forSegment: beforeAfter), "Before / After")
        XCTAssertNil(FlowReviewPresentation(segmentIndex: -1))
        XCTAssertNil(FlowReviewPresentation(segmentIndex: FlowReviewPresentation.allCases.count))
    }

    func testEachSliceDirectionHasOneLabeledSegment() {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))

        XCTAssertEqual(view.sliceDirectionControl.segmentCount, FlowSliceDirection.allCases.count)
        for direction in FlowSliceDirection.allCases {
            XCTAssertEqual(FlowSliceDirection(segmentIndex: direction.segmentIndex), direction)
            let label = view.sliceDirectionControl.label(forSegment: direction.segmentIndex)
            XCTAssertEqual(label, direction.segmentLabel)
        }
        let backward = FlowSliceDirection.backward.segmentIndex
        XCTAssertEqual(view.sliceDirectionControl.label(forSegment: backward), "Backward")
        XCTAssertNil(FlowSliceDirection(segmentIndex: FlowSliceDirection.allCases.count))
    }

    func testControlsSelectTheSegmentOfThePresentationAndDirectionOnScreen() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        try view.display(makeShippingReport())
        XCTAssertEqual(view.modeControl.selectedSegment, FlowReviewPresentation.delta.segmentIndex)
        XCTAssertEqual(view.sliceDirectionControl.selectedSegment, FlowSliceDirection.forward.segmentIndex)

        for presentation in FlowReviewPresentation.allCases {
            view.setPresentation(presentation)
            XCTAssertEqual(view.modeControl.selectedSegment, presentation.segmentIndex)
            XCTAssertEqual(view.presentation, presentation)
            XCTAssertEqual(view.reviewMode, presentation.rawValue)
            XCTAssertEqual(view.comparisonGraphIsVisible, presentation == .beforeAfter)
        }

        view.setPresentation(.delta)
        view.setSlice(.backward)
        XCTAssertEqual(view.sliceDirectionControl.selectedSegment, FlowSliceDirection.backward.segmentIndex)
        XCTAssertEqual(view.preferredSliceDirection, .backward)
    }

    func testChoosingASegmentShowsItsPresentation() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        try view.display(makeShippingReport())

        view.modeControl.selectedSegment = FlowReviewPresentation.beforeAfter.segmentIndex
        let action = try XCTUnwrap(view.modeControl.action)
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: view.modeControl.target, from: view.modeControl))

        XCTAssertEqual(view.presentation, .beforeAfter)
        XCTAssertTrue(view.comparisonGraphIsVisible)
        XCTAssertEqual(recorder.preferences, [.presentation(.beforeAfter)])
    }
}
