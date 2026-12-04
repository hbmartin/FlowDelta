@testable import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// A call resolves only to a callable of a type that the caller can name where it is, as member references link only
/// to such a type (`MemberIndex.resolve(type:in:)` and `canSee(type:in:from:named:)`), and a name-only call counts
/// the types that declare its name by their full paths (`MemberIndex.typePaths(declaring:family:includingTests:)`).
final class CallGraphVisibilityTests: XCTestCase {
    func testSwiftCallsReachTheTypeOfTheCallersModuleOrOfTheOneItImports() throws {
        let config = "struct Config {\n    func load() {}\n}"
        let report = try analyzeMembers([
            added("Sources/App/Config.swift", .swift, config),
            added("Sources/Kit/Config.swift", .swift, config),
            added("Sources/App/Boot.swift", .swift, "func boot(config: Config) {\n    config.load()\n}"),
            added("Sources/Tool/Run.swift", .swift, "import Kit\n\nfunc run() {\n    Config().load()\n}"),
            added("Sources/Other/Guess.swift", .swift, "func guess(config: Config) {\n    config.load()\n}")
        ])

        XCTAssertEqual(callEdges(in: report, from: ["boot", "guess", "run"]), [
            "boot -> Config.load receiver added",
            "guess -> ?load - added",
            "run -> ?Config - added",
            "run -> Config.load receiver added"
        ])
        XCTAssertEqual(calleePaths(in: report), ["Sources/App/Config.swift", "Sources/Kit/Config.swift"])
    }

    func testScriptAndPythonCallsReachAnotherFilesTypeOnlyThroughAnImportThatNamesIt() throws {
        let report = try analyzeMembers([
            added("web/cart.ts", .typescript, "export class Cart { total() {} }"),
            added("web/imports.ts", .typescript, """
            import { Cart } from './cart'

            function priced(cart) { cart.total() }
            """),
            added("web/guesses.ts", .typescript, "function guessed(cart) { cart.total() }"),
            added("shop/basket.py", .python, "class Basket:\n    def weigh(self):\n        pass\n"),
            added("shop/imports.py", .python, """
            from shop.basket import Basket


            def weighed(basket):
                basket.weigh()
            """),
            added("shop/guesses.py", .python, "def guessed_weight(basket):\n    basket.weigh()\n")
        ])

        XCTAssertEqual(callEdges(in: report, from: ["priced", "guessed", "weighed", "guessed_weight"]), [
            "guessed -> ?total - added",
            "guessed_weight -> ?weigh - added",
            "priced -> Cart.total receiver added",
            "weighed -> Basket.weigh receiver added"
        ])
    }

    func testANameThatTwoTypesOfOneLastNameDeclareResolvesToNeitherByName() throws {
        let report = try analyzeMembers([
            added("Sources/App/States.swift", .swift, """
            enum Editing {
                struct State {
                    func rewind() {}
                    func persist() {}
                }
            }
            enum Viewing {
                struct State {
                    var rewind: () -> Void = {}
                }
            }
            func restart() {
                let current = input
                current.rewind()
                current.persist()
            }
            """)
        ])

        // `Viewing.State` declares `rewind` as a property, which a call may call too.
        XCTAssertEqual(callEdges(in: report, from: ["restart"]), [
            "restart -> ?rewind - added",
            "restart -> Editing.State.persist name added"
        ])
    }

    // MARK: Support

    private func added(_ path: String, _ language: SourceLanguage, _ source: String) -> MemberSource {
        (path: path, language: language, old: "", new: source + "\n")
    }

    /// The paths of the callables that the report's calls resolve to.
    private func calleePaths(in report: RevisionFlowDeltaReport) -> Set<String> {
        guard let graph = report.callGraph else { return [] }
        let resolved = Set(graph.edges.map(\.callee))
        return Set(graph.nodes.filter { resolved.contains($0.id) && !$0.external }.compactMap(\.path))
    }
}
