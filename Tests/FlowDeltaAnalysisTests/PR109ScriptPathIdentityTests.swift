@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// A TypeScript or Python module that each spelling of a folder holds is a module of its own: an import relative to
/// one spelling reaches the file of that spelling, and a call through a value of a type it imports reaches that
/// type's method, though the other spelling's file declares a type of the same name with a method of the same name.
final class PR109ScriptPathIdentityTests: XCTestCase {
    // MARK: TypeScript

    /// `new Box().work()` in each spelling's `main.ts` reaches the `work()` of the `Box` that its own `./box` declares.
    func testATypeScriptReceiverCallReachesTheMethodOfItsOwnSpelling() throws {
        let report = try analyzeTwins { folder, version in
            [
                Self.scriptBox(in: folder, returning: version),
                (
                    "\(folder)/main.ts",
                    "import { Box } from './box'\nexport function run() {}\n",
                    "import { Box } from './box'\nexport function run() { new Box().work() }\n"
                )
            ]
        }

        XCTAssertEqual(PathTwins.edges(in: report, from: "run"), [
            "run@decomposed/main.ts -> Box.work@decomposed/box.ts receiver",
            "run@decomposed/main.ts -> Box@<none> -",
            "run@precomposed/main.ts -> Box.work@precomposed/box.ts receiver",
            "run@precomposed/main.ts -> Box@<none> -"
        ])
    }

    /// A parameter typed with the `Box` that each spelling's `./box` exports reaches that `Box`'s `work()`.
    func testATypeScriptParameterReachesTheMethodOfItsOwnSpelling() throws {
        let report = try analyzeTwins { folder, version in
            [
                Self.scriptBox(in: folder, returning: version),
                (
                    "\(folder)/main.ts",
                    "import { Box } from './box'\nexport function run(b: Box) {}\n",
                    "import { Box } from './box'\nexport function run(b: Box) { b.work() }\n"
                )
            ]
        }

        XCTAssertEqual(PathTwins.edges(in: report, from: "run"), [
            "run@decomposed/main.ts -> Box.work@decomposed/box.ts receiver",
            "run@precomposed/main.ts -> Box.work@precomposed/box.ts receiver"
        ])
    }

    /// Classes declared at one offset of a function in the files at both spellings of one path are two classes, so a
    /// call through each one's instance reaches its own method.
    func testAFunctionLocalClassIsAClassOfItsOwnFile() throws {
        let report = try analyzeTwins { folder, version in
            [(
                "\(folder)/make.ts",
                "export function run() {\n  class Box { work() { return 0 } }\n  return new Box()\n}\n",
                "export function run() {\n  class Box { work() { return \(version) } }\n  return new Box().work()\n}\n"
            )]
        }

        XCTAssertEqual(PathTwins.edges(in: report, from: "run"), [
            "run@decomposed/make.ts -> Box.work@decomposed/make.ts receiver",
            "run@decomposed/make.ts -> Box@<none> -",
            "run@precomposed/make.ts -> Box.work@precomposed/make.ts receiver",
            "run@precomposed/make.ts -> Box@<none> -"
        ])
    }

    // MARK: Python

    /// `Box().work()` in each spelling's `main.py` reaches the `work()` of the `Box` that its own `.box` declares.
    func testAPythonReceiverCallReachesTheMethodOfItsOwnSpelling() throws {
        let report = try analyzeTwins { folder, version in
            [
                Self.pythonBox(in: folder, returning: version),
                (
                    "\(folder)/main.py",
                    "from .box import Box\n\n\ndef run():\n    pass\n",
                    "from .box import Box\n\n\ndef run():\n    Box().work()\n"
                )
            ]
        }

        XCTAssertEqual(PathTwins.edges(in: report, from: "run"), [
            "run@decomposed/main.py -> Box.work@decomposed/box.py receiver",
            "run@decomposed/main.py -> Box@<none> -",
            "run@precomposed/main.py -> Box.work@precomposed/box.py receiver",
            "run@precomposed/main.py -> Box@<none> -"
        ])
    }

    /// A parameter annotated with the `Box` that each spelling's `.box` declares reaches that `Box`'s `work()`, which
    /// only a file that imports the other spelling's module could name.
    func testAPythonParameterReachesTheMethodOfItsOwnSpelling() throws {
        let report = try analyzeTwins { folder, version in
            [
                Self.pythonBox(in: folder, returning: version),
                (
                    "\(folder)/main.py",
                    "from .box import Box\n\n\ndef run(b: Box):\n    pass\n",
                    "from .box import Box\n\n\ndef run(b: Box):\n    b.work()\n"
                )
            ]
        }

        XCTAssertEqual(PathTwins.edges(in: report, from: "run"), [
            "run@decomposed/main.py -> Box.work@decomposed/box.py receiver",
            "run@precomposed/main.py -> Box.work@precomposed/box.py receiver"
        ])
    }

    // MARK: Support

    /// The analyzed report of the files that `files` lists for each spelling of the folder `café`, the decomposed one
    /// first, with the version 1 for it and 2 for the precomposed one.
    private func analyzeTwins(
        _ files: (_ folder: String, _ version: Int) -> [(path: String, old: String, new: String)]
    ) throws -> RevisionFlowDeltaReport {
        try PathTwins.analyze(files(PathTwins.decomposed, 1) + files(PathTwins.precomposed, 2))
    }

    /// A `box.ts` in the folder whose class `Box` has a method `work()` that returns 0, and then the version.
    private static func scriptBox(
        in folder: String,
        returning version: Int
    ) -> (path: String, old: String, new: String) {
        (
            "\(folder)/box.ts",
            "export class Box {\n  work() { return 0 }\n}\n",
            "export class Box {\n  work() { return \(version) }\n}\n"
        )
    }

    /// A `box.py` in the folder whose class `Box` has a method `work()` that returns 0, and then the version.
    private static func pythonBox(
        in folder: String,
        returning version: Int
    ) -> (path: String, old: String, new: String) {
        (
            "\(folder)/box.py",
            "class Box:\n    def work(self):\n        return 0\n",
            "class Box:\n    def work(self):\n        return \(version)\n"
        )
    }
}
