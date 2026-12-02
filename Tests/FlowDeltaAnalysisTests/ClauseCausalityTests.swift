import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// `case` and `catch` clauses match in order, so a changed clause decides what the clauses after it, the default and
/// the no-match path run; a dispatch with no catch-all decides between its handlers and letting the error go on.
final class ClauseCausalityTests: XCTestCase {
    typealias Probe = CausalityProbe

    // MARK: Cases

    func testChangedCaseAffectsTheCasesMatchedAfterIt() throws {
        let function = try Probe.function(Self.name, Self.name.replacingOccurrences(of: "case 1:", with: "case 1, 3:"))

        XCTAssertEqual(Probe.affected(function), [
            "case 2 [controlDependence]",
            "default [controlDependence]",
            "log(code) [controlDependence]",
            "text = \"one\" [controlDependence]",
            "text = \"two\" [controlDependence]"
        ])
        XCTAssertEqual(try Probe.node("return text", in: function).state, .retained)
    }

    func testChangedLastCaseLeavesTheCasesBeforeItAlone() throws {
        let function = try Probe.function(Self.name, Self.name.replacingOccurrences(of: "case 2:", with: "case 2, 4:"))

        XCTAssertEqual(Probe.affected(function), [
            "default [controlDependence]",
            "log(code) [controlDependence]",
            "text = \"two\" [controlDependence]"
        ])
    }

    func testAddedCaseChangesWhatTheDefaultRuns() throws {
        let new = Self.name.replacingOccurrences(
            of: "    default:",
            with: "    case 5:\n        text = \"five\"\n    default:"
        )
        let function = try Probe.function(Self.name, new)

        XCTAssertEqual(Probe.affected(function), [
            "default [controlDependence]",
            "log(code) [controlDependence]",
            "return text [dependencyAdded]"
        ])
        let log = try Probe.node("log(code)", in: function)
        XCTAssertEqual(Probe.triggers(of: log, in: function), ["case 5"])
    }

    func testChangedTaglessGoCaseAffectsTheDefault() throws {
        let old = """
        package main

        func sign(x int) int {
        \tswitch {
        \tcase x > 0:
        \t\tpositive(x)
        \tdefault:
        \t\tnegative(x)
        \t}
        \treturn x
        }
        """
        let function = try Probe.function(
            old,
            old.replacingOccurrences(of: "x > 0", with: "x >= 0"),
            path: "sign.go",
            language: .go
        )

        XCTAssertEqual(Probe.affected(function), [
            "default [controlDependence]",
            "negative(x) [controlDependence]",
            "positive(x) [controlDependence]"
        ])
    }

    // MARK: Catch clauses

    func testChangedCatchPatternAffectsItsHandlerAndWhatAnUncaughtErrorSkips() throws {
        let old = Self.load(clauses: "} catch let error as DecodingError {\n        report(error)\n")
        let function = try Probe.function(old, old.replacingOccurrences(of: "DecodingError", with: "URLError"))

        // An error the clause no longer catches now leaves the function before `finish()`; `error` has a new type.
        XCTAssertEqual(Probe.affected(function), [
            "finish() [controlDependence]",
            "report(error) [controlDependence, definitionChanged]"
        ])
        Probe.assertNoStructuralNodeIsAffected(function)
    }

    func testChangedPythonExceptTypeAffectsItsHandler() throws {
        let old = """
        def load(path):
            try:
                read(path)
            except ValueError as error:
                report(error)
            finish()
        """
        let function = try Probe.function(
            old,
            old.replacingOccurrences(of: "ValueError", with: "KeyError"),
            path: "load.py",
            language: .python
        )

        XCTAssertEqual(Probe.affected(function), [
            "finish() [controlDependence]",
            "report(error) [controlDependence, definitionChanged]"
        ])
    }

    func testAddedCatchAllLeavesTheFirstHandlerAlone() throws {
        let typed = "} catch let error as DecodingError {\n        report(error)\n"
        let function = try Probe.function(
            Self.load(clauses: typed),
            Self.load(clauses: typed + "    } catch {\n        fail()\n")
        )

        // Every error is now caught, so `finish()` runs after any of them; the typed handler runs as before.
        XCTAssertEqual(Probe.affected(function), ["finish() [controlContext]"])
        let finish = try Probe.node("finish()", in: function)
        XCTAssertEqual(Probe.triggers(of: finish, in: function), ["catch", "fail()"])
    }

    func testCatchAllHandlerDecidesNothingAfterTheDo() throws {
        let old = Self.load(clauses: "} catch {\n        report(error)\n")
        let function = try Probe.function(old, old.replacingOccurrences(of: "report(error)", with: "report(error, 1)"))

        XCTAssertEqual(Probe.affected(function), [])
    }

    func testNestedHandlerPassesUncaughtErrorsToTheOuterOne() throws {
        let function = try Probe.function(Self.nested(inner: "DecodingError"), Self.nested(inner: "URLError"))

        // An error the inner clause stops catching goes to the outer handler and skips `mid()`, but not `finish()`.
        XCTAssertEqual(Probe.affected(function), [
            "catch [controlDependence]",
            "fail() [controlDependence]",
            "mid() [controlDependence]",
            "report(error) [controlDependence, definitionChanged]"
        ])
        XCTAssertEqual(try Probe.node("finish()", in: function).state, .retained)
    }

    // MARK: Helpers

    static let name = """
    func name(of code: Int) -> String {
        var text = "other"
        switch code {
        case 1:
            text = "one"
        case 2:
            text = "two"
        default:
            log(code)
        }
        return text
    }
    """

    static func load(clauses: String) -> String {
        """
        func load(path: String) {
            do {
                try read(path)
            \(clauses)    }
            finish()
        }
        """
    }

    static func nested(inner: String) -> String {
        """
        func load(path: String) {
            do {
                do {
                    try read(path)
                } catch let error as \(inner) {
                    report(error)
                }
                mid()
            } catch {
                fail()
            }
            finish()
        }
        """
    }
}
