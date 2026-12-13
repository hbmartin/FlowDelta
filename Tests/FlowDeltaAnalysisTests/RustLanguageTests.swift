import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaFlow
@testable import FlowDeltaParse
import XCTest

/// Rust entities, control flow and def-use, read from tree-sitter-rust 0.24.
final class RustLanguageTests: XCTestCase {
    func testEntitiesQualifyImplsTraitImplsAndInlineModules() throws {
        let entities = try rustEntities("""
        pub struct Cart { items: Vec<u32> }
        impl Cart {
            pub fn new() -> Self { Cart { items: Vec::new() } }
            fn total(&self) -> u32 { 0 }
        }
        impl fmt::Display for Cart {
            fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result { Ok(()) }
        }
        impl<T: Clone> Wrapper<T> { fn get(&self) -> T { self.0.clone() } }
        trait Shape { fn area(&self) -> f64; fn name(&self) -> String { String::new() } }
        enum Kind { A, B(u8) }
        const LIMIT: u32 = 3;
        static NAME: &str = "x";
        mod inner { pub fn helper() {} mod deeper { fn leaf() {} } }
        fn free(#[allow(unused)] x: u8, (a, b): (u8, u8), mut c: u8) {}
        """)

        XCTAssertEqual(entities, [
            "type Cart []",
            "method Cart.new() [Cart]",
            "method Cart.total(&self) [Cart] self",
            "method <Cart as fmt::Display>.fmt(&self, f: &mut fmt::Formatter) [Cart] self,f",
            "method Wrapper.get(&self) [Wrapper] self",
            "type Shape []",
            "method Shape.area(&self) [Shape] self",
            "method Shape.name(&self) [Shape] self",
            "type Kind []",
            "topLevelBinding LIMIT []",
            "topLevelBinding NAME []",
            "function inner.helper() []",
            "function inner.deeper.leaf() []",
            "function free(#[allow(unused)] x: u8, (a, b): (u8, u8), mut c: u8) [] x,a,b,c"
        ])
    }

    func testATraitImplMethodWithoutAContainerPathDerivesItsType() throws {
        let snapshot = SourceSnapshot(
            path: "src/lib.rs",
            revision: RevisionIdentity("r"),
            language: .rust,
            text: "impl fmt::Display for Cart { fn fmt(&self) {} }\n"
        )
        let method = try XCTUnwrap(SourceEntityExtractor().entities(in: SourceSyntaxParser().parse(snapshot)).first)
        let legacy = SourceEntity(
            id: method.id,
            kind: method.kind,
            name: method.name,
            qualifiedName: method.qualifiedName,
            path: method.path,
            range: method.range,
            body: method.body
        )
        XCTAssertEqual(method.qualifiedName, "<Cart as fmt::Display>.fmt(&self)")
        XCTAssertEqual(legacy.resolvedContainerPath, ["Cart"])
    }

    func testIfElseMatchAndLetElseBranch() throws {
        let flow = try rustFlow("""
        fn f(n: u8, input: Option<u8>) -> u8 {
            if n == 0 { return 1; } else if n > 9 { log(); } else { other(); }
            let label = match n {
                0 => 1,
                _ => 2,
            };
            match input {
                Some(v) if v > 3 => return v,
                Some(_) => { log(); }
                None => {}
            }
            let Some(x) = input else { return 0; };
            x + label
        }
        """)

        XCTAssertEqual(
            flow.successors(of: "if n == 0"),
            ["conditionFalse(false) if n > 9", "conditionTrue(true) return 1"]
        )
        XCTAssertEqual(
            flow.successors(of: "if n > 9"),
            ["conditionFalse(false) other();", "conditionTrue(true) log();"]
        )
        // A match in value position stays one node. A statement match starts at the first arm and advances on
        // pattern or guard failure.
        XCTAssertTrue(flow.labels.contains { $0.hasPrefix("let label = match n {") })
        XCTAssertEqual(
            flow.successors(of: "match input"),
            ["switchCase(match) Some(v)"]
        )
        XCTAssertEqual(
            flow.successors(of: "Some(v)"),
            ["conditionFalse(no match) Some(_)", "conditionTrue(matched) v > 3"]
        )
        XCTAssertEqual(flow.successors(of: "v > 3"), ["conditionFalse(false) Some(_)", "conditionTrue(true) return v"])
        XCTAssertEqual(flow.successors(of: "let Some(x) = input"), [
            "conditionFalse(false) return 0", "conditionTrue(true) x + label"
        ])
    }

    func testLoopsHonorLabelsAndOnlyBreakLeavesALoop() throws {
        let flow = try rustFlow("""
        fn f(grid: &[Vec<u8>]) -> u8 {
            let mut sum = 0;
            'outer: for row in grid {
                for &cell in row {
                    if cell == 0 { continue 'outer; }
                    if cell > 9 { break 'outer; }
                    sum += cell;
                }
            }
            done(sum);
            loop {
                sum += 1;
                if sum > 3 { break; }
            }
            while let Some(x) = next(sum) { sum += x; }
            sum
        }
        """)

        XCTAssertEqual(flow.successors(of: "continue 'outer"), ["continueFlow loop for row in grid"])
        XCTAssertEqual(flow.successors(of: "break 'outer"), ["breakFlow after loop"])
        let outerExit = try XCTUnwrap(flow.edge(from: "break 'outer")?.target)
        XCTAssertEqual(flow.successors(of: outerExit), ["fallthrough done(sum);"])
        XCTAssertEqual(flow.successors(of: "loop"), ["conditionTrue(body) sum += 1;"])
        XCTAssertEqual(flow.successors(of: "loop while let Some(x) = next(sum)"), [
            "conditionFalse(done) after loop", "conditionTrue(body) sum += x;"
        ])
    }

    func testQuestionMarkPanicsAndDivergingMacrosReachTheErrorExit() throws {
        let flow = try rustFlow("""
        fn f(path: &str) -> Result<u8, Error> {
            let text = read(path)?;
            if text.is_empty() { panic!("empty {path}"); }
            let parse = |s: &str| s.parse::<u8>().ok()?;
            unreachable!();
        }
        """)

        XCTAssertEqual(flow.successors(of: "let text = read(path)?;"), [
            "fallthrough if text.is_empty()", "throwFlow(?) Error Exit"
        ])
        XCTAssertEqual(flow.successors(of: "panic!(\"empty {path}\")"), ["throwFlow Error Exit"])
        // A `?` inside a closure leaves the closure, not the function.
        XCTAssertEqual(
            flow.successors(of: "let parse = |s: &str| s.parse::<u8>().ok()?;"),
            ["fallthrough unreachable!()"]
        )
        XCTAssertEqual(flow.successors(of: "unreachable!()"), ["throwFlow Error Exit"])
    }

    func testLabeledWhileLetChainRetriesFromItsFirstCondition() throws {
        let flow = try rustFlow("""
        fn f(value: u8) -> Result<(), Error> {
            'scan: while let Some(value) = next()? && keep(value) {
                if skip(value) { continue 'scan; }
                if stop(value) { break 'scan; }
                output(value);
            }
            finished(value);
            Ok(())
        }
        """)

        let first = "let Some(value) = next()?"
        XCTAssertEqual(flow.successors(of: first), [
            "conditionFalse(false) after loop", "conditionTrue(true) keep(value)", "throwFlow(?) Error Exit"
        ])
        XCTAssertEqual(flow.successors(of: "continue 'scan"), ["continueFlow \(first)"])
        XCTAssertEqual(flow.successors(of: "break 'scan"), ["breakFlow after loop"])
        XCTAssertEqual(flow.successors(of: "output(value);"), ["loopBack(next) \(first)"])
        XCTAssertTrue(flow.data.contains("value: \(first) -> keep(value)"))
        XCTAssertTrue(flow.data.contains("value: Entry -> finished(value);"))
    }

    func testFileMacroFactsDistinguishLocalImportedAndStandardPanic() throws {
        let snapshot = SourceSnapshot(
            path: "src/lib.rs",
            revision: RevisionIdentity("r"),
            language: .rust,
            text: """
            mod helpers {
                macro_rules! continue_work { () => { () } }
                pub(crate) use continue_work;
            }
            mod imported {
                use crate::helpers::continue_work as panic;
                fn f() { panic!(); after(); }
            }
            mod defined {
                macro_rules! panic { () => { () } }
                fn f() { panic!(); after(); }
            }
            mod standard {
                use core::panic;
                fn f() { panic!("stop"); }
            }
            """
        )
        let analysis = try SourceAnalyzer().analyze(snapshot)
        let functions = analysis.entities.filter { $0.name == "f" }
        XCTAssertEqual(functions.count, 3)
        for function in functions {
            let graph = try XCTUnwrap(analysis.graphs[function.id])
            let flow = RustFlow(graph: graph, dataEdges: [])
            if function.qualifiedName == "standard.f()" {
                XCTAssertEqual(flow.successors(of: "panic!(\"stop\")"), ["throwFlow Error Exit"])
            } else {
                XCTAssertEqual(flow.successors(of: "panic!();"), ["fallthrough after();"])
            }
        }
    }

    func testRustFailurePathsKeepOuterBindingsAndGuardErrors() throws {
        let flow = try rustFlow("""
        fn f(x: i32, v: Option<i32>, guard: Result<bool, Error>) -> Result<i32, Error> {
            if let Some(x) = v && positive(x) { success(x); } else /* reason */ { failure(x); }
            match v {
                Some(x) if guard? => return Ok(x),
                _ => fallback(x),
            }
            let Some(x) = v else { return Ok(x); };
            Ok(x)
        }
        """)
        XCTAssertTrue(flow.data.contains("x: Entry -> failure(x);"))
        XCTAssertTrue(flow.data.contains("x: Entry -> return Ok(x)"))
        XCTAssertTrue(flow.data.contains("x: let Some(x) = v -> positive(x)"))
        XCTAssertTrue(flow.successors(of: "guard?").contains("throwFlow(?) Error Exit"))
        XCTAssertTrue(flow.successors(of: "guard?").contains("conditionFalse(false) _"))
    }

    func testRustLabeledBlocksAndMacroBindings() throws {
        let flow = try rustFlow("""
        fn f() {
            macro_rules! panic { () => { () } }
            'out: {
                panic!();
                break 'out;
                skipped();
            }
            std::panic!("stop");
        }
        """)
        XCTAssertEqual(flow.successors(of: "break 'out"), ["breakFlow after block"])
        XCTAssertTrue(flow.successors(of: "panic!();").contains("fallthrough break 'out"))
        XCTAssertEqual(flow.successors(of: "std::panic!(\"stop\")"), ["throwFlow Error Exit"])
        XCTAssertFalse(flow.labels.contains("skipped();"))
    }

    func testPatternsBindOnlyTheirNamesAndShadowingReadsTheOuterBinding() throws {
        let flow = try rustFlow("""
        fn f(input: Option<u8>, pair: (u8, u8), point: Point) -> u8 {
            let x = 1;
            let x = x + 1;
            let (a, b) = pair;
            let Point { x: px, y } = point;
            let none: Option<u8> = None;
            match input {
                Some(n) if n > b => n,
                Some(_) | None => x + px + y + a,
            }
        }
        """)

        // `Point`, `Some` and `None` name a type and variants, not variables; a guard reads its arm's own binding.
        XCTAssertEqual(flow.data, [
            "a: let (a, b) = pair; -> x + px + y + a",
            "b: let (a, b) = pair; -> n > b",
            "input: Entry -> match input",
            "n: Some(n) -> n",
            "n: Some(n) -> n > b",
            "pair: Entry -> let (a, b) = pair;",
            "point: Entry -> let Point { x: px, y } = point;",
            "px: let Point { x: px, y } = point; -> x + px + y + a",
            "x: let x = 1; -> let x = x + 1;",
            "x: let x = x + 1; -> x + px + y + a",
            "y: let Point { x: px, y } = point; -> x + px + y + a"
        ])
    }

    func testForInValuePositionKeepsTheIterationBindingLocal() throws {
        let flow = try rustFlow("""
        fn f(value: u8, values: Vec<u8>, scale: u8) {
            let done = for value in values { output(value * scale); };
            after(value);
        }
        """)
        let assignment = "let done = for value in values { output(value * scale); };"
        XCTAssertEqual(flow.successors(of: assignment), ["fallthrough after(value);"])
        XCTAssertEqual(flow.data, [
            "scale: Entry -> \(assignment)", "value: Entry -> after(value);", "values: Entry -> \(assignment)"
        ])
    }

    /// A match or `for` used as a value may run an arm's or the body's writes, so they reach later uses alongside
    /// the definitions before it, unless every arm writes; a `let` inside an arm declares a new local instead.
    func testWritesInAMatchOrForUsedAsAValueMayReachLaterUses() throws {
        let flow = try rustFlow("""
        fn f(n: u8, values: Vec<u8>, mut count: u8, mut total: u8, mut seen: u8) {
            let label = match n {
                0 => { count += 1; "zero" }
                k => { let count = k; "other" }
            };
            let done = for value in values { total += value; };
            let flag = match n { 0 => { seen = 1; true } _ => { seen = 2; false } };
            report(label, count, total, seen);
        }
        """)
        let match = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let label = match n") })
        let loop = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let done = for value") })
        let everyArm = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let flag = match n") })
        let report = "report(label, count, total, seen);"
        XCTAssertEqual(flow.data.filter { $0.hasSuffix("-> \(report)") }, [
            "count: Entry -> \(report)",
            "count: \(match) -> \(report)",
            "label: \(match) -> \(report)",
            "seen: \(everyArm) -> \(report)",
            "total: Entry -> \(report)",
            "total: \(loop) -> \(report)"
        ])
    }

    func testMacroTokensFormatArgumentsAndClosuresRead() throws {
        let flow = try rustFlow("""
        fn f(width: usize, name: &str, items: Vec<u8>) {
            let total = items.len();
            println!("{name}: {total:>width$} {}", self::count(items.first()));
            let add = |d: u8| d + total as u8;
            assert_eq!(add(1), width as u8, "{{name}}");
        }
        """)

        XCTAssertEqual(flow.data, [
            "add: let add = |d: u8| d + total as u8; -> assert_eq!(add(1), width as u8, \"{{name}}\");",
            "items: Entry -> let total = items.len();",
            "items: Entry -> println!(\"{name}: {total:>width$} {}\", self::count(items.first()));",
            "name: Entry -> println!(\"{name}: {total:>width$} {}\", self::count(items.first()));",
            "total: let total = items.len(); -> let add = |d: u8| d + total as u8;",
            "total: let total = items.len(); -> println!(\"{name}: {total:>width$} {}\", self::count(items.first()));",
            "width: Entry -> assert_eq!(add(1), width as u8, \"{{name}}\");",
            "width: Entry -> println!(\"{name}: {total:>width$} {}\", self::count(items.first()));"
        ])
    }

    func testNestedFormatMacroReadsTheExplicitValueAndImplicitWidth() throws {
        let flow = try rustFlow("""
        fn f(value: u8, shown: u8, width: usize) {
            log!(format!(r"{value:0width$}", value = shown));
        }
        """)
        let label = #"log!(format!(r"{value:0width$}", value = shown));"#
        XCTAssertEqual(flow.data, ["shown: Entry -> \(label)", "width: Entry -> \(label)"])
    }

    func testFormatArgumentNamesReadImplicitCaptures() {
        XCTAssertEqual(
            LanguageBindingRules.formatArgumentNames(in: "{a} {b:?} {:>w$} {{c}} {0} {:.*} {d:e$.f$} {}"),
            ["a", "b", "w", "d", "e", "f"]
        )
    }

    // MARK: - Support

    private func rustEntities(_ source: String) throws -> [String] {
        let snapshot = SourceSnapshot(
            path: "src/lib.rs",
            revision: RevisionIdentity("r"),
            language: .rust,
            text: source
        )
        return try SourceEntityExtractor().entities(in: SourceSyntaxParser().parse(snapshot)).map { entity in
            let container = (entity.containerPath ?? []).joined(separator: ".")
            let parameters = (entity.parameterNames ?? []).joined(separator: ",")
            return "\(entity.kind) \(entity.qualifiedName) [\(container)]\(parameters.isEmpty ? "" : " \(parameters)")"
        }
    }

    func testMatchGuardEffectsReachFallbackWithoutABypass() throws {
        let flow = try rustFlow("""
        fn f(mut out: u8) {
            match () {
                _ if { out = 3; out == 0 } => (),
                _ => { black_box(out); }
            }
        }
        """)
        let reaching = flow.data.filter { $0.hasPrefix("out:") && $0.hasSuffix("black_box(out);") }
        XCTAssertEqual(reaching.count, 1, "\(flow.data)")
        XCTAssertTrue(reaching.first?.contains("out = 3") == true)
    }

    func testConditionalMatchWritesKeepTheEarlierDefinition() throws {
        let flow = try rustFlow("""
        fn f(mut out: u8, flag: bool) {
            let value = match flag {
                true => { if flag { out = 3; } 1 },
                false => { if flag { out = 4; } 0 },
            };
            black_box((out, value));
        }
        """)
        let reaching = flow.data.filter { $0.hasPrefix("out:") && $0.hasSuffix("black_box((out, value));") }
        XCTAssertEqual(reaching.count, 2, "\(flow.data)")
        XCTAssertTrue(reaching.contains("out: Entry -> black_box((out, value));"))
        XCTAssertTrue(reaching.contains { $0.contains("let value = match flag") })
    }

    func testOnlyContinuingMatchPathsCountForDefiniteWrites() throws {
        let flow = try rustFlow("""
        fn f(mut out: u8, flag: bool) {
            let value = match flag {
                _ => { if flag { return; } else { out = 3; } 1 },
            };
            black_box((out, value));
        }
        """)
        let reaching = flow.data.filter { $0.hasPrefix("out:") && $0.hasSuffix("black_box((out, value));") }
        XCTAssertEqual(reaching.count, 1, "\(flow.data)")
        XCTAssertTrue(reaching.first?.contains("let value = match flag") == true)
    }

    func testMatchValueRespectsShortCircuitWritesAndLetChainBindings() throws {
        let flow = try rustFlow("""
        fn f(mut out: u8, flag: bool, input: Option<u8>) {
            let value = match input {
                _ if flag && { out = 3; false } => 1,
                _ => {
                    if let Some(inner) = input && (inner > 2 || flag) { out += inner; }
                    0
                }
            };
            black_box((out, value));
        }
        """)
        let reaching = flow.data.filter { $0.hasPrefix("out:") && $0.hasSuffix("black_box((out, value));") }
        XCTAssertEqual(reaching.count, 2, "\(flow.data)")
        XCTAssertTrue(reaching.contains("out: Entry -> black_box((out, value));"))
        XCTAssertFalse(flow.data.contains { $0.hasPrefix("inner: Entry") })
    }

    func testWhileInMatchKeepsReadsAfterAZeroIterationPath() throws {
        let flow = try rustFlow("""
        fn f(flag: bool, input: u8, mut changed: u8) {
            let value = match () {
                _ => {
                    while flag { return; }
                    black_box(input);
                    while flag { changed = 1; }
                    changed
                }
            };
            black_box((value, changed));
        }
        """)
        let match = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let value = match") })
        XCTAssertTrue(flow.data.contains("input: Entry -> \(match)"))
        let later = "black_box((value, changed));"
        XCTAssertEqual(flow.data.filter { $0.hasPrefix("changed:") && $0.hasSuffix(later) }, [
            "changed: Entry -> \(later)", "changed: \(match) -> \(later)"
        ])
    }

    func testLetChainFailureKeepsOuterWritesAndDropsShadowedPatternBindings() throws {
        let flow = try rustFlow("""
        fn f(input: Option<u8>, flag: bool, untouched: u8, mut written: u8) {
            let value = match () {
                _ => {
                    if { written = 3; flag } && let Some(written) = input && flag {
                        black_box(written);
                    }
                    if let Some(untouched) = input && flag {
                        black_box(untouched);
                    }
                    while let Some(untouched) = input && flag {
                        black_box(untouched);
                        return;
                    }
                    0
                }
            };
            black_box((untouched, written, value));
        }
        """)
        let match = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let value = match") })
        let later = "black_box((untouched, written, value));"
        XCTAssertEqual(flow.data.filter { $0.hasSuffix(later) }, [
            "untouched: Entry -> \(later)", "value: \(match) -> \(later)", "written: \(match) -> \(later)"
        ])
    }

    private func rustFlow(_ source: String, function: String = "f") throws -> RustFlow {
        let snapshot = SourceSnapshot(
            path: "src/lib.rs",
            revision: RevisionIdentity("r"),
            language: .rust,
            text: source
        )
        let tree = try SourceSyntaxParser().parse(snapshot)
        let entity = try XCTUnwrap(SourceEntityExtractor().entities(in: tree).first { $0.name == function })
        let graph = try SourceControlFlowBuilder().build(for: entity, language: .rust)
        let data = try XCTUnwrap(DefUseBuilder().build(for: entity, graph: graph, language: .rust))
        return RustFlow(graph: graph, dataEdges: data.edges.map { ($0.symbol, $0.definition, $0.use) })
    }
}

/// A Rust function's control flow, its nodes named by their one-line labels, and its def-use edges.
private struct RustFlow {
    let graph: ControlFlowGraph
    let names: [StableID: String]
    let data: [String]

    init(graph: ControlFlowGraph, dataEdges: [(String, StableID, StableID)]) {
        self.graph = graph
        let names = Dictionary(
            graph.nodes.map { ($0.id, $0.label.replacingOccurrences(of: "\n", with: " ")) },
            uniquingKeysWith: { first, _ in first }
        )
        self.names = names
        data = dataEdges.map { "\($0.0): \(names[$0.1] ?? "?") -> \(names[$0.2] ?? "?")" }.sorted()
    }

    var labels: Set<String> {
        Set(names.values)
    }

    func edge(from label: String) -> FlowEdge? {
        graph.edges.first { names[$0.source] == label }
    }

    func successors(of label: String) -> [String] {
        let sources = Set(graph.nodes.filter { names[$0.id] == label }.map(\.id))
        return successors(ofIDs: sources)
    }

    func successors(of id: StableID) -> [String] {
        successors(ofIDs: [id])
    }

    private func successors(ofIDs sources: Set<StableID>) -> [String] {
        graph.edges.filter { sources.contains($0.source) }.map { edge in
            "\(edge.kind.rawValue)\(edge.label.map { "(\($0))" } ?? "") \(names[edge.target] ?? "?")"
        }.sorted()
    }
}
