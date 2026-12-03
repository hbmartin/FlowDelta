#if canImport(CoreGraphics)
    import CoreGraphics
#endif
import Foundation

/// A run's track in its gap, counted from the top, and, when the run was split to break a cycle of contacts, the
/// dogleg that joins its halves: a vertical at `x` from the run's track down to the lower half's track.
struct TrackAssignment {
    struct Dogleg {
        let x: CGFloat
        let track: Int
    }

    let track: Int
    let dogleg: Dogleg?
}

/// The tracks of the runs in one gap.
///
/// 1. **Contacts.** Where a vertical leaving one run upward meets a vertical leaving another downward, the first run
///    must sit higher, or the two verticals would overlap. This holds only for runs whose edges could be confused,
///    that is, unless every pair of their edges shares a source or a target.
/// 2. **Doglegs.** When contacts form a cycle, as when two runs cross with each one's upper end above the other's
///    lower end, no order works. A run on the cycle is split in two: an upper half with the run's upward verticals
///    and a lower half with its downward ones, joined by a vertical where no other vertical comes near. This repeats
///    until the contacts are acyclic or no run on a cycle can be split.
/// 3. **Crossings.** For any other pair of runs that overlap along the gap, the order drawing fewer crossings is
///    preferred, by the difference.
/// 4. **Order.** A greedy feedback-arc-set order (Eades, Lin and Smyth) keeps as much preference as it can, contacts
///    first, and a stable topological sort then puts every contact the right way round. Ties keep the runs' natural
///    order: by tier, then left to right.
/// 5. **Tracks.** In that order, each run takes the first track below every run it must or should sit under, and
///    clear of the runs near it along the gap.
enum ChannelTracks {
    /// A whole run, or one half of a split run.
    private struct Part {
        let run: Int
        let piece: ChannelRun
        /// The dogleg's x for an upper half; nil for a whole run or a lower half.
        let doglegX: CGFloat?
        let isLowerHalf: Bool
    }

    /// - Parameters:
    ///   - columns: where verticals pass the gap without a run, such as straight edges and lanes.
    ///   - conflicting: whether two runs' edges include a pair that shares neither source nor target.
    static func assign(
        _ runs: [ChannelRun],
        columns: [CGFloat],
        clearance: CGFloat,
        conflicting: ([Int], [Int]) -> Bool
    ) -> [TrackAssignment] {
        guard runs.count > 1 else { return runs.map { _ in TrackAssignment(track: 0, dogleg: nil) } }
        var parts = runs.indices.map { Part(run: $0, piece: runs[$0], doglegX: nil, isLowerHalf: false) }
        var relations = Relations(parts.map(\.piece), clearance: clearance, conflicting: conflicting)
        while let split = splitOnCycle(parts, relations, columns: columns, clearance: clearance) {
            parts = split
            relations = Relations(parts.map(\.piece), clearance: clearance, conflicting: conflicting)
            for (upper, part) in parts.enumerated() where part.doglegX != nil {
                if let lower = parts.firstIndex(where: { $0.run == part.run && $0.isLowerHalf }) {
                    relations.require(upper, above: lower)
                }
            }
        }
        let natural = parts.indices.sorted { lhs, rhs in
            let left = parts[lhs].piece
            let right = parts[rhs].piece
            return (left.tier, left.low, left.high, lhs) < (right.tier, right.low, right.high, rhs)
        }
        let order = contactOrder(feedbackOrder(natural, relations.weights), relations.contacts)
        var tracks = [Int](repeating: -1, count: parts.count)
        for (position, part) in order.enumerated() {
            let placed = order[..<position]
            var track = placed.filter { relations.weights[$0][part] > 0 }.map { tracks[$0] + 1 }.max() ?? 0
            while placed.contains(where: { tracks[$0] == track && relations.near[$0][part] }) {
                track += 1
            }
            tracks[part] = track
        }
        return runs.indices.map { run in
            let upper = parts.firstIndex { $0.run == run && !$0.isLowerHalf } ?? run
            guard let x = parts[upper].doglegX, let lower = parts.firstIndex(where: { $0.run == run && $0.isLowerHalf })
            else { return TrackAssignment(track: tracks[upper], dogleg: nil) }
            return TrackAssignment(track: tracks[upper], dogleg: TrackAssignment.Dogleg(x: x, track: tracks[lower]))
        }
    }

    /// The parts with one whole run on a cycle of contacts split in two, or nil when the contacts are acyclic or no
    /// run on a cycle can be split.
    private static func splitOnCycle(
        _ parts: [Part],
        _ relations: Relations,
        columns: [CGFloat],
        clearance: CGFloat
    ) -> [Part]? {
        let stalled = stalledParts(relations.contacts)
        guard !stalled.isEmpty else { return nil }
        let obstacles = Array(Set(parts.flatMap { $0.piece.up + $0.piece.down } + columns)).sorted()
        for index in stalled where parts[index].doglegX == nil && !parts[index].isLowerHalf {
            let piece = parts[index].piece
            guard !piece.up.isEmpty, !piece.down.isEmpty,
                  isOnCycle(index, among: stalled, relations.contacts),
                  let x = doglegX(piece, obstacles: obstacles, clearance: clearance)
            else { continue }
            var split = parts
            split[index] = Part(
                run: parts[index].run,
                piece: ChannelRun(tier: piece.tier, up: piece.up, down: [x], edges: piece.edges),
                doglegX: x,
                isLowerHalf: false
            )
            split.append(Part(
                run: parts[index].run,
                piece: ChannelRun(tier: piece.tier, up: [x], down: piece.down, edges: piece.edges),
                doglegX: nil,
                isLowerHalf: true
            ))
            return split
        }
        return nil
    }

    /// The parts a topological sort of the contacts cannot place, in index order: those on a cycle and those below
    /// one.
    private static func stalledParts(_ contacts: [[Bool]]) -> [Int] {
        var waiting = contacts.indices.map { lower in contacts.indices.count { contacts[$0][lower] } }
        var ready = contacts.indices.filter { waiting[$0] == 0 }
        var placed = [Bool](repeating: false, count: contacts.count)
        while let part = ready.popLast() {
            placed[part] = true
            for lower in contacts.indices where contacts[part][lower] {
                waiting[lower] -= 1
                if waiting[lower] == 0 {
                    ready.append(lower)
                }
            }
        }
        return contacts.indices.filter { !placed[$0] }
    }

    private static func isOnCycle(_ part: Int, among candidates: [Int], _ contacts: [[Bool]]) -> Bool {
        var seen = Set<Int>()
        var stack = candidates.filter { contacts[part][$0] }
        while let next = stack.popLast() {
            if next == part {
                return true
            }
            if seen.insert(next).inserted {
                stack.append(contentsOf: candidates.filter { contacts[next][$0] })
            }
        }
        return false
    }

    /// The x for a dogleg within the run, at least `clearance` from every vertical in the gap: the middle of the
    /// widest such stretch, the leftmost of equals.
    private static func doglegX(_ piece: ChannelRun, obstacles: [CGFloat], clearance: CGFloat) -> CGFloat? {
        var best: (x: CGFloat, width: CGFloat)?
        for (left, right) in zip(obstacles, obstacles.dropFirst()) {
            let low = max(left + clearance, piece.low)
            let high = min(right - clearance, piece.high)
            guard low <= high, best.map({ right - left > $0.width }) ?? true else { continue }
            best = (min(max((left + right) / 2, low), high), right - left)
        }
        return best?.x
    }

    /// The parts ordered to keep the heaviest preferences: sources first, then sinks last, else the part whose
    /// preferences most favor it going first. Ties go to the natural order.
    private static func feedbackOrder(_ natural: [Int], _ weights: [[Int]]) -> [Int] {
        // Among the parts not yet ordered: how many prefer to sit above each part, how many it prefers to sit
        // above, and its outgoing minus its incoming weight.
        var incoming = [Int](repeating: 0, count: weights.count)
        var outgoing = incoming
        var balance = incoming
        for higher in weights.indices {
            for lower in weights.indices where weights[higher][lower] > 0 {
                outgoing[higher] += 1
                incoming[lower] += 1
                balance[higher] += weights[higher][lower]
                balance[lower] -= weights[higher][lower]
            }
        }
        var remaining = natural
        var head: [Int] = []
        var tail: [Int] = []
        while !remaining.isEmpty {
            let part: Int
            if let source = remaining.firstIndex(where: { incoming[$0] == 0 }) {
                part = remaining.remove(at: source)
                head.append(part)
            } else if let sink = remaining.lastIndex(where: { outgoing[$0] == 0 }) {
                part = remaining.remove(at: sink)
                tail.append(part)
            } else {
                var best = 0
                for index in remaining.indices where balance[remaining[index]] > balance[remaining[best]] {
                    best = index
                }
                part = remaining.remove(at: best)
                head.append(part)
            }
            for other in remaining {
                if weights[part][other] > 0 {
                    incoming[other] -= 1
                    balance[other] += weights[part][other]
                }
                if weights[other][part] > 0 {
                    outgoing[other] -= 1
                    balance[other] -= weights[other][part]
                }
            }
        }
        return head + tail.reversed()
    }

    /// `preferred` reordered so every contact puts the higher part first, choosing among the parts free to go next
    /// the one that comes first in `preferred`. A cycle of contacts left by `splitOnCycle` is broken at its first
    /// part in `preferred`.
    private static func contactOrder(_ preferred: [Int], _ contacts: [[Bool]]) -> [Int] {
        var waiting = [Int](repeating: 0, count: preferred.count)
        for higher in preferred {
            for lower in preferred where contacts[higher][lower] {
                waiting[lower] += 1
            }
        }
        var remaining = preferred
        var order: [Int] = []
        order.reserveCapacity(preferred.count)
        while !remaining.isEmpty {
            let part = remaining.remove(at: remaining.firstIndex { waiting[$0] == 0 } ?? 0)
            order.append(part)
            for lower in remaining where contacts[part][lower] {
                waiting[lower] -= 1
            }
        }
        return order
    }
}

/// How the runs of one gap must or would rather be ordered.
private struct Relations {
    private static let contactWeight = 1 << 20

    /// Whether two runs are too near along the gap to share a track.
    private(set) var near: [[Bool]]
    /// Whether the first run must sit above the second.
    private(set) var contacts: [[Bool]]
    /// How strongly the first run should sit above the second: a contact weighs far more than any crossing count.
    private(set) var weights: [[Int]]

    init(_ runs: [ChannelRun], clearance: CGFloat, conflicting: ([Int], [Int]) -> Bool) {
        near = [[Bool]](repeating: [Bool](repeating: false, count: runs.count), count: runs.count)
        contacts = near
        weights = [[Int]](repeating: [Int](repeating: 0, count: runs.count), count: runs.count)
        for first in runs.indices {
            for second in runs.indices.dropFirst(first + 1) where runs[first].isNear(
                runs[second],
                clearance: clearance
            ) {
                relate(first, second, runs: runs, clearance: clearance) {
                    conflicting(runs[first].edges, runs[second].edges)
                }
            }
        }
    }

    mutating func require(_ higher: Int, above lower: Int) {
        near[higher][lower] = true
        near[lower][higher] = true
        contacts[higher][lower] = true
        weights[higher][lower] = Self.contactWeight
    }

    private mutating func relate(
        _ first: Int,
        _ second: Int,
        runs: [ChannelRun],
        clearance: CGFloat,
        conflicting: () -> Bool
    ) {
        near[first][second] = true
        near[second][first] = true
        let isConflict = conflicting()
        let firstAbove = isConflict && runs[first].mustSitAbove(runs[second], clearance: clearance)
        let secondAbove = isConflict && runs[second].mustSitAbove(runs[first], clearance: clearance)
        if firstAbove {
            require(first, above: second)
        }
        if secondAbove {
            require(second, above: first)
        }
        guard !firstAbove, !secondAbove else { return }
        let firstCost = runs[first].crossings(above: runs[second])
        let secondCost = runs[second].crossings(above: runs[first])
        if firstCost < secondCost {
            weights[first][second] = secondCost - firstCost
        } else if secondCost < firstCost {
            weights[second][first] = firstCost - secondCost
        }
    }
}
