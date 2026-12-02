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
        XCTAssertEqual(styled.map(stripANSI), table.lines(), "Escapes never change the layout")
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

    private func stripANSI(_ line: String) -> String {
        var result = ""
        var escaping = false
        for scalar in line.unicodeScalars {
            if scalar == "\u{1B}" {
                escaping = true
            } else if escaping {
                escaping = scalar != "m"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}
