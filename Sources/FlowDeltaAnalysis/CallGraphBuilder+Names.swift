import FlowDeltaCore

extension CallResolver {
    /// Whether a member call through a variable that names no type says nothing about its callee by its name alone:
    /// a name of `MemberIndex.isCommon`, or one of `commonCallNames`, which standard library, Foundation and runtime
    /// collections, strings, sequences, URLs, streams, locks and tasks share, and in Rust one of
    /// `rustCommonCallNames`. Names compare case-insensitively.
    static func isCommonCallName(_ name: String, family: MemberFamily) -> Bool {
        MemberIndex.isCommon(name) || commonCallNames.contains(name.lowercased())
            || family == .rust && rustCommonCallNames.contains(name)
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

    /// Method names, sorted, that Rust's standard `Option`, `Result`, iterators, slices, strings, maps, smart
    /// pointers and conversion traits declare, such as `items.iter()` or `value.unwrap()`.
    private static let rustCommonCallNames: Set<String> = [
        "all", "and_then", "any", "as_bytes", "as_deref", "as_mut", "as_ref", "as_slice", "as_str", "borrow",
        "borrow_mut", "bytes", "chain", "chars", "chunks", "clone", "cloned", "cmp", "collect", "contains_key",
        "copied", "count", "dedup", "default", "deref", "drain", "ends_with", "entry", "enumerate", "eq", "expect",
        "expect_err", "extend_from_slice", "filter_map", "find_map", "flat_map", "fmt", "fold", "for_each", "from",
        "get_mut", "get_or_insert_with", "hash", "inspect", "into", "into_inner", "into_iter", "is_empty", "is_err",
        "is_none", "is_ok", "is_some", "is_some_and", "iter", "iter_mut", "keys", "len", "lines", "map_err", "map_or",
        "map_or_else", "nth", "ok", "ok_or", "ok_or_else", "or_default", "or_else", "or_insert", "or_insert_with",
        "parse", "partial_cmp", "peekable", "position", "product", "push_str", "recv", "retain", "rev", "skip",
        "sort_by", "sort_by_key", "sort_unstable", "split_whitespace", "spawn", "starts_with", "step_by", "swap",
        "take", "to_lowercase", "to_owned", "to_string", "to_uppercase", "to_vec", "truncate", "try_from", "try_into",
        "unwrap", "unwrap_err", "unwrap_or", "unwrap_or_default", "unwrap_or_else", "values", "values_mut",
        "windows", "write_all", "write_fmt", "write_str", "zip"
    ]
}
