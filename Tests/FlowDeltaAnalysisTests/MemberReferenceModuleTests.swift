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

    func testAModuleCountsOnlyForTheNamesItImports() throws {
        let cases: [(imports: String, parameter: String, linked: String)] = [
            // `util` declares a `Props` too, but the file imports only its `helper`.
            ("import { Props } from './Card';\nimport { helper } from './util';\n", "Props", "src/Card.tsx"),
            // The file calls the other module's `Props` `OtherProps`, so `props` is `Card`'s.
            (
                "import { Props } from './Card';\nimport { Props as OtherProps } from './util';\n",
                "Props",
                "src/Card.tsx"
            ),
            // A namespace import counts for the names the file qualifies with it.
            ("import * as Util from './util';\nimport Card from './Card';\n", "Util.Props", "src/util.ts"),
            // A default import of the type's own name counts for that type.
            ("import Props from './util';\nimport * as Card from './Card';\n", "Props", "src/util.ts")
        ]
        for (imports, parameter, linked) in cases {
            let dialog = { (body: String) in
                imports + "\nexport function Dialog(props: \(parameter)) {\n  \(body)\n}\n"
            }
            let report = try analyzeMembers([
                props(in: "src/Card.tsx", adding: "title"),
                props(in: "src/util.ts", adding: "title", defaultExport: imports.hasPrefix("import Props ")),
                ("src/Dialog.tsx", .typescript, dialog("return 0;"), dialog("return props.title;"))
            ])

            XCTAssertEqual(
                MemberReferences.references(in: report.files),
                try [MemberReference(
                    user: changedEntityID("Dialog", in: report),
                    definer: entityID("Props", at: linked, in: report),
                    member: "title"
                )],
                imports
            )
        }
    }

    func testACommentInAnImportStatementNamesNoModule() throws {
        let cases = [
            "import {\n  Props, /* from './util' */\n} from './Card';\n",
            "import {\n  Props, // don't\n} from './Card';\n",
            "import { Props } from /* './util' */ './Card'; // from './util'\n",
            "const { Props } = /* './util' */ require('./Card');\n"
        ]
        for imports in cases {
            let dialog = { (body: String) in
                imports + "\nexport function Dialog(props: Props) {\n  \(body)\n}\n"
            }
            let report = try analyzeMembers([
                props(in: "src/Card.tsx", adding: "title"),
                props(in: "src/util.ts", adding: "title"),
                ("src/Dialog.tsx", .typescript, dialog("return 0;"), dialog("return props.title;"))
            ])

            XCTAssertEqual(
                MemberReferences.references(in: report.files),
                try [MemberReference(
                    user: changedEntityID("Dialog", in: report),
                    definer: entityID("Props", at: "src/Card.tsx", in: report),
                    member: "title"
                )],
                imports
            )
        }
    }

    func testACommentInAPythonImportListEndsNoName() throws {
        let reader = { (body: String) in
            "from app.card import (  # the card's names\n    Helper,  # see helper()\n    Props,\n)\n\n\n"
                + "def dialog(props):\n    return \(body)\n"
        }
        let report = try analyzeMembers([
            ("app/card.py", .python, "class Props:\n    name = 1\n", "class Props:\n    name = 1\n    title = 2\n"),
            ("app/dialog.py", .python, reader("0"), reader("props.title"))
        ])

        XCTAssertEqual(
            MemberReferences.references(in: report.files),
            try [MemberReference(
                user: changedEntityID("dialog", in: report),
                definer: entityID("Props", at: "app/card.py", in: report),
                member: "title"
            )]
        )
    }

    func testADuckTypedPythonReaderLinksOnlyThroughAnImport() throws {
        // The tradeoff: a Python function that is handed a `Shape` without importing it links to nothing, though
        // its parameter is named after `Shape` and only `Shape` declares `depth_mm`.
        for (header, isLinked) in [("", false), ("from app.shape import Shape\n\n\n", true)] {
            let reader = { (body: String) in header + "def area(shape, item):\n    return \(body)\n" }
            let report = try analyzeMembers([
                (
                    "app/shape.py", .python,
                    "class Shape:\n    width = 1\n",
                    "class Shape:\n    width = 1\n    height = 2\n    depth_mm = 3\n"
                ),
                ("app/area.py", .python, reader("0"), reader("shape.height + item.depth_mm"))
            ])

            XCTAssertEqual(
                MemberReferences.references(in: report.files),
                isLinked
                    ? try ["depth_mm", "height"].map { member in
                        try MemberReference(
                            user: changedEntityID("area", in: report),
                            definer: changedEntityID("Shape", in: report),
                            member: member
                        )
                    }.sorted()
                    : [],
                header
            )
        }
    }

    func testAPythonModuleImportCountsForTheNamesTheFileQualifiesWithIt() throws {
        for (statement, annotation, isLinked) in [
            ("import app.card", "app.card.Props", true),
            ("import app.card as c", "c.Props", true),
            ("from app import card", "card.Props", true),
            ("import app.card", "object", false)
        ] {
            let reader = { (body: String) in
                "\(statement)\n\n\ndef dialog(props: \(annotation)):\n    return \(body)\n"
            }
            let report = try analyzeMembers([
                ("app/card.py", .python, "class Props:\n    name = 1\n", "class Props:\n    name = 1\n    title = 2\n"),
                ("app/dialog.py", .python, reader("0"), reader("props.title"))
            ])

            XCTAssertEqual(
                MemberReferences.references(in: report.files),
                isLinked
                    ? try [MemberReference(
                        user: changedEntityID("dialog", in: report),
                        definer: entityID("Props", at: "app/card.py", in: report),
                        member: "title"
                    )]
                    : [],
                statement + " " + annotation
            )
        }
    }

    func testATypeInAnotherFileLinksOnlyThroughAnImportEvenWhenItIsTheOnlyOne() throws {
        let script = { (body: String) in
            "import { DialogProps } from './types';\n\nexport function Dialog(props: DialogProps) {\n  \(body)\n}\n"
        }
        let python = { (body: String) in "def dialog(props):\n    return \(body)\n" }
        let go = { (body: String) in "package b\n\nfunc Use(props a.Props) string {\n\treturn \(body)\n}\n" }
        let sources: [[MemberSource]] = [
            [
                props(in: "src/Card.tsx", adding: "title"),
                ("src/Dialog.tsx", .typescript, script("return 0;"), script("const {title} = props;\n  return title;"))
            ],
            [
                ("app/card.py", .python, "class Props:\n    name = 1\n", "class Props:\n    name = 1\n    title = 2\n"),
                ("app/dialog.py", .python, python("0"), python("props.title"))
            ],
            [
                (
                    "a/props.go", .go,
                    "package a\n\ntype Props struct {\n\tName string\n}\n",
                    "package a\n\ntype Props struct {\n\tName  string\n\tTitle string\n}\n"
                ),
                ("b/use.go", .go, go("\"\""), go("props.Title"))
            ]
        ]
        for files in sources {
            let report = try analyzeMembers(files)

            XCTAssertEqual(MemberReferences.references(in: report.files), [], files[1].path)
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
            ("@/components/Card", "src/Dialog.tsx", "src/components/Card.tsx"),
            // Without a `src` directory, a root alias can name a path under any of the importer's directories.
            ("@/lib/db", "app/dashboard/page.tsx", "lib/db.ts"),
            ("~/lib/db", "app/page.tsx", "lib/db.ts")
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
            "lib/Card.tsx", "lib/db.ts", "app/card.py", "app/models.py", "app/__init__.py"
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

        let script = """
        import { A, B as C } from './a';
        import type {
          D,
        } from "./b";
        const { e, f: g } = require('./c');
        import './d';
        import X, * as Y from './e';
        const Z = require('./f');
        export { H } from './h';
        // import { I } from './i';

        """
        XCTAssertEqual(MemberImports.moduleImports(in: script, language: .typescript), [
            MemberModuleImport(module: "./a", names: ["A": "A", "C": "B"]),
            MemberModuleImport(module: "./b", names: ["D": "D"]),
            MemberModuleImport(module: "./c", names: ["e": "e", "g": "f"]),
            MemberModuleImport(module: "./d"),
            MemberModuleImport(module: "./e", names: ["X": "default"], namespaces: ["Y"]),
            MemberModuleImport(module: "./f", namespaces: ["Z"])
        ])
        let python = """
        from app.card import Props, Panel as P  # the card
        import os, app.panel as panel, app.box
        from . import (
            x,
            y as z,
        )
        from m import *

        """
        XCTAssertEqual(MemberImports.moduleImports(in: python, language: .python), [
            MemberModuleImport(module: "app.card", names: ["Props": "Props", "P": "Panel"]),
            MemberModuleImport(module: "app.card.Props", namespaces: ["Props"]),
            MemberModuleImport(module: "app.card.Panel", namespaces: ["P"]),
            MemberModuleImport(module: "os", namespaces: ["os"]),
            MemberModuleImport(module: "app.panel", namespaces: ["panel"]),
            MemberModuleImport(module: "app.box", namespaces: ["app.box"]),
            MemberModuleImport(module: ".", names: ["x": "x", "z": "y"]),
            MemberModuleImport(module: ".x", namespaces: ["x"]),
            MemberModuleImport(module: ".y", namespaces: ["z"]),
            MemberModuleImport(module: "m", importsAll: true)
        ])
        XCTAssertEqual(MemberImports.moduleImports(in: "import Foundation\n", language: .swift), [])
        XCTAssertEqual(
            MemberImports.qualifiedNames(in: "a = Util.Props\nb = xUtil.Other + Util.\nc = app.box.Box", by: [
                "Util", "app.box"
            ]),
            ["Util": ["Props"], "app.box": ["Box"]]
        )
    }

    // MARK: Support

    /// A file whose own `Props` interface adds the member.
    private func props(in path: String, adding member: String, defaultExport: Bool = false) -> MemberSource {
        let decl = defaultExport ? "export default interface Props" : "export interface Props"
        return (
            path, .typescript,
            "\(decl) {\n  name: string;\n}\n",
            "\(decl) {\n  name: string;\n  \(member): string;\n}\n"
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
