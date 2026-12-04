import FlowDeltaCore
import Foundation
import XCTest

/// A call edge's optional resolution keeps 0.3 reports and their encoding as they are.
final class CallGraphModelTests: XCTestCase {
    func testTheOriginalInitializerCanBeTakenAsAFunction() {
        let makeEdge = CallGraphEdge.init(id:caller:callee:state:)
        let caller = StableID(rawValue: "caller")
        let callee = StableID(rawValue: "callee")
        let edge = CallGraphEdge(caller: caller, callee: callee, state: .added)
        XCTAssertEqual(makeEdge(nil, caller, callee, .added), edge)
    }

    private let caller = StableID(rawValue: "caller")
    private let callee = StableID(rawValue: "callee")

    private var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    func testAnEdgeWithoutResolutionEncodesAsBefore() throws {
        let edge = CallGraphEdge(id: StableID(rawValue: "edge"), caller: caller, callee: callee, state: .added)

        let json = try XCTUnwrap(String(data: encoder.encode(edge), encoding: .utf8))

        XCTAssertEqual(json, #"{"callee":"callee","caller":"caller","id":"edge","state":"added"}"#)
        XCTAssertNil(edge.resolution)
    }

    func testAnEdgeWithoutResolutionDecodesFromAnOldReport() throws {
        let json = #"{"id":"edge","caller":"caller","callee":"callee","state":"removed"}"#

        let edge = try JSONDecoder().decode(CallGraphEdge.self, from: Data(json.utf8))

        XCTAssertEqual(
            edge,
            CallGraphEdge(id: StableID(rawValue: "edge"), caller: caller, callee: callee, state: .removed)
        )
        XCTAssertNil(edge.resolution)
    }

    func testTheResolutionRoundTripsAndKeepsTheEdgeID() throws {
        for resolution in CallResolution.allCases {
            let edge = CallGraphEdge(caller: caller, callee: callee, state: .retained, resolution: resolution)

            let json = try XCTUnwrap(String(data: encoder.encode(edge), encoding: .utf8))
            let decoded = try JSONDecoder().decode(CallGraphEdge.self, from: Data(json.utf8))

            XCTAssertTrue(json.contains(#""resolution":"\#(resolution.rawValue)""#), json)
            XCTAssertEqual(decoded, edge)
            XCTAssertEqual(decoded.resolution, resolution)
            XCTAssertEqual(edge.id, CallGraphEdge(caller: caller, callee: callee, state: .retained).id)
        }
    }

    func testTheEdgeIDDependsOnlyOnTheCallerAndCallee() {
        let edge = CallGraphEdge(caller: caller, callee: callee, state: .added, resolution: .name)

        XCTAssertEqual(edge.id, StableID(namespace: "call-edge", components: [caller.rawValue, callee.rawValue]))
    }

    func testResolutionsEncodeByName() {
        XCTAssertEqual(CallResolution.allCases.map(\.rawValue), ["direct", "receiver", "name", "index"])
    }
}
