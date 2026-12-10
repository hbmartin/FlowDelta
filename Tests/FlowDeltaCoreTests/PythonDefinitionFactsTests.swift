@testable import FlowDeltaCore
import Foundation
import XCTest

final class PythonDefinitionFactsTests: XCTestCase {
    func testDefinitionFactsDistinguishBindingOwnershipAndExecutionKind() throws {
        let source = """
        def ordinary(callback):
            global active, resource
            import queue as resource
            active = callback()
            def nested():
                yield 1
            return active

        def iterator():
            global active
            del active
            yield 1

        async def coroutine() -> Result:
            global active
            active = create()
            return active

        async def stream():
            await wait()
            yield 1

        class Product(api.Base):
            from helpers import process as save
            shadowed = None
            class Property:
                value = 0

            @staticmethod
            def build() -> Result:
                return Result()
        """
        let snapshot = SourceSnapshot(
            path: "entry.py",
            revision: RevisionIdentity("target"),
            language: .python,
            text: source
        )
        let facts = try XCTUnwrap(snapshot.pythonFacts)
        func offset(of spelling: String) -> Int {
            (source as NSString).range(of: spelling).location
        }

        let regular = try XCTUnwrap(facts.definitions.callables[offset(of: "def ordinary")]).effects
        XCTAssertEqual(regular.kind, .synchronous)
        XCTAssertEqual(regular.parameters.map(\.name), ["callback"])
        XCTAssertEqual(regular.usedParameters, ["callback"])
        XCTAssertEqual(regular.writes, ["active", "resource"])

        let iterator = try XCTUnwrap(facts.definitions.callables[offset(of: "def iterator")]).effects
        XCTAssertEqual(iterator.kind, .generator)
        XCTAssertEqual(iterator.writes, ["active"])

        let coroutine = try XCTUnwrap(facts.definitions.callables[offset(of: "async def coroutine")]).effects
        XCTAssertEqual(coroutine.kind, .coroutine)
        XCTAssertFalse(coroutine.kind.exposesResult(awaited: false))
        XCTAssertTrue(coroutine.kind.exposesResult(awaited: true))
        XCTAssertEqual(coroutine.annotatedResult?.type, "Result")
        XCTAssertEqual(facts.definitions.callables[offset(of: "async def stream")]?.effects.kind, .asyncGenerator)

        let product = try XCTUnwrap(facts.definitions.classes[offset(of: "class Product")])
        XCTAssertEqual(product.base, "api.Base")
        XCTAssertEqual(product.shadowingMembers, ["save", "shadowed", "Property"])
        XCTAssertEqual(
            facts.definitions.callables[offset(of: "def build")]?.decorators,
            [.init(name: "staticmethod", called: false)]
        )
    }

    func testReceiverNamespaceUsesTheCallablePresentAtTheLookup() throws {
        let source = """
        def mutate():
            global value
            value = None

        before = mutate
        mutate = None

        if enabled:
            from remote import mutate

        from local import replace
        def replace():
            return None
        """
        let snapshot = SourceSnapshot(
            path: "entry.py",
            revision: RevisionIdentity("target"),
            language: .python,
            text: source
        )
        let facts = try XCTUnwrap(snapshot.pythonFacts)
        let namespace = facts.receiverNamespace.inExecutionOrder(true)
        let before = (source as NSString).range(of: "before =").location
        let after = (source as NSString).range(of: "from local").location
        XCTAssertEqual(namespace.callable(named: "mutate", at: before)?.writes, ["value"])
        XCTAssertNil(namespace.callable(named: "mutate", at: after))
        XCTAssertNil(namespace.binding("mutate", at: after)?.pythonImport)
        XCTAssertNotNil(namespace.callable(named: "replace", at: source.utf16.count))
        XCTAssertNil(namespace.binding("replace", at: source.utf16.count)?.pythonImport)
    }
}
