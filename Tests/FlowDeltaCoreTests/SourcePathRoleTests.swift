import FlowDeltaCore
import XCTest

/// Which repository paths hold tests rather than production code.
final class SourcePathRoleTests: XCTestCase {
    func testATestDirectoryMakesEveryFileInItATest() {
        let paths = [
            "Tests/FlowDeltaUITests/GraphAccessibilityTestSupport.swift",
            "tests/fixtures/data.json",
            "pkg/test/helpers.go",
            "src/__tests__/frame.ts",
            "src/__mocks__/api.js",
            "internal/testdata/input.go",
            "app/spec/models/user.rb",
            "web/specs/cart.js",
            "Sources/FlowDeltaCoreTests/Model.swift",
            "Packages/Kit/UnitTests/Helpers.swift"
        ]
        for path in paths {
            XCTAssertTrue(SourcePathRole.isTest(path), path)
        }
    }

    func testATestFileNameMakesTheFileATest() {
        let paths = [
            "pkg/frame_test.go",
            "lib/test_frame.py",
            "lib/frame_test.py",
            "conftest.py",
            "src/frame.test.ts",
            "src/frame.test.tsx",
            "src/frame.spec.js",
            "src/a.b.spec.mjs",
            "Sources/Kit/FrameTests.swift",
            "src/cart/tests.rs",
            "src/cart_test.rs",
            "src/cart_tests.rs",
            "tests/integration.rs"
        ]
        for path in paths {
            XCTAssertTrue(SourcePathRole.isTest(path), path)
        }
    }

    func testNearMissesAreProduction() {
        let paths = [
            "Sources/Testing/Frame.swift",
            "Sources/Spectrum/Bands.swift",
            "contest.py",
            "latest.go",
            "lib/testing.py",
            "lib/attest_frame.py",
            "src/test.ts",
            "src/frame.test",
            "src/frame.testing.ts",
            "src/spec.ts",
            "Sources/Kit/FrameTests.ts",
            "Sources/Kit/FrameTest.swift",
            "Sources/Contests/Score.swift",
            "Sources/Test/Score.swift",
            "Tests",
            "Sources/Kit/Tests.md.swift",
            "src/contests.rs",
            "src/testing.rs",
            ""
        ]
        for path in paths {
            XCTAssertFalse(SourcePathRole.isTest(path), path)
        }
    }

    func testOnlyDirectoriesCountAsTestDirectories() {
        XCTAssertFalse(SourcePathRole.isTest("Sources/Kit/test"))
        XCTAssertFalse(SourcePathRole.isTest("Sources/Kit/specs"))
        XCTAssertTrue(SourcePathRole.isTest("Sources/Kit/test/Frame.swift"))
    }

    func testLeadingAndRepeatedSeparatorsAreIgnored() {
        XCTAssertTrue(SourcePathRole.isTest("./Tests/Frame.swift"))
        XCTAssertTrue(SourcePathRole.isTest("/repo/tests//frame.py"))
        XCTAssertFalse(SourcePathRole.isTest("/repo/Sources//frame.py"))
    }
}
