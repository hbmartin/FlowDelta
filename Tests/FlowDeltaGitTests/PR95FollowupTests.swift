import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #95: a Cargo manifest keeps the parts of a dotted key apart, so a quoted key that
/// holds a dot names one key, as Cargo reads it.
final class PR95FollowupTests: XCTestCase {
    /// `"edition.workspace"` is one key that Cargo does not know, so `edition = "2018"` beside it keeps the package at
    /// 2018. A dotted key or a `[package.edition]` table still inherits the workspace's edition.
    func testAQuotedKeyHoldingADotIsOneKey() {
        for literal in ["\"edition.workspace\" = true", "'edition.workspace' = true"] {
            let manifest = RustCargoManifest("[package]\nname = \"pkg\"\nedition = \"2018\"\n\(literal)")
            XCTAssertFalse(manifest.inheritsEdition, literal)
            XCTAssertEqual(manifest.edition, 2018, literal)
        }
        for inherited in [
            "[package]\nname = \"member\"\nedition.workspace = true",
            "[package]\nname = \"member\"\n[package.edition]\nworkspace = true",
            "package.name = \"member\"\npackage.edition.workspace = true"
        ] {
            var manifest = RustCargoManifest(inherited)
            XCTAssertTrue(manifest.inheritsEdition, inherited)
            manifest.inheritedEdition = 2018
            XCTAssertEqual(manifest.edition, 2018, inherited)
        }
    }
}
