@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// TypeScript and JavaScript destructuring, which reads the members it names from its value.
final class MemberReferenceDestructuringTests: XCTestCase {
    func testDestructuringAVariableNamedAfterTheTypeLinksToItsMember() throws {
        let reads = [
            "const {width} = frame;\n  return width;",
            "let width;\n  ({width} = frame);\n  return width;",
            "const {height, width = 1} = frame;\n  return width + height;"
        ]
        for language in [SourceLanguage.typescript, .javascript] {
            for read in reads {
                let report = try analyzeMembers(frame(language: language, added: "width", read: read))
                XCTAssertEqual(
                    MemberReferences.references(in: report.files),
                    try [MemberReference(
                        user: changedEntityID("draw", in: report),
                        definer: changedEntityID("Frame", in: report),
                        member: "width"
                    )],
                    "\(language): \(read)"
                )
            }
        }
    }

    func testARenamedPropertyReadsItsKeyNotItsBinding() throws {
        let report = try analyzeMembers(frame(
            language: .typescript,
            added: "w = 2;\n  width",
            read: "const {w: width} = frame;\n  return width;"
        ))

        XCTAssertEqual(
            MemberReferences.references(in: report.files).map(\.member),
            ["w"]
        )
    }

    func testRestComputedNestedAndParameterPatternsReadNothingFromTheirValue() throws {
        let reads = [
            "const {...rest} = frame;\n  return rest;",
            "const {[key]: width} = frame;\n  return width;",
            "const {a: {width}} = frame;\n  return width;",
            "const {width} = load(frame);\n  return width;",
            "const {width} = frames[0];\n  return width;"
        ]
        for read in reads {
            let report = try analyzeMembers(frame(language: .typescript, added: "width", read: read))
            XCTAssertEqual(MemberReferences.references(in: report.files), [], read)
        }

        let parameter = try analyzeMembers([
            (
                "frame.ts", .typescript,
                "export class Frame {\n  height = 1;\n}\n",
                "export class Frame {\n  height = 1;\n  width = 2;\n}\n"
            ),
            (
                "draw.ts", .typescript,
                "export function draw({height}) {\n  return height;\n}\n",
                "export function draw({height, width}) {\n  return width;\n}\n"
            )
        ])
        XCTAssertEqual(MemberReferences.references(in: parameter.files), [])
    }

    func testOnlyAValueThatIsOneExpressionNamesItsType() throws {
        // A value whose last token is `frame` need not be `frame`.
        let opaque = [
            "const {width} = key ?? frame;\n  return width;",
            "const {width} = key ? frames : frame;\n  return width;",
            "const {width} = () => frame;\n  return width;",
            "const {width} = (key, frame);\n  return width;"
        ]
        for read in opaque {
            let report = try analyzeMembers(frame(language: .typescript, added: "width", read: read))
            XCTAssertEqual(MemberReferences.references(in: report.files), [], read)
        }

        // Parentheses, `!`, `as` and `satisfies` keep the value's type.
        let typed = [
            "const {width} = (frame);\n  return width;",
            "const {width} = frame!;\n  return width;",
            "const {width} = (key as Frame);\n  return width;",
            "const {width} = key satisfies Frame;\n  return width;"
        ]
        for read in typed {
            let report = try analyzeMembers(frame(language: .typescript, added: "width", read: read))
            XCTAssertEqual(MemberReferences.references(in: report.files).map(\.member), ["width"], read)
        }
    }

    func testDestructuringThisReadsTheOwnType() throws {
        let report = try analyzeMembers([(
            "frame.ts", .typescript,
            "export class Frame {\n  height = 1;\n  area() {\n    return 0;\n  }\n}\n",
            "export class Frame {\n  height = 1;\n  width = 2;\n  area() {\n    const {width, height} = this;\n"
                + "    return width * height;\n  }\n}\n"
        )])

        XCTAssertEqual(
            MemberReferences.references(in: report.files),
            try [MemberReference(
                user: changedEntityID("area", in: report),
                definer: changedEntityID("Frame", in: report),
                member: "width"
            )]
        )
    }

    // MARK: Support

    /// A `Frame` class that adds `added`, and a `draw(frame)`, in a file that imports `Frame`, that starts reading it
    /// with `read`.
    private func frame(language: SourceLanguage, added: String, read: String) -> [MemberSource] {
        let suffix = language == .typescript ? "ts" : "js"
        let header = "import { Frame } from './frame';\n\n"
        return [
            (
                "frame.\(suffix)", language,
                "export class Frame {\n  height = 1;\n}\n",
                "export class Frame {\n  height = 1;\n  \(added) = 2;\n}\n"
            ),
            (
                "draw.\(suffix)", language,
                header + "export function draw(frame, frames, key) {\n  return 0;\n}\n",
                header + "export function draw(frame, frames, key) {\n  \(read)\n}\n"
            )
        ]
    }
}
