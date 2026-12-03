@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// TypeScript, JavaScript and Python types are named per file and Go types per package, so a type name that several
/// of them declare means the reader's own type or one it imports.
final class MemberReferenceModuleTests: XCTestCase {
    func testAnotherFilesTypeOfTheSameNameDoesNotLink() throws {
        // `Dialog.tsx` and `Card.tsx` each declare their own `Props`; only `Card`'s adds `title`.
        for read in ["const {title} = props;\n  return title;", "return props.title;"] {
            let report = try analyzeMembers([
                props(in: "src/Card.tsx", adding: "title"),
                (
                    "src/Dialog.tsx", .typescript,
                    "interface Props {\n  title: string;\n}\n\n" + dialog("return 0;"),
                    "interface Props {\n  title: string;\n}\n\n" + dialog(read)
                )
            ])

            XCTAssertEqual(MemberReferences.references(in: report.files), [], read)
        }
    }

    func testATypeNameThatSeveralFilesDeclareLinksToTheImportedOne() throws {
        for (specifier, linked) in [("./Card", "src/Card.tsx"), ("./Panel.js", "src/Panel.tsx"), (nil, nil)] {
            let header = specifier.map { "import { Props } from '\($0)';\n\n" } ?? ""
            let report = try analyzeMembers([
                props(in: "src/Card.tsx", adding: "title"),
                props(in: "src/Panel.tsx", adding: "title"),
                ("src/Dialog.tsx", .typescript, header + dialog("return 0;"), header + dialog("return props.title;"))
            ])

            XCTAssertEqual(
                MemberReferences.references(in: report.files),
                try linked.map { path in
                    try [MemberReference(
                        user: changedEntityID("Dialog", in: report),
                        definer: entityID("Props", at: path, in: report),
                        member: "title"
                    )]
                } ?? [],
                specifier ?? "no import"
            )
        }
    }

    func testAPythonModuleSeesTheTypeItImports() throws {
        let module = { (path: String) -> MemberSource in
            (path, .python, "class Props:\n    name = 1\n", "class Props:\n    name = 1\n    title = 2\n")
        }
        for (statement, linked) in [
            ("from app.card import Props", "app/card.py"),
            ("from .panel import Props", "app/panel.py"),
            ("import os", nil)
        ] {
            let reader = { (body: String) in "\(statement)\n\n\ndef dialog(props):\n    return \(body)\n" }
            let report = try analyzeMembers([
                module("app/card.py"),
                module("app/panel.py"),
                ("app/dialog.py", .python, reader("0"), reader("props.title"))
            ])

            XCTAssertEqual(
                MemberReferences.references(in: report.files),
                try linked.map { path in
                    try [MemberReference(
                        user: changedEntityID("dialog", in: report),
                        definer: entityID("Props", at: path, in: report),
                        member: "title"
                    )]
                } ?? [],
                statement
            )
        }
    }

    func testAGoPackageSeesItsOwnType() throws {
        let props = { (package: String) -> MemberSource in
            (
                "\(package)/props.go", .go,
                "package \(package)\n\ntype Props struct {\n\tName string\n}\n",
                "package \(package)\n\ntype Props struct {\n\tName  string\n\tTitle string\n}\n"
            )
        }
        let use = { (body: String) in "package a\n\nfunc Use(props Props) string {\n\treturn \(body)\n}\n" }
        let report = try analyzeMembers([props("a"), props("b"), ("a/use.go", .go, use("\"\""), use("props.Title"))])

        XCTAssertEqual(
            MemberReferences.references(in: report.files),
            try [MemberReference(
                user: changedEntityID("Use", in: report),
                definer: entityID("Props", at: "a/props.go", in: report),
                member: "Title"
            )]
        )
    }

    func testAnImportNamesTheFileItResolvesTo() {
        // Each module, imported by the file, and the file it is.
        let scripts: [(module: String, importer: String, file: String?)] = [
            ("./Card", "src/Dialog.tsx", "src/Card.tsx"),
            ("../ui/card.js", "src/app/Dialog.tsx", "src/ui/card.ts"),
            ("./widgets", "src/Dialog.tsx", "src/widgets/index.ts"),
            ("@/components/Card", "src/Dialog.tsx", "src/components/Card.tsx")
        ]
        let pythons: [(module: String, importer: String, file: String?)] = [
            ("app.card", "app/dialog.py", "app/card.py"),
            ("..models", "app/views/dialog.py", "app/models.py"),
            ("app", "app/dialog.py", "app/__init__.py")
        ]
        // A package, and a sibling module of another package.
        let unresolved: [(module: String, importer: String, file: String?)] = [
            ("react", "src/Dialog.tsx", nil), (".models", "app/x/y.py", nil)
        ]
        let files = [
            "src/Card.tsx", "src/ui/card.ts", "src/widgets/index.ts", "src/components/Card.tsx", "src/react.ts",
            "lib/Card.tsx", "app/card.py", "app/models.py", "app/__init__.py"
        ]
        for (family, cases) in [(MemberFamily.script, scripts), (.python, pythons)] {
            for (module, importer, file) in cases + unresolved {
                XCTAssertEqual(
                    files.filter { MemberImports.module(module, importedBy: importer, is: $0, family: family) },
                    file.map { [$0] } ?? [],
                    "\(module) from \(importer)"
                )
            }
        }

        let script = "import { A } from './a';\nimport {\n  B,\n} from \"./b\";\nconst c = require('./c');\n"
            + "import './d';\n"
        XCTAssertEqual(MemberImports.modules(in: script, language: .typescript), ["./a", "./b", "./c", "./d"])
        let python = "from app.card import Props\nimport os, app.panel as panel\nfrom . import x\n"
        XCTAssertEqual(MemberImports.modules(in: python, language: .python), ["app.card", "os", "app.panel", "."])
        XCTAssertEqual(MemberImports.modules(in: "import Foundation\n", language: .swift), [])
    }

    // MARK: Support

    /// A file whose own `Props` interface adds the member.
    private func props(in path: String, adding member: String) -> MemberSource {
        (
            path, .typescript,
            "export interface Props {\n  name: string;\n}\n",
            "export interface Props {\n  name: string;\n  \(member): string;\n}\n"
        )
    }

    /// A `Dialog(props: Props)` function with the body.
    private func dialog(_ body: String) -> String {
        "export function Dialog(props: Props) {\n  \(body)\n}\n"
    }

    /// The ID of the changed entity with the name in the file at the path.
    private func entityID(_ name: String, at path: String, in report: RevisionFlowDeltaReport) throws -> StableID {
        try XCTUnwrap(
            report.entityChanges.first { change in
                change.kind != .unchanged && (change.new ?? change.old).map { $0.name == name && $0.path == path }
                    ?? false
            }?.entityID,
            "\(path): \(name)"
        )
    }
}
