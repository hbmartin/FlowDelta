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
}

public extension FlowDeltaReviewViewDelegate {
    func flowDeltaReviewView(_: FlowDeltaReviewView, didChoose _: FlowReviewPreferenceChange) {}

    func flowDeltaReviewView(_: FlowDeltaReviewView, menuItemsForNodeWithStableID _: String) -> [NSMenuItem] {
        []
    }
}
