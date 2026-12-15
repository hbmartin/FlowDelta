import FlowDeltaCore
import FlowDeltaExport
import XCTest

/// An explanation renders as a tree of the function and the node: box-drawn in text, nested lists in Markdown.
final class ExplanationRendererTests: XCTestCase {
    private func id(_ name: String) -> StableID {
        StableID(rawValue: "d.\(name)")
    }

    private func reference(_ name: String, _ label: String, _ state: DeltaState, new: Int?, old: Int?)
        -> FlowExplainNodeReference
    {
        FlowExplainNodeReference(id: id(name), label: label, state: state, newLine: new, oldLine: old)
    }

    private func trigger(_ node: FlowExplainNodeReference, affects count: Int, by bases: [AffectedBasis])
        -> FlowExplainTrigger
    {
        FlowExplainTrigger(
            nodeID: node.id,
            label: node.label,
            state: node.state,
            newLine: node.newLine,
            oldLine: node.oldLine,
            affectedCount: count,
            bases: bases
        )
    }

    private func cause(
        _ node: FlowExplainNodeReference,
        _ link: FlowExplainLink,
        end: FlowExplainChainEnd? = nil,
        causes: [FlowExplainCause] = []
    ) -> FlowExplainCause {
        FlowExplainCause(
            nodeID: node.id,
            label: node.label,
            state: node.state,
            newLine: node.newLine,
            oldLine: node.oldLine,
            links: [link],
            end: end,
            causes: causes
        )
    }

    private func link(_ basis: AffectedBasis, _ mechanism: CausalityMechanism, _ symbol: String? = nil)
        -> FlowExplainLink
    {
        FlowExplainLink(basis: basis, mechanism: mechanism, symbol: symbol, explanation: "")
    }

    private var guardNode: FlowExplainNodeReference {
        reference("g", "guard !items.isEmpty", .added, new: 1, old: nil)
    }

    private var conditionNode: FlowExplainNodeReference {
        reference("i", "if item.isTaxable", .modified, new: 4, old: 3)
    }

    private var function: FlowFunctionExplanation {
        FlowFunctionExplanation(
            id: StableID(rawValue: "function"),
            name: "Cart.shippingTotal(items:)",
            path: "Sources/Cart.swift",
            change: FlowExplainEntityChange(
                kind: .modified,
                entityKind: .method,
                confidence: MatchConfidence(tier: .exactName, score: 1),
                oldName: "Cart.shippingTotal(items:)",
                newName: "Cart.shippingTotal(items:)",
                oldPath: "Sources/Cart.swift",
                newPath: "Sources/Cart.swift",
                oldLine: 0,
                newLine: 0
            ),
            classifications: [.conditionChanged],
            counts: FlowExplainStateCounts(added: 2, removed: 1, modified: 1, affected: 3, retained: 4),
            triggers: [
                trigger(guardNode, affects: 1, by: [.control]),
                trigger(conditionNode, affects: 2, by: [.control, .data])
            ],
            triggerCount: 4,
            concern: FlowExplainConcern(id: StableID(rawValue: "concern"), kind: .behavioral, title: "Shipping total")
        )
    }

    private var causes: [FlowExplainCause] {
        let condition = cause(conditionNode, link(.control, .controlDependence), end: .changed)
        let statementNode = reference("x", "total += item.tax", .affected, new: 5, old: 4)
        let statement = cause(statementNode, link(.data, .dependencyChanged, "total"), causes: [condition])
        let feeNode = reference("fee", "let fee = total + 10", .affected, new: 8, old: 7)
        return [
            cause(guardNode, link(.control, .controlContext), end: .changed),
            cause(feeNode, link(.data, .definitionChanged, "fee"), causes: [statement])
        ]
    }

    private var node: FlowNodeExplanation {
        FlowNodeExplanation(
            id: id("ret"),
            kind: .basicBlock,
            label: "return fee",
            oldNodeID: StableID(rawValue: "old.ret"),
            newNodeID: StableID(rawValue: "new.ret"),
            oldLine: 9,
            newLine: 9,
            state: .affected,
            reportedState: .affected,
            confidence: MatchConfidence(tier: .gumTree, score: 0.95),
            visibility: [
                FlowExplainVisibility(policy: .showAll, state: .affected, hidden: false),
                FlowExplainVisibility(policy: .hideFormatting, state: .affected, hidden: false),
                FlowExplainVisibility(policy: .hideCosmetic, state: .retained, hidden: false)
            ],
            causes: causes,
            forwardSlice: FlowExplainSlice(nodeCount: 2, changedNodes: []),
            backwardSlice: FlowExplainSlice(nodeCount: 9, changedNodes: [
                guardNode,
                conditionNode,
                reference("p", "print(fee)", .removed, new: nil, old: 8)
            ]),
            coverage: FlowExplainNodeCoverage(status: .uncovered, untestedLines: [9]),
            paths: FlowExplainPaths(changes: [
                FlowExplainPathChange(id: StableID(rawValue: "p1"), kind: .added, presence: .new),
                FlowExplainPathChange(id: StableID(rawValue: "p2"), kind: .modified, presence: .both),
                FlowExplainPathChange(id: StableID(rawValue: "p3"), kind: .modified, presence: .both)
            ], truncated: false),
            steps: [FlowExplainStep(
                id: "function#d.g",
                narration: "Adds `guard !items.isEmpty` and 1 more statement — affects 1 node by control.",
                role: .affected
            )]
        )
    }

    private func explanation(node: FlowNodeExplanation?, noise: FlowNoisePolicy = .showAll) -> FlowExplanation {
        FlowExplanation(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("head"),
            query: node.map { .node(id: $0.id) } ?? .function(name: "shippingTotal"),
            noise: noise,
            function: function,
            node: node
        )
    }

    func testTextDrawsTheFunctionAndNodeAsATree() {
        XCTAssertEqual(ExplanationRenderer().text(explanation(node: node)), """
        Explanation of `return fee` for base..head (show-all)
        ├─ Function: Cart.shippingTotal(items:) at Sources/Cart.swift:1
        │  ├─ Change: modified, matched by exactName 1.00
        │  ├─ Classifications: conditionChanged
        │  ├─ Nodes: 2 added, 1 removed, 1 modified, 3 affected, 4 retained
        │  ├─ Triggers: 2 of 4
        │  │  ├─ `guard !items.isEmpty` (added, line 2) affects 1 node by control
        │  │  └─ `if item.isTaxable` (modified, line 5) affects 2 nodes by control and data
        │  └─ Concern: Shipping total (behavioral)
        └─ Node: `return fee` (affected, line 10)
           ├─ Match: gumTree 0.95
           ├─ Noise: none; shown as retained by hide-cosmetic
           ├─ Causes
           │  ├─ control (controlContext) from `guard !items.isEmpty` (added, line 2)
           │  └─ data `fee` (definitionChanged) from `let fee = total + 10` (affected, line 9)
           │     └─ data `total` (dependencyChanged) from `total += item.tax` (affected, line 6)
           │        └─ control (controlDependence) from `if item.isTaxable` (modified, line 5)
           ├─ Affects: no nodes
           ├─ Forward slice: 2 nodes, no changes
           ├─ Backward slice: 9 nodes, 3 changes
           │  ├─ `guard !items.isEmpty` (added, line 2)
           │  ├─ `if item.isTaxable` (modified, line 5)
           │  └─ `print(fee)` (removed, base line 9)
           ├─ Coverage: uncovered; untested line 10
           ├─ Paths: 3 changed paths pass the node: 1 added, 2 modified
           └─ Walkthrough
              └─ Affected by: Adds `guard !items.isEmpty` and 1 more statement — affects 1 node by control.

        """)
    }

    func testMarkdownNestsTheSameTreeAsLists() {
        XCTAssertEqual(ExplanationRenderer().markdown(explanation(node: node)), """
        ## Explanation of `return fee`

        Revisions `base..head`, noise policy show-all.

        - **Function:** `Cart.shippingTotal(items:)` at `Sources/Cart.swift:1`
          - **Change:** modified, matched by exactName 1.00
          - **Classifications:** conditionChanged
          - **Nodes:** 2 added, 1 removed, 1 modified, 3 affected, 4 retained
          - **Triggers:** 2 of 4
            - `guard !items.isEmpty` (added, line 2) affects 1 node by control
            - `if item.isTaxable` (modified, line 5) affects 2 nodes by control and data
          - **Concern:** Shipping total (behavioral)
        - **Node:** `return fee` (affected, line 10)
          - **Match:** gumTree 0.95
          - **Noise:** none; shown as retained by hide-cosmetic
          - **Causes**
            - control (controlContext) from `guard !items.isEmpty` (added, line 2)
            - data `fee` (definitionChanged) from `let fee = total + 10` (affected, line 9)
              - data `total` (dependencyChanged) from `total += item.tax` (affected, line 6)
                - control (controlDependence) from `if item.isTaxable` (modified, line 5)
          - **Affects:** no nodes
          - **Forward slice:** 2 nodes, no changes
          - **Backward slice:** 9 nodes, 3 changes
            - `guard !items.isEmpty` (added, line 2)
            - `if item.isTaxable` (modified, line 5)
            - `print(fee)` (removed, base line 9)
          - **Coverage:** uncovered; untested line 10
          - **Paths:** 3 changed paths pass the node: 1 added, 2 modified
          - **Walkthrough**
            - **Affected by:** Adds `guard !items.isEmpty` and 1 more statement — affects 1 node by control.

        """)
    }

    func testFunctionExplanationRendersWithoutANode() {
        let renamed = FlowFunctionExplanation(
            id: StableID(rawValue: "function"),
            name: "Cart.total(items:)",
            path: "Sources/Cart.swift",
            change: FlowExplainEntityChange(
                kind: .renamed,
                entityKind: .method,
                confidence: MatchConfidence(tier: .structuralHash, score: 0.875),
                oldName: "Cart.sum(items:)",
                newName: "Cart.total(items:)",
                oldPath: "Sources/Sum.swift",
                newPath: "Sources/Cart.swift",
                oldLine: 4,
                newLine: 11
            ),
            counts: FlowExplainStateCounts(added: 0, removed: 0, modified: 0, affected: 0, retained: 3),
            hiddenNodeCount: 1
        )
        let explanation = FlowExplanation(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("head"),
            query: .function(name: "total"),
            noise: .hideCosmetic,
            function: renamed
        )

        XCTAssertEqual(ExplanationRenderer().text(explanation), """
        Explanation of Cart.total(items:) for base..head (hide-cosmetic)
        └─ Function: Cart.total(items:) at Sources/Cart.swift:12
           ├─ Change: renamed from Cart.sum(items:) in Sources/Sum.swift, matched by structuralHash 0.88
           ├─ Nodes: 3 retained
           ├─ Hidden as noise: 1 node
           └─ Triggers: none

        """)
        XCTAssertEqual(ExplanationRenderer().markdown(explanation), """
        ## Explanation of `Cart.total(items:)`

        Revisions `base..head`, noise policy hide-cosmetic.

        - **Function:** `Cart.total(items:)` at `Sources/Cart.swift:12`
          - **Change:** renamed from `Cart.sum(items:)` in `Sources/Sum.swift`, matched by structuralHash 0.88
          - **Nodes:** 3 retained
          - **Hidden as noise:** 1 node
          - **Triggers:** none

        """)
    }

    func testChainEndsNoiseAndHiddenStatesAreNamed() {
        let link = [FlowExplainLink(basis: .data, symbol: "v", explanation: "")]
        let hidden = FlowNodeExplanation(
            id: id("n"),
            kind: .basicBlock,
            label: "let v = 1",
            oldLabel: "let v=1",
            newLine: 2,
            state: .retained,
            reportedState: .modified,
            noise: .formatting,
            visibility: [
                FlowExplainVisibility(policy: .showAll, state: .modified, hidden: false),
                FlowExplainVisibility(policy: .hideFormatting, state: .retained, hidden: true),
                FlowExplainVisibility(policy: .hideCosmetic, state: .retained, hidden: true)
            ],
            causes: [
                FlowExplainCause(nodeID: id("a"), label: "a", state: .affected, links: link, end: .cycle),
                FlowExplainCause(
                    nodeID: id("b"),
                    label: "b",
                    state: .affected,
                    newLine: 0,
                    links: link,
                    end: .repeated
                ),
                FlowExplainCause(
                    nodeID: id("c"),
                    label: "c",
                    state: .affected,
                    oldLine: 0,
                    links: link,
                    end: .depthLimit
                ),
                FlowExplainCause(nodeID: id("u"), label: "u", state: .retained, links: link, end: .unchanged),
                FlowExplainCause(
                    nodeID: id("ghost"),
                    links: [FlowExplainLink(basis: .control, explanation: "")],
                    end: .missing
                )
            ],
            causesTruncated: true,
            affectedNodes: [reference("x", "use(v)", .affected, new: 3, old: 3)],
            forwardSlice: FlowExplainSlice(nodeCount: 1, changedNodes: []),
            backwardSlice: FlowExplainSlice(
                nodeCount: 2,
                changedNodes: [reference("e", "entry", .added, new: nil, old: nil)]
            ),
            coverage: FlowExplainNodeCoverage(status: .partiallyCovered, untestedLines: [2, 4]),
            paths: FlowExplainPaths(changes: [], truncated: true),
            steps: []
        )
        let text = ExplanationRenderer().text(explanation(node: hidden, noise: .hideFormatting))

        XCTAssertTrue(text.contains("""
        └─ Node: `let v = 1` (retained, reported modified, line 3)
           ├─ Was: `let v=1`
           ├─ Noise: formatting; hidden by hide-formatting and hide-cosmetic
           ├─ Causes: some chains stop at the depth limit
           │  ├─ data `v` from `a` (affected) — cycle
           │  ├─ data `v` from `b` (affected, line 1) — repeated
           │  ├─ data `v` from `c` (affected, base line 1) — depth limit
           │  ├─ data `v` from `u` (retained) — the dependency itself changed
           │  └─ control from node d.ghost — not in this function
           ├─ Affects: 1 node
           │  └─ `use(v)` (affected, line 4)
           ├─ Forward slice: 1 node, no changes
           ├─ Backward slice: 2 nodes, 1 change
           │  └─ `entry` (added)
           ├─ Coverage: partially covered; untested lines 3, 5
           ├─ Paths: no changed path passes the node; the path search was cut short, so some may be missing
           └─ Walkthrough: no step
        """), text)
    }

    func testUnknownCoverageSaysWhyInTextAndMarkdown() {
        let reason = "No coverage file matches Sources/Cart_Old.swift, so its changes have unknown coverage."
        let unknown = FlowNodeExplanation(
            id: id("ret"),
            kind: .basicBlock,
            label: "return fee",
            newLine: 9,
            state: .added,
            reportedState: .added,
            forwardSlice: FlowExplainSlice(nodeCount: 1, changedNodes: []),
            backwardSlice: FlowExplainSlice(nodeCount: 1, changedNodes: []),
            coverage: FlowExplainNodeCoverage(status: .unknown, reason: reason)
        )
        let text = ExplanationRenderer().text(explanation(node: unknown))
        XCTAssertTrue(text.contains("\n   ├─ Coverage: unknown. \(reason)\n"), text)
        let markdown = ExplanationRenderer().markdown(explanation(node: unknown))
        XCTAssertTrue(
            markdown.contains(
                "\n  - **Coverage:** unknown. No coverage file matches Sources/Cart\\_Old.swift, so its changes have "
                    + "unknown coverage.\n"
            ),
            markdown
        )
    }

    func testJSONIsTheExplanationWithSortedKeys() throws {
        let explanation = explanation(node: node)
        let json = try ExplanationRenderer().json(explanation)

        XCTAssertTrue(json.hasPrefix("{\n  \"base\" : {\n"), json)
        XCTAssertTrue(json.hasSuffix("}\n"))
        XCTAssertTrue(json.contains("\"path\" : \"Sources/Cart.swift\""), "Slashes are not escaped")
        XCTAssertTrue(json.contains("""
          "query" : {
            "node" : {
              "id" : "d.ret"
            }
          },
          "schemaVersion" : 1,
          "target" : {
        """), json)
        let decoded = try JSONDecoder().decode(FlowExplanation.self, from: Data(json.utf8))
        XCTAssertEqual(decoded, explanation)
        XCTAssertEqual(try ExplanationRenderer().json(decoded), json)
    }
}

/// Labels stay on one line within their width, nothing in them can restyle or reorder the terminal, and a line
/// read in the base says so.
final class ExplanationRendererLabelTests: XCTestCase {
    private func id(_ name: String) -> StableID {
        StableID(rawValue: "d.\(name)")
    }

    func testLabelsAreCutToOneLineAndEscaped() {
        let long = String(repeating: "veryLongName", count: 8)
        let tricky = FlowNodeExplanation(
            id: id("n"),
            kind: .basicBlock,
            label: "log(\"\u{1B}[31m\",\n    \(long))",
            state: .added,
            reportedState: .added,
            forwardSlice: FlowExplainSlice(nodeCount: 1, changedNodes: []),
            backwardSlice: FlowExplainSlice(nodeCount: 1, changedNodes: [])
        )
        let concern = FlowExplainConcern(id: StableID(rawValue: "c"), kind: .refactoring, title: "Rename *all* <b>")
        let function = FlowFunctionExplanation(
            id: StableID(rawValue: "f"),
            name: "f()",
            path: "a_b.swift",
            change: FlowExplainEntityChange(kind: .added, entityKind: .function, newPath: "a_b.swift"),
            counts: FlowExplainStateCounts(added: 1, removed: 0, modified: 0, affected: 0, retained: 0),
            concern: concern
        )
        let explanation = FlowExplanation(
            base: RevisionIdentity("a"),
            target: RevisionIdentity("b"),
            query: .node(id: id("n")),
            noise: .showAll,
            function: function,
            node: tricky
        )
        // The escape counts toward the label's 60 columns: 18 before the names, 41 of them, and "…".
        let label = "`log(\"\\u{1B}[31m\", veryLongNameveryLongNameveryLongNameveryL…`"

        let text = ExplanationRenderer().text(explanation)
        XCTAssertTrue(text.hasPrefix("Explanation of \(label) for a..b (show-all)\n"), text)
        XCTAssertTrue(text.contains("├─ Function: f() at a_b.swift\n"), text)
        XCTAssertTrue(text.contains("│  └─ Concern: Rename *all* <b> (refactoring)\n"), text)
        XCTAssertTrue(text.contains("└─ Node: \(label) (added)\n"), text)
        XCTAssertFalse(text.unicodeScalars.contains("\u{1B}"))

        let markdown = ExplanationRenderer().markdown(explanation)
        XCTAssertTrue(markdown.hasPrefix("## Explanation of \(label)\n"), markdown)
        XCTAssertTrue(markdown.contains("- **Function:** `f()` at `a_b.swift`\n"), markdown)
        XCTAssertTrue(markdown.contains("  - **Concern:** Rename \\*all\\* \\<b\\> (refactoring)\n"), markdown)
        XCTAssertTrue(markdown.contains("  - **Causes:** none\n"), markdown)
    }

    /// A node explanation of `label` in a function added at the top of `a.swift`.
    private func explanation(labelled label: String) -> FlowExplanation {
        FlowExplanation(
            base: RevisionIdentity("a"),
            target: RevisionIdentity("b"),
            query: .node(id: id("n")),
            noise: .showAll,
            function: FlowFunctionExplanation(
                id: StableID(rawValue: "f"),
                name: "f()",
                path: "a.swift",
                change: FlowExplainEntityChange(kind: .added, entityKind: .function, newPath: "a.swift"),
                counts: FlowExplainStateCounts(added: 1, removed: 0, modified: 0, affected: 0, retained: 0)
            ),
            node: FlowNodeExplanation(
                id: id("n"),
                kind: .basicBlock,
                label: label,
                state: .added,
                reportedState: .added,
                forwardSlice: FlowExplainSlice(nodeCount: 1, changedNodes: []),
                backwardSlice: FlowExplainSlice(nodeCount: 1, changedNodes: [])
            )
        )
    }

    func testALabelIsCutBetweenEscapesNotInsideOne() {
        let bells = String(repeating: "\u{7}", count: 20)
        let text = ExplanationRenderer().text(explanation(labelled: bells))
        let label = "`" + String(repeating: "\\u{7}", count: 11) + "…`"
        XCTAssertTrue(text.hasPrefix("Explanation of \(label) for a..b (show-all)\n"), text)
    }

    func testBidirectionalControlsAreEscaped() {
        let controls = ["\u{202E}", "\u{2066}", "\u{200F}", "\u{061C}"]
        let label = "a" + controls.joined() + "b"
        let escaped = "`a\\u{202E}\\u{2066}\\u{200F}\\u{61C}b`"

        let text = ExplanationRenderer().text(explanation(labelled: label))
        let markdown = ExplanationRenderer().markdown(explanation(labelled: label))
        XCTAssertTrue(text.contains("└─ Node: \(escaped) (added)\n"), text)
        XCTAssertTrue(markdown.contains("- **Node:** \(escaped) (added)\n"), markdown)
        for output in [text, markdown] {
            XCTAssertFalse(output.unicodeScalars.contains { controls.joined().unicodeScalars.contains($0) })
        }
    }

    func testALocationReadInTheBaseSaysSo() {
        // `explain Sources/Old.swift:4` fell back to the base, where `price` was before it moved to Pricing.swift.
        let price = FlowFunctionExplanation(
            id: StableID(rawValue: "price"),
            name: "price(_ value: Int)",
            path: "Sources/Pricing.swift",
            change: FlowExplainEntityChange(
                kind: .moved,
                entityKind: .function,
                oldName: "price(_ value: Int)",
                newName: "price(_ value: Int)",
                oldPath: "Sources/Old.swift",
                newPath: "Sources/Pricing.swift",
                oldLine: 2,
                newLine: 5
            ),
            counts: FlowExplainStateCounts(added: 0, removed: 0, modified: 1, affected: 0, retained: 1)
        )
        let doubled = FlowNodeExplanation(
            id: id("double"),
            kind: .basicBlock,
            label: "let doubled = value * 3",
            oldLabel: "let doubled = value * 2",
            oldLine: 3,
            newLine: 6,
            state: .modified,
            reportedState: .modified,
            forwardSlice: FlowExplainSlice(nodeCount: 2, changedNodes: []),
            backwardSlice: FlowExplainSlice(nodeCount: 1, changedNodes: [])
        )
        let explanation = FlowExplanation(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("head"),
            query: .location(path: "Sources/Old.swift", line: 4),
            noise: .showAll,
            function: price,
            node: doubled,
            side: .base
        )

        XCTAssertEqual(ExplanationRenderer().text(explanation), """
        Explanation of `let doubled = value * 2` for base..head (show-all)
        ├─ Location: Sources/Old.swift:4 in the base, as no target function covers the line
        ├─ Function: price(_ value: Int) at Sources/Old.swift:3 in the base
        │  ├─ Change: moved from Sources/Old.swift
        │  ├─ Nodes: 1 modified, 1 retained
        │  └─ Triggers: none
        └─ Node: `let doubled = value * 2` (modified, base line 4)
           ├─ Now: `let doubled = value * 3`
           ├─ Noise: none
           ├─ Causes: none
           ├─ Affects: no nodes
           ├─ Forward slice: 2 nodes, no changes
           ├─ Backward slice: 1 node, no changes
           └─ Walkthrough: no step

        """)
        let markdown = ExplanationRenderer().markdown(explanation)
        XCTAssertTrue(markdown.contains("""
        - **Location:** `Sources/Old.swift:4` in the base, as no target function covers the line
        - **Function:** `price(_ value: Int)` at `Sources/Old.swift:3` in the base

        """), markdown)
        XCTAssertTrue(markdown.contains("""
        - **Node:** `let doubled = value * 2` (modified, base line 4)
          - **Now:** `let doubled = value * 3`
        """), markdown)

        let asked = FlowExplanation(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("head"),
            query: .location(path: "Sources/Old.swift", line: 4, side: .base),
            noise: .showAll,
            function: price,
            side: .base
        )
        XCTAssertTrue(ExplanationRenderer().text(asked).contains("├─ Location: Sources/Old.swift:4 in the base\n"))

        let target = FlowExplanation(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("head"),
            query: .location(path: "Sources/Pricing.swift", line: 7),
            noise: .showAll,
            function: price,
            node: doubled,
            side: .target
        )
        let targetText = ExplanationRenderer().text(target)
        XCTAssertTrue(targetText.contains("├─ Location: Sources/Pricing.swift:7 in the target\n"), targetText)
        XCTAssertTrue(targetText.contains("├─ Function: price(_ value: Int) at Sources/Pricing.swift:6\n"), targetText)
        XCTAssertTrue(targetText.contains("└─ Node: `let doubled = value * 3` (modified, line 7)\n"), targetText)
    }
}

// MARK: Shared outline

extension ExplanationRendererTests {
    /// The review view shows the outline FlowDeltaCore builds; the renderer's text is that outline, byte for byte, and
    /// each line that names a node of the function records the node's delta ID for the popover's buttons.
    func testTextIsTheCoreOutlineTheReviewShows() throws {
        let explanation = explanation(node: node)
        XCTAssertEqual(ExplanationRenderer().text(explanation), FlowExplanationOutline.text(explanation))
        XCTAssertEqual(
            FlowExplanationOutline.textLines(explanation),
            ExplanationRenderer().text(explanation).split(separator: "\n").map(String.init)
        )

        let branches = FlowExplanationOutline.branches(for: explanation)
        XCTAssertEqual(branches.map(\.title), ["Function", "Node"])
        XCTAssertTrue(branches.allSatisfy { $0.nodeID == nil }, "The function and node lines name no other node")
        let triggers = try XCTUnwrap(branches[0].children.first { $0.title == "Triggers" })
        XCTAssertEqual(triggers.children.map(\.nodeID), [id("g"), id("i")])
        let nodeChildren = branches[1].children
        let causes = try XCTUnwrap(nodeChildren.first { $0.title == "Causes" })
        XCTAssertEqual(causes.children.map(\.nodeID), [id("g"), id("fee")])
        XCTAssertEqual(causes.children.last?.children.first?.nodeID, id("x"))
        XCTAssertEqual(causes.children.last?.children.first?.children.first?.nodeID, id("i"))
        let backward = try XCTUnwrap(nodeChildren.first { $0.title == "Backward slice" })
        XCTAssertEqual(backward.children.map(\.nodeID), [id("g"), id("i"), id("p")])
        XCTAssertTrue(nodeChildren.filter { $0.title == "Coverage" || $0.title == "Paths" }.allSatisfy {
            $0.nodeID == nil
        })
    }

    func testACauseTheFunctionLacksNamesNoNode() throws {
        let missing = FlowExplainCause(
            nodeID: StableID(rawValue: "gone"),
            links: [FlowExplainLink(basis: .control, explanation: "")],
            end: .missing
        )
        let lone = FlowNodeExplanation(
            id: id("ret"),
            kind: .basicBlock,
            label: "return fee",
            state: .affected,
            reportedState: .affected,
            causes: [missing],
            forwardSlice: FlowExplainSlice(nodeCount: 1, changedNodes: []),
            backwardSlice: FlowExplainSlice(nodeCount: 1, changedNodes: [])
        )
        let causes = try XCTUnwrap(
            FlowExplanationOutline.branches(for: explanation(node: lone))[1].children.first { $0.title == "Causes" }
        )
        XCTAssertEqual(causes.children.count, 1)
        XCTAssertNil(causes.children.first?.nodeID)
        XCTAssertEqual(
            FlowExplanationOutline.line(causes.children[0], markdown: false),
            "control from node gone — not in this function"
        )
    }
}
