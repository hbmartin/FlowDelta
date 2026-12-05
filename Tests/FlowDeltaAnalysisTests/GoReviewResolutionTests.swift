@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class GoReviewResolutionTests: XCTestCase {
    func testTypeSwitchAliasesResolveOnlyWithinTheirOwnCases() throws {
        let report = try analyzeMembers([
            ("config/config.go", .go, "", "package config\nfunc Validate() {}"),
            ("app/run.go", .go, "", """
            package app
            import "example.org/review/config"
            type Validator struct{}
            type Other struct{}
            func (Validator) Validate() {}
            func (Other) Validate() {}
            func Single(value any) {
                switch config := value.(type) {
                case Validator: config.Validate()
                case *Other: config.Validate()
                }
                config.Validate()
            }
            func Several(value interface{ Validate() }) {
                switch config := value.(type) {
                case Validator, Other: config.Validate()
                default: config.Validate()
                }
            }
            """)
        ], goPackages: ["config/config.go": "example.org/review/config"])

        XCTAssertEqual(callEdges(in: report, from: ["Single", "Several"]), [
            "Several -> ?Validate - added",
            "Single -> Other.Validate receiver added",
            "Single -> Validate direct added",
            "Single -> Validator.Validate receiver added"
        ])
    }

    func testTypeSwitchCaseAliasTakesPrecedenceOverItsInitializer() throws {
        let report = try analyzeMembers([("run.go", .go, "", """
        package app
        type Panel struct{}
        type Fallback struct{}
        func (Panel) Render() {}
        func (Fallback) Render() {}
        func Same(value interface { Render() }) {
            p := Fallback{}
            switch p := value; p := p.(type) {
            case Panel: p.Render()
            case *Panel, Fallback: p.Render()
            default: p.Render()
            }
            p.Render()
        }
        func Distinct(value any) {
            switch q := value; p := q.(type) {
            case Panel: p.Render()
            }
        }
        """)])

        XCTAssertEqual(callEdges(in: report, from: ["Distinct", "Same"]), [
            "Distinct -> Panel.Render receiver added",
            "Same -> ?Render - added",
            "Same -> Fallback.Render receiver added",
            "Same -> Panel.Render receiver added"
        ])
        let same = try changedEntityID("Same", in: report)
        let references = MemberReferences.references(in: report.files).filter {
            $0.user == same && $0.member == "Render"
        }
        XCTAssertEqual(Set(references.map(\.definer)), try [
            changedEntityID("Render", in: "Panel", of: report),
            changedEntityID("Render", in: "Fallback", of: report)
        ])
    }

    func testSameBlockShortDeclarationsPreserveParameterAndLocalTypes() throws {
        let report = try analyzeMembers([("run.go", .go, "", """
        package app
        type Server struct{}
        type Other struct{}
        func (Server) Launch() {}
        func (Other) Launch() {}
        func setup(s Server) (Server, error) { return s, nil }
        func Parameter(srv Server) { srv, err := setup(srv); _ = err; srv.Launch() }
        func Local() { srv := Server{}; srv, err := setup(srv); _ = err; srv.Launch() }
        func Shadow(srv Server) { { srv := Other{}; srv.Launch() } }
        """)])

        XCTAssertEqual(callEdges(in: report, from: ["Parameter", "Local", "Shadow"]).filter { $0.contains("Launch") }, [
            "Local -> Server.Launch receiver added",
            "Parameter -> Server.Launch receiver added",
            "Shadow -> Other.Launch receiver added"
        ])
        XCTAssertEqual(MemberReferences.references(in: report.files).filter { $0.member == "Launch" }.count, 3)
    }

    func testPromotionChoosesTheShallowestOwnerWithinThePackage() throws {
        let report = try analyzeMembers([
            ("app/base.go", .go, "", """
            package app
            type Base struct{}
            type Alternate struct{}
            func (Base) Render() {}
            func (Alternate) Render() {}
            """),
            ("app/panel.go", .go, "", """
            /* package misleading */
            package app
            type Panel struct{ Base }
            type Direct struct{ Base }
            type Ambiguous struct{ Base; Alternate }
            func (Direct) Render() {}
            func Run(p Panel) { p.Render() }
            func Own(p Direct) { p.Render() }
            """),
            ("foreign/panel.go", .go, "", """
            package foreign
            type Panel struct{}
            func (Panel) Render() {}
            """),
            ("app/external_test.go", .go, "", """
            // package misleading
            package app_test
            type Panel struct{}
            func (Panel) Render() {}
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["Own", "Run"]), [
            "Own -> Direct.Render receiver added",
            "Run -> Base.Render receiver added"
        ])
        let reader = try XCTUnwrap(report.entityChanges.compactMap(\.new).first { $0.name == "Run" })
        let index = MemberIndex(files: report.files)
        let scope = MemberScope(of: reader, family: .go, side: .target)
        XCTAssertNil(index.goMemberOwner("Render", receiver: ["Ambiguous"], scope: scope))
        let readerID = try changedEntityID("Run", in: report)
        let reference = try XCTUnwrap(MemberReferences.references(in: report.files).first { $0.user == readerID })
        XCTAssertEqual(reference.definer, try changedEntityID("Render", in: "Base", of: report))
    }

    func testTestFactoryResultsAreVisibleOnlyToTheirOwnPackageTests() throws {
        let report = try analyzeMembers([
            ("panel.go", .go, "", """
            package app
            type Panel struct{}
            func (Panel) Render() {}
            """),
            ("panel_test.go", .go, "", """
            package app
            func buildPanel() Panel { return Panel{} }
            func Internal() { p := buildPanel(); p.Render() }
            """),
            ("external_test.go", .go, "", """
            package app_test
            type ExternalPanel struct{}
            func (ExternalPanel) Render() {}
            func buildPanel() ExternalPanel { return ExternalPanel{} }
            func External() { p := buildPanel(); p.Render() }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["Internal", "External"]), [
            "External -> ExternalPanel.Render receiver added",
            "External -> buildPanel direct added",
            "Internal -> Panel.Render receiver added",
            "Internal -> buildPanel direct added"
        ])
        let names = MemberIndex(files: report.files).typeNames(on: .target)
        XCTAssertNil(names.goResult(of: "buildPanel", in: "panel.go"))
        XCTAssertEqual(names.goResult(of: "buildPanel", in: "panel_test.go"), "Panel")
        XCTAssertEqual(names.goResult(of: "buildPanel", in: "external_test.go"), "ExternalPanel")
    }

    func testGenericGoReceiversAndEmbeddedTypesResolveTheirMembers() throws {
        let report = try analyzeMembers([
            ("base.go", .go, "", """
            package app
            type Base[K, V any] struct{}
            func (Base[K, V]) Render() {}
            type Other struct{}
            func (Other) Paint() {}
            """),
            ("box.go", .go, "", """
            package app
            type Holder[K, V any] struct{}
            func (Holder[K, V]) Paint() {}
            func (b *Holder[K, V]) Show() { b.Paint() }
            func (b *Holder[K, V]) Shadow() { { b := Other{}; b.Paint() } }
            type Box struct{ Base[string, int] }
            type PointerBox struct{ *Base[int, int] }
            type Named struct{ field Base[int, string] }
            func Promoted(b Box) { b.Render() }
            func PromotedPointer(b PointerBox) { b.Render() }
            """)
        ])
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let edges = graph.edges.compactMap { edge -> String? in
            guard let caller = nodes[edge.caller], let callee = nodes[edge.callee], edge.resolution == .receiver
            else { return nil }
            return "\(caller.name) -> \(callee.name)"
        }
        XCTAssertEqual(Set(edges), [
            "*Holder[K, V].Show() -> Holder[K, V].Paint()",
            "*Holder[K, V].Shadow() -> Other.Paint()",
            "Promoted(b Box) -> Base[K, V].Render()",
            "PromotedPointer(b PointerBox) -> Base[K, V].Render()"
        ])
        let references = MemberReferences.references(in: report.files)
        XCTAssertEqual(references.count, 4)
        let reader = try XCTUnwrap(report.entityChanges.compactMap(\.new).first { $0.name == "Promoted" })
        let index = MemberIndex(files: report.files)
        let scope = MemberScope(of: reader, family: .go, side: .target)
        XCTAssertNil(index.goMemberOwner("Render", receiver: ["Named"], scope: scope))
    }
}
