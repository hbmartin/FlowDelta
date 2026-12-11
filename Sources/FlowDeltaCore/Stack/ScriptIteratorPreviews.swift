/// Non-semantic memoization shared by the replays of a single receiver flow. Only the
/// current version of a preview can be extended. A branch using an older version
/// builds its own preview, so it cannot see later reads or writes from another path.
final class ScriptIteratorPreviews {
    typealias Location = ScriptReceiverFlow.Location

    struct Cursor: Sendable {
        let id: Int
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
        /// Resume points widened for advances from uncertain positions.
        var resumePoints = 0
        var resumeTransfers = 0
    }

    final class Preview {
        let scheduled: Bool
        var next: Int
        var requests = 0
        var previewedRejection = false
        var overlay: [Location: ScriptCallbackValue] = [:]
        var observedWrites: Set<ScriptReceiverFlow.Mutation> = []
        var sourceReads: Set<Location> = []
        var replayReads: Set<Location> = []
        var window = Window()
        var version = 0
        var sourceRevision: Int
        var replayRevision: Int?
        fileprivate var lastUse = 0

        init(scheduled: Bool, next: Int, sourceRevision: Int, replayRevision: Int?) {
            self.scheduled = scheduled
            self.next = next
            self.sourceRevision = sourceRevision
            self.replayRevision = replayRevision
        }
    }

    private struct CaptureChange {
        let parent: Int
        let location: Location
    }

    /// Capture changes by absolute revision. Revision `r` is the `r`th change ever recorded. A
    /// dependency walk only reads revisions above its own start, so older entries can be dropped.
    private struct Journal {
        private(set) var base = 0
        private(set) var changes: [CaptureChange] = []
        private var compactAt = ScriptIteratorPreviews.journalMinimum

        var revision: Int {
            base + changes.count
        }

        var needsCompaction: Bool {
            changes.count >= compactAt
        }

        func change(at revision: Int) -> CaptureChange? {
            let index = revision - 1 - base
            return changes.indices.contains(index) ? changes[index] : nil
        }

        mutating func append(_ change: CaptureChange) -> Int {
            changes.append(change)
            return revision
        }

        /// Drops what no walk starting at or after `floor` can read.
        mutating func compact(keepingAfter floor: Int) {
            let drop = min(max(floor - base, 0), changes.count)
            if drop > 0, changes.count > max(ScriptIteratorPreviews.journalMinimum, 2 * (revision - floor)) {
                changes.removeFirst(drop)
                base += drop
            }
            // Checking scans the retained previews, so it runs once per `journalMinimum` changes.
            compactAt = changes.count + ScriptIteratorPreviews.journalMinimum
        }
    }

    private static let previewLimit = 512
    fileprivate static let journalMinimum = 4096
    /// A preview that started further back than this no longer keeps the journal alive. It fails
    /// its next dependency check and is rebuilt, which is cheaper than walking that many changes.
    private static let retainedSpan = 2 * journalMinimum

    private var previews: [Int: Preview] = [:]
    private var nextPreview = 0
    private var uses = 0
    private var sourceJournal = Journal()
    private var replayJournal = Journal()
    private(set) var statistics = Statistics()

    var retainedChanges: Int {
        sourceJournal.changes.count + replayJournal.changes.count
    }

    func sourceChanged(_ location: Location, after parent: Int) -> Int {
        let revision = sourceJournal.append(CaptureChange(parent: parent, location: location))
        if sourceJournal.needsCompaction {
            sourceJournal.compact(keepingAfter: floor(of: sourceJournal) { $0.sourceRevision })
        }
        return revision
    }

    func replayChanged(_ location: Location, after parent: Int?) -> Int {
        // A bulk update can start a new lineage. Its starting values are incomparable to any older revision.
        let revision = replayJournal.append(CaptureChange(parent: parent ?? -1, location: location))
        if replayJournal.needsCompaction {
            replayJournal.compact(keepingAfter: floor(of: replayJournal) { $0.replayRevision })
        }
        return revision
    }

    private func floor(of journal: Journal, start: (Preview) -> Int?) -> Int {
        let oldest = journal.revision - Self.retainedSpan
        return previews.values.compactMap(start).filter { $0 >= oldest }.min() ?? journal.revision
    }

    func start(
        _ pending: ScriptIteratorFact.Pending,
        scheduled: Bool,
        at offset: Int,
        through end: Int,
        sourceRevision: Int,
        replayRevision: Int?
    ) -> (cursor: Cursor, preview: Preview, reused: Bool) {
        uses += 1
        if let cursor = pending.preview, let preview = previews[cursor.id],
           preview.version == cursor.version, preview.scheduled == scheduled,
           reusable(preview, from: offset, through: end, sourceRevision: sourceRevision, replayRevision: replayRevision)
        {
            preview.version += 1
            preview.sourceRevision = sourceRevision
            preview.replayRevision = replayRevision
            preview.lastUse = uses
            return (Cursor(id: cursor.id, version: preview.version), preview, true)
        }
        let preview = Preview(
            scheduled: scheduled,
            next: pending.frame.statement,
            sourceRevision: sourceRevision,
            replayRevision: replayRevision
        )
        preview.lastUse = uses
        let cursor = Cursor(id: nextPreview, version: 0)
        nextPreview += 1
        previews[cursor.id] = preview
        if previews.count > Self.previewLimit + Self.previewLimit / 4 {
            // Least recently used previews go first. A cursor that misses builds a fresh preview.
            let evicted = previews.sorted { $0.value.lastUse < $1.value.lastUse }
                .prefix(previews.count - Self.previewLimit)
            for (id, _) in evicted {
                previews.removeValue(forKey: id)
            }
        }
        return (cursor, preview, false)
    }

    private func reusable(
        _ preview: Preview, from offset: Int, through end: Int, sourceRevision: Int, replayRevision: Int?
    ) -> Bool {
        preview.window.start.contains(offset) && preview.window.end.contains(end)
            && unchanged(preview.sourceReads, in: sourceJournal, from: preview.sourceRevision, through: sourceRevision)
            && unchanged(preview.replayReads, in: replayJournal, from: preview.replayRevision, through: replayRevision)
    }

    private func unchanged(
        _ dependencies: Set<Location>, in journal: Journal, from start: Int?, through end: Int?
    ) -> Bool {
        if dependencies.isEmpty {
            return true
        }
        guard let start, var current = end else { return false }
        // A revision below the journal's base was dropped, so the walk stops short of `start`.
        while current > start, let change = journal.change(at: current) {
            statistics.dependencyChecks += 1
            if dependencies.contains(change.location) {
                return false
            }
            current = change.parent
        }
        return current == start
    }

    func recordResumePoints(_ count: Int, transfers: Int) {
        statistics.resumePoints += count
        statistics.resumeTransfers += transfers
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
    private func protectedPreviewSlice(
        _ pending: ScriptIteratorFact.Pending,
        site: Suspension,
        preview: ScriptIteratorPreviews.Preview,
        body: SyntaxNode
    ) -> [SyntaxNode] {
        guard !site.blocked, site.adoption != [.never] else { return [] }
        var roots: [SyntaxNode] = []
        if !preview.previewedRejection, site.isYield || site.iteratorKind == .returnValue,
           site.adoption?.contains(where: { $0 != .fulfilled && $0 != .never }) ?? site.mayReject
        {
            preview.previewedRejection = true
            roots += Self.protectedAbruptSuffix(of: body, at: site, throwing: true)
        }
        guard preview.next == pending.frame.statement else { return roots }
        if site.iteratorKind == .returnValue {
            preview.next += 1
            if site.adoption?.contains(where: { $0 != .rejected && $0 != .never }) != false {
                roots += Self.protectedAbruptSuffix(of: body, at: site, throwing: false)
            }
        } else if pending.site?.isYield != true || pending.queued > 0 {
            preview.next += 1
            roots += Self.protectedSuffix(of: body, after: site)
        }
        return roots
    }

    func previewSlice(
        _ pending: ScriptIteratorFact.Pending,
        sequence: [IteratorStatement]?,
        preview: ScriptIteratorPreviews.Preview,
        body: SyntaxNode,
        reused: Bool
    ) -> [SyntaxNode] {
        if let site = pending.frame.suspension {
            return protectedPreviewSlice(pending, site: site, preview: preview, body: body)
        }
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
