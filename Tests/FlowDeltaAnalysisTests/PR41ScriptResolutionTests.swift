@testable import FlowDeltaCore
import XCTest

final class PR41ScriptResolutionTests: XCTestCase {
    func testScriptLoopReadsAccountForBackEdgesAndFreshTargets() throws {
        let report = try analyzeMembers([("run.js", .javascript, "", """
        class Slow { charge() {} }
        class Fast { charge() {} }
        class Order { ship() {} }
        function backEdge(flag) {
            let item = new Slow();
            while (flag) { item.charge(); item = new Fast(); }
        }
        function sameType(flag) {
            let item = new Slow();
            for (; flag; item = new Slow()) { item.charge(); }
        }
        function incrementBackEdge(flag) {
            let item = new Slow();
            for (; flag; item = new Fast()) { item.charge(); }
        }
        function fresh(orders) {
            for (const order of orders) order.ship();
        }
        function freshVar(orders) {
            for (var order of orders) order.ship();
        }
        function reassigned() {
            let order = new Order();
            order = lookup();
            order.ship();
        }
        """)])
        XCTAssertEqual(callEdges(
            in: report, from: ["backEdge", "sameType", "incrementBackEdge", "fresh", "freshVar", "reassigned"]
        ).filter { $0.contains("charge") || $0.contains("ship") }, [
            "backEdge -> ?charge - added",
            "fresh -> Order.ship receiver added",
            "freshVar -> Order.ship receiver added",
            "incrementBackEdge -> ?charge - added",
            "reassigned -> ?ship - added",
            "sameType -> Slow.charge receiver added"
        ])
    }

    func testInvokedCallbacksInvalidateOnlyTheirCapturesAndKeepDeclaredHints() throws {
        let report = try analyzeMembers([("run.ts", .typescript, "", """
        class Slow { charge() {} }
        class Fast { charge() {} }
        function inline() {
            let item = new Slow();
            once(() => { item = new Fast(); });
            item.charge();
        }
        function named() {
            let item = new Slow();
            function assign() { item = new Fast(); }
            assign();
            item.charge();
        }
        function boundCallback() {
            let item = new Slow();
            const assign = () => { item = new Fast(); };
            once(assign);
            item.charge();
        }
        function dormant() {
            let item = new Slow();
            const assign = () => { item = new Fast(); };
            item.charge();
        }
        function shadow() {
            let item = new Slow();
            once(item => { item = new Fast(); });
            item.charge();
        }
        function typed() {
            let item: Slow = new Slow();
            once(() => { item = substitute(); });
            item.charge();
        }
        """)])
        XCTAssertEqual(callEdges(
            in: report, from: ["inline", "named", "boundCallback", "dormant", "shadow", "typed"]
        ).filter { $0.contains("charge") }, [
            "boundCallback -> ?charge - added",
            "dormant -> Slow.charge receiver added",
            "inline -> ?charge - added",
            "named -> ?charge - added",
            "shadow -> Slow.charge receiver added",
            "typed -> Slow.charge receiver added"
        ])
    }

    func testScriptFieldConstructorsRespectParametersAndLocalShadows() throws {
        let report = try analyzeMembers([("run.ts", .typescript, "", """
        class Panel { draw() {} }
        class Parameter {
            constructor(Panel: any) { this.panel = new Panel(); }
            visit() { this.panel.draw(); }
        }
        class Local {
            constructor() {
                const Panel = factory();
                this.panel = new Panel();
            }
            visit() { this.panel.draw(); }
        }
        class Verified {
            constructor() { this.panel = new Panel(); }
            visit() { this.panel.draw(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Parameter.visit", "Local.visit", "Verified.visit"]), [
            "Local.visit -> ?draw - added",
            "Parameter.visit -> ?draw - added",
            "Verified.visit -> Panel.draw receiver added"
        ])
    }

    func testScriptClassAndInstanceCallsUseTheirOwnMethods() throws {
        let report = try analyzeMembers([("run.ts", .typescript, "", """
        class Service {
            static start() {}
            run() {}
        }
        function typed(value: Service) { value.start(); value.run(); }
        function constructed() { const value = new Service(); value.start(); value.run(); }
        function classOnly() { Service.start(); Service.run(); }
        class StaticService { run() {} }
        class Holder {
            service = new Service();
            start = this.service.run();
            static service = new StaticService();
            static finish = this.service.run();
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["typed", "constructed", "classOnly"]).filter {
            $0.contains("start") || $0.contains("run ")
        }, [
            "classOnly -> ?run - added",
            "classOnly -> Service.start receiver added",
            "constructed -> ?start - added",
            "constructed -> Service.run receiver added",
            "typed -> ?start - added",
            "typed -> Service.run receiver added"
        ])
        let holder = try XCTUnwrap(report.entityChanges.compactMap(\.new).first { $0.name == "Holder" })
        let index = MemberIndex(files: report.files)
        let reads = try XCTUnwrap(index.reads(of: holder, side: .target))
        let types = reads.receivers["run", default: []].compactMap { receiver -> [String]? in
            guard case let .propertyType(scope) = receiver else { return nil }
            return scope.typePath
        }
        XCTAssertEqual(reads.receivers["run"]?.count, 2)
        XCTAssertEqual(types, [["Service"], ["StaticService"]])
    }

    func testScriptStaticAndInstanceFieldsCanShareAName() throws {
        let report = try analyzeMembers([("run.ts", .typescript, "", """
        class Box { static frame = 1; frame = 2; }
        function readType() { return Box.frame; }
        function readInstance(box: Box) { return box.frame; }
        """)])
        let box = try changedEntityID("Box", in: report)
        let reads = MemberReferences.references(in: report.files).filter { $0.member == "frame" }
        XCTAssertEqual(Set(reads.map(\.definer)), [box])
        XCTAssertEqual(Set(reads.map(\.user)), try [
            changedEntityID("readInstance", in: report),
            changedEntityID("readType", in: report)
        ])
    }

    func testRequireUsesObjectPropertiesAndExplicitRuntimeExports() throws {
        let report = try analyzeMembers([
            ("object.js", .javascript, "", """
            function foo() {}
            function bar() {}
            function attach() {}
            function hidden() {}
            module.exports = { foo, "alias": bar };
            module.exports.added = attach;
            """),
            ("uncertain.js", .javascript, "", """
            function foo() {}
            module.exports = { foo, ...document };
            """),
            ("esm.ts", .typescript, "", """
            function original() {}
            function hidden() {}
            export { original as entry };
            export type { hidden };
            """),
            ("types.ts", .typescript, "", """
            function Shape() {}
            export default interface Shape {}
            """),
            ("caller.js", .javascript, "", """
            const { foo, alias: renamed, added, hidden } = require('./object');
            const property = require('./object').alias;
            const { foo: uncertain } = require('./uncertain');
            const { entry, hidden: typeOnly } = require('./esm');
            const { default: shape } = require('./types');
            function run() {
                foo(); renamed(); added(); hidden(); property(); uncertain(); entry(); typeOnly(); shape();
            }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), [
            "run -> ?hidden - added", "run -> ?shape - added", "run -> ?typeOnly - added", "run -> ?uncertain - added",
            "run -> attach direct added", "run -> bar direct added", "run -> foo direct added",
            "run -> original direct added"
        ])
    }

    func testImmediatelyInvokedCommonJSWritesInvalidateEarlierExports() throws {
        let report = try analyzeMembers([
            ("replaced.js", .javascript, "", """
            function legacy() {}
            function modern() {}
            module.exports = legacy;
            (function() { module.exports = modern; })();
            """),
            ("dormant.js", .javascript, "", """
            function legacy() {}
            function modern() {}
            module.exports = legacy;
            function uncalled() { module.exports = modern; }
            ((module) => { module.exports = modern; })({});
            """),
            ("once.js", .javascript, "", """
            function modern() {}
            (() => { module.exports = modern; })();
            """),
            ("caller.js", .javascript, "", """
            const replaced = require('./replaced');
            const dormant = require('./dormant');
            const once = require('./once');
            function run() { replaced(); dormant(); once(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), [
            "run -> ?replaced - added", "run -> legacy direct added", "run -> modern direct added"
        ])
    }

    func testAmbientRecoveryAndDeclareExportPrecedence() throws {
        let report = try analyzeMembers([
            ("globals.d.ts", .typescript, "", "declare class Ambient { tap(): void; }\ntype Broken = ;"),
            ("broken-module.d.ts", .typescript, "", "declare class Private { tap(): void; }\nexport {"),
            ("barrel.d.ts", .typescript, "", """
            export declare class Widget { right(): void; }
            export * from './other';
            """),
            ("other.d.ts", .typescript, "", "export declare class Widget { wrong(): void; }"),
            ("use.ts", .typescript, "", """
            import { Widget } from './barrel';
            export function useAmbient(value: Ambient) { value.tap(); }
            export function cannotUsePrivate(value: Private) { value.tap(); }
            export function useBarrel(value: Widget) { value.right(); value.wrong(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["useAmbient", "cannotUsePrivate", "useBarrel"]), [
            "cannotUsePrivate -> ?tap - added", "useAmbient -> Ambient.tap receiver added",
            "useBarrel -> ?wrong - added", "useBarrel -> Widget.right receiver added"
        ])
    }
}
