import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class SARIFTests: XCTestCase {
    private typealias Fixture = InteropFixture
    private let exporter = SARIFExporter()

    func testDefaultSARIFMatchesTheCheckedInGolden() throws {
        let url = try XCTUnwrap(Bundle.module.url(
            forResource: "default-sarif",
            withExtension: "txt",
            subdirectory: "Fixtures"
        ))
        XCTAssertEqual(try exporter.render(Fixture.goldenReport()), try String(contentsOf: url, encoding: .utf8))
    }

    func testEveryExportSatisfiesTheSchemaRequirements() throws {
        let reports = [
            Fixture.goldenReport(),
            makeReport(),
            makeTangledReport(),
            Fixture.report([]),
            makeReport(nodeCount: 60)
        ]
        for report in reports {
            let json = try exporter.render(report)
            XCTAssertTrue(json.hasSuffix("}\n"))
            let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
            XCTAssertEqual(SARIFSchemaCheck.violations(in: object), [], json)
            XCTAssertEqual(try JSONDecoder().decode(SARIF.Log.self, from: Data(json.utf8)), exporter.log(for: report))
        }
    }

    func testSchemaCheckFindsBrokenLogs() throws {
        let json = try exporter.render(makeReport())
        let broken = [
            json.replacingOccurrences(of: "\"version\" : \"2.1.0\"", with: "\"version\" : \"2.0.0\""),
            json.replacingOccurrences(of: "\"startLine\" : 4", with: "\"startLine\" : 0"),
            json.replacingOccurrences(of: "\"level\" : \"note\"", with: "\"level\" : \"info\""),
            json.replacingOccurrences(of: "\"ruleIndex\" : 0", with: "\"ruleIndex\" : 1"),
            json.replacingOccurrences(of: "\"threadFlows\" : [", with: "\"unused\" : [")
        ]
        for text in broken {
            XCTAssertNotEqual(text, json)
            let object = try JSONSerialization.jsonObject(with: Data(text.utf8))
            XCTAssertFalse(SARIFSchemaCheck.violations(in: object).isEmpty, text)
        }
    }

    func testRunDeclaresTheToolRulesAndUTF16Columns() throws {
        let run = try XCTUnwrap(SARIFExporter(toolVersion: "0.4.0-dev").log(for: makeReport()).runs.first)

        XCTAssertEqual(run.tool.driver.name, "FlowDelta")
        XCTAssertEqual(run.tool.driver.version, "0.4.0-dev")
        XCTAssertEqual(run.tool.driver.rules?.map(\.id), ["FD1001", "FD1002", "FD1003"])
        XCTAssertEqual(run.tool.driver.rules?.map(\.defaultConfiguration?.level), [.note, .note, .note])
        XCTAssertEqual(run.columnKind, .utf16CodeUnits)
        XCTAssertNil(exporter.log(for: makeReport()).runs.first?.tool.driver.version)
    }

    func testOneResultPerFunctionDeltaAfterNoiseFiltering() {
        let tidy = Fixture.change(
            old: Fixture.entity("tidy", lines: 40 ... 50),
            new: Fixture.entity("tidy", lines: 40 ... 50)
        )
        let tidyFunction = Fixture.function(tidy, nodes: [
            Fixture.node("spacing", .modified, line: 42, noise: .formatting),
            Fixture.node("after", .affected, line: 44, triggers: ["spacing"])
        ])
        let base = makeReport()
        let report = Fixture.report(
            base.entityChanges + [tidy, Fixture.goldenReport().entityChanges[0]],
            functions: base.functionDeltas + [tidyFunction] + Fixture.goldenReport().functionDeltas
        )

        func results(_ noise: FlowNoisePolicy) -> [String] {
            exporter.log(for: report, options: FlowDeltaExportOptions(noise: noise)).runs[0].results.map {
                "\($0.ruleId ?? "") \($0.locations?.first?.logicalLocations?.first?.fullyQualifiedName ?? "")"
            }
        }
        XCTAssertEqual(results(.showAll), ["FD1002 review(\"quoted\")", "FD1001 compute()", "FD1001 tidy()"])
        XCTAssertEqual(results(.hideFormatting), ["FD1002 review(\"quoted\")", "FD1001 compute()"])
    }

    func testChangedFunctionResultLocatesItsFirstChangedStatementAndNamesItsCounts() throws {
        let result = try XCTUnwrap(exporter.log(for: makeReport()).runs.first?.results.first)

        XCTAssertEqual(result.ruleId, "FD1001")
        XCTAssertEqual(result.ruleIndex, 0)
        XCTAssertEqual(result.level, .note)
        XCTAssertEqual(
            result.message.text,
            "Control flow changed in compute(): 1 added, 1 removed, 1 modified, 2 affected (control + data context)."
        )
        let primary = try XCTUnwrap(result.locations?.first?.physicalLocation)
        XCTAssertEqual(primary.artifactLocation.uri, "Sources/A.swift")
        XCTAssertEqual(primary.artifactLocation.uriBaseId, "%SRCROOT%")
        XCTAssertEqual(primary.region, SARIF.Region(startLine: 4, startColumn: 5, endLine: 4, endColumn: 21))
        XCTAssertEqual(result.locations?.first?.logicalLocations?.first?.fullyQualifiedName, "compute()")
        XCTAssertEqual(result.properties?["classifications"], .array([.string("guardInserted")]))
    }

    func testRelatedLocationsListChangedThenAffectedNodesWithRemovalsOnTheBaseSide() throws {
        let result = try XCTUnwrap(exporter.log(for: makeReport()).runs.first?.results.first)
        let related = try XCTUnwrap(result.relatedLocations)

        XCTAssertEqual(related.map(\.id), [1, 2, 3, 4, 5])
        XCTAssertEqual(related.map(\.message?.text), [
            "added: guard x > 0",
            "modified: let total = a + b",
            "removed: log(total)",
            "affected (control): use(x)",
            "affected (data): return total"
        ])
        XCTAssertEqual(related.map { $0.physicalLocation?.region?.startLine }, [4, 6, 8, 9, 10])
        XCTAssertEqual(related.map { $0.properties?["flowDeltaSide"] }, [nil, nil, .string("base"), nil, nil])
    }

    func testCodeFlowsRunFromEachTriggerToTheNodesItAffects() throws {
        let result = try XCTUnwrap(exporter.log(for: makeReport()).runs.first?.results.first)
        let flows = try XCTUnwrap(result.codeFlows)

        XCTAssertEqual(flows.map(\.message?.text), ["guard x > 0 affects 1 node.", "let total = a + b affects 1 node."])
        XCTAssertEqual(flows.map(\.threadFlows.count), [1, 1])
        XCTAssertEqual(
            flows.map { $0.threadFlows[0].locations.map(\.location?.message?.text) },
            [
                ["added: guard x > 0", "affected (control): use(x)"],
                ["modified: let total = a + b", "affected (data): return total"]
            ]
        )
    }

    func testRemovedFunctionIsLocatedOnTheBaseSide() throws {
        let gone = Fixture.change(old: Fixture.entity("gone", lines: 1 ... 3), new: nil)
        let function = Fixture.function(gone, nodes: [Fixture.node("x", .removed, line: 2, label: "x()")])
        let result = try XCTUnwrap(exporter.log(for: Fixture.report([gone], functions: [function])).runs[0].results
            .first)

        XCTAssertEqual(result.locations?.first?.physicalLocation?.region?.startLine, 3)
        XCTAssertEqual(result.locations?.first?.properties?["flowDeltaSide"], .string("base"))
    }

    func testFunctionThatOnlyLostStatementsIsLocatedAtItsTargetDeclaration() throws {
        let change = Fixture.change(
            old: Fixture.entity("f", lines: 1 ... 9),
            new: Fixture.entity("f", lines: 11 ... 19)
        )
        let function = Fixture.function(change, nodes: [Fixture.node("x", .removed, line: 4)])
        let result = try XCTUnwrap(exporter.log(for: Fixture.report([change], functions: [function])).runs[0].results
            .first)

        XCTAssertEqual(result.locations?.first?.physicalLocation?.region?.startLine, 12)
        XCTAssertNil(result.locations?.first?.properties)
        XCTAssertEqual(result.relatedLocations?.first?.properties?["flowDeltaSide"], .string("base"))
    }

    func testRelatedLocationsAndCodeFlowsAreCappedDeterministically() throws {
        let capped = SARIFExporter(maximumRelatedLocations: 25)
        let report = makeReport(nodeCount: 60)
        let result = try XCTUnwrap(capped.log(for: report).runs.first?.results.first)

        XCTAssertEqual(result.relatedLocations?.count, 25)
        XCTAssertEqual(result.relatedLocations?.map(\.id), Array(1 ... 25))
        XCTAssertEqual(result.properties?["omittedRelatedLocations"], .integer(40))
        XCTAssertEqual(result.codeFlows?.count, 25)
        XCTAssertEqual(result.properties?["omittedCodeFlows"], .integer(7))

        let shuffled = Fixture.report(report.entityChanges, functions: report.functionDeltas.map { function in
            Fixture.function(
                function.entityChange,
                nodes: function.nodes.reversed(),
                classifications: function.classifications
            )
        })
        XCTAssertEqual(try capped.render(shuffled), try capped.render(report))
    }

    func testFingerprintsHashTheRulePathAndQualifiedName() throws {
        let result = try XCTUnwrap(exporter.log(for: makeReport()).runs.first?.results.first)

        XCTAssertEqual(
            result.partialFingerprints,
            ["flowDelta/v1": StableDigest.hex("FD1001|Sources/A.swift|compute()")]
        )
    }

    func testTangledRevisionIsReportedAtTheFirstBehavioralConcernMember() throws {
        let results = exporter.log(for: makeTangledReport()).runs[0].results
        let tangled = try XCTUnwrap(results.last)

        XCTAssertEqual(tangled.ruleId, "FD1003")
        XCTAssertEqual(tangled.ruleIndex, 2)
        XCTAssertEqual(
            tangled.message.text,
            "Tangled revision: 2 behavioral concerns (beta(); compute()). They are easier to review apart."
        )
        XCTAssertEqual(tangled.locations?.first?.physicalLocation?.artifactLocation.uri, "Sources/B.swift")
        XCTAssertEqual(tangled.locations?.first?.physicalLocation?.region?.startLine, 21)
        XCTAssertEqual(tangled.partialFingerprints?["flowDelta/v1"], StableDigest.hex("FD1003|Sources/B.swift|beta()"))
        XCTAssertFalse(exporter.log(for: makeReport()).runs[0].results.contains { $0.ruleId == "FD1003" })
    }

    func testArtifactURIsArePercentEncodedRelativeReferences() throws {
        let change = Fixture.change(
            old: Fixture.entity("f", path: "dir name/a#b:c%é.swift", lines: 0 ... 3),
            new: Fixture.entity("f", path: "dir name/a#b:c%é.swift", lines: 0 ... 3)
        )
        let function = Fixture.function(change, nodes: [Fixture.node("s", .modified, line: 1)])
        let result = try XCTUnwrap(exporter.log(for: Fixture.report([change], functions: [function])).runs[0].results
            .first)

        XCTAssertEqual(
            result.locations?.first?.physicalLocation?.artifactLocation.uri,
            "dir%20name/a%23b%3Ac%25%C3%A9.swift"
        )
    }

    // MARK: Fixture

    /// `compute()` in Sources/A.swift: a guard added on line 4 (1-based), a modified statement on line 6, a removed
    /// statement that was on base line 8, and statements on lines 9 and 10 that the guard and the modified
    /// statement affect. With `nodeCount`, it also adds that many statements, each affecting the next.
    private func makeReport(nodeCount: Int = 0) -> RevisionFlowDeltaReport {
        let change = Fixture.change(
            old: Fixture.entity("compute", lines: 2 ... 30),
            new: Fixture.entity("compute", lines: 2 ... 30)
        )
        var nodes = [
            Fixture.node("entry", .retained, line: nil, label: "Entry", kind: .entry),
            Fixture.node("guard", .added, line: 3, label: "guard x > 0", kind: .condition),
            Fixture.node("total", .modified, line: 5, oldLine: 4, label: "let total = a + b"),
            Fixture.node("log", .removed, line: 7, label: "log(total)"),
            Fixture.node("use", .affected, line: 8, label: "use(x)", triggers: ["guard"]),
            Fixture.node("return", .affected, line: 9, label: "return total", triggers: ["total"], basis: .data),
            Fixture.node("kept", .retained, line: 10, label: "kept()")
        ]
        for index in 0 ..< nodeCount {
            nodes.append(Fixture.node(
                "extra\(index)",
                index.isMultiple(of: 2) ? .added : .affected,
                line: 100 + index,
                triggers: index.isMultiple(of: 2) ? [] : ["extra\(index - 1)"]
            ))
        }
        let function = Fixture.function(change, nodes: nodes, classifications: [.guardInserted])
        return Fixture.report([change], functions: [function])
    }

    /// `makeReport()` with a second changed function, `beta()` in Sources/B.swift on line 21, and two behavioral
    /// concerns, the first holding `beta()`.
    private func makeTangledReport() -> RevisionFlowDeltaReport {
        let report = makeReport()
        let beta = Fixture.change(
            old: Fixture.entity("beta", path: "Sources/B.swift", lines: 20 ... 25),
            new: Fixture.entity("beta", path: "Sources/B.swift", lines: 20 ... 25)
        )
        let betaFunction = Fixture.function(beta, nodes: [Fixture.node("b", .modified, line: 22)])
        func concern(_ name: String) -> FlowConcern {
            FlowConcern(
                id: StableID(rawValue: "concern.\(name)"),
                kind: .behavioral,
                title: "\(name)()",
                memberIDs: [StableID(rawValue: "entity.\(name)")],
                links: []
            )
        }
        return Fixture.report(
            report.entityChanges + [beta],
            functions: report.functionDeltas + [betaFunction],
            concerns: [concern("beta"), concern("compute")]
        )
    }
}
