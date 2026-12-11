import FlowDeltaCore
import Foundation
import XCTest

final class PR61FollowupTests: XCTestCase {
    func testRootAliasSelectsTheModuleBeforeLookingForAnExport() throws {
        let report = try fixture("RootAliasSelectsTheModuleBeforeLookingForAnExport", files: [
            ("lib/db.ts", .typescript),
            ("app/lib/db.ts", .typescript),
            ("app/use.ts", .typescript)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["named", "namespace"], members: ["query"]),
            [
                "named -> ?query",
                "namespace -> ?query"
            ]
        )
    }

    func testSwiftSpecialTypeSpellingsAndMultilineAliases() throws {
        let report = try fixture("SwiftSpecialTypeSpellingsAndMultilineAliases", files: [
            ("Escaped.swift", .swift),
            ("Aliases.swift", .swift)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["escaped", "multiline"], members: ["hit", "work"]),
            [
                "escaped -> ?hit",
                "multiline -> ?work"
            ]
        )
    }

    func testIteratorOperationsRespectRequestOrderAndAllocationIdentity() throws {
        let report = try fixture("IteratorOperationsRespectRequestOrderAndAllocationIdentity", files: [
            ("use.js", .javascript)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: [
                    "closeUnstarted",
                    "droppingPending",
                    "enumerateProperties",
                    "helperReturn",
                    "inlineReturn",
                    "returnInTry",
                    "throwUnstarted",
                    "twoFactoryIndependentPositions",
                    "twoFactoryInstances"
                ],
                members: ["charge"]
            ),
            [
                "closeUnstarted -> Slow.charge @ use.js",
                "droppingPending -> Fast.charge @ use.js",
                "enumerateProperties -> Slow.charge @ use.js",
                "helperReturn -> Slow.charge @ use.js",
                "inlineReturn -> Slow.charge @ use.js",
                "returnInTry -> Slow.charge @ use.js",
                "throwUnstarted -> Slow.charge @ use.js",
                "twoFactoryIndependentPositions -> Fast.charge @ use.js",
                "twoFactoryInstances -> ?charge"
            ]
        )
    }

    func testIteratorResumesIncludeTheSavedAndNestedYields() throws {
        let report = try fixture("IteratorResumesIncludeTheSavedAndNestedYields", files: [
            ("use.js", .javascript)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["nestedSettled", "nestedUncertain", "topLevelSettled"],
                members: ["charge"]
            ),
            [
                "nestedSettled -> ?charge",
                "nestedUncertain -> ?charge",
                "topLevelSettled -> ?charge"
            ]
        )
    }

    func testIteratorReturnsAndForAwaitTrackTheirOwnValuesAndScopes() throws {
        let report = try fixture("IteratorReturnsAndForAwaitTrackTheirOwnValuesAndScopes", files: [
            ("use.js", .javascript)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: [
                    "cleanupFactory",
                    "cleanupLocalFactory",
                    "emptyForAwait",
                    "makeReturnLogical",
                    "makeReturnLogicalAnd",
                    "nestedForAwait"
                ],
                members: ["charge"]
            ),
            [
                "cleanupFactory -> ?charge",
                "cleanupLocalFactory -> ?charge",
                "emptyForAwait -> Fast.charge @ use.js",
                "makeReturnLogical -> ?charge",
                "makeReturnLogicalAnd -> ?charge",
                "nestedForAwait -> Slow.charge @ use.js"
            ]
        )
    }

    func testPythonJoinsKeepAnnotationBindingsAndAllowUnknownCallbacks() throws {
        let report = try fixture("PythonJoinsKeepAnnotationBindingsAndAllowUnknownCallbacks", files: [
            ("first.py", .python),
            ("other.py", .python),
            ("join_case.py", .python),
            ("callbacks.py", .python)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["branch_constructor", "join_control", "known_callable", "unknown_callable", "unknown_else"],
                members: ["hit"]
            ),
            [
                "branch_constructor -> ?hit",
                "join_control -> Widget.hit @ first.py",
                "known_callable -> A.hit @ callbacks.py",
                "unknown_callable -> ?hit",
                "unknown_else -> ?hit"
            ]
        )
    }

    func testPythonGeneratorEffectsFollowIterationAndManagerLifetime() throws {
        let report = try fixture("PythonGeneratorEffectsFollowIterationAndManagerLifetime", files: [
            ("managers.py", .python),
            ("wrapped_generator.py", .python),
            ("higher_order.py", .python)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: [
                    "after_cleanup_precise",
                    "callback_shadow",
                    "default_shadow",
                    "inside_cleanup",
                    "never_entered",
                    "saved_async_manager",
                    "saved_manager",
                    "via_cache",
                    "via_identity",
                    "via_lru"
                ],
                members: ["hit"]
            ),
            [
                "after_cleanup_precise -> ?hit",
                "callback_shadow -> ?hit",
                "default_shadow -> ?hit",
                "inside_cleanup -> A.hit @ managers.py",
                "never_entered -> A.hit @ managers.py",
                "saved_async_manager -> ?hit",
                "saved_manager -> ?hit",
                "via_cache -> ?hit",
                "via_identity -> ?hit",
                "via_lru -> ?hit"
            ]
        )
    }

    func testPythonIteratorExceptionsUseReachableBackedges() throws {
        let report = try fixture("PythonIteratorExceptionsUseReachableBackedges", files: [
            ("loop_target.py", .python)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "run_destructured", "run_early_exit"], members: ["hit"]),
            [
                "run -> ?hit",
                "run_destructured -> ?hit",
                "run_early_exit -> A.hit @ loop_target.py"
            ]
        )
    }

    func testPythonPropertiesAreRecognizedByDecoratorOrigin() throws {
        let report = try fixture("PythonPropertiesAreRecognizedByDecoratorOrigin", files: [
            ("props.py", .python)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["aliased_property", "local_method", "plain_method"], members: ["hit"]),
            [
                "aliased_property -> ?hit",
                "local_method -> Local.hit @ props.py",
                "plain_method -> Plain.hit @ props.py"
            ]
        )
    }

    func testPythonMethodChainsTreatReboundAnnotationsAsUnknown() throws {
        let report = try fixture("PythonMethodChainsTreatReboundAnnotationsAsUnknown", files: [
            ("initial.py", .python),
            ("replacement.py", .python),
            ("models.py", .python),
            ("use.py", .python)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["annotated_alias"], members: ["close"]),
            [
                "annotated_alias -> ?close"
            ]
        )
    }

    func testPythonFactoryDecoratorsRespectWildcardAndEarlierBindings() throws {
        let report = try fixture("PythonFactoryDecoratorsRespectWildcardAndEarlierBindings", files: [
            ("__init__.py", .python),
            ("helpers.py", .python),
            ("late.py", .python),
            ("late_use.py", .python),
            ("wild.py", .python),
            ("wild_use.py", .python)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["late_make", "wild_plain"], members: ["save"]),
            [
                "late_make -> ?save",
                "wild_plain -> ?save"
            ]
        )
    }

    func testPythonRecoveryRetainsIntactModuleRebindings() throws {
        let report = try analyzeMembers([
            ("models.py", .python, "", """
            class Base:
                def save(self): pass

            class Child(Base):
                pass

            class Conditional(Base):
                pass

            class Unchanged(Base):
                pass

            Child = None
            if flag:
                Conditional = None

            def local():
                Unchanged = None

            def broken(:
                pass
            """),
            ("use.py", .python, "", """
            from models import Child, Conditional, Unchanged

            def changed():
                Child().save()

            def conditional():
                Conditional().save()

            def unchanged():
                Unchanged().save()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["changed", "conditional", "unchanged"], members: ["save"]),
            [
                "changed -> ?save",
                "conditional -> ?save",
                "unchanged -> Base.save @ models.py"
            ]
        )
    }

    private func fixture(_ name: String, files: [(String, SourceLanguage)]) throws -> RevisionFlowDeltaReport {
        let root = try XCTUnwrap(Bundle.module.resourceURL).appendingPathComponent("Fixtures/PR61/" + name)
        return try analyzeMembers(files.map { path, language in
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            return (path, language, "", source)
        })
    }
}
