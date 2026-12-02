import Foundation

/// The refactorings FlowDelta's entity matching can report, in PyRef's vocabulary.
public enum PyRefRefactoring {
    public enum Kind: String, CaseIterable, Sendable {
        case renameMethod = "Rename Method"
        case moveMethod = "Move Method"
        case addParameter = "Add Parameter"
        case removeParameter = "Remove Parameter"
        case changeParameter = "Change/Rename Parameter"

        /// The metric name prefix, such as `renameMethod`.
        var metricName: String {
            switch self {
            case .renameMethod: "renameMethod"
            case .moveMethod: "moveMethod"
            case .addParameter: "addParameter"
            case .removeParameter: "removeParameter"
            case .changeParameter: "changeParameter"
            }
        }
    }

    /// What a detection and an oracle row must agree on to match. Parameter changes match on the method, not on
    /// the parameter names, because the oracle writes several parameters in one row.
    public struct Key: Hashable, Sendable {
        public let kind: Kind
        /// The repository-relative Python file the method was in.
        public let file: String
        /// The method's name, before a rename.
        public let method: String
        /// A rename's new name or a move's target file; nil for parameter changes.
        public let detail: String?

        public init(kind: Kind, file: String, method: String, detail: String?) {
            self.kind = kind
            self.file = file
            self.method = method
            self.detail = detail
        }
    }

    /// The key a description states, in PyRef's words or in the Python-adapted RefactoringMiner's, or nil when this
    /// reader does not understand it.
    static func key(kind: Kind, description: String) -> Key? {
        let lines = description.split(separator: "\n", maxSplits: 1).map(String.init)
        guard lines.count == 2, let file = pythonFile(inLocation: lines[0]) else { return nil }
        let statement = lines[1].trimmingCharacters(in: .whitespaces)
        return pyRefKey(kind: kind, file: file, statement: statement)
            ?? minerKey(kind: kind, file: file, statement: statement)
    }

    /// Reads `The method "f" is renamed to "g"` and the like.
    private static func pyRefKey(kind: Kind, file: String, statement: String) -> Key? {
        let method = #"^The method "([^"]+)""#
        let parameters = #"^The parameter\(s\) "[^"]*""#
        let inClass = #"(?: in the class "[^"]*")?\s*"#
        switch kind {
        case .renameMethod:
            let pattern = method + inClass + #"is renamed to "([^"]+)""#
            guard let found = captures(pattern, in: statement) else { return nil }
            return Key(kind: kind, file: file, method: found[0], detail: found[1])
        case .moveMethod:
            let ofClass = #"(?: of the class "[^"]*")?\s*"#
            let pattern = method + ofClass + #"in the file "([^"]+)"\s*is moved to the file "([^"]+)""#
            guard let found = captures(pattern, in: statement) else { return nil }
            return Key(kind: kind, file: found[1], method: found[0], detail: found[2])
        case .addParameter:
            let pattern = parameters + inClass + #"is/are added to the method "([^"]+)""#
            return captures(pattern, in: statement).map { Key(kind: kind, file: file, method: $0[0], detail: nil) }
        case .removeParameter:
            let pattern = parameters + #"\s*is/are removed from the method "([^"]+)""#
            return captures(pattern, in: statement).map { Key(kind: kind, file: file, method: $0[0], detail: nil) }
        case .changeParameter:
            let pattern = parameters + #" of the method "([^"]+)""# + inClass + "is/are changed"
            return captures(pattern, in: statement).map { Key(kind: kind, file: file, method: $0[0], detail: nil) }
        }
    }

    /// Reads `Rename Method\tpackage f(self C) : void renamed to package g(self C) : void in class org.m.C` and
    /// the like, where `org.` and the dotted module stand for the file.
    private static func minerKey(kind: Kind, file: String, statement: String) -> Key? {
        let callable = #"\S+ (\w+)\("#
        let parameter = #"\s+\S+ : .*? in method "# + callable
        switch kind {
        case .renameMethod:
            let pattern = #"^Rename Method\s+"# + callable + ".*? renamed to " + callable
            return captures(pattern, in: statement).map { Key(kind: kind, file: file, method: $0[0], detail: $0[1]) }
        case .moveMethod:
            let source = #"^Move Method\s+"# + callable + #".*? from class \S+ to "#
            let pattern = source + callable + #".* from class (\S+)$"#
            guard let found = captures(pattern, in: statement), let target = pythonFile(inModulePath: found[2]) else {
                return nil
            }
            return Key(kind: kind, file: file, method: found[0], detail: target)
        case .addParameter:
            return captures("^Add Parameter" + parameter, in: statement).map {
                Key(kind: kind, file: file, method: $0[0], detail: nil)
            }
        case .removeParameter:
            return captures("^Remove Parameter" + parameter, in: statement).map {
                Key(kind: kind, file: file, method: $0[0], detail: nil)
            }
        case .changeParameter:
            return nil
        }
    }

    /// `t/core/utils.py` from `org.t.core.utils.PyDummyClass2`: the module is the path before the first
    /// capitalized component, which names a class.
    private static func pythonFile(inModulePath path: String) -> String? {
        var components = path.split(separator: ".").map(String.init)
        guard components.first == "org" else { return nil }
        components.removeFirst()
        let module = components.prefix { !($0.first?.isUppercase ?? true) }
        return module.isEmpty ? nil : module.joined(separator: "/") + ".py"
    }

    /// The capture groups of the first match of `pattern` in `text`.
    private static func captures(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? Regex(pattern), let match = text.firstMatch(of: regex) else { return nil }
        return match.output.dropFirst().map { $0.substring.map(String.init) ?? "" }
    }

    /// `dit/npjdist.py` from `Location: dit/npjdist.py/JointDistribution`.
    private static func pythonFile(inLocation line: String) -> String? {
        guard line.hasPrefix("Location: "), let end = line.range(of: ".py") else { return nil }
        let start = line.index(line.startIndex, offsetBy: "Location: ".count)
        return String(line[start ..< end.upperBound])
    }
}

/// One row of PyRef's oracle CSV.
public struct PyRefRow: Hashable, Sendable {
    /// The repository's web URL, such as `https://github.com/dit/dit`.
    public let repository: String
    public let commit: String
    public let type: String
    /// `TP`, `CTP` (a true positive with a correction) or `FP`.
    public let validation: String
    /// What the row states, or nil when its type is not one FlowDelta reports or its description did not parse.
    public let key: PyRefRefactoring.Key?

    /// Reads a row keyed by the CSV's column names, or returns nil when its commit is not a commit URL.
    public init?(fields: [String: String]) {
        guard let url = fields["commit"]?.trimmingCharacters(in: .whitespaces),
              let marker = url.range(of: "/commit/")
        else { return nil }
        let commit = String(url[marker.upperBound...])
        guard commit.count == 40, commit.allSatisfy(\.isHexDigit) else { return nil }
        repository = String(url[..<marker.lowerBound])
        self.commit = commit.lowercased()
        type = fields["refactoring type"]?.trimmingCharacters(in: .whitespaces) ?? ""
        validation = fields["validation"]?.trimmingCharacters(in: .whitespaces) ?? ""
        key = PyRefRefactoring.Kind(rawValue: type).flatMap {
            PyRefRefactoring.key(kind: $0, description: fields["description"] ?? "")
        }
    }

    public var isSupportedType: Bool {
        PyRefRefactoring.Kind(rawValue: type) != nil
    }

    public var isTruePositive: Bool {
        validation == "TP" || validation == "CTP"
    }

    public var isFalsePositive: Bool {
        validation == "FP"
    }
}

/// The oracle's scored rows grouped by commit, in the order commits first appear.
struct PyRefOracle {
    struct Commit {
        let repository: String
        let commit: String
        var positives: Set<PyRefRefactoring.Key> = []
        var negatives: Set<PyRefRefactoring.Key> = []
    }

    var commits: [Commit] = []
    var rows = 0
    var scoredRows = 0
    var unsupportedRows = 0
    var unparsedRows = 0

    init(csv text: String) {
        var index: [String: Int] = [:]
        for record in CSVReader.records(in: text) {
            guard let row = PyRefRow(fields: record) else { continue }
            rows += 1
            guard row.isSupportedType else {
                unsupportedRows += 1
                continue
            }
            guard let key = row.key, row.isTruePositive || row.isFalsePositive else {
                unparsedRows += 1
                continue
            }
            scoredRows += 1
            let id = "\(row.repository)/\(row.commit)"
            if index[id] == nil {
                index[id] = commits.count
                commits.append(Commit(repository: row.repository, commit: row.commit))
            }
            guard let position = index[id] else { continue }
            if row.isTruePositive {
                commits[position].positives.insert(key)
            } else {
                commits[position].negatives.insert(key)
            }
        }
    }
}
