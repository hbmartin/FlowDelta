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

/// The last names of the types that the analyzed files declare, extend or declare members in, on either side and by
/// family (`MemberIndex.typePath(of:)`), with and without those that only test paths declare: whether a variable is
/// named after a type that a caller in or outside tests can name. `MemberIndex.resolve(type:in:)` then says which
/// type the name means where the caller is.
struct DeclaredTypeNames {
    /// The names by family, with those that only test paths declare (index 1) or without them (index 0).
    private let names: [[MemberFamily: Set<String>]]

    init(_ entities: [SourceEntity]) {
        var production: [MemberFamily: Set<String>] = [:]
        var all: [MemberFamily: Set<String>] = [:]
        for entity in entities {
            guard let language = SourceLanguage(path: entity.path),
                  let name = MemberIndex.typePath(of: entity).last
            else { continue }
            all[MemberFamily(language), default: []].insert(name)
            if !SourcePathRole.isTest(entity.path) {
                production[MemberFamily(language), default: []].insert(name)
            }
        }
        names = [production, all]
    }

    /// Whether a type of the name is declared, by a declaration that a caller in or outside tests can see.
    func declares(_ name: String, family: MemberFamily, includingTests: Bool) -> Bool {
        names[includingTests ? 1 : 0][family]?.contains(name) == true
    }
}
