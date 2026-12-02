import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// The regions both builders record while lowering compound statements.
final class RegionRecordingTests: XCTestCase {
    func testSwiftRecordsARegionForEveryCompoundStatement() throws {
        let built = try build("run.swift", .swift, """
        func run(items: [Int], limit: Int) throws -> Int {
            var total = 0
            guard limit > 0 else { return 0 }
            for item in items {
                if item > limit { break }
                if item < 0 { continue } else { total += item }
            }
            while total > limit { total -= 1 }
            repeat { total += 1 } while total < 3
            switch total {
            case 0: return 1
            default: total += 1
            }
            do { try check(total) } catch { return -1 }
            do { total += 2 }
            return total
        }
        """)
        let regions = try verifiedRegions(built)
        XCTAssertEqual(regions.map(\.kind).sorted(by: { $0.rawValue < $1.rawValue }), [
            .do, .guard, .if, .if, .loop, .loop, .loop, .switch, .try
        ])
        XCTAssertEqual(regions.map(\.id), regions.map(\.id).sorted())
        XCTAssertEqual(try ownerText(of: .guard, in: built), "guard limit > 0 else { return 0 }")

        let loop = try region(.loop, headed: "for items", in: built)
        let breakIf = try region(.if, headed: "if item > limit", in: built)
        let elseIf = try region(.if, headed: "if item < 0", in: built)
        XCTAssertEqual(breakIf.parentID, loop.id)
        XCTAssertEqual(elseIf.parentID, loop.id)
        XCTAssertNil(loop.parentID)
        XCTAssertEqual(loop.continuationID.flatMap(built.label), "while total > limit")
        XCTAssertTrue(loop.nodeIDs.contains { built.label($0) == "after for" }, "A loop owns its exit join")
        XCTAssertEqual(breakIf.earlyExitEdgeIDs.count, 1, "The break leaves the `if` for the loop's exit")

        let guardRegion = try region(.guard, headed: "guard limit > 0", in: built)
        XCTAssertEqual(guardRegion.continuationID.flatMap(built.label), "for items")
        XCTAssertEqual(guardRegion.earlyExitEdgeIDs.count, 1, "The return in `else`")
        let repeatLoop = try region(.loop, headed: "repeat", in: built)
        XCTAssertTrue(repeatLoop.nodeIDs.contains { built.label($0) == "while total < 3" })
        XCTAssertTrue(repeatLoop.nodeIDs.contains { built.label($0) == "total += 1" })
    }

    func testGenericBuilderRecordsRegionsForEveryLanguage() throws {
        let fixtures: [(String, SourceLanguage, String, [FlowRegionKind])] = [
            ("run.ts", .typescript, """
            function run(items: number[]): number {
              let total = 0;
              for (const item of items) { if (item > 3) { break; } total += item; }
              do { total -= 1; } while (total > 9);
              switch (total) { case 1: return 1; default: total += 1; }
              try { check(total); } catch (error) { return -1; } finally { log(total); }
              return total;
            }
            """, [.if, .loop, .loop, .switch, .try]),
            ("run.py", .python, """
            def run(items):
                total = 0
                for item in items:
                    if item > 3:
                        break
                    elif item < 0:
                        continue
                    total += item
                while total > 9:
                    total -= 1
                match total:
                    case 1:
                        return 1
                try:
                    check(total)
                except ValueError:
                    return -1
                return total
            """, [.if, .loop, .loop, .switch, .try]),
            ("run.go", .go, """
            func run(items []int) int {
                total := 0
                for _, item := range items {
                    if item > 3 {
                        break
                    }
                    total += item
                }
                switch total {
                case 1:
                    return 1
                }
                return total
            }
            """, [.if, .loop, .switch])
        ]
        for (path, language, text, kinds) in fixtures {
            let built = try build(path, language, text)
            let regions = try verifiedRegions(built)
            XCTAssertEqual(regions.map(\.kind).sorted(by: { $0.rawValue < $1.rawValue }), kinds, path)
            let inner = try XCTUnwrap(regions.first { $0.kind == .if }, path)
            XCTAssertEqual(regions.first { $0.id == inner.parentID }?.kind, .loop, path)
            XCTAssertEqual(regions.filter { $0.parentID == nil }.count, kinds.count - 1, path)
        }
    }

    func testGraphsWithoutCompoundStatementsRecordNoRegions() throws {
        let built = try build("run.swift", .swift, "func run() { work() }")
        XCTAssertEqual(built.graph.regions, [])
        let again = try build("run.swift", .swift, "func run() { work() }")
        XCTAssertEqual(built.graph, again.graph)
    }

    func testRegionsAreTheSameOnEveryBuild() throws {
        let source = """
        func run(items: [Int]) -> Int {
            var total = 0
            for item in items { if item > 1 { total += item } }
            return total
        }
        """
        let first = try build("run.swift", .swift, source)
        let second = try build("run.swift", .swift, source)
        XCTAssertEqual(first.graph.regions, second.graph.regions)
        XCTAssertEqual(first.graph.regions?.count, 2)
    }

    func testEveryDoAndTryStatementRecordsARegionOwnedByTheStatement() throws {
        let fixtures: [(String, SourceLanguage, String, Set<String>)] = [
            ("run.swift", .swift, """
            func run(seed: Int) throws -> Int {
                do { try check(seed) } catch let error as RunError { log(error) } catch { return 0 }
                do { log(seed) }
                do {} catch { log(error) }
                return seed
            }
            """, ["do_statement"]),
            ("run.ts", .typescript, """
            function run(seed: number): number {
              try { check(seed); } catch (error) { log(error); }
              try { check(seed); } finally { log(seed); }
              try { check(seed); } catch { return 0; } finally { log(seed); }
              return seed;
            }
            """, ["try_statement"]),
            ("run.py", .python, """
            def run(seed):
                try:
                    check(seed)
                except ValueError as error:
                    log(error)
                try:
                    check(seed)
                finally:
                    log(seed)
                try:
                    check(seed)
                except* ValueError:
                    return 0
                return seed
            """, ["try_statement"])
        ]
        for (path, language, text, ownerKinds) in fixtures {
            let built = try build(path, language, text)
            let regions = try verifiedRegions(built).filter { $0.kind == .try || $0.kind == .do }
            XCTAssertEqual(regions.count, 3, path)
            for region in regions {
                let owner = try XCTUnwrap(built.syntaxByID[region.ownerSyntaxID], path)
                XCTAssertTrue(ownerKinds.contains(owner.kind), "\(path): \(owner.kind)")
                let entry = try XCTUnwrap(built.graph.nodes.first { $0.id == region.entryID }, path)
                XCTAssertEqual(entry.synthesis?.ownerSyntaxID, owner.id, "\(path): the statement's own node enters it")
                let structural = built.graph.nodes.filter { $0.synthesis?.ownerSyntaxID == owner.id }
                XCTAssertTrue(structural.allSatisfy { region.nodeIDs.contains($0.id) }, path)
            }
        }
    }

    func testDoAndTryJoinsStayRetainedWhenTheirBodiesDoNotChange() throws {
        let fixtures: [(String, SourceLanguage, String, [(String, String)])] = [
            ("run.swift", .swift, """
            func run(seed: Int) throws -> Int {
                let base = seed
                do {
                    try check(base)
                    log(base)
                } catch let error as RunError {
                    log(error)
                } catch {
                    return 0
                }
                return base
            }
            """, [
                ("let base = seed", "let base = compute(seed, scale: 2)"),
                ("return base", "return base + 1"),
                ("log(error)", "report(error, base)")
            ]),
            ("run.ts", .typescript, """
            function run(seed: number): number {
              const base = seed;
              try {
                check(base);
              } catch (error) {
                log(error);
              } finally {
                done(base);
              }
              return base;
            }
            """, [
                ("const base = seed;", "const base = compute(seed, 2);"),
                ("return base;", "return base + 1;"),
                ("log(error);", "report(error, base);")
            ]),
            ("run.py", .python, """
            def run(seed):
                base = seed
                try:
                    check(base)
                except ValueError as error:
                    log(error)
                finally:
                    done(base)
                return base
            """, [
                ("base = seed", "base = compute(seed, 2)"),
                ("return base", "return base + 1"),
                ("log(error)", "report(error, base)")
            ])
        ]
        for (path, language, old, edits) in fixtures {
            for (before, after) in edits {
                let new = old.replacingOccurrences(of: before, with: after)
                let delta = try delta(path, language, old: old, new: new)
                let structural = delta.nodes.filter { ($0.old ?? $0.new)?.synthesis != nil }
                XCTAssertFalse(structural.isEmpty, path)
                for node in structural {
                    let label = (node.old ?? node.new)?.label ?? "?"
                    XCTAssertEqual(node.state, .retained, "\(path) after `\(after)`: \(label)")
                }
            }
        }
    }

    // MARK: Helpers

    private func delta(_ path: String, _ language: SourceLanguage, old: String, new: String) throws
        -> FunctionFlowDelta
    {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [
            FileComparison(
                old: SourceSnapshot(path: path, revision: base, language: language, text: old),
                new: SourceSnapshot(path: path, revision: target, language: language, text: new)
            )
        ]))
        return try XCTUnwrap(report.functionDeltas.first)
    }

    private struct Built {
        let graph: ControlFlowGraph
        let text: String
        let syntaxByID: [StableID: SyntaxNode]

        func label(_ id: StableID) -> String? {
            graph.nodes.first { $0.id == id }?.label
        }
    }

    private func build(_ path: String, _ language: SourceLanguage, _ text: String) throws -> Built {
        let analysis = try SourceAnalyzer().analyze(SourceSnapshot(
            path: path,
            revision: RevisionIdentity("r"),
            language: language,
            text: text
        ))
        let entity = try XCTUnwrap(analysis.entities.first { analysis.graphs[$0.id] != nil })
        let syntax = [entity.body] + entity.body.descendants
        return try Built(
            graph: XCTUnwrap(analysis.graphs[entity.id]),
            text: text,
            syntaxByID: Dictionary(syntax.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        )
    }

    /// The graph's regions, after checking each against the shape the graph gives its nodes.
    private func verifiedRegions(_ built: Built, file: StaticString = #filePath, line: UInt = #line) throws
        -> [FlowRegion]
    {
        let regions = try XCTUnwrap(built.graph.regions, file: file, line: line)
        let index = FlowGraphIndex(built.graph)
        let byID = Dictionary(uniqueKeysWithValues: regions.map { ($0.id, $0) })
        for region in regions {
            let name = "\(region.kind) \(built.label(region.entryID) ?? "?")"
            let shape = FlowRegionAnalysis.shape(of: Set(region.nodeIDs), entry: region.entryID, in: index)
            XCTAssertTrue(shape.isSingleEntry, name, file: file, line: line)
            XCTAssertEqual(shape.continuationID, region.continuationID, name, file: file, line: line)
            XCTAssertEqual(shape.earlyExitEdgeIDs, region.earlyExitEdgeIDs, name, file: file, line: line)
            XCTAssertTrue(region.nodeIDs.contains(region.entryID), name, file: file, line: line)
            XCTAssertNotNil(built.syntaxByID[region.ownerSyntaxID], name, file: file, line: line)
            if let parentID = region.parentID {
                let parent = try XCTUnwrap(byID[parentID], name, file: file, line: line)
                XCTAssertTrue(Set(region.nodeIDs).isSubset(of: parent.nodeIDs), name, file: file, line: line)
            }
        }
        return regions
    }

    private func region(_ kind: FlowRegionKind, headed label: String, in built: Built) throws -> FlowRegion {
        try XCTUnwrap(built.graph.regions?.first { region in
            region.kind == kind && built.label(region.entryID).map { $0.hasPrefix(label) } == true
        }, "\(kind) \(label)")
    }

    private func ownerText(of kind: FlowRegionKind, in built: Built) throws -> String? {
        let region = try XCTUnwrap(built.graph.regions?.first { $0.kind == kind })
        return built.syntaxByID[region.ownerSyntaxID]?.text
    }
}
