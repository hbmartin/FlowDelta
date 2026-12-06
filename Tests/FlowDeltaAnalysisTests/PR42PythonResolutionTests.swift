@testable import FlowDeltaCore
import XCTest

final class PR42PythonResolutionTests: XCTestCase {
    func testNonlocalConstructorDoesNotUseTheGlobalClass() throws {
        let report = try analyzeMembers([("use.py", .python, "", """
        class Store:
            def save(self): pass
        def outer(Store):
            class Holder:
                def configure(self):
                    nonlocal Store
                    self.store = Store()
            def run():
                nonlocal Store
                Store().save()
            run()
        def global_constructor():
            Store().save()
        """)])
        let entities = report.entityChanges.compactMap(\.new)
        let configure = try XCTUnwrap(entities.first { $0.name == "configure" })
        let declarations = MemberDeclarations.declarations(in: configure, language: .python, entities: entities)
        let property = try XCTUnwrap(declarations["store"]?.receiverTypes.first)
        XCTAssertNil(property.name)
        XCTAssertNil(property.pythonImport)
        XCTAssertEqual(callEdges(in: report, from: ["run", "global_constructor"]).filter { $0.contains("save") }, [
            "global_constructor -> Store.save receiver added", "run -> ?save - added"
        ])
    }

    func testImportedPythonFactoryUsesTheReturnTypeFromItsOwnModule() throws {
        let report = try analyzeMembers([
            ("model.py", .python, "", "class Store:\n    def save(self): pass"),
            ("factory.py", .python, "", "from model import Store as Result\ndef make() -> Result: return Result()"),
            ("decoy.py", .python, "", "class Other:\n    def save(self): pass\ndef make() -> Other: return Other()"),
            ("use.py", .python, "", """
            class Store:
                def save(self): pass
            def direct():
                from factory import make
                make().save()
            def aliased():
                from factory import make as create
                value = create()
                value.save()
            class Holder:
                def __init__(self):
                    from factory import make
                    self.store = make()
                def read(self):
                    self.store.save()
            """)
        ])
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let readers = graph.edges.compactMap { edge -> String? in
            guard let caller = nodes[edge.caller], let callee = nodes[edge.callee], callee.name.contains("save")
            else { return nil }
            XCTAssertEqual(callee.path, "model.py")
            XCTAssertEqual(edge.resolution, .receiver)
            return caller.name
        }
        XCTAssertEqual(Set(readers), ["direct()", "aliased()", "Holder.read(self)"])
    }

    func testDottedPythonImportsAccumulateUntilThePackageBindingChanges() throws {
        let report = try analyzeMembers([
            ("pkg/a.py", .python, "", "class Panel:\n    def draw(self): pass"),
            ("pkg/b.py", .python, "", "class Other:\n    def paint(self): pass"),
            ("use.py", .python, "", """
            def imports():
                import pkg.a, pkg.b
                pkg.a.Panel().draw()
                pkg.b.Other().paint()
            def conditional(flag):
                import pkg.a
                if flag:
                    import pkg.b
                pkg.a.Panel().draw()
            def aliased_rebind():
                import pkg.a
                import pkg.b as pkg
                pkg.a.Panel().draw()
                pkg.Other().paint()
            def assigned_rebind():
                import pkg.a
                pkg = unknown()
                pkg.a.Panel().draw()
            """)
        ])
        XCTAssertEqual(
            callEdges(in: report, from: ["imports", "conditional", "aliased_rebind", "assigned_rebind"])
                .filter { $0.contains("draw") || $0.contains("paint") },
            [
                "aliased_rebind -> ?draw - added",
                "aliased_rebind -> Other.paint receiver added",
                "assigned_rebind -> ?draw - added",
                "conditional -> Panel.draw receiver added",
                "imports -> Other.paint receiver added",
                "imports -> Panel.draw receiver added"
            ]
        )
    }

    func testShortCircuitingPreservesSkippedReceiverWrites() throws {
        let report = try analyzeMembers([("use.py", .python, "", """
        class Slow:
            def charge(self): pass
        class Fast:
            def charge(self): pass
        def skipped_and():
            item = Slow()
            if False and (item := Fast()):
                pass
            item.charge()
        def skipped_or():
            item = Slow()
            True or (item := Fast())
            item.charge()
        def definite():
            item = Slow()
            True and (item := Fast())
            item.charge()
        def conditional(flag):
            item = Slow()
            flag and (item := Fast())
            item.charge()
        """)])
        XCTAssertEqual(
            callEdges(in: report, from: ["skipped_and", "skipped_or", "definite", "conditional"])
                .filter { $0.contains("charge") },
            [
                "conditional -> ?charge - added",
                "definite -> Fast.charge receiver added",
                "skipped_and -> Slow.charge receiver added",
                "skipped_or -> Slow.charge receiver added"
            ]
        )
    }

    func testLoopElseRunsOnlyForNormalExhaustion() throws {
        let report = try analyzeMembers([("use.py", .python, "", """
        class Slow:
            def charge(self): pass
        class Fast:
            def charge(self): pass
        def maybe_break(items, flag):
            item = Slow()
            for _ in items:
                if flag:
                    item = Fast()
                    break
                continue
            else:
                item = Slow()
            item.charge()
        def definite_break():
            item = Slow()
            while True:
                item = Fast()
                break
                item = Slow()
            else:
                item = Slow()
            item.charge()
        def exhaustion(items):
            item = Fast()
            for _ in items:
                continue
            else:
                item = Slow()
            item.charge()
        def empty():
            item = Fast()
            while False:
                break
            else:
                item = Slow()
            item.charge()
        def inner_break(items):
            item = Fast()
            for _ in items:
                for _ in items:
                    break
            else:
                item = Slow()
            item.charge()
        """)])
        XCTAssertEqual(
            callEdges(in: report, from: ["maybe_break", "definite_break", "exhaustion", "empty", "inner_break"])
                .filter { $0.contains("charge") },
            [
                "definite_break -> Fast.charge receiver added",
                "empty -> Slow.charge receiver added",
                "exhaustion -> Slow.charge receiver added",
                "inner_break -> Slow.charge receiver added",
                "maybe_break -> ?charge - added"
            ]
        )
    }
}
