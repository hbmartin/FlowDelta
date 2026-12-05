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

    func testClassComprehensionsUseTheClassNamespaceOnlyForTheFirstIterable() throws {
        let report = try analyzeMembers([
            ("one.py", .python, "", "def check(): return (1,)"),
            ("two.py", .python, "", "def check(): return (2,)"),
            ("run.py", .python, "", """
            from one import check
            import one as lib
            def direct():
                class C:
                    from two import check
                    results = check()
            def first():
                class C:
                    from two import check
                    results = [item for item in check()]
            def body():
                class C:
                    from two import check
                    results = {item: check() for item in (0,)}
            def filtered():
                class C:
                    from two import check
                    results = {item for item in (0,) if check()}
            def later():
                class C:
                    from two import check
                    results = (inner for outer in (0,) for inner in check())
            def nested():
                class C:
                    from two import check
                    results = [x for x in [check() for y in check()]]
            def qualified():
                class C:
                    import two as lib
                    results = [lib.check() for item in (0,)]
            def shadowed(callbacks):
                class C:
                    from two import check
                    results = [check() for check in callbacks]
            def shadowed_qualified(callbacks):
                class C:
                    import two as lib
                    results = [lib.check() for lib in callbacks]
            def shadowed_nested(callbacks):
                class C:
                    results = [[check() for inner in (0,)] for check in callbacks]
            def does_not_leak(callbacks):
                results = [check() for check in callbacks]
                return check()
            """)
        ])

        try assertCheckEdges(in: report, are: [
            "direct()": ["two.py"], "first()": ["two.py"], "body()": ["one.py"], "filtered()": ["one.py"],
            "later()": ["one.py"], "nested()": ["one.py", "two.py"], "qualified()": ["one.py"],
            "shadowed(callbacks)": ["external"], "shadowed_qualified(callbacks)": ["external"],
            "shadowed_nested(callbacks)": ["external"], "does_not_leak(callbacks)": ["external", "one.py"]
        ])
    }

    func testModuleComprehensionAssignmentsInvalidateEarlierImports() throws {
        let importCheck = "from one import check\n"
        let replacement = "def replacement(): pass\n"
        let assigning = "values = [(check := replacement) for item in (0,)]\n"
        let bodies = [
            "assigned": importCheck + replacement + assigning,
            "restored": replacement + assigning + importCheck,
            "local_loop": importCheck + "values = [check for check in (0,)]\n",
            "local_lambda": importCheck + replacement + "values = [lambda: (check := replacement) for item in (0,)]\n",
            "lambda_default": importCheck + replacement
                + "values = [lambda x=(check := replacement): x for x in (0,)]\n",
            "generator": importCheck + replacement + "values = tuple((check := replacement) for item in (0,))\n",
            "nested": importCheck + replacement + "values = [[(check := replacement) for x in (0,)] for y in (0,)]\n"
        ]
        let sources: [MemberSource] = bodies.sorted { $0.key < $1.key }.map { name, source in
            (name + ".py", .python, "", source + "def \(name)(): return check()\n")
        }
        let report = try analyzeMembers([("one.py", .python, "", "def check(): pass")] + sources)

        try assertCheckEdges(in: report, are: [
            "assigned()": ["external"], "restored()": ["one.py"], "local_loop()": ["one.py"],
            "local_lambda()": ["one.py"], "lambda_default()": ["external"], "generator()": ["external"],
            "nested()": ["external"]
        ])
    }

    func testLambdaDefaultAssignmentsShadowImportedFunctionsInTheEnclosingFunction() throws {
        let report = try analyzeMembers([
            ("one.py", .python, "", "def check(): pass"),
            ("run.py", .python, "", """
            from one import check
            def replacement(): pass
            def comprehension_default():
                values = [lambda arg=(check := replacement): arg for item in (0,)]
                return check()
            def plain_default():
                factory = lambda arg=(check := replacement): arg
                return check()
            def iteration_only():
                values = [check for check in (0,)]
                return check()
            def lambda_body():
                values = [lambda: (check := replacement) for item in (0,)]
                return check()
            """)
        ])

        try assertCheckEdges(in: report, are: [
            "comprehension_default()": ["external"], "plain_default()": ["external"],
            "iteration_only()": ["one.py"], "lambda_body()": ["one.py"]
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

    private func assertCheckEdges(
        in report: RevisionFlowDeltaReport,
        are expected: [String: Set<String>],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let graph = try XCTUnwrap(report.callGraph, file: file, line: line)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        var actual: [String: Set<String>] = [:]
        for edge in graph.edges {
            guard let caller = nodes[edge.caller]?.name, let callee = nodes[edge.callee],
                  callee.name == "check()" || callee.name == "check"
            else { continue }
            if let path = callee.path {
                XCTAssertEqual(edge.resolution, .direct, file: file, line: line)
                actual[caller, default: []].insert(path)
            } else {
                actual[caller, default: []].insert("external")
            }
        }
        XCTAssertEqual(actual, expected, file: file, line: line)
    }
}
