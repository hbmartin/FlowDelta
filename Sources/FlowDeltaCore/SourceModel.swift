import Foundation

public enum SourceLanguage: String, Codable, CaseIterable, Sendable {
    case swift
    case typescript
    case javascript
    case python
    case go
    case rust

    public init?(path: String) {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "swift": self = .swift
        case "ts", "tsx", "mts", "cts": self = .typescript
        case "js", "jsx", "mjs", "cjs": self = .javascript
        case "py", "pyi": self = .python
        case "go": self = .go
        case "rs": self = .rust
        default: return nil
        }
    }

    public var displayName: String {
        switch self {
        case .swift: "Swift"
        case .typescript: "TypeScript"
        case .javascript: "JavaScript"
        case .python: "Python"
        case .go: "Go"
        case .rust: "Rust"
        }
    }

    // Whether FlowDelta builds def-use graphs, and so data context and data slices, for this language.
}

public struct SourceLocation: Codable, Hashable, Sendable, Comparable {
    public let utf8Offset: Int
    public let utf16Offset: Int
    public let line: Int
    public let utf16Column: Int

    public init(utf8Offset: Int, utf16Offset: Int, line: Int, utf16Column: Int) {
        precondition(utf8Offset >= 0)
        precondition(utf16Offset >= 0)
        precondition(line >= 0)
        precondition(utf16Column >= 0)
        self.utf8Offset = utf8Offset
        self.utf16Offset = utf16Offset
        self.line = line
        self.utf16Column = utf16Column
    }

    public static func < (lhs: SourceLocation, rhs: SourceLocation) -> Bool {
        lhs.utf16Offset < rhs.utf16Offset
    }
}

public struct SourceRange: Codable, Hashable, Sendable {
    public let start: SourceLocation
    public let end: SourceLocation

    public init(start: SourceLocation, end: SourceLocation) {
        precondition(start <= end)
        self.start = start
        self.end = end
    }

    public var utf8Range: Range<Int> {
        start.utf8Offset ..< end.utf8Offset
    }

    public var utf16Range: Range<Int> {
        start.utf16Offset ..< end.utf16Offset
    }

    public var isEmpty: Bool {
        start == end
    }

    public func contains(utf16Offset: Int) -> Bool {
        utf16Range.contains(utf16Offset)
    }
}

public struct RevisionIdentity: Codable, Hashable, Sendable {
    public let value: String

    public init(_ value: String) {
        self.value = value
    }
}

/// Source-derived data shared by copies of a snapshot, including an unsuccessful read.
final class SnapshotFactsCache<Facts: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Facts??

    @discardableResult
    func facts(compute: () -> Facts?) -> Facts? {
        lock.lock()
        defer { lock.unlock() }
        if let stored {
            return stored
        }
        let result = compute()
        stored = .some(result)
        return result
    }
}

public struct SourceSnapshot: Codable, Hashable, Sendable {
    public let path: String
    public let revision: RevisionIdentity
    public let language: SourceLanguage
    public let text: String
    /// The Go package's complete import path, when known from this revision's module.
    public let goPackageImportPath: String?
    /// Re-export statements from unchanged local modules reachable from this file's imports.
    package let scriptModuleReexports: [String: [MemberModuleImport]]?
    /// Sorted explicit local export names from unchanged modules, including names that hide a star re-export.
    package let scriptModuleExplicitExports: [String: [String]]?
    /// Public-to-local export names from unchanged modules. An empty map is known export metadata.
    package let scriptModuleLocalExports: [String: [String: String]]?
    let scriptFactsCache: SnapshotFactsCache<ScriptModuleFacts>?
    let swiftAliasesCache: SnapshotFactsCache<[MemberImports.SwiftAlias]>?
    let pythonFactsCache: SnapshotFactsCache<PythonPackageBindings>?
    package let rustRevisionContext: RustModules.RevisionContext?
    let rustFactsCache: SnapshotFactsCache<RustModules.FileFacts>?

    var scriptFacts: ScriptModuleFacts? {
        scriptFactsCache?.facts {
            MemberImports.scriptModuleFacts(in: text, language: language, path: path)
                ?? ScriptModuleFacts(scope: .uncertain)
        }
    }

    var swiftAliases: [MemberImports.SwiftAlias] {
        swiftAliasesCache?.facts { MemberImports.aliases(in: text) } ?? []
    }

    var pythonFacts: PythonPackageBindings? {
        pythonFactsCache?.facts { PythonPackageBindings(snapshot: self) }
    }

    package var rustFacts: RustModules.FileFacts? {
        rustFactsCache?.facts { RustModules.facts(in: text) }
    }

    public init(path: String, revision: RevisionIdentity, language: SourceLanguage, text: String) {
        self.init(path: path, revision: revision, language: language, text: text, goPackageImportPath: nil)
    }

    public init(
        path: String, revision: RevisionIdentity, language: SourceLanguage, text: String, goPackageImportPath: String?
    ) {
        self.init(
            path: path,
            revision: revision,
            language: language,
            text: text,
            goPackageImportPath: goPackageImportPath,
            scriptModuleReexports: nil
        )
    }

    package init(
        path: String,
        revision: RevisionIdentity,
        language: SourceLanguage,
        text: String,
        goPackageImportPath: String?,
        scriptModuleReexports: [String: [MemberModuleImport]]?,
        scriptModuleExplicitExports: [String: [String]]? = nil,
        scriptModuleLocalExports: [String: [String: String]]? = nil,
        rustRevisionContext: RustModules.RevisionContext? = nil
    ) {
        self.init(
            path: path,
            revision: revision,
            language: language,
            text: text,
            goPackageImportPath: goPackageImportPath,
            scriptModuleReexports: scriptModuleReexports,
            scriptModuleExplicitExports: scriptModuleExplicitExports,
            scriptModuleLocalExports: scriptModuleLocalExports,
            rustRevisionContext: rustRevisionContext,
            scriptFactsCache: MemberFamily(language) == .script ? SnapshotFactsCache() : nil,
            swiftAliasesCache: language == .swift ? SnapshotFactsCache() : nil,
            pythonFactsCache: language == .python ? SnapshotFactsCache() : nil,
            rustFactsCache: language == .rust ? SnapshotFactsCache() : nil
        )
    }

    private init(
        path: String,
        revision: RevisionIdentity,
        language: SourceLanguage,
        text: String,
        goPackageImportPath: String?,
        scriptModuleReexports: [String: [MemberModuleImport]]?,
        scriptModuleExplicitExports: [String: [String]]?,
        scriptModuleLocalExports: [String: [String: String]]?,
        rustRevisionContext: RustModules.RevisionContext?,
        scriptFactsCache: SnapshotFactsCache<ScriptModuleFacts>?,
        swiftAliasesCache: SnapshotFactsCache<[MemberImports.SwiftAlias]>?,
        pythonFactsCache: SnapshotFactsCache<PythonPackageBindings>?,
        rustFactsCache: SnapshotFactsCache<RustModules.FileFacts>?
    ) {
        self.path = path
        self.revision = revision
        self.language = language
        self.text = text
        self.goPackageImportPath = goPackageImportPath
        self.scriptModuleReexports = scriptModuleReexports
        self.scriptModuleExplicitExports = scriptModuleExplicitExports
        self.scriptModuleLocalExports = scriptModuleLocalExports
        self.rustRevisionContext = rustRevisionContext
        self.scriptFactsCache = scriptFactsCache
        self.swiftAliasesCache = swiftAliasesCache
        self.pythonFactsCache = pythonFactsCache
        self.rustFactsCache = rustFactsCache
    }

    package func with(
        scriptModuleReexports: [String: [MemberModuleImport]],
        scriptModuleExplicitExports: [String: [String]]? = nil,
        scriptModuleLocalExports: [String: [String: String]]? = nil
    ) -> Self {
        Self(
            path: path,
            revision: revision,
            language: language,
            text: text,
            goPackageImportPath: goPackageImportPath,
            scriptModuleReexports: scriptModuleReexports,
            scriptModuleExplicitExports: scriptModuleExplicitExports,
            scriptModuleLocalExports: scriptModuleLocalExports,
            rustRevisionContext: rustRevisionContext,
            scriptFactsCache: scriptFactsCache,
            swiftAliasesCache: swiftAliasesCache,
            pythonFactsCache: pythonFactsCache,
            rustFactsCache: rustFactsCache
        )
    }

    package func with(rustRevisionContext: RustModules.RevisionContext) -> Self {
        Self(
            path: path,
            revision: revision,
            language: language,
            text: text,
            goPackageImportPath: goPackageImportPath,
            scriptModuleReexports: scriptModuleReexports,
            scriptModuleExplicitExports: scriptModuleExplicitExports,
            scriptModuleLocalExports: scriptModuleLocalExports,
            rustRevisionContext: rustRevisionContext,
            scriptFactsCache: scriptFactsCache,
            swiftAliasesCache: swiftAliasesCache,
            pythonFactsCache: pythonFactsCache,
            rustFactsCache: rustFactsCache
        )
    }

    package var scriptDependencies: [MemberModuleImport] {
        guard let scriptFacts else { return [] }
        return scriptFacts.imports.map(\.0) + scriptFacts.reexports
    }

    private enum CodingKeys: String, CodingKey {
        case path, revision, language, text, goPackageImportPath
        case scriptModuleReexports, scriptModuleExplicitExports, scriptModuleLocalExports, rustRevisionContext
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            path: values.decode(String.self, forKey: .path),
            revision: values.decode(RevisionIdentity.self, forKey: .revision),
            language: values.decode(SourceLanguage.self, forKey: .language),
            text: values.decode(String.self, forKey: .text),
            goPackageImportPath: values.decodeIfPresent(String.self, forKey: .goPackageImportPath),
            scriptModuleReexports: values.decodeIfPresent(
                [String: [MemberModuleImport]].self,
                forKey: .scriptModuleReexports
            ),
            scriptModuleExplicitExports: values.decodeIfPresent(
                [String: [String]].self,
                forKey: .scriptModuleExplicitExports
            ),
            scriptModuleLocalExports: values.decodeIfPresent(
                [String: [String: String]].self,
                forKey: .scriptModuleLocalExports
            ),
            rustRevisionContext: values.decodeIfPresent(RustModules.RevisionContext.self, forKey: .rustRevisionContext)
        )
    }

    /// Two snapshots are equal when every field is, their paths byte for byte, as git tells files apart.
    public static func == (lhs: SourceSnapshot, rhs: SourceSnapshot) -> Bool {
        ExactPath.isSame(lhs.path, as: rhs.path) && lhs.revision == rhs.revision && lhs.language == rhs.language && lhs
            .text == rhs.text
            && lhs.goPackageImportPath == rhs.goPackageImportPath && lhs.scriptModuleReexports == rhs
            .scriptModuleReexports && lhs.scriptModuleExplicitExports == rhs.scriptModuleExplicitExports
            && lhs.scriptModuleLocalExports == rhs.scriptModuleLocalExports
            && lhs.rustRevisionContext == rhs.rustRevisionContext
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(ExactPath(path))
        hasher.combine(revision)
        hasher.combine(language)
        hasher.combine(text)
        hasher.combine(goPackageImportPath)
        hasher.combine(scriptModuleReexports)
        hasher.combine(scriptModuleExplicitExports)
        hasher.combine(scriptModuleLocalExports)
        hasher.combine(rustRevisionContext)
    }
}

public struct FileComparison: Codable, Hashable, Sendable {
    public let old: SourceSnapshot?
    public let new: SourceSnapshot?
    /// The file's unified diff from `old` to `new` with no context lines, as `git diff -U0` prints it, or nil when it
    /// is unknown. FlowDeltaGit's `GitUnifiedDiffCommand` builds the git commands `GitCLIRevisionProvider` makes it
    /// with.
    ///
    /// The source gutter (`FlowSourceMarks`), the stack planner's hunk alignment and affected ranges read it so:
    ///
    /// - It is this file's diff. `GitCLIRevisionProvider` keeps only the file's own patch, which a host can do with
    ///   `GitUnifiedDiffCommand.patch(in:path:oldPath:)`.
    /// - Each hunk is a header, `@@ -<old start>[,<old count>] +<new start>[,<new count>] @@` with 1-based lines, a
    ///   count of 1 when it is left out and a span of no lines starting at the line before it, followed by the hunk's
    ///   `-` and `+` lines, and any `\ No newline at end of file`.
    /// - A hunk has no context lines. Each hunk's span is read as changed from its first line to its last, so a context
    ///   line in it would read as changed.
    /// - File headers are optional, so a diff of hunks alone works, and every hunk in it is the file's. When `---` and
    ///   `+++` lines name paths, as `UnifiedDiffParser` reads them, only the hunks of the patches that name the file
    ///   are read, as `UnifiedFilePatch.hunks(in:oldPath:newPath:)` gives them: the gutter, the patches whose path is
    ///   its side's; the stack planner and affected ranges, the patches whose `---` path is `old`'s or whose `+++`
    ///   path is `new`'s. When no patch names the file, every hunk is read as its. Other lines outside hunks, such as
    ///   `diff --git`, `index` and mode lines, are skipped.
    /// - An empty diff, or one without hunks, marks no lines in the gutter; the stack planner keeps such a file whole,
    ///   as one hunk.
    ///
    /// Nil leaves the changed lines unknown: the gutter marks only the lines of the file's function changes, the stack
    /// planner treats the whole file as one hunk and reports `missingUnifiedDiff`, and affected ranges take no lines
    /// from it. The gutter, the stack planner and affected ranges read a diff with a hunk header that does not parse as
    /// nil, and the planner reports `malformedUnifiedDiff` instead.
    public let unifiedDiff: String?

    public init(old: SourceSnapshot?, new: SourceSnapshot?, unifiedDiff: String? = nil) {
        precondition(old != nil || new != nil)
        self.old = old
        self.new = new
        self.unifiedDiff = unifiedDiff
    }

    public var path: String {
        new?.path ?? old?.path ?? ""
    }

    public var language: SourceLanguage {
        new?.language ?? old?.language ?? SourceLanguage(path: path) ?? .swift
    }
}

public struct RevisionComparison: Codable, Hashable, Sendable {
    public let base: RevisionIdentity
    public let target: RevisionIdentity
    public let files: [FileComparison]

    public init(base: RevisionIdentity, target: RevisionIdentity, files: [FileComparison]) {
        self.base = base
        self.target = target
        // Files sort by path as strings do, and two spellings of one path, such as a precomposed and a decomposed
        // accent, by their bytes.
        self.files = files.sorted { ExactPath.precedes($0.path, $1.path) }
    }
}
