@testable import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// How `CallGraphBuilder` resolves each call to a callee: by its receiver's type, by a name that is unique, or to the
/// external node.
final class CallGraphResolutionTests: XCTestCase {
    // MARK: Swift

    func testSwiftTypedReceiversResolveToTheirOwnType() throws {
        let report = try analyzeMembers([
            added("Sources/App/Shapes.swift", .swift, """
            typealias Bee = Beta
            struct Alpha {
                func render() {}
                func run() {
                    self.render()
                    Beta.make()
                    Bee.make()
                    Beta().render()
                    makeBeta().paint()
                    Beta.make().paint()
                }
            }
            struct Beta {
                static func make() -> Beta { Beta() }
                func render() {}
                func paint() {}
            }
            func makeBeta() -> Beta { Beta() }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["Alpha.run"]), [
            "Alpha.run -> ?Beta - added",
            "Alpha.run -> Alpha.render receiver added",
            "Alpha.run -> Beta.make receiver added",
            "Alpha.run -> Beta.paint receiver added",
            "Alpha.run -> Beta.render receiver added",
            "Alpha.run -> makeBeta direct added"
        ])
    }

    func testSwiftUntypedVariablesResolveOnlyThroughAUniqueUncommonName() throws {
        let report = try analyzeMembers([
            added("Sources/App/Gauge.swift", .swift, """
            struct Gauge {
                func recompute() {}
                func update() {}
                func redraw() {}
            }
            struct Dial {
                func redraw() {}
            }
            struct Panel {
                func run() {
                    let widget = input
                    widget.recompute()
                    widget.update()
                    widget.redraw()
                    gauge.redraw()
                    dial.redraw()
                }
            }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["Panel.run"]), [
            "Panel.run -> ?redraw - added",
            "Panel.run -> ?update - added",
            "Panel.run -> Dial.redraw receiver added",
            "Panel.run -> Gauge.recompute name added",
            "Panel.run -> Gauge.redraw receiver added"
        ])
    }

    func testAVariableNamedAfterATypeWithoutTheMemberIsExternal() throws {
        let report = try analyzeMembers([
            added("Sources/App/Cart.swift", .swift, """
            struct Cart {}
            struct Ledger {
                func settleBalance() {}
            }
            func checkout() {
                cart.settleBalance()
            }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["checkout"]), ["checkout -> ?settleBalance - added"])
    }

    func testSwiftBareCallsTryImplicitSelfBeforeFreeFunctions() throws {
        let report = try analyzeMembers([
            added("Sources/App/Frame.swift", .swift, """
            struct Frame {
                func layout() {}
                func run() { layout() }
                func shadowed(layout: () -> Void) { layout() }
                func local() {
                    let layout = {}
                    layout()
                }
            }
            func outer() {
                func layout() {}
                layout()
            }
            """),
            added("Sources/App/Free.swift", .swift, """
            func layout() {}
            func main() { layout() }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["Frame.run", "Frame.shadowed", "Frame.local", "main", "outer"]), [
            "Frame.local -> ?layout - added",
            "Frame.run -> Frame.layout receiver added",
            "Frame.shadowed -> ?layout - added",
            "main -> layout direct added",
            "outer -> layout direct added"
        ])
        let graph = try XCTUnwrap(report.callGraph)
        func calleePath(from caller: String) -> String? {
            let id = graph.nodes.first { $0.name.hasPrefix(caller + "(") }?.id
            let edge = graph.edges.first { $0.caller == id }
            return graph.nodes.first { $0.id == edge?.callee }?.path
        }
        XCTAssertEqual(calleePath(from: "outer"), "Sources/App/Frame.swift", "a nested function shadows the free one")
        XCTAssertEqual(calleePath(from: "main"), "Sources/App/Free.swift", "a nested function is not free")
    }

    func testSwiftArgumentLabelsBreakATie() throws {
        let report = try analyzeMembers([
            added("Sources/App/Canvas.swift", .swift, """
            struct Canvas {
                func draw(at point: Int) {}
                func draw(in rect: Int) {}
                func fill(_ color: Int, then done: () -> Void) {}
                func fill(_ color: Int) {}
                func run() {
                    draw(at: 1)
                    self.draw(in: 2)
                    fill(1) { }
                    draw(over: 3)
                }
            }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["Canvas.run"]), [
            "Canvas.run -> ?draw - added",
            "Canvas.run -> Canvas.draw receiver added",
            "Canvas.run -> Canvas.draw receiver added",
            "Canvas.run -> Canvas.fill receiver added"
        ])
        let graph = try XCTUnwrap(report.callGraph)
        let callees = Set(graph.edges.compactMap { edge in graph.nodes.first { $0.id == edge.callee }?.name })
        XCTAssertTrue(callees.isSuperset(of: [
            "Canvas.draw(at point: Int)", "Canvas.draw(in rect: Int)", "Canvas.fill(_ color: Int,then done: () -> Void)"
        ]))
    }

    func testSwiftImplicitMemberCallsRequireAnExplicitTypeAndSubscriptsNeverCall() throws {
        let report = try analyzeMembers([
            added("Sources/App/Route.swift", .swift, """
            struct Route {
                static func make() -> Route { Route() }
                func groups() -> [Int] { [] }
                func run(table: [String: Int]) {
                    let route: Route = .make()
                    var groups: [String: Int] = [:]
                    groups["a"] = table["a"]
                    _ = groups["b", default: 0]
                }
                func untyped() { let route = .make() }
            }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["Route.run", "Route.untyped"]), [
            "Route.run -> Route.make receiver added",
            "Route.untyped -> ?make - added"
        ])
    }

    /// In `99b2584`, a production method's local `groups` dictionary "called" the test helper `groups(of:)`.
    func testALocalDictionaryDoesNotCallATestHelperOfTheSameName() throws {
        let report = try analyzeMembers([
            changed(
                "Sources/FlowDeltaUI/FlowGraphView+Accessibility.swift",
                .swift,
                old: """
                extension FlowGraphView {
                    func setAccessibilityRegions(_ regions: [Region]) {
                        accessibilityModel.regions = regions
                    }
                }
                """,
                new: """
                extension FlowGraphView {
                    func setAccessibilityRegions(_ regions: [Region]) {
                        var groups: [StableID: FlowGraphRegionGroup] = [:]
                        for region in regions {
                            let model = accessibilityModel
                            let group = model.groups[region.id] ?? model.previousGroups[region.id]
                            groups[region.id] = group
                        }
                        accessibilityModel.previousGroups = accessibilityModel.groups.filter { groups[$0.key] == nil }
                        accessibilityModel.groups = groups
                    }
                }
                """
            ),
            added("Tests/FlowDeltaUITests/GraphAccessibilityTestSupport.swift", .swift, """
            enum GraphAccessibilityReview {
                static func groups(of graph: FlowGraphView) -> [Int] { [] }
            }
            """)
        ])

        let edges = callEdges(in: report, from: ["FlowGraphView.setAccessibilityRegions"])
        XCTAssertFalse(edges.contains { $0.contains("GraphAccessibilityReview") }, edges.description)
        XCTAssertEqual(edges, ["FlowGraphView.setAccessibilityRegions -> ?filter - added"])
    }

    // MARK: Boundary and families

    func testProductionNeverResolvesToTestsButTestsResolveToProduction() throws {
        let report = try analyzeMembers([
            added("Sources/App/Engine.swift", .swift, """
            func start() {
                fixtureEngine()
                probe.rebuildCaches()
            }
            func boot() {}
            struct Engine {
                func rebuildCaches() {}
            }
            """),
            added("Tests/AppTests/EngineTests.swift", .swift, """
            @testable import App

            func fixtureEngine() {}
            struct Probe {
                func rebuildCaches() {}
            }
            func testBoot() {
                boot()
                fixtureEngine()
                probe.rebuildCaches()
            }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["start", "testBoot"]), [
            "start -> ?fixtureEngine - added",
            "start -> Engine.rebuildCaches name added",
            "testBoot -> Probe.rebuildCaches receiver added",
            "testBoot -> boot direct added",
            "testBoot -> fixtureEngine direct added"
        ])
    }

    func testCallsNeverResolveAcrossLanguageFamilies() throws {
        let report = try analyzeMembers([
            added("Sources/App/Main.swift", .swift, "func main() {\n    helper()\n    tool.sharpenBlade()\n}\n"),
            added("web/helper.ts", .typescript, """
            export function helper() {}
            export class Tool { sharpenBlade() {} }
            """),
            added("web/main.js", .javascript, """
            import { helper, Tool } from './helper'
            function run() { helper(); tool.sharpenBlade() }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["main", "run"]), [
            "main -> ?helper - added",
            "main -> ?sharpenBlade - added",
            "run -> Tool.sharpenBlade receiver added",
            "run -> helper direct added"
        ])
    }

    // MARK: TypeScript and JavaScript

    func testScriptReceiversAndFreeFunctions() throws {
        let report = try analyzeMembers([
            added("web/shapes.ts", .typescript, """
            import { Frame } from './other'

            export class Shape {
              draw() {}
              static create(): Shape { return new Shape() }
              run(frame: Frame) {
                this.draw();
                Shape.create();
                new Shape().draw();
                layoutAll();
                local();
                frame.draw();
              }
            }
            function layoutAll() {}
            """),
            added("web/other.ts", .typescript, """
            export function local() {}
            export class Frame { draw() {} }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["Shape.run"]), [
            "Shape.run -> ?Shape - added",
            "Shape.run -> ?local - added",
            "Shape.run -> Frame.draw receiver added",
            "Shape.run -> Shape.create receiver added",
            "Shape.run -> Shape.draw receiver added",
            "Shape.run -> layoutAll direct added"
        ])
    }

    // MARK: Python

    func testPythonModulesSelfAndImportedFunctions() throws {
        let report = try analyzeMembers([
            added("app/util.py", .python, """
            def normalize(x):
                return x

            def tidy(x):
                return x
            """),
            added("app/main.py", .python, """
            import util
            from util import tidy

            class Runner:
                def step(self):
                    pass

                def run(self, data):
                    self.step()
                    util.normalize(data)
                    tidy(data)
                    helper(data)
                    data[0](1)

            def helper(x):
                return x
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["Runner.run"]), [
            "Runner.run -> Runner.step receiver added",
            "Runner.run -> helper direct added",
            "Runner.run -> normalize direct added",
            "Runner.run -> tidy direct added"
        ])
    }

    // MARK: Go

    func testGoPackagesReceiversAndDirectories() throws {
        let report = try analyzeMembers([
            added("pkg/geom/area.go", .go, """
            package geom

            func Area() int { return 1 }
            """),
            added("cmd/tool/main.go", .go, """
            package main

            import "example.com/proj/pkg/geom"

            type Panel struct{}

            func (p *Panel) Resize() {}

            func (p *Panel) Run(handlers map[string]func()) {
                p.Resize()
                geom.Area()
                helper()
                Area()
                handlers["k"]()
            }

            func helper() {}
            """)
        ], goPackages: ["pkg/geom/area.go": "example.com/proj/pkg/geom"])

        XCTAssertEqual(callEdges(in: report, from: ["*Panel.Run"]), [
            "*Panel.Run -> *Panel.Resize receiver added",
            "*Panel.Run -> ?Area - added",
            "*Panel.Run -> Area direct added",
            "*Panel.Run -> helper direct added"
        ])
    }

    // MARK: Graph

    func testAPairKeepsItsStrongestResolution() throws {
        let report = try analyzeMembers([
            changed(
                "Sources/App/Gauge.swift",
                .swift,
                old: """
                struct Gauge {
                    func recompute() {}
                    func run() { other.recompute() }
                }
                """,
                new: """
                struct Gauge {
                    func recompute() {}
                    func run() {
                        other.recompute()
                        recompute()
                    }
                }
                """
            )
        ])

        XCTAssertEqual(callEdges(in: report, from: ["Gauge.run"]), ["Gauge.run -> Gauge.recompute receiver retained"])
    }

    func testTheGraphDoesNotDependOnFileOrChangeOrder() throws {
        let report = try analyzeMembers([
            added("Sources/App/A.swift", .swift, "struct Alpha {\n    func go() { beta.spin(); helper() }\n}\n"),
            added("Sources/App/B.swift", .swift, "struct Beta {\n    func spin() {}\n}\nfunc helper() {}\n"),
            added("web/c.ts", .typescript, "function run() { helper(); thing.spin() }\nfunction helper() {}\n"),
            added("app/d.py", .python, "def run():\n    helper()\n\ndef helper():\n    pass\n"),
            added("go/e/e.go", .go, "package e\n\nfunc Run() { Helper() }\n\nfunc Helper() {}\n")
        ])
        let builder = CallGraphBuilder()
        let expected = builder.build(files: report.files)
        let reversed = report.files.reversed().map { file in
            FileFlowDelta(comparison: file.comparison, entityChanges: file.entityChanges.reversed(), functionDeltas: [])
        }
        let rotated = Array(report.files.dropFirst(2) + report.files.prefix(2))

        XCTAssertEqual(expected, report.callGraph)
        XCTAssertEqual(builder.build(files: reversed), expected)
        XCTAssertEqual(builder.build(files: rotated), expected)
        XCTAssertTrue(expected.edges.contains { $0.resolution != nil })
    }

    // MARK: Support

    private func added(_ path: String, _ language: SourceLanguage, _ source: String) -> MemberSource {
        (path: path, language: language, old: "", new: source + "\n")
    }

    private func changed(_ path: String, _ language: SourceLanguage, old: String, new: String) -> MemberSource {
        (path: path, language: language, old: old + "\n", new: new + "\n")
    }
}
