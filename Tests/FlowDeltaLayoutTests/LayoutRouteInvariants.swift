#if canImport(CoreGraphics)
    import CoreGraphics
#endif
import FlowDeltaCore
import FlowDeltaLayout
import Foundation
import XCTest

/// Checks that hold for every route a layout draws, whatever the graph:
///
/// 1. No segment passes through the interior of a node other than the edge's own ends.
/// 2. Edges that share no end node never run along each other, and a data dependency never runs along a control
///    edge, even one with the same ends: the dotted line would hide under the solid one.
/// 3. No edge bends on, or within `tolerance` of, another edge's route unless the two are of one sort (control or
///    data) and share a source or a target: such a bend reads as a junction that is not there.
/// 4. Every point lies in the document: `x ≥ 0` and `y ≥ 0`.
enum RouteInvariants {
    /// How near two routes may come before they read as touching.
    static let tolerance: CGFloat = 3

    private struct Route {
        let id: StableID
        let source: StableID
        let target: StableID
        let points: [CGPoint]
        let isBackEdge: Bool
        let isData: Bool
        let segments: [(CGPoint, CGPoint)]
        /// The route's bounds, grown by the tolerance.
        let bounds: CGRect

        init(edge: FlowEdge, route: EdgeRoute) {
            id = edge.id
            source = edge.source
            target = edge.target
            points = route.points
            isBackEdge = route.isBackEdge
            isData = edge.kind == .dataDependency
            segments = Array(zip(points, points.dropFirst()))
            let xs = points.map(\.x)
            let ys = points.map(\.y)
            bounds = CGRect(
                x: (xs.min() ?? 0) - RouteInvariants.tolerance,
                y: (ys.min() ?? 0) - RouteInvariants.tolerance,
                width: (xs.max() ?? 0) - (xs.min() ?? 0) + 2 * RouteInvariants.tolerance,
                height: (ys.max() ?? 0) - (ys.min() ?? 0) + 2 * RouteInvariants.tolerance
            )
        }

        /// Whether the two may run along each other: control edges, or data edges, that share an end node.
        func mayRunAlong(_ other: Route) -> Bool {
            isData == other.isData && !Set([source, target]).isDisjoint(with: [other.source, other.target])
        }

        /// Whether the two may bend on each other: control edges, or data edges, that share a source or a target.
        func mayBendOn(_ other: Route) -> Bool {
            isData == other.isData && (source == other.source || target == other.target)
        }
    }

    /// A description of every broken check, empty when the layout keeps them all.
    static func violations(_ graph: ControlFlowGraph, _ result: GraphLayoutResult) -> [String] {
        let routes = routes(graph, result)
        var found: [String] = []
        for route in routes {
            for (id, frame) in result.nodeFrames.sorted(by: { $0.key < $1.key })
                where id != route.source && id != route.target
            {
                if route.segments.contains(where: { LayoutFixture.segment($0.0, $0.1, entersInteriorOf: frame) }) {
                    found.append("1: \(name(route)) passes through \(id.rawValue)")
                }
            }
        }
        for (offset, first) in routes.enumerated() {
            for second in routes.dropFirst(offset + 1) where first.bounds.intersects(second.bounds) {
                if !first.mayRunAlong(second), overlaps(first, second) {
                    found.append("2: \(name(first)) runs along \(name(second))")
                }
                guard !first.mayBendOn(second) else { continue }
                for (bender, other) in [(first, second), (second, first)] {
                    if let bend = bender.points.dropFirst().dropLast().first(where: { near($0, other) }) {
                        found.append("3: \(name(bender)) bends at \(bend) on \(name(other))")
                    }
                }
            }
        }
        for route in result.edgeRoutes.values.sorted(by: { $0.id < $1.id }) {
            if let point = route.points.first(where: { $0.x < 0 || $0.y < 0 }) {
                found.append("4: \(route.id.rawValue) has \(point) outside the document")
            }
        }
        return found
    }

    /// Crossings between the routes of different edges drawn against the flow.
    static func laneCrossings(_ graph: ControlFlowGraph, _ result: GraphLayoutResult) -> Int {
        let lanes = laneRoutes(graph, result)
        return lanes.enumerated().reduce(0) { count, pair in
            count + lanes.dropFirst(pair.offset + 1).reduce(0) { $0 + crossings(pair.element, $1) }
        }
    }

    /// Crossings between the routes of edges drawn against the flow and the routes of every other edge, or of the
    /// edge `other` alone.
    static func laneCrossingsWithOtherEdges(
        _ graph: ControlFlowGraph,
        _ result: GraphLayoutResult,
        only other: StableID? = nil
    ) -> Int {
        let lanes = laneRoutes(graph, result)
        let others = routes(graph, result).filter { !$0.isBackEdge && (other == nil || $0.id == other) }
        return lanes.reduce(0) { count, lane in count + others.reduce(0) { $0 + crossings(lane, $1) } }
    }

    static func assertHold(
        _ graph: ControlFlowGraph,
        _ result: GraphLayoutResult,
        _ message: @autoclosure () -> String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let found = violations(graph, result)
        XCTAssertTrue(found.isEmpty, "\(message()) \(found.joined(separator: "\n"))", file: file, line: line)
    }

    private static func routes(_ graph: ControlFlowGraph, _ result: GraphLayoutResult) -> [Route] {
        graph.edges.sorted { $0.id < $1.id }.compactMap { edge in
            result.edgeRoutes[edge.id].map { Route(edge: edge, route: $0) }
        }
    }

    /// The routes of control edges drawn against the flow in lanes, without self-loops.
    private static func laneRoutes(_ graph: ControlFlowGraph, _ result: GraphLayoutResult) -> [Route] {
        routes(graph, result).filter { !$0.isData && $0.isBackEdge && $0.source != $0.target }
    }

    /// The points where segments of one route cross segments of another.
    private static func crossings(_ first: Route, _ second: Route) -> Int {
        first.segments.reduce(0) { count, segment in
            count + second.segments.count { crosses(segment.0, segment.1, $0.0, $0.1) }
        }
    }

    private static func name(_ route: Route) -> String {
        "\(route.source.rawValue)\(route.isData ? "⇢" : "→")\(route.target.rawValue)"
    }

    /// Whether two routes have parallel segments nearer than the tolerance that overlap along their length.
    private static func overlaps(_ first: Route, _ second: Route) -> Bool {
        first.segments.contains { start, end in
            second.segments.contains { otherStart, otherEnd in
                if start.x == end.x, otherStart.x == otherEnd.x, abs(start.x - otherStart.x) < tolerance {
                    return overlap(start.y, end.y, otherStart.y, otherEnd.y) > 0.5
                }
                if start.y == end.y, otherStart.y == otherEnd.y, abs(start.y - otherStart.y) < tolerance {
                    return overlap(start.x, end.x, otherStart.x, otherEnd.x) > 0.5
                }
                return false
            }
        }
    }

    private static func overlap(_ first: CGFloat, _ second: CGFloat, _ third: CGFloat, _ fourth: CGFloat) -> CGFloat {
        min(max(first, second), max(third, fourth)) - max(min(first, second), min(third, fourth))
    }

    private static func near(_ point: CGPoint, _ route: Route) -> Bool {
        route.segments.contains { start, end in
            let x = min(max(point.x, min(start.x, end.x)), max(start.x, end.x))
            let y = min(max(point.y, min(start.y, end.y)), max(start.y, end.y))
            return hypot(point.x - x, point.y - y) < tolerance
        }
    }

    /// Whether a horizontal and a vertical segment cross at a point inside both.
    private static func crosses(_ start: CGPoint, _ end: CGPoint, _ otherStart: CGPoint, _ otherEnd: CGPoint) -> Bool {
        let (horizontal, vertical) = start.y == end.y ? ((start, end), (otherStart, otherEnd))
            : ((otherStart, otherEnd), (start, end))
        guard horizontal.0.y == horizontal.1.y, vertical.0.x == vertical.1.x else { return false }
        let x = vertical.0.x
        let y = horizontal.0.y
        return x > min(horizontal.0.x, horizontal.1.x) && x < max(horizontal.0.x, horizontal.1.x)
            && y > min(vertical.0.y, vertical.1.y) && y < max(vertical.0.y, vertical.1.y)
    }
}
