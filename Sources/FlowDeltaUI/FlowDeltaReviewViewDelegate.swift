import AppKit
import FlowDeltaCore

/// Lets a host follow a review and add its own commands to graph node menus.
@MainActor
public protocol FlowDeltaReviewViewDelegate: AnyObject {
    /// Called once per change to `FlowDeltaReviewView.state`, after the view has rendered it.
    func flowDeltaReviewView(
        _ view: FlowDeltaReviewView,
        didChange state: FlowReviewState,
        cause: FlowReviewChangeCause
    )

    /// Called for an explicit preference choice, after any state callback for the action.
    /// The choice is reported even when it changes no visible state. To support subclass overrides, implement
    /// this requirement on the class that declares conformance to the delegate protocol.
    func flowDeltaReviewView(_ view: FlowDeltaReviewView, didChoose preference: FlowReviewPreferenceChange)

    /// Items appended, after a separator, to the context menu of the graph node with `stableID`. Items that already
    /// belong to a menu are copied, so the same items can be returned for every menu.
    func flowDeltaReviewView(_ view: FlowDeltaReviewView, menuItemsForNodeWithStableID stableID: String) -> [NSMenuItem]

    /// Called once per change to `FlowDeltaReviewView.hasCoverage`, after the view has updated its controls and
    /// after any state callback for the change. `setCoverage(_:)` changes it, and so does `display(_:)` of a report
    /// that the coverage does not cover, or covers again. A new view has no coverage, so the first call reports
    /// `true`. To support subclass overrides, implement this requirement on the class that declares conformance to
    /// the delegate protocol.
    ///
    /// The delegate hears net changes: the view compares `hasCoverage` with the value it last reported once the
    /// change, and any change made from the state callback, is done. So when `display(_:)` shows a range the
    /// coverage does not cover and the state callback calls `setCoverage(_:)` with coverage of that range, this is
    /// not called, although `hasCoverage` was false during the state callback.
    func flowDeltaReviewView(_ view: FlowDeltaReviewView, didChangeCoverageAvailability hasCoverage: Bool)
}

public extension FlowDeltaReviewViewDelegate {
    func flowDeltaReviewView(_: FlowDeltaReviewView, didChoose _: FlowReviewPreferenceChange) {}

    func flowDeltaReviewView(_: FlowDeltaReviewView, menuItemsForNodeWithStableID _: String) -> [NSMenuItem] {
        []
    }

    func flowDeltaReviewView(_: FlowDeltaReviewView, didChangeCoverageAvailability _: Bool) {}
}
