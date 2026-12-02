/// The wording of conflict preview prompts.
///
/// A prompt says what each branch does and what to check, in plain words. It points at code to read together and
/// never states how the merge turns out, so it avoids words such as "conflict", "breaks", "safe" and "will".
enum ConflictPrompt {
    /// The most characters of code a prompt quotes; longer code ends in "…".
    static let codeLimit = 60

    /// `text` on one line as a code span, cut to `codeLimit` characters.
    static func code(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let cut = line.count > codeLimit ? line.prefix(codeLimit - 1) + "…" : line
        return FlowWalkthrough.code(cut)
    }

    static func sameStatement(left: ConflictUnit, right: ConflictUnit, function: String) -> String {
        let place = "in \(code(function))"
        switch (left.kind, right.kind) {
        case (.added, .added):
            return "Both branches add code at the same place \(place): \(code(left.label)) on the left and "
                + "\(code(right.label)) on the right. Check their order and the combined result."
        case (.modified, .modified):
            return "Both branches change \(code(left.label)) \(place). Check the combined result."
        case (.removed, .removed):
            return "Both branches remove \(code(left.label)) \(place). Check the combined result."
        case (.removed, _):
            return "The left branch removes \(code(left.label)) \(place), and the right branch changes it. "
                + "Check which version to keep."
        default:
            return "The right branch removes \(code(right.label)) \(place), and the left branch changes it. "
                + "Check which version to keep."
        }
    }

    /// Describes both branches renaming the declaration `name`, to `left` and `right`.
    static func bothRename(_ name: String, left: String, right: String) -> String {
        guard left != right else {
            return "Both branches rename \(code(name)) to \(code(left)). Check the combined result."
        }
        return "Both branches rename \(code(name)): to \(code(left)) on the left and \(code(right)) on the right. "
            + "Check which name to keep."
    }

    static func removedFunction(by remover: ConflictBranch?, function: String) -> String {
        guard let remover else {
            return "Both branches remove \(code(function)). Check the combined result."
        }
        let other = remover.other
        return "\(capitalized(remover.phrase)) removes \(code(function)), and \(other.phrase) changes it. Check "
            + "whether \(other.phrase)'s changes are still needed."
    }

    /// Describes a data confluence: `definition` on `branch` sets `symbol`, which `use` on the other branch reads
    /// directly or through the `through` symbols.
    static func dataConfluence(
        _ branch: ConflictBranch,
        definition: ConflictUnit,
        use: ConflictUnit,
        symbol: String,
        through: [String],
        function: String
    ) -> String {
        let reads = through.isEmpty ? "which reads it"
            : "which depends on it through \(through.map(code).joined(separator: ", "))"
        let closing = if use.kind == .removed {
            "Check the combined result."
        } else if definition.kind == .removed {
            "Check where \(code(use.label)) gets \(code(symbol)) from now."
        } else {
            "Check \(code(use.label)) with the new \(code(symbol))."
        }
        return "In \(code(function)), \(branch.phrase) \(verb(definition)) \(code(definition.label)), which sets "
            + "\(code(symbol)), and \(branch.other.phrase) \(verb(use)) \(code(use.label)), \(reads). \(closing)"
    }

    /// Describes a control confluence: `decision` on `branch` decides whether `dependent` on the other branch runs.
    static func controlConfluence(
        _ branch: ConflictBranch,
        decision: ConflictUnit,
        dependent: ConflictUnit,
        function: String
    ) -> String {
        let closing = dependent.kind == .removed ? "Check the combined result."
            : "Check when \(code(dependent.label)) runs with both changes."
        return "In \(code(function)), \(branch.phrase) \(verb(decision)) the decision \(code(decision.label)), and "
            + "\(branch.other.phrase) \(verb(dependent)) \(code(dependent.label)), which runs depending on it. "
            + closing
    }

    /// Describes a call interference: `branch` changes, renames or removes `callee`, and the other branch adds or
    /// changes the call `call` in `caller`.
    static func callInterference(
        _ branch: ConflictBranch,
        callee: ConflictCallee,
        callAdded: Bool,
        call: String,
        caller: String
    ) -> String {
        let action = callAdded ? "adds" : "changes"
        let site = "in \(code(caller)): \(code(call))"
        let other = branch.other.phrase
        switch callee.change {
        case .changed:
            return "\(capitalized(branch.phrase)) changes what \(code(callee.name)) does, and \(other) \(action) a "
                + "call to it \(site). Check that the call still gets what it expects."
        case .removed:
            return "\(capitalized(branch.phrase)) removes \(code(callee.name)), and \(other) \(action) a call to it "
                + "\(site). Check where the call should go."
        case let .redeclared(changesBehavior):
            let change = changesBehavior ? " and what it does" : ""
            let expects = changesBehavior ? " and still gets what it expects" : ""
            return "\(capitalized(branch.phrase)) changes the declaration of \(code(callee.name))\(change), and "
                + "\(other) \(action) a call to it \(site). Check that the call matches the new declaration\(expects)."
        case let .renamed(newName):
            return "\(capitalized(branch.phrase)) renames \(code(callee.name)) to \(code(newName)), and \(other) "
                + "\(action) a call to \(code(callee.name)) \(site). Check which name the call uses."
        }
    }

    static func bothAdd(qualifiedName: String, path: String) -> String {
        "Both branches add \(code(qualifiedName)) to \(code(path)). Check whether the two versions duplicate each "
            + "other or need combining."
    }

    /// Describes a textual overlap on the zero-based base `lines`.
    static func textualOverlap(lines: ClosedRange<Int>, path: String, function: String?) -> String {
        let span = lines.count == 1 ? "line \(lines.lowerBound + 1)"
            : "lines \(lines.lowerBound + 1)–\(lines.upperBound + 1)"
        let scope = function.map { " in \(code($0))" } ?? ""
        return "Both branches edit \(span) of \(code(path))\(scope). Check how the edits combine."
    }

    private static func verb(_ unit: ConflictUnit) -> String {
        switch unit.kind {
        case .added: "adds"
        case .modified: "changes"
        case .removed: "removes"
        }
    }

    private static func capitalized(_ phrase: String) -> String {
        phrase.prefix(1).uppercased() + phrase.dropFirst()
    }
}
