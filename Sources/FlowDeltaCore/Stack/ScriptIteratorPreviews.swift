/// Non-semantic memoization shared by the replays of a single receiver flow. Only the
/// current version of a preview can be extended. A branch using an older version
/// builds its own preview, so it cannot see later reads or writes from another path.
final class ScriptIteratorPreviews {
    typealias Location = ScriptReceiverFlow.Location

    struct Cursor: Sendable {
        let index: Int
        let version: Int
    }

    struct Window {
        var start = Int.min ..< Int.max
        var end = Int.min ..< Int.max

        mutating func intersect(_ other: Self) {
            start = start.clamped(to: other.start)
            end = end.clamped(to: other.end)
        }
    }

    struct Statistics {
        var dependencyChecks = 0
        var overlayJoins = 0
    }

    final class Preview {
        let scheduled: Bool
        var next: Int
        var requests = 0
        var overlay: [Location: ScriptCallbackValue] = [:]
        var observedWrites: Set<ScriptReceiverFlow.Mutation> = []
        var sourceReads: Set<Location> = []
        var replayReads: Set<Location> = []
        var window = Window()
        var version = 0
        var sourceRevision: Int
        var replayRevision: Int?

        init(scheduled: Bool, next: Int, sourceRevision: Int, replayRevision: Int?) {
            self.scheduled = scheduled
            self.next = next
            self.sourceRevision = sourceRevision
            self.replayRevision = replayRevision
        }
    }

    private var previews: [Preview] = []
    private struct CaptureChange {
        let parent: Int
        let location: Location
    }

    private var sourceChanges: [CaptureChange] = []
    private var replayChanges: [CaptureChange] = []
    private(set) var statistics = Statistics()

    func sourceChanged(_ location: Location, after parent: Int) -> Int {
        sourceChanges.append(CaptureChange(parent: parent, location: location))
        return sourceChanges.count
    }

    func replayChanged(_ location: Location, after parent: Int?) -> Int {
        // A bulk update can start a new lineage. Its starting values are incomparable to any older revision.
        replayChanges.append(CaptureChange(parent: parent ?? -1, location: location))
        return replayChanges.count
    }

    func start(
        _ pending: ScriptIteratorFact.Pending,
        scheduled: Bool,
        at offset: Int,
        through end: Int,
        sourceRevision: Int,
        replayRevision: Int?
    ) -> (cursor: Cursor, preview: Preview, reused: Bool) {
        if let cursor = pending.preview, previews.indices.contains(cursor.index),
           previews[cursor.index].version == cursor.version, previews[cursor.index].scheduled == scheduled,
           let preview = reusable(
               cursor.index, from: offset, through: end, sourceRevision: sourceRevision, replayRevision: replayRevision
           )
        {
            preview.version += 1
            preview.sourceRevision = sourceRevision
            preview.replayRevision = replayRevision
            return (Cursor(index: cursor.index, version: preview.version), preview, true)
        }
        let preview = Preview(
            scheduled: scheduled,
            next: pending.frame.statement,
            sourceRevision: sourceRevision,
            replayRevision: replayRevision
        )
        let cursor = Cursor(index: previews.count, version: 0)
        previews.append(preview)
        return (cursor, preview, false)
    }

    private func reusable(
        _ index: Int, from offset: Int, through end: Int, sourceRevision: Int, replayRevision: Int?
    ) -> Preview? {
        let preview = previews[index]
        guard preview.window.start.contains(offset), preview.window.end.contains(end),
              unchanged(preview.sourceReads, in: sourceChanges, from: preview.sourceRevision, through: sourceRevision),
              unchanged(preview.replayReads, in: replayChanges, from: preview.replayRevision, through: replayRevision)
        else { return nil }
        return preview
    }

    private func unchanged(
        _ dependencies: Set<Location>, in changes: [CaptureChange], from start: Int?, through end: Int?
    ) -> Bool {
        if dependencies.isEmpty {
            return true
        }
        guard let start, var current = end else { return false }
        while current > start, changes.indices.contains(current - 1) {
            let change = changes[current - 1]
            statistics.dependencyChecks += 1
            if dependencies.contains(change.location) {
                return false
            }
            current = change.parent
        }
        return current == start
    }

    func joining(_ prior: ScriptCallbackValue?, with overlay: ScriptCallbackValue) -> ScriptCallbackValue {
        statistics.overlayJoins += 1
        return (prior ?? .init()).joined(with: overlay)
    }
}

extension ScriptReceiverFlow {
    /// A capture can be reused while both its call site and its lookup position remain
    /// inside these bounds and no new binding for this location has been published.
    func captureWindow(at location: Location, from start: Int, through end: Int) -> ScriptIteratorPreviews.Window {
        let scope = location.scope
        guard scope.contains(start) else {
            return .init(start: Self.outside(scope, at: start))
        }
        if scope.contains(end) {
            return .init(start: scope, end: bindingWindow(at: end, for: location).clamped(to: scope))
        }
        return .init(
            start: bindingWindow(at: start, for: location).clamped(to: scope),
            end: Self.outside(scope, at: end)
        )
    }

    private func bindingWindow(at offset: Int, for location: Location) -> Range<Int> {
        var range = Int.min ..< Int.max
        for candidate in (bindings[location.name] ?? []).reversed() where candidate.scriptScope == location.scope {
            let visible = candidate.from ..< candidate.through
            if visible.contains(offset) {
                return range.clamped(to: visible)
            }
            range = range.clamped(to: Self.outside(visible, at: offset))
        }
        return range
    }

    private static func outside(_ range: Range<Int>, at offset: Int) -> Range<Int> {
        offset < range.lowerBound ? Int.min ..< range.lowerBound : range.upperBound ..< Int.max
    }
}

extension ScriptInvocationEffects {
    func previewSlice(
        _ pending: ScriptIteratorFact.Pending,
        sequence: [IteratorStatement]?,
        preview: ScriptIteratorPreviews.Preview,
        body: SyntaxNode,
        reused: Bool
    ) -> [SyntaxNode] {
        guard let sequence, pending.site != nil || pending.canStart else { return reused ? [] : [body] }
        var slice: [SyntaxNode] = []
        let requests = pending.queued + (pending.site?.isYield == true ? 0 : 1)
        while preview.next < sequence.count, preview.requests < requests {
            let statement = sequence[preview.next]
            preview.next += 1
            if let site = pending.site, statement.node.range.start.utf16Offset <= site.offset {
                slice += Self.possibleSuffix(of: statement.node, after: site.offset)
            } else {
                slice.append(statement.node)
            }
            if statement.yield {
                preview.requests += 1
            }
        }
        if preview.next == sequence.count {
            preview.requests = requests
        }
        return slice
    }
}
