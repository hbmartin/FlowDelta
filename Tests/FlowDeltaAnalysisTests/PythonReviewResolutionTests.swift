@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class PythonReviewResolutionTests: XCTestCase {
    func testClassBindingsShadowOnlyWithinTheExecutingSuite() throws {
        let report = try analyzeMembers([
            ("one.py", .python, "", "def validate(): pass"),
            ("two.py", .python, "", "def inspect(): pass"),
            ("run.py", .python, "", """
            import one as config
            def helper(): pass
            def assigned(callback):
                class Inner:
                    helper = callback
                    helper()
                    config = callback
                    config.validate()
            def enclosing(callback):
                class Inner:
                    helper = callback
                    config = callback
                helper()
                config.validate()
            def execution_order(callback):
                class Inner:
                    config.validate()
                    config = callback
                    import two as local
                    local.inspect()
            def class_function():
                class Inner:
                    def own(): pass
                    own()
                own()
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["assigned", "enclosing", "execution_order", "class_function"]), [
            "assigned -> ?helper - added",
            "assigned -> ?validate - added",
            "class_function -> ?own - added",
            "class_function -> Inner.own direct added",
            "enclosing -> helper direct added",
            "enclosing -> validate direct added",
            "execution_order -> inspect direct added",
            "execution_order -> validate direct added"
        ])
    }

    func testModuleDefinitionsAndImportsReplaceEarlierBindingsInSourceOrder() throws {
        let report = try analyzeMembers([
            ("one.py", .python, "", "def check(): pass\ndef verify(): pass"),
            ("run.py", .python, "", """
            def decorate(fn): return fn
            if True:
                from one import check
                from one import check as saved
            @decorate
            def check(): pass
            def restored(): pass
            from one import check as restored
            from one import check as ClassBinding
            class ClassBinding: pass
            import one as selected
            if flag:
                def selected(): pass
            def local(): check()
            def imported(): saved()
            def replacement(): restored()
            def opaque(): ClassBinding()
            def uncertain(): selected.verify()
            """)
        ])
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let callers: Set = ["local()", "imported()", "replacement()"]
        let actual = Dictionary(uniqueKeysWithValues: graph.edges.compactMap { edge -> (String, String)? in
            guard let caller = nodes[edge.caller], callers.contains(caller.name),
                  let path = nodes[edge.callee]?.path, edge.resolution == .direct
            else { return nil }
            return (caller.name, path)
        })
        XCTAssertEqual(actual, ["local()": "run.py", "imported()": "one.py", "replacement()": "one.py"])
        XCTAssertEqual(callEdges(in: report, from: ["opaque", "uncertain"]), [
            "opaque -> ?ClassBinding - added",
            "uncertain -> ?verify - added"
        ])
    }

    func testModuleRebindingDiffsTheCalleeByRevision() throws {
        let initial = """
        if True:
            from one import check
        """
        let call = "\ndef run(): check()"
        let report = try analyzeMembers([
            ("one.py", .python, "def check(): pass", "def check(): pass"),
            ("run.py", .python, initial + call, initial + "\ndef check(): pass" + call)
        ])
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let edges = graph.edges.compactMap { edge -> String? in
            guard nodes[edge.caller]?.name == "run()", let path = nodes[edge.callee]?.path,
                  edge.resolution == .direct
            else { return nil }
            return "\(path) \(edge.state.rawValue)"
        }
        XCTAssertEqual(edges.sorted(), ["one.py removed", "run.py added"])
    }
}
