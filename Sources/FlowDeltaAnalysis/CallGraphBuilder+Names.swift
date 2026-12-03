import FlowDeltaCore

extension CallResolver {
    /// Whether a member call through a variable that names no type says nothing about its callee by its name alone:
    /// a name of `MemberIndex.isCommon`, or one of `commonCallNames`, which standard library, Foundation and runtime
    /// collections, strings, sequences, URLs, streams, locks and tasks share. Names compare case-insensitively.
    static func isCommonCallName(_ name: String) -> Bool {
        MemberIndex.isCommon(name) || commonCallNames.contains(name.lowercased())
    }

    /// Whether an argument label is a preposition or another label that the common calls of many types share, such
    /// as `to` in `move(to:)` or `contentsOf` in `append(contentsOf:)`, and so says nothing about the callee.
    static func isCommonCallLabel(_ label: String) -> Bool {
        commonCallLabels.contains(label)
    }

    private static let commonCallLabels: Set<String> = [
        "after", "as", "at", "before", "by", "contentsOf", "for", "forKey", "from", "in", "into", "of", "on",
        "options", "separator", "through", "to", "upTo", "where", "while", "with"
    ]

    /// Method names, lowercased and sorted, that a call through an untyped variable most often makes on a standard
    /// type rather than on one the analyzed files declare, such as `seen.insert(x)` on a `Set` or `path.move(to:)`
    /// on a `Path`.
    private static let commonCallNames: Set<String> = [
        "add", "addobserver", "allsatisfy", "append", "appending", "appendingpathcomponent", "assign", "async",
        "asyncafter", "call", "cancel", "catch", "clear", "close", "compactmap", "compare", "components", "concat",
        "connect", "contains", "copy", "decode", "delete", "disconnect", "dispatch", "do", "done", "drop", "dropfirst",
        "droplast", "emit", "encode", "endswith", "entries", "enumerated", "every", "exec", "execute", "extend",
        "fetch", "filter", "finally", "find", "findindex", "first", "firstindex", "flatmap", "flush", "foreach",
        "format", "formintersection", "formsymmetricdifference", "formunion", "get", "handle", "has", "hasprefix",
        "hassuffix", "includes", "index", "indexof", "insert", "intersection", "invoke", "isdisjoint", "issubset",
        "issuperset", "join", "joined", "last", "lastindex", "layout", "load", "lock", "log", "lower", "lowercased",
        "map", "match", "max", "merge", "min", "move", "next", "notify", "observe", "open", "partition", "pop",
        "popfirst", "poplast", "post", "prefix", "process", "push", "read", "receive", "reduce", "reload", "remove",
        "removeall", "removefirst", "removelast", "removevalue", "replace", "replaceall", "replacesubrange",
        "replacing", "reservecapacity", "reset", "resume", "reversed", "run", "save", "scan", "seek", "send", "set",
        "setdefault", "shuffled", "signal", "sink", "slice", "some", "sort", "sorted", "splice", "split", "start",
        "startswith", "stop", "strip", "subscribe", "subtracting", "suffix", "sum", "suspend", "sync", "test", "then",
        "trim", "trimmingcharacters", "union", "unlock", "update", "updatevalue", "upper", "uppercased", "valueof",
        "wait", "with", "write"
    ]
}

/// The full paths of the types that the analyzed files declare, extend or declare members in, on either side and by
/// family, such as `["FooView", "Coordinator"]` for `FooView.Coordinator` however a declaration spells it, so that two
/// nested types of the same name stay apart. `MemberIndex.typePath(of:)` and `resolve(type:in:)` read the same paths
/// for member reads; this type keeps the call graph's reading in one place until the two share it.
struct TypePaths {
    /// The paths by last name and family, with those that only test paths declare (index 1) or without them
    /// (index 0).
    private let paths: [[MemberFamily: [String: Set<[String]>]]]

    init(_ entities: [SourceEntity]) {
        var production: [MemberFamily: [String: Set<[String]>]] = [:]
        var all: [MemberFamily: [String: Set<[String]>]] = [:]
        for entity in entities {
            guard let language = SourceLanguage(path: entity.path) else { continue }
            let isType = entity.kind == .type || entity.kind == .typeExtension
            let path = Self.normalized(entity.resolvedContainerPath + (isType ? [entity.name] : []))
            guard let last = path.last else { continue }
            all[MemberFamily(language), default: [:]][last, default: []].insert(path)
            if !SourcePathRole.isTest(entity.path) {
                production[MemberFamily(language), default: [:]][last, default: []].insert(path)
            }
        }
        paths = [production, all]
    }

    /// A container path with each dotted name split into its parts and generic arguments dropped, such as
    /// `["FooView", "Coordinator"]` for `["FooView.Coordinator"]`.
    static func normalized(_ path: [String]) -> [String] {
        path.flatMap { name in
            name.split(separator: ".").map { String($0.prefix { $0 != "<" }) }
        }
    }

    /// Whether a type of the name is declared, by a path that a caller in or outside tests can see.
    func declares(_ name: String, family: MemberFamily, includingTests: Bool) -> Bool {
        paths[includingTests ? 1 : 0][family]?[name] != nil
    }

    /// Whether a type of the name can hold a callee for a caller in or outside tests: any type for a caller in tests,
    /// and for another caller any but one that only test paths declare or declare members in.
    func isVisible(_ name: String, family: MemberFamily, includingTests: Bool) -> Bool {
        guard !includingTests, let last = Self.normalized([name]).last else { return true }
        return declares(last, family: family, includingTests: false)
            || !declares(last, family: family, includingTests: true)
    }

    /// The path of the type that `type`, such as `["Coordinator"]`, names from inside the types `scope`: the
    /// innermost type around the caller whose path ends in `type`; else the innermost declared path of `type` inside
    /// one of those types or at the top level; else the only declared path that ends in `type`.
    func path(of type: [String], from scope: [String], family: MemberFamily, includingTests: Bool) -> [String]? {
        // The declared paths that end in the type's last name.
        guard let last = type.last, let declared = paths[includingTests ? 1 : 0][family]?[last] else { return nil }
        for length in stride(from: scope.count, through: type.count, by: -1)
            where scope[..<length].suffix(type.count).elementsEqual(type)
        {
            return Array(scope[..<length])
        }
        for length in stride(from: scope.count, through: 0, by: -1) {
            let path = Array(scope[..<length]) + type
            if declared.contains(path) {
                return path
            }
        }
        let matches = declared.filter { $0.count > type.count && $0.suffix(type.count).elementsEqual(type) }
        return matches.count == 1 ? matches.first : nil
    }
}
