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

    /// Called for an explicit control, keyboard or menu choice, even when it changes no visible state.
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
