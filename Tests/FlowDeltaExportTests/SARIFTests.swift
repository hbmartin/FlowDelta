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
            makeReport(nodeCount: 60),
            makeRemovedReport(fileSurvives: true),
            makeRemovedReport(fileSurvives: false),
            makeTangledReport(removingBeta: true)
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

    /// Base lines mean nothing in the target revision code scanning shows, so a removed node is listed in the
    /// result's properties instead.
    func testRelatedLocationsListTargetNodesAndPropertiesListBaseNodes() throws {
        let result = try XCTUnwrap(exporter.log(for: makeReport()).runs.first?.results.first)
        let related = try XCTUnwrap(result.relatedLocations)

        XCTAssertEqual(related.map(\.id), [1, 2, 3, 4])
        XCTAssertEqual(related.map(\.message?.text), [
            "added: guard x > 0",
            "modified: let total = a + b",
            "affected (control): use(x)",
            "affected (data): return total"
        ])
        XCTAssertEqual(related.map { $0.physicalLocation?.region?.startLine }, [4, 6, 9, 10])
        XCTAssertTrue(related.allSatisfy { $0.properties == nil })
        XCTAssertEqual(result.properties?["baseLocations"], .array([baseLocation("removed: log(total)", line: 8)]))
        XCTAssertNil(result.properties?["omittedBaseLocations"])
    }

    func testCodeFlowsFromARemovedTriggerStartAtTheNodesItAffects() throws {
        let change = Fixture.change(
            old: Fixture.entity("f", lines: 0 ... 9),
            new: Fixture.entity("f", lines: 0 ... 8)
        )
        let function = Fixture.function(change, nodes: [
            Fixture.node("before", .retained, line: 1),
            Fixture.node("check", .removed, line: 3, label: "guard ok"),
            Fixture.node("use", .affected, line: 3, oldLine: 4, label: "use()", triggers: ["check"])
        ])
        let result = try XCTUnwrap(exporter.log(for: Fixture.report([change], functions: [function])).runs[0].results
            .first)

        XCTAssertEqual(result.locations?.first?.physicalLocation?.region?.startLine, 4, "At the survivor after it")
        XCTAssertNil(result.locations?.first?.properties)
        XCTAssertEqual(result.relatedLocations?.map(\.message?.text), ["affected (control): use()"])
        XCTAssertEqual(result.codeFlows?.map(\.message?.text), ["guard ok (removed) affects 1 node."])
        XCTAssertEqual(
            result.codeFlows?.first?.threadFlows.first?.locations.map(\.location?.message?.text),
            ["affected (control): use()"]
        )
        XCTAssertEqual(result.properties?["baseLocations"], .array([baseLocation("removed: guard ok", line: 4)]))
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

    /// A removed method is located at the type that still encloses it in the target.
    func testRemovedFunctionIsLocatedAtItsEnclosingTargetDeclaration() throws {
        let box = Fixture.change(
            old: Fixture.entity("Box", lines: 0 ... 20, kind: .type),
            new: Fixture.entity("Box", lines: 0 ... 15, kind: .type)
        )
        let gone = Fixture.change(old: Fixture.entity("gone", lines: 5 ... 8), new: nil)
        let function = Fixture.function(gone, nodes: [Fixture.node("x", .removed, line: 6, label: "x()")])
        let result = try XCTUnwrap(exporter.log(for: Fixture.report([box, gone], functions: [function])).runs[0]
            .results.first)
        let location = try XCTUnwrap(result.locations?.first)

        XCTAssertEqual(location.physicalLocation?.artifactLocation.uri, "Sources/A.swift")
        XCTAssertEqual(location.physicalLocation?.region, SARIF.Region(
            startLine: 1,
            startColumn: 5,
            endLine: 16,
            endColumn: 21
        ))
        XCTAssertEqual(location.logicalLocations?.first?.fullyQualifiedName, "gone()")
        XCTAssertNil(location.properties)
        XCTAssertNil(result.relatedLocations)
        XCTAssertEqual(result.properties?["baseDeclaration"], baseLocation("gone()", line: 6, lastLine: 9))
        XCTAssertEqual(result.properties?["baseLocations"], .array([baseLocation("removed: x()", line: 7)]))
    }

    /// Without an enclosing declaration, a removed function is located at its file, or, when the target has no such
    /// file, only by name.
    func testRemovedFunctionIsLocatedAtItsFileOrOnlyByName() throws {
        let surviving = try XCTUnwrap(exporter.log(for: makeRemovedReport(fileSurvives: true)).runs[0].results.first)
        let atFile = try XCTUnwrap(surviving.locations?.first)
        XCTAssertEqual(atFile.physicalLocation?.artifactLocation.uri, "Sources/Gone.swift")
        XCTAssertNil(atFile.physicalLocation?.region, "The whole file")
        XCTAssertEqual(atFile.logicalLocations?.first?.fullyQualifiedName, "gone()")
        XCTAssertEqual(surviving.properties?["baseDeclaration"], baseLocation(
            "gone()",
            path: "Sources/Gone.swift",
            line: 2,
            lastLine: 4
        ))

        let deleted = try XCTUnwrap(exporter.log(for: makeRemovedReport(fileSurvives: false)).runs[0].results.first)
        let byName = try XCTUnwrap(deleted.locations?.first)
        XCTAssertNil(byName.physicalLocation)
        XCTAssertEqual(byName.logicalLocations?.first?.fullyQualifiedName, "gone()")
        XCTAssertEqual(
            deleted.partialFingerprints,
            ["flowDelta/v1": StableDigest.hex("FD1001|Sources/Gone.swift|gone()")]
        )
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
        XCTAssertNil(result.relatedLocations)
        XCTAssertEqual(result.properties?["baseLocations"], .array([baseLocation("removed: x", line: 5)]))
    }

    func testRelatedLocationsAndCodeFlowsAreCappedDeterministically() throws {
        let capped = SARIFExporter(maximumRelatedLocations: 25)
        let report = makeReport(nodeCount: 60)
        let result = try XCTUnwrap(capped.log(for: report).runs.first?.results.first)

        XCTAssertEqual(result.relatedLocations?.count, 25)
        XCTAssertEqual(result.relatedLocations?.map(\.id), Array(1 ... 25))
        XCTAssertEqual(result.properties?["omittedRelatedLocations"], .integer(39))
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

    /// Same-named functions in one file, such as a Python redefinition, are told apart by their order, target
    /// declarations first; the first keeps the plain fingerprint.
    func testFingerprintsTellApartSameNamedFunctionsInOneFile() {
        func twin(_ id: String, old: ClosedRange<Int>?, new: ClosedRange<Int>?) -> (EntityChange, FunctionFlowDelta) {
            let change = Fixture.change(
                old: old.map { Fixture.entity("twin", lines: $0, id: id) },
                new: new.map { Fixture.entity("twin", lines: $0, id: id) }
            )
            let line = (new ?? old ?? 0 ... 0).lowerBound + 1
            return (change, Fixture.function(change, nodes: [
                Fixture.node("\(id).s", new == nil ? .removed : .added, line: line)
            ]))
        }
        let twins = [
            twin("late", old: 20 ... 25, new: 30 ... 35),
            twin("removed", old: 2 ... 4, new: nil),
            twin("early", old: nil, new: 10 ... 12)
        ]
        func fingerprints(_ pairs: [(EntityChange, FunctionFlowDelta)]) -> [String: String] {
            let report = Fixture.report(pairs.map(\.0), functions: pairs.map(\.1))
            return Dictionary(uniqueKeysWithValues: exporter.log(for: report).runs[0].results.map { result in
                (
                    result.properties?["baseDeclaration"] == nil
                        ? "\(result.locations?.first?.physicalLocation?.region?.startLine ?? 0)"
                        : "removed",
                    result.partialFingerprints?["flowDelta/v1"] ?? ""
                )
            })
        }
        let plain = "FD1001|Sources/A.swift|twin()"

        XCTAssertEqual(fingerprints(twins), [
            "12": StableDigest.hex(plain),
            "32": StableDigest.hex(plain + "|1"),
            "removed": StableDigest.hex(plain + "|2")
        ])
        XCTAssertEqual(fingerprints(twins.reversed()), fingerprints(twins))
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

        let removed = try XCTUnwrap(exporter.log(for: makeTangledReport(removingBeta: true)).runs[0].results.last)
        XCTAssertEqual(removed.ruleId, "FD1003")
        XCTAssertEqual(removed.locations?.first?.physicalLocation?.artifactLocation.uri, "Sources/B.swift")
        XCTAssertNil(removed.locations?.first?.physicalLocation?.region)
        XCTAssertNil(removed.locations?.first?.properties)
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

    /// A function removed from one of the files at two spellings of a path, whose accent is composed two ways, is
    /// located at its own file, which the target keeps: not at a type of the other file that encloses its lines,
    /// nor at the path the other file moved to. Same-named functions of the two files keep plain fingerprints.
    func testAFunctionInTheFileAtOneSpellingOfAPathIsLocatedInThatFile() throws {
        let decomposed = "\(PathSpellings.decomposed)/A.swift"
        let precomposed = "\(PathSpellings.precomposed)/A.swift"
        let gone = Fixture.change(old: Fixture.entity("gone", path: decomposed, lines: 5 ... 8), new: nil)
        let box = Fixture.change(
            old: Fixture.entity("Box", path: precomposed, lines: 0 ... 20, kind: .type),
            new: Fixture.entity("Box", path: "Moved.swift", lines: 0 ... 15, kind: .type)
        )
        let kept = [(decomposed, "kept.d"), (precomposed, "kept.p")].map { path, id in
            Fixture.change(
                old: Fixture.entity("kept", path: path, lines: 30 ... 32, id: id),
                new: Fixture.entity("kept", path: path, lines: 30 ... 32, id: id)
            )
        }
        func function(_ change: EntityChange) -> FunctionFlowDelta {
            Fixture.function(change, nodes: [Fixture.node("x", change.new == nil ? .removed : .modified, line: 6)])
        }
        func snapshot(_ path: String, _ revision: String) -> SourceSnapshot {
            SourceSnapshot(path: path, revision: RevisionIdentity(revision), language: .swift, text: "")
        }
        let report = RevisionFlowDeltaReport(base: .init("base"), target: .init("target"), files: [
            Fixture.file(
                decomposed,
                old: "",
                new: "",
                changes: [gone, kept[0]],
                functions: [function(gone), function(kept[0])]
            ),
            FileFlowDelta(
                comparison: FileComparison(old: snapshot(precomposed, "base"), new: snapshot("Moved.swift", "target")),
                entityChanges: [box, kept[1]],
                functionDeltas: [function(kept[1])]
            )
        ])

        let results = exporter.log(for: report).runs[0].results
        let removed = try XCTUnwrap(results.first { $0.properties?["baseDeclaration"] != nil })
        let location = try XCTUnwrap(removed.locations?.first)

        XCTAssertEqual(location.physicalLocation?.artifactLocation.uri, "cafe%CC%81/A.swift")
        XCTAssertNil(location.physicalLocation?.region, "The whole file")
        XCTAssertEqual(
            Set(results.compactMap { $0.partialFingerprints?["flowDelta/v1"] }),
            Set([("gone", decomposed), ("kept", decomposed), ("kept", precomposed)].map { name, path in
                StableDigest.hex("FD1001|\(path)|\(name)()")
            })
        )
    }

    // MARK: Fixture

    /// The `baseLocations` entry or `baseDeclaration` for a base range on `line` ... `lastLine` (1-based), from
    /// column 5 to 21 as `InteropFixture.range` spans.
    private func baseLocation(
        _ message: String,
        path: String = "Sources/A.swift",
        line: Int,
        lastLine: Int? = nil
    ) -> FlowDeltaJSONValue {
        .object([
            "message": .string(message),
            "uri": .string(path),
            "region": .object([
                "startLine": .integer(line),
                "startColumn": .integer(5),
                "endLine": .integer(lastLine ?? line),
                "endColumn": .integer(21)
            ])
        ])
    }

    /// `gone()`, removed from lines 2–4 of Sources/Gone.swift, a file the target keeps or deleted.
    private func makeRemovedReport(fileSurvives: Bool) -> RevisionFlowDeltaReport {
        let gone = Fixture.change(old: Fixture.entity("gone", path: "Sources/Gone.swift", lines: 1 ... 3), new: nil)
        let function = Fixture.function(gone, nodes: [Fixture.node("x", .removed, line: 2, label: "x()")])
        let file = Fixture.file(
            "Sources/Gone.swift",
            old: "func gone() {}",
            new: fileSurvives ? "" : nil,
            changes: [gone],
            functions: [function]
        )
        return RevisionFlowDeltaReport(base: .init("base"), target: .init("target"), files: [file])
    }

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

    /// `makeReport()` with a second changed function, `beta()` in Sources/B.swift on line 21, or removed from there,
    /// and two behavioral concerns, the first holding `beta()`.
    private func makeTangledReport(removingBeta: Bool = false) -> RevisionFlowDeltaReport {
        let report = makeReport()
        let beta = Fixture.change(
            old: Fixture.entity("beta", path: "Sources/B.swift", lines: 20 ... 25),
            new: removingBeta ? nil : Fixture.entity("beta", path: "Sources/B.swift", lines: 20 ... 25)
        )
        let betaFunction = Fixture.function(
            beta,
            nodes: [Fixture.node("b", removingBeta ? .removed : .modified, line: 22)]
        )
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
