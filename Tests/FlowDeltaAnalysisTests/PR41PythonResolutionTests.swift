@testable import FlowDeltaCore
import XCTest

final class PR41PythonResolutionTests: XCTestCase {
    func testPythonConstructorTypesFollowReachingAssignments() throws {
        let report = try analyzeMembers([("run.py", .python, "", """
        class Slow:
            def charge(self): pass
        class Fast:
            def charge(self): pass
        def unknown_after_if(flag):
            item = Slow()
            if flag:
                item = Fast()
            item.charge()
        def same_in_every_branch(flag):
            if flag:
                item = Fast()
            else:
                item = Fast()
            item.charge()
        def known_before_and_inside(flag):
            item = Slow()
            item.charge()
            if flag:
                item = Fast()
                item.charge()
        def conditional_only(flag):
            if flag:
                item = Fast()
            item.charge()
        """)])
        XCTAssertEqual(callEdges(
            in: report,
            from: ["unknown_after_if", "same_in_every_branch", "known_before_and_inside", "conditional_only"]
        ).filter { $0.contains("charge") }, [
            "conditional_only -> ?charge - added",
            "known_before_and_inside -> Fast.charge receiver added",
            "known_before_and_inside -> Slow.charge receiver added",
            "same_in_every_branch -> Fast.charge receiver added",
            "unknown_after_if -> ?charge - added"
        ])
    }

    func testLocalNamesAfterNestedBodiesAndAllPatternTargetsShadowConstructors() throws {
        let report = try analyzeMembers([("run.py", .python, "", """
        class Panel:
            def draw(self): pass
        class AfterLambda:
            def __init__(self):
                cb = lambda: None
                Panel = make()
                self.value = Panel()
            def visit(self):
                self.value.draw()
        class AfterFunction:
            def __init__(self):
                def f(): pass
                Panel = make()
                self.value = Panel()
            def visit(self):
                self.value.draw()
        class TupleTarget:
            def __init__(self):
                _, Panel = make()
                self.value = Panel()
            def visit(self):
                self.value.draw()
        class LoopTarget:
            def __init__(self):
                for _, Panel in make():
                    pass
                self.value = Panel()
            def visit(self):
                self.value.draw()
        def shadowing(Panel):
            value = Panel()
            value.draw()
        def ordinary():
            value = Panel()
            value.draw()
        """)])
        XCTAssertEqual(callEdges(
            in: report, from: [
                "AfterLambda.visit",
                "AfterFunction.visit",
                "TupleTarget.visit",
                "LoopTarget.visit",
                "shadowing",
                "ordinary"
            ]
        ).filter { $0.contains("draw") }, [
            "AfterFunction.visit -> ?draw - added",
            "AfterLambda.visit -> ?draw - added",
            "LoopTarget.visit -> ?draw - added",
            "TupleTarget.visit -> ?draw - added",
            "ordinary -> Panel.draw receiver added",
            "shadowing -> ?draw - added"
        ])
    }

    func testLocalImportOriginWinsOverAnIdenticallyNamedClassAndStopsAtRebinding() throws {
        let report = try analyzeMembers([
            ("app/panel.py", .python, "", """
            class Panel:
                def draw(self): pass
            """),
            ("app/use.py", .python, "", """
            class Panel:
                def draw(self): pass
            class Owner:
                def __init__(self):
                    from .panel import Panel as P
                    self.value = P()
                def visit(self):
                    self.value.draw()
            class ImportedNamespace:
                def __init__(self):
                    import app.panel as view
                    self.value = view.Panel()
                def visit(self):
                    self.value.draw()
            class Rebound:
                def __init__(self):
                    from .panel import Panel as P
                    P = make()
                    self.value = P()
                def visit(self):
                    self.value.draw()
            def local_alias():
                from .panel import Panel as P
                value = P()
                value.draw()
            """)
        ])
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let paths = graph.edges.compactMap { edge -> String? in
            guard let caller = nodes[edge.caller], let callee = nodes[edge.callee],
                  callee.name.contains("draw")
            else { return nil }
            return "\(caller.name) -> \(callee.path ?? "?")"
        }
        XCTAssertEqual(Set(paths), [
            "ImportedNamespace.visit(self) -> app/panel.py",
            "Owner.visit(self) -> app/panel.py",
            "Rebound.visit(self) -> ?",
            "local_alias() -> app/panel.py"
        ])
    }

    func testFreshLoopAndLambdaReceiversKeepHintsWithoutInheritingShadowedTypes() throws {
        let report = try analyzeMembers([("run.py", .python, "", """
        class Cart:
            def checkout(self): pass
        class Other:
            def checkout(self): pass
        def loop(carts):
            for cart in carts:
                cart.checkout()
        def shadow(cart: Other, carts):
            for cart in carts:
                cart.checkout()
        def lambda_read():
            return lambda cart: cart.checkout()
        def lambda_shadow(cart: Other):
            return lambda cart: cart.checkout()
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["loop", "shadow"]).filter { $0.contains("checkout") }, [
            "loop -> Cart.checkout receiver added", "shadow -> ?checkout - added"
        ])
        let index = MemberIndex(files: report.files)
        for (name, receiver) in [("lambda_read", MemberReceiver.variable("cart")), ("lambda_shadow", .opaque)] {
            let entity = try XCTUnwrap(report.entityChanges.compactMap(\.new).first { $0.name == name })
            XCTAssertEqual(index.reads(of: entity, side: .target)?.receivers["checkout"], [receiver])
        }
    }

    func testClassAttributesResolveThroughClsAndThroughInstances() throws {
        let report = try analyzeMembers([("run.py", .python, "", """
        class Store:
            def save(self): pass
        class Owner:
            store = Store()
            @classmethod
            def class_call(cls):
                cls.store.save()
            def instance_call(self):
                self.store.save()
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Owner.class_call", "Owner.instance_call"]), [
            "Owner.class_call -> Store.save receiver added",
            "Owner.instance_call -> Store.save receiver added"
        ])
    }
}
