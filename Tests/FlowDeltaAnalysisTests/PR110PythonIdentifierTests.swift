@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Python reads every identifier in NFKC, so an import looks for the module that the NFKC form of each of its dotted
/// names spells: `from cafe\u{301} import Box` compiles to `IMPORT_NAME 'caf\u{e9}'`, and `from \u{FB01}le import Box`
/// to `IMPORT_NAME 'file'`. The paths of the files stay their bytes, so the module names only the file whose path
/// spells that form, never the file at another spelling of it.
final class PR110PythonIdentifierTests: XCTestCase {
    private let decomposed = PathTwins.decomposed
    private let precomposed = PathTwins.precomposed

    /// An import that spells the module's accent decomposed reaches the only file, whose name spells it precomposed:
    /// a class's method through a constructed value, a function the import names, and a function that the module's
    /// name qualifies.
    func testADecomposedImportReachesThePrecomposedModule() throws {
        let report = try PathTwins.analyze([
            Self.module("\(precomposed).py", returning: 2),
            Self.caller(in: "main.py", importing: decomposed)
        ])

        XCTAssertEqual(Self.edges(in: report), [
            "run@main.py -> Box.work@precomposed.py receiver",
            "run@main.py -> Box@<none> -",
            "run@main.py -> helper@precomposed.py direct",
            "run@main.py -> other@precomposed.py direct"
        ])
    }

    /// With files at both spellings of the module's name, a decomposed import reaches only the precomposed one, which
    /// is the one Python loads.
    func testADecomposedImportReachesOnlyThePrecomposedFile() throws {
        let report = try PathTwins.analyze([
            Self.module("\(decomposed).py", returning: 1),
            Self.module("\(precomposed).py", returning: 2),
            Self.caller(in: "main.py", importing: decomposed)
        ])

        XCTAssertEqual(Self.edges(in: report), [
            "run@main.py -> Box.work@precomposed.py receiver",
            "run@main.py -> Box@<none> -",
            "run@main.py -> helper@precomposed.py direct",
            "run@main.py -> other@precomposed.py direct"
        ])
    }

    /// A compatibility character in a module's name reads as its NFKC form: `\u{FB01}le` names `file.py`, not the
    /// file whose name spells the ligature, which no Python import can name.
    func testACompatibilityCharacterNamesTheModuleOfItsNFKCForm() throws {
        let report = try PathTwins.analyze([
            Self.module("\u{FB01}le.py", returning: 1),
            Self.module("file.py", returning: 2),
            Self.caller(in: "main.py", importing: "\u{FB01}le")
        ])

        XCTAssertEqual(Self.edges(in: report), [
            "run@main.py -> Box.work@file.py receiver",
            "run@main.py -> Box@<none> -",
            "run@main.py -> helper@file.py direct",
            "run@main.py -> other@file.py direct"
        ])
    }

    /// A relative import climbs from its importer's package and then names the file its NFKC form spells.
    func testARelativeDecomposedImportReachesThePrecomposedSibling() throws {
        let report = try PathTwins.analyze([
            Self.module("pkg/\(decomposed).py", returning: 1),
            Self.module("pkg/\(precomposed).py", returning: 2),
            (
                "pkg/main.py",
                "from .\(decomposed) import Box, helper\n\n\ndef run():\n    pass\n",
                "from .\(decomposed) import Box, helper\n\n\ndef run():\n    Box().work()\n    helper()\n"
            )
        ])

        XCTAssertEqual(Self.edges(in: report), [
            "run@pkg/main.py -> Box.work@pkg/caf\\u{e9}.py receiver",
            "run@pkg/main.py -> Box@<none> -",
            "run@pkg/main.py -> helper@pkg/caf\\u{e9}.py direct"
        ])
    }

    /// Each dotted name of an imported package path reads in its NFKC form: `import cafe\u{301}.sub` reaches the
    /// module under the precomposed folder, through the package path and through a constructed value.
    func testADottedDecomposedImportReachesThePrecomposedPackage() throws {
        let report = try PathTwins.analyze([
            ("\(decomposed)/__init__.py", "", "\n"),
            ("\(precomposed)/__init__.py", "", "\n"),
            Self.module("\(decomposed)/sub.py", returning: 1),
            Self.module("\(precomposed)/sub.py", returning: 2),
            (
                "main.py",
                "import \(decomposed).sub\n\n\ndef run():\n    pass\n",
                "import \(decomposed).sub\n\n\ndef run():\n    \(decomposed).sub.Box().work()\n"
                    + "    \(decomposed).sub.helper()\n"
            )
        ])

        XCTAssertEqual(Self.edges(in: report), [
            "run@main.py -> Box.work@precomposed/sub.py receiver",
            "run@main.py -> Box@<none> -",
            "run@main.py -> helper@precomposed/sub.py direct"
        ])
    }

    // MARK: Standard modules

    /// A decorator imported from a module whose name spells a compatibility character is the standard one that the
    /// name's NFKC form names: `\u{FF46}unctools` is `functools`, so what a call through either cached property
    /// calls is the value the property holds, not its method.
    func testACompatibilityCharacterNamesTheStandardDecoratorsModule() throws {
        let report = try analyzeMembers([
            ("lib.py", .python, "", """
            from \u{FF46}unctools import cached_property
            import \u{FF46}unctools
            class Holder:
                @cached_property
                def make(self):
                    return lambda: "callable from imported cached property"
                @\u{FF46}unctools.cached_property
                def build(self):
                    return lambda: "callable from cached property"
                def plain(self): return "method"
            """),
            ("use.py", .python, "", """
            from lib import Holder
            def run_make(): return Holder().make()
            def run_build(): return Holder().build()
            def run_plain(): return Holder().plain()
            """)
        ])

        XCTAssertEqual(
            try pr53Edges(
                report, callers: ["run_make", "run_build", "run_plain"], members: ["make", "build", "plain"]
            ),
            ["run_build -> ?build", "run_make -> ?make", "run_plain -> Holder.plain @ lib.py"]
        )
    }

    // MARK: Support

    /// The edges from `run`, as `PathTwins.edges(in:from:)` describes them, with each non-ASCII scalar spelled
    /// `\u{hex}`, so that two spellings of one path differ in an assertion wherever they are in the path: Swift's
    /// `String` equality takes `pkg/caf\u{e9}.py` and `pkg/cafe\u{301}.py` for one string.
    private static func edges(in report: RevisionFlowDeltaReport) -> [String] {
        PathTwins.edges(in: report, from: "run").map { edge in
            edge.unicodeScalars.map { $0.isASCII ? String($0) : "\\u{\(String($0.value, radix: 16))}" }.joined()
        }
    }

    /// A module whose class `Box` has a method `work()`, and whose functions `helper()` and `other()`, each return 0
    /// and then the version.
    private static func module(_ path: String, returning version: Int) -> (path: String, old: String, new: String) {
        let text = { (value: Int) in
            "class Box:\n    def work(self):\n        return \(value)\n\n\ndef helper():\n    return \(value)\n"
                + "\n\ndef other():\n    return \(value)\n"
        }
        return (path, text(0), text(version))
    }

    /// A file whose `run()` comes to call `Box().work()` and `helper()` from the module, through `from … import`, and
    /// `other()` through the module's name, through `import`.
    private static func caller(in path: String, importing module: String) -> (path: String, old: String, new: String) {
        let imports = "import \(module)\nfrom \(module) import Box, helper\n\n\n"
        return (
            path,
            imports + "def run():\n    pass\n",
            imports + "def run():\n    Box().work()\n    helper()\n    \(module).other()\n"
        )
    }
}
