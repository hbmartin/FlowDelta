import FlowDeltaCore
import XCTest

private let pr60Prelude = #"""
class A:
    def hit(self): return 'A'
class B:
    def hit(self): return 'B'
current = None
def swap():
    global current
    current = B()
def mutate():
    global current
    current = B()

"""#

private extension XCTestCase {
    func pr60Hits(_ source: String, callers: Set<String>) throws -> [String] {
        let report = try analyzeMembers([("use.py", .python, "", pr60Prelude + source)])
        return try pr53Edges(report, callers: callers, members: ["hit"])
    }
}

final class PR60PythonTests: XCTestCase {
    // MARK: - Definition facts

    func testCachedAndAbstractPropertiesAreNotReceiverMethods() throws {
        let report = try analyzeMembers([
            ("lib.py", .python, "", #"""
            import abc
            import functools
            from functools import cached_property
            class Holder:
                @functools.cached_property
                def build(self):
                    return lambda: "callable from cached property"
                @cached_property
                def make(self):
                    return lambda: "callable from imported cached property"
                @abc.abstractproperty
                def create(self):
                    return lambda: "callable from abstract property"
                def plain(self): return "method"
            """#),
            ("use.py", .python, "", #"""
            from lib import Holder
            def run_build(): return Holder().build()
            def run_make(): return Holder().make()
            def run_create(): return Holder().create()
            def run_plain(): return Holder().plain()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run_build", "run_make", "run_create", "run_plain"],
                members: ["build", "make", "create", "plain"]
            ),
            [
                "run_build -> ?build",
                "run_create -> ?create",
                "run_make -> ?make",
                "run_plain -> Holder.plain @ lib.py"
            ]
        )
    }

    func testGeneratorPassedToAStoringCalleeKeepsItsLaterEffects() throws {
        XCTAssertEqual(
            try pr60Hits(#"""
            saved = []
            def store(g):
                saved.append(g)
            def drain():
                for g in saved:
                    list(g)
            async def astore(g):
                for _ in g:
                    pass
            def consume(g):
                for _ in g:
                    pass

            def stored():
                global current
                current = A()
                pending = (effect() for _ in [1])
                store(pending)
                effect = mutate
                drain()
                return current.hit()
            async def deferred_store():
                global current
                current = A()
                pending = (effect() for _ in [1])
                task = astore(pending)
                effect = mutate
                await task
                return current.hit()
            def direct():
                global current
                current = A()
                pending = (effect() for _ in [1])
                consume(pending)
                effect = mutate
                return current.hit()
            """#, callers: ["stored", "deferred_store", "direct"]),
            ["deferred_store -> ?hit", "direct -> A.hit @ use.py", "stored -> ?hit"]
        )
    }

    func testDecoratedGeneratorRunsWhenCalled() throws {
        XCTAssertEqual(
            try pr60Hits(#"""
            import contextlib
            from contextlib import contextmanager

            @contextmanager
            def swapped():
                global current
                current = B()
                yield
            @contextlib.contextmanager
            def qualified_swap():
                global current
                current = B()
                yield
            class Holder:
                @staticmethod
                def plain():
                    global current
                    current = B()
                    yield
            def plain():
                global current
                current = B()
                yield

            def managed():
                global current
                current = A()
                with swapped():
                    return current.hit()
            def qualified():
                global current
                current = A()
                with qualified_swap():
                    return current.hit()
            def control():
                global current
                current = A()
                p = plain()
                return current.hit()
            """#, callers: ["managed", "qualified", "control"]),
            ["control -> A.hit @ use.py", "managed -> ?hit", "qualified -> ?hit"]
        )
    }

    func testClassmethodFactoryAcceptsResultPreservingDecorators() throws {
        let report = try analyzeMembers([
            ("lib.py", .python, "", #"""
            import functools
            from functools import lru_cache
            class Product:
                def save(self): return "product"
            def custom(function): return lambda *args: None
            class Factory:
                @classmethod
                @functools.cache
                def cached(cls) -> Product: return Product()
                @classmethod
                @lru_cache(maxsize=None)
                def bounded(cls) -> Product: return Product()
                @staticmethod
                @functools.lru_cache
                def static() -> Product: return Product()
                @classmethod
                @custom
                def wrapped(cls) -> Product: return Product()
                @functools.cache
                @classmethod
                def inverted(cls) -> Product: return Product()
            """#),
            ("wild.py", .python, "", #"""
            from helpers import *
            import functools
            class Product:
                def save(self): return "wild"
            class Factory:
                @classmethod
                @functools.cache
                def cached(cls) -> Product: return Product()
                @classmethod
                def plain(cls) -> Product: return Product()
            """#),
            ("use.py", .python, "", #"""
            from lib import Factory
            def run_cached(): return Factory.cached().save()
            def run_bounded(): return Factory.bounded().save()
            def run_static(): return Factory.static().save()
            def run_wrapped(): return Factory.wrapped().save()
            def run_inverted(): return Factory.inverted().save()
            """#),
            ("wild_use.py", .python, "", #"""
            from wild import Factory
            def wild_cached(): return Factory.cached().save()
            def wild_plain(): return Factory.plain().save()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: [
                    "run_cached", "run_bounded", "run_static", "run_wrapped", "run_inverted",
                    "wild_cached", "wild_plain"
                ],
                members: ["save"]
            ),
            [
                "run_bounded -> Product.save @ lib.py",
                "run_cached -> Product.save @ lib.py",
                "run_inverted -> ?save",
                "run_static -> Product.save @ lib.py",
                "run_wrapped -> ?save",
                "wild_cached -> Product.save @ wild.py",
                "wild_plain -> Product.save @ wild.py"
            ]
        )
    }

    // MARK: - Raising exits and consumption sites

    func testComprehensionCanRaiseIntoTheHandler() throws {
        XCTAssertEqual(
            try pr60Hits(#"""
            def comprehension(r: B, values):
                item = A()
                try:
                    item = r
                    rows = [int(x) for x in values]
                except ValueError:
                    return item.hit()
                return None
            """#, callers: ["comprehension"]),
            ["comprehension -> B.hit @ use.py"]
        )
    }

    func testYieldAugmentedAssignmentUnpackingAndIterationCanRaise() throws {
        XCTAssertEqual(
            try pr60Hits(#"""
            def gen(r: B):
                conn = A()
                try:
                    conn = r
                    yield
                except GeneratorExit:
                    conn.hit()
                    raise
            def aug(r: B, total):
                item = A()
                try:
                    item = r
                    total += 1
                except TypeError:
                    return item.hit()
                return None
            def unpack(r: B, pair):
                item = A()
                a = b = None
                try:
                    item = r
                    a, b = pair
                except ValueError:
                    return item.hit()
                return None
            def iterate(r: B, values):
                item = A()
                try:
                    item = r
                    for _ in values:
                        pass
                except ValueError:
                    return item.hit()
                return None
            def later_step(r: B, values):
                item = A()
                try:
                    for _ in values:
                        item = r
                except ValueError:
                    return item.hit()
                return None
            """#, callers: ["gen", "aug", "unpack", "iterate", "later_step"]),
            [
                "aug -> B.hit @ use.py",
                "gen -> B.hit @ use.py",
                "iterate -> B.hit @ use.py",
                "later_step -> ?hit",
                "unpack -> B.hit @ use.py"
            ]
        )
    }

    func testDelegationDisplaysAndChainedAssignmentsConsumeOrEscape() throws {
        XCTAssertEqual(
            try pr60Hits(#"""
            import asyncio
            def gen_swap():
                global current
                current = B()
                yield 1
            async def aswap():
                global current
                current = B()

            def delegate():
                global current
                current = A()
                yield from gen_swap()
                current.hit()
            def tupled():
                global current
                current = A()
                first, second = gen_swap(), None
                for _ in first:
                    pass
                return current.hit()
            def chained():
                global current
                current = A()
                first = second = gen_swap()
                for _ in first:
                    pass
                return current.hit()
            async def gathered():
                global current
                current = A()
                await asyncio.gather(*[aswap()])
                return current.hit()
            def lazy_chain():
                global current
                current = A()
                first = second = gen_swap()
                return current.hit()
            """#, callers: ["delegate", "tupled", "chained", "gathered", "lazy_chain"]),
            [
                "chained -> ?hit",
                "delegate -> ?hit",
                "gathered -> ?hit",
                "lazy_chain -> A.hit @ use.py",
                "tupled -> ?hit"
            ]
        )
    }

    // MARK: - Joins and callable identity

    func testConditionalAndAliasedCallablesKeepTheirWrites() throws {
        XCTAssertEqual(
            try pr60Hits(#"""
            if choose():
                def module_change():
                    global current
                    current = B()
            def schedule(fn):
                fn()

            def local_cond(flag):
                global current
                current = A()
                if flag:
                    def change():
                        global current
                        current = B()
                change()
                return current.hit()
            def alias():
                global current
                current = A()
                effect = swap
                effect()
                return current.hit()
            def cb():
                global current
                current = A()
                schedule(module_change)
                return current.hit()
            async def mixed(flag):
                global current
                current = A()
                if flag:
                    def change():
                        global current
                        current = B()
                else:
                    async def change():
                        global current
                        current = B()
                pending = change()
                return current.hit()
            def quiet(flag):
                global current
                current = A()
                if flag:
                    def change(): return 1
                else:
                    def change(): return 2
                change()
                return current.hit()
            """#, callers: ["local_cond", "alias", "cb", "mixed", "quiet"]),
            ["alias -> ?hit", "cb -> ?hit", "local_cond -> ?hit", "mixed -> ?hit", "quiet -> A.hit @ use.py"]
        )
    }

    func testImportedConstructorKeepsItsTypeAtAJoin() throws {
        let report = try analyzeMembers([
            ("models.py", .python, "", #"""
            class Widget:
                def save(self): return "widget"
            """#),
            ("use.py", .python, "", #"""
            from models import Widget
            class Local:
                def save(self): return "local"
            def run(widget: Widget, flag):
                if flag:
                    widget = Widget()
                return widget.save()
            def local(item: Local, flag):
                if flag:
                    item = Local()
                return item.save()
            def differ(item: Local, flag):
                if flag:
                    item = Widget()
                return item.save()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "local", "differ"], members: ["save"]),
            ["differ -> ?save", "local -> Local.save @ use.py", "run -> Widget.save @ models.py"]
        )
    }

    func testNestedComprehensionKeepsTheEnclosingFunctionLocal() throws {
        XCTAssertEqual(
            try pr60Hits(#"""
            def outer():
                current = A()
                def inner(items):
                    return [(swap(), current.hit()) for _ in items]
                return inner
            """#, callers: ["inner"]),
            ["inner -> A.hit @ use.py"]
        )
    }

    func testGeneratorConsumedInFinallyUsesItsLiveCallees() throws {
        XCTAssertEqual(
            try pr60Hits(#"""
            def finalized():
                global current
                current = A()
                pending = (effect() for _ in [1])
                effect = mutate
                try:
                    pass
                finally:
                    list(pending)
                return current.hit()
            """#, callers: ["finalized"]),
            ["finalized -> ?hit"]
        )
    }

    // MARK: - Walrus in a generator

    func testGeneratorWalrusTargetIsUnknownAfterCreation() throws {
        XCTAssertEqual(
            try pr60Hits(#"""
            def walrus(items):
                last = A()
                g = ((last := B()) for _ in items)
                list(g)
                return last.hit()
            """#, callers: ["walrus"]),
            ["walrus -> ?hit"]
        )
    }
}

/// Findings already fixed on main, kept as regressions.
final class PR60PythonCoverageTests: XCTestCase {
    func testParameterUsedOnlyInANestedScopeKeepsTheCallbackWrites() throws {
        XCTAssertEqual(
            try pr60Hits(#"""
            def invoke_class(cb):
                class H:
                    v = cb()
                return H
            def invoke_nested(cb):
                def go():
                    cb()
                go()
            def via_class():
                global current
                current = A()
                invoke_class(swap)
                return current.hit()
            def via_nested():
                global current
                current = A()
                invoke_nested(swap)
                return current.hit()
            def control():
                global current
                current = A()
                invoke_class(len)
                return current.hit()
            """#, callers: ["via_class", "via_nested", "control"]),
            ["control -> A.hit @ use.py", "via_class -> ?hit", "via_nested -> ?hit"]
        )
    }

    func testStarredArgumentMakesTheCallbackPositionUncertain() throws {
        XCTAssertEqual(
            try pr60Hits(#"""
            def invoke(first, second, cb=None):
                if cb:
                    cb()
            def starred(pair):
                global current
                current = A()
                invoke(*pair, swap)
                return current.hit()
            """#, callers: ["starred"]),
            ["starred -> ?hit"]
        )
    }

    func testGeneratorTargetShadowsTheEnclosingName() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", #"""
            class Widget:
                def price(self): return 1
            class Gadget:
                def price(self): return 2
            def total(widgets: list[Widget]):
                w = Gadget()
                return sum(w.price() for w in widgets)
            def build(widgets: list[Widget]):
                class Catalog:
                    w = Gadget()
                    total = sum(w.price() for w in widgets)
                return Catalog
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["total", "build"], members: ["price"]),
            ["build -> ?price", "total -> Widget.price @ use.py"]
        )
    }
}
