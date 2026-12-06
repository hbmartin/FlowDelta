@testable import FlowDeltaCore
import XCTest

final class PR42ScriptResolutionTests: XCTestCase {
    func testIIFEExportsDoNotBorrowFileLevelValuesBehindLocalBindings() throws {
        let report = try analyzeMembers([
            ("whole.js", .javascript, "", """
            function legacy() {}
            function modern() {}
            (() => { const legacy = modern; module.exports = legacy; })();
            """),
            ("object.js", .javascript, "", """
            function legacy() {}
            function modern() {}
            (() => { const legacy = modern; module.exports = { legacy, alias: legacy, visible: modern }; })();
            """),
            ("use.js", .javascript, "", """
            const whole = require('./whole');
            const { legacy: shorthand, alias, visible } = require('./object');
            function run() { whole(); shorthand(); alias(); visible(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), [
            "run -> ?alias - added", "run -> ?shorthand - added", "run -> ?whole - added", "run -> modern direct added"
        ])
    }

    func testIIFEDefaultsObserveArgumentsAndTheParameterScope() throws {
        let report = try analyzeMembers([
            ("omitted.js", .javascript, "", """
            function prior() {}
            function replacement() {}
            module.exports = prior;
            ((value = (module.exports = replacement)) => { if (false) { var module; } })();
            """),
            ("present.js", .javascript, "", """
            function prior() {}
            function replacement() {}
            module.exports = prior;
            ((value = (module.exports = replacement)) => {})(1);
            """),
            ("undefined.js", .javascript, "", """
            function prior() {}
            function replacement() {}
            module.exports = prior;
            ((value = (module.exports = replacement)) => {})(undefined);
            """),
            ("parameter.js", .javascript, "", """
            function prior() {}
            function replacement() {}
            module.exports = prior;
            ((module, value = (module.exports = replacement)) => {})({});
            """),
            ("use.js", .javascript, "", """
            const omitted = require('./omitted');
            const present = require('./present');
            const absent = require('./undefined');
            const parameter = require('./parameter');
            function useOmitted() { omitted(); }
            function usePresent() { present(); }
            function useUndefined() { absent(); }
            function useParameter() { parameter(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["useOmitted", "usePresent", "useUndefined", "useParameter"]), [
            "useOmitted -> ?omitted - added",
            "useParameter -> prior direct added",
            "usePresent -> prior direct added",
            "useUndefined -> ?absent - added"
        ])
    }

    func testIIFEDistinguishesHoistedAndBlockScopedModuleNames() throws {
        let report = try analyzeMembers([
            ("hoisted.js", .javascript, "", """
            function keep() {}
            function decoy() {}
            module.exports = keep;
            (() => { if (false) { var module; } module = {}; module.exports = decoy; })();
            """),
            ("block.js", .javascript, "", """
            function actual() {}
            function decoy() {}
            (() => {
                { const module = {}; module.exports = decoy; }
                module.exports = actual;
            })();
            """),
            ("use.js", .javascript, "", """
            const hoisted = require('./hoisted');
            const block = require('./block');
            function useHoisted() { hoisted(); }
            function useBlock() { block(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["useHoisted", "useBlock"]), [
            "useBlock -> actual direct added", "useHoisted -> keep direct added"
        ])
    }

    func testESMPropertyFallbackIgnoresLocalsButRespectsRealCommonJSWrites() throws {
        let report = try analyzeMembers([
            ("esm.mjs", .javascript, "", "const exports = {}; export function entry() {}"),
            ("detached.js", .javascript, "", "exports = {}; exports.entry = decoy; export function entry() {}"),
            ("mixed.js", .javascript, "", "export function entry() {} module.exports = unknown();"),
            ("use.js", .javascript, "", """
            const { entry } = require('./esm.mjs');
            const { entry: detached } = require('./detached');
            const { entry: mixed } = require('./mixed');
            function useESM() { entry(); }
            function useDetached() { detached(); }
            function useMixed() { mixed(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["useESM", "useDetached", "useMixed"]), [
            "useDetached -> entry direct added", "useESM -> entry direct added", "useMixed -> ?mixed - added"
        ])
    }

    func testCallbackEffectsFollowCapturedBindingsAndBranchTargets() throws {
        let report = try analyzeMembers([("run.ts", .typescript, "", """
        class Slow { charge() {} }
        class Fast { charge() {} }
        function shadowCaller() {
            let item = new Slow();
            function swap() { item = new Fast(); }
            { let item = new Slow(); swap(); item.charge(); }
            item.charge();
        }
        function agree(flag) {
            let item = new Slow();
            function swap() { item = new Fast(); }
            let callback = swap;
            if (flag) { callback = swap; }
            callback();
            item.charge();
        }
        function different(flag) {
            let item = new Slow();
            let callback = () => {};
            if (flag) { callback = () => { item = new Fast(); }; }
            callback();
            item.charge();
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["agree", "different", "shadowCaller"]).filter {
            $0.contains("charge")
        }, [
            "agree -> ?charge - added", "different -> ?charge - added",
            "shadowCaller -> ?charge - added", "shadowCaller -> Slow.charge receiver added"
        ])
    }

    func testCallbackAssignedInsideLoopAffectsItsNextIteration() throws {
        let report = try analyzeMembers([("run.js", .javascript, "", """
        class Slow { charge() {} }
        class Fast { charge() {} }
        function invoked(flag) {
            let item = new Slow();
            let callback;
            while (flag) {
                item.charge();
                callback = () => { item = new Fast(); };
                callback();
            }
        }
        function uninvoked(flag) {
            let item = new Slow();
            let callback;
            while (flag) {
                item.charge();
                callback = () => { item = new Fast(); };
            }
        }
        function breakBeforeCall(flag) {
            let item = new Slow();
            const callback = () => { item = new Fast(); };
            while (flag) {
                item.charge();
                break;
                callback();
            }
        }
        function breakBeforeBackEdge(flag) {
            let item = new Slow();
            let callback = () => {};
            while (flag) {
                item.charge();
                callback();
                callback = () => { item = new Fast(); };
                break;
            }
        }
        function carried(flag) {
            let item = new Slow();
            let callback = () => {};
            while (flag) {
                item.charge();
                callback();
                callback = () => { item = new Fast(); };
            }
        }
        """)])
        let callers: Set = ["invoked", "uninvoked", "carried", "breakBeforeCall", "breakBeforeBackEdge"]
        XCTAssertEqual(callEdges(in: report, from: callers).filter { $0.contains("charge") }, [
            "breakBeforeBackEdge -> Slow.charge receiver added",
            "breakBeforeCall -> Slow.charge receiver added",
            "carried -> ?charge - added",
            "invoked -> ?charge - added",
            "uninvoked -> Slow.charge receiver added"
        ])
    }
}
