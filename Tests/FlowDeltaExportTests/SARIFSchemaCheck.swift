import Foundation

/// The parts of the SARIF 2.1.0 JSON schema the SARIF export relies on, checked without fetching the schema.
///
/// The rules come from `sarif-schema-2.1.0.json` (OASIS, errata 01:
/// https://docs.oasis-open.org/sarif/sarif/v2.1.0/errata01/os/schemas/sarif-schema-2.1.0.json): a log requires
/// `version` ("2.1.0") and `runs`; a run requires `tool`, a tool `driver`, a tool component `name`, a reporting
/// descriptor `id`, a result `message`, a message `text` or `id`, a code flow at least one thread flow and a thread
/// flow at least one location; a physical location requires `artifactLocation` (or `address`) and a region
/// `startLine` (or an offset); lines and columns are at least 1; `level` and `columnKind` are enumerations;
/// `relatedLocations` are unique; `ruleIndex` and location `id` are at least -1; `partialFingerprints` are strings.
/// GitHub code scanning also needs a result's `locations` to hold at least one location.
struct SARIFSchemaCheck {
    private typealias Object = [String: Any]

    /// The rules found broken, each as `path: problem`.
    private(set) var problems: [String] = []

    /// The rules `log` breaks, each as `path: problem`. Empty when it satisfies them all.
    static func violations(in log: Any) -> [String] {
        var check = SARIFSchemaCheck()
        check.check(log: log)
        return check.problems
    }

    private mutating func fail(_ path: String, _ problem: String) {
        problems.append("\(path): \(problem)")
    }

    private mutating func check(log: Any) {
        guard let log = log as? Object else { return fail("$", "not an object") }
        if log["version"] as? String != "2.1.0" {
            fail("$.version", "must be 2.1.0")
        }
        if log["$schema"] != nil, !(log["$schema"] is String) {
            fail("$.$schema", "must be a string")
        }
        guard let runs = log["runs"] as? [Object] else { return fail("$.runs", "required array") }
        for (index, run) in runs.enumerated() {
            check(run: run, path: "$.runs[\(index)]")
        }
    }

    private mutating func check(run: Object, path: String) {
        guard let driver = (run["tool"] as? Object)?["driver"] as? Object else {
            return fail(path, "tool.driver is required")
        }
        if !(driver["name"] is String) {
            fail("\(path).tool.driver", "name is required")
        }
        let rules = driver["rules"] as? [Object] ?? []
        let ruleIDs = rules.map { $0["id"] as? String }
        if ruleIDs.contains(nil) || Set(ruleIDs).count != rules.count {
            fail("\(path).tool.driver.rules", "every rule needs a unique id")
        }
        for (index, rule) in rules.enumerated() {
            checkLevel((rule["defaultConfiguration"] as? Object)?["level"], path: "\(path).rules[\(index)]")
        }
        if let kind = run["columnKind"], !["utf16CodeUnits", "unicodeCodePoints"].contains(kind as? String) {
            fail("\(path).columnKind", "not a column kind")
        }
        for (index, result) in (run["results"] as? [Object] ?? []).enumerated() {
            check(result: result, ruleIDs: ruleIDs, path: "\(path).results[\(index)]")
        }
    }

    private mutating func check(result: Object, ruleIDs: [String?], path: String) {
        checkMessage(result["message"], path: "\(path).message")
        checkLevel(result["level"], path: path)
        if let index = result["ruleIndex"] as? Int,
           index < -1 || (index >= 0 && ruleIDs.indices.contains(index) == false)
           || (index >= 0 && ruleIDs[index] != result["ruleId"] as? String)
        {
            fail("\(path).ruleIndex", "does not name ruleId")
        }
        let locations = result["locations"] as? [Object] ?? []
        if locations.isEmpty {
            fail("\(path).locations", "GitHub needs at least one")
        }
        let related = result["relatedLocations"] as? [Object] ?? []
        if Set(related.map { $0["id"] as? Int }).count != related.count {
            fail("\(path).relatedLocations", "not unique")
        }
        for (index, location) in locations.enumerated() {
            check(location: location, path: "\(path).locations[\(index)]")
        }
        for (index, location) in related.enumerated() {
            check(location: location, path: "\(path).relatedLocations[\(index)]")
        }
        for (index, flow) in (result["codeFlows"] as? [Object] ?? []).enumerated() {
            check(codeFlow: flow, path: "\(path).codeFlows[\(index)]")
        }
        if let fingerprints = result["partialFingerprints"],
           (fingerprints as? Object)?.values.allSatisfy({ $0 is String }) != true
        {
            fail("\(path).partialFingerprints", "values must be strings")
        }
    }

    private mutating func check(codeFlow: Object, path: String) {
        let threads = codeFlow["threadFlows"] as? [Object] ?? []
        if threads.isEmpty {
            fail(path, "needs a thread flow")
        }
        for thread in threads {
            let steps = thread["locations"] as? [Object] ?? []
            if steps.isEmpty {
                fail(path, "a thread flow needs a location")
            }
            for case let location as Object in steps.map({ $0["location"] }) {
                check(location: location, path: "\(path).location")
            }
        }
    }

    private mutating func check(location: Object, path: String) {
        if let id = location["id"] as? Int, id < -1 {
            fail("\(path).id", "below -1")
        }
        if let message = location["message"] {
            checkMessage(message, path: "\(path).message")
        }
        guard let physical = location["physicalLocation"] as? Object else { return }
        if !((physical["artifactLocation"] as? Object)?["uri"] is String) {
            fail(path, "physicalLocation.artifactLocation.uri is required here")
        }
        if let region = physical["region"] as? Object {
            check(region: region, path: "\(path).region")
        }
    }

    private mutating func check(region: Object, path: String) {
        guard let startLine = region["startLine"] as? Int else { return fail(path, "startLine is required") }
        for key in ["startLine", "startColumn", "endLine", "endColumn"] {
            if let value = region[key], (value as? Int).map({ $0 >= 1 }) != true {
                fail("\(path).\(key)", "below 1")
            }
        }
        let endLine = region["endLine"] as? Int ?? startLine
        let startColumn = region["startColumn"] as? Int ?? 1
        let endColumn = region["endColumn"] as? Int ?? Int.max
        if endLine < startLine || (endLine == startLine && endColumn < startColumn) {
            fail(path, "ends before it starts")
        }
    }

    private mutating func checkMessage(_ message: Any?, path: String) {
        guard let message = message as? Object else { return fail(path, "required") }
        if !(message["text"] is String), !(message["id"] is String) {
            fail(path, "needs text or id")
        }
    }

    private mutating func checkLevel(_ level: Any?, path: String) {
        if let level, !["none", "note", "warning", "error"].contains(level as? String) {
            fail("\(path).level", "not a level")
        }
    }
}
