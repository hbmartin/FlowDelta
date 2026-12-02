import FlowDeltaCore
import FlowDeltaExport
import XCTest

final class TextTableTests: XCTestCase {
    private let header = ["CHANGE", "ENTITY", "PATH", "CONFIDENCE"]

    func testASCIITableKeepsTheLegacyLayout() {
        let table = TextTable(
            header: header,
            sections: [TextTable.Section(rows: [["MODIFIED", "review(\"quoted\")", "Review.swift", "exactName 100%"]])]
        )
        XCTAssertEqual(table.lines(), [
            "CHANGE    ENTITY            PATH          CONFIDENCE    ",
            "--------  ----------------  ------------  --------------",
            "MODIFIED  review(\"quoted\")  Review.swift  exactName 100%"
        ])
        XCTAssertEqual(table.columnWidths, [8, 16, 12, 14])
    }

    func testColumnsLineUpByDisplayWidth() {
        let table = TextTable(header: ["A", "B"], sections: [TextTable.Section(rows: [
            ["日本語", "x"],
            ["👨‍👩‍👧‍👦", "y"],
            ["e\u{301}", "z"]
        ])])
        XCTAssertEqual(table.lines(), [
            "A       B",
            "------  -",
            "日本語  x",
            "👨‍👩‍👧‍👦      y",
            "e\u{301}       z"
        ])
    }

    func testSectionsWriteHeadingsAboveTheirRowsAndSkipEmptySections() {
        let table = TextTable(header: ["A"], sections: [
            TextTable.Section(heading: "First", rows: [["1"]]),
            TextTable.Section(heading: "Empty", rows: []),
            TextTable.Section(rows: [["2"]]),
            TextTable.Section(heading: "Last", rows: [["3"]])
        ])
        XCTAssertEqual(table.lines(), ["A", "-", "▸ First", "1", "2", "▸ Last", "3"])
    }

    func testRowsTakeTheHeaderColumnCount() {
        let table = TextTable(header: ["A", "B"], sections: [TextTable.Section(rows: [["1"], ["2", "3", "extra"]])])
        XCTAssertEqual(table.lines(), ["A  B", "-  -", "1   ", "2  3"])
    }

    func testMaximumWidthTruncatesColumnsInPriorityOrderDownToTheFloor() {
        let entity = String(repeating: "e", count: 30)
        let path = String(repeating: "p", count: 40)
        func table(_ maximumWidth: Int?) -> TextTable {
            TextTable(
                header: header,
                sections: [TextTable.Section(heading: String(repeating: "h", count: 100), rows: [
                    ["MODIFIED", entity, path, "exactName 100%"]
                ])],
                maximumWidth: maximumWidth,
                truncationOrder: [2, 1]
            )
        }
        XCTAssertEqual(table(nil).columnWidths, [8, 30, 40, 14])
        XCTAssertEqual(table(98).columnWidths, [8, 30, 40, 14], "Fits exactly")
        XCTAssertEqual(table(80).columnWidths, [8, 30, 22, 14], "PATH gives up width first")
        XCTAssertEqual(table(60).columnWidths, [8, 20, 12, 14], "Then ENTITY")
        XCTAssertEqual(table(30).columnWidths, [8, 12, 12, 14], "Neither goes below the floor")

        let lines = table(60).lines()
        XCTAssertEqual(lines.map { DisplayWidth.columns(of: $0) }, [60, 60, 60, 60])
        XCTAssertEqual(lines[2], "▸ " + String(repeating: "h", count: 57) + "…", "The heading line fits too")
        let truncatedEntity = String(repeating: "e", count: 19) + "…"
        let truncatedPath = String(repeating: "p", count: 11) + "…"
        XCTAssertEqual(lines[3], "MODIFIED  \(truncatedEntity)  \(truncatedPath)  exactName 100%")
        XCTAssertTrue(lines[0].hasPrefix("CHANGE    ENTITY"), "Headers narrower than the floor are kept")
    }

    func testNonPositiveMaximumWidthMeansNoLimit() {
        let rows = [["MODIFIED", String(repeating: "e", count: 30), String(repeating: "p", count: 40), "—"]]
        let unlimited = TextTable(header: header, sections: [TextTable.Section(heading: "Group", rows: rows)])
        for width in [0, -1, Int.min] {
            var table = TextTable(
                header: header,
                sections: [TextTable.Section(heading: "Group", rows: rows)],
                maximumWidth: width,
                truncationOrder: [2, 1]
            )
            XCTAssertNil(table.maximumWidth, "\(width)")
            XCTAssertEqual(table.lines(), unlimited.lines(), "\(width)")
            table.maximumWidth = 50
            table.maximumWidth = width
            XCTAssertNil(table.maximumWidth, "Setting \(width)")
        }
    }

    func testControlCharactersAreEscapedBeforeMeasuringAndPainting() {
        let table = TextTable(
            header: ["NAME\u{7}", "PATH"],
            sections: [TextTable.Section(heading: "\u{1B}]0;title\u{7}", rows: [
                ["a\u{1B}[2Jb", "x\ty\r\nz\u{85}\u{0}"],
                ["line\u{2028}break", "ok"]
            ])]
        )
        let lines = table.lines { TerminalStyle.ansi.paint($0.text, for: .added) }
        let name = #"a\u{1B}[2Jb"#
        let path = #"x\u{9}y\u{D}\u{A}z\u{85}\u{0}"#
        let separated = #"line\u{2028}break"#
        func paint(_ text: String) -> String {
            TerminalStyle.ansi.paint(text, for: .added)
        }
        func spaces(_ count: Int) -> String {
            String(repeating: " ", count: count)
        }
        XCTAssertEqual(table.columnWidths, [17, 29], "Escapes are measured as the text they write")
        XCTAssertEqual(lines, [
            #"NAME\u{7}"# + spaces(8) + "  PATH" + spaces(25),
            String(repeating: "-", count: 17) + "  " + String(repeating: "-", count: 29),
            #"▸ \u{1B}]0;title\u{7}"#,
            paint(name) + spaces(6) + "  " + paint(path),
            paint(separated) + "  " + paint("ok") + spaces(27)
        ])
        XCTAssertEqual(ExportFixture.strippingANSI(lines.joined()), table.lines().joined(), "Only SGR escapes remain")
    }

    func testBidirectionalControlsAreEscapedSoTextCannotReorderTheLine() {
        let controls: [Unicode.Scalar] = [
            "\u{061C}", "\u{200E}", "\u{200F}", "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}",
            "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}"
        ]
        for control in controls {
            let text = "admin" + String(Character(control)) + "txt.exe"
            let hex = String(control.value, radix: 16, uppercase: true)
            XCTAssertEqual(TextTable.escapingControlCharacters(text), "admin\\u{\(hex)}txt.exe", hex)
        }
        let table = TextTable(header: ["NAME"], sections: [TextTable.Section(rows: [["a\u{202E}b"]])])
        XCTAssertEqual(table.lines(), ["NAME      ", "----------", #"a\u{202E}b"#], "Escapes are measured as written")

        let kept = "e\u{301} \u{200D}\u{1F469} \u{2067}"
        XCTAssertEqual(
            TextTable.escapingControlCharacters(kept),
            "e\u{301} \u{200D}\u{1F469} \\u{2067}",
            "Other format characters, such as the zero-width joiner, are kept"
        )
    }

    func testMaximumWidthTruncatesWideTextWithoutSplittingClusters() {
        let table = TextTable(
            header: ["NAME", "PATH"],
            sections: [TextTable.Section(rows: [["名前", "ディレクトリファイル.swift"]])],
            maximumWidth: 20,
            truncationOrder: [1]
        )
        let lines = table.lines()
        XCTAssertEqual(table.columnWidths, [4, 14])
        XCTAssertEqual(lines[2], "名前  ディレクトリ… ", "A wide character that would straddle is padded instead")
        XCTAssertEqual(lines.map { DisplayWidth.columns(of: $0) }, [20, 20, 20])
    }

    func testDecoratorStylesBodyCellsAfterPadding() {
        let table = TextTable(header: ["CHANGE", "ENTITY"], sections: [TextTable.Section(rows: [
            ["ADDED", "alpha"],
            ["REMOVED", "beta"]
        ])])
        let kinds: [EntityChangeKind] = [.added, .removed]
        let styled = table.lines { cell in
            cell.column == 0 ? TerminalStyle.ansi.paint(cell.text, for: kinds[cell.row]) : cell.text
        }
        XCTAssertEqual(styled, [
            "CHANGE   ENTITY",
            "-------  ------",
            "\u{1B}[32mADDED\u{1B}[0m    alpha ",
            "\u{1B}[31mREMOVED\u{1B}[0m  beta  "
        ])
        XCTAssertEqual(styled.map(ExportFixture.strippingANSI), table.lines(), "Escapes never change the layout")
        XCTAssertEqual(table.lines { TerminalStyle.plain.paint($0.text, for: .added) }, table.lines())
    }

    func testANSIStyleColorsEachKindAndPlainLeavesTextAlone() {
        let codes = EntityChangeKind.allCases.map { TerminalStyle.ansi.paint("x", for: $0) }
        XCTAssertEqual(codes, [
            "\u{1B}[32mx\u{1B}[0m",
            "\u{1B}[31mx\u{1B}[0m",
            "\u{1B}[33mx\u{1B}[0m",
            "\u{1B}[36mx\u{1B}[0m",
            "\u{1B}[34mx\u{1B}[0m",
            "\u{1B}[2mx\u{1B}[0m"
        ])
        let plain = EntityChangeKind.allCases.map { TerminalStyle.plain.paint("x", for: $0) }
        XCTAssertEqual(plain, ["x", "x", "x", "x", "x", "x"])
        XCTAssertEqual(TerminalStyle.ansi.paint("", for: .added), "", "Nothing to color")
    }
}
