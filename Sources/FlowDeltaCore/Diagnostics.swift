import Foundation

public enum DiagnosticSeverity: String, Codable, CaseIterable, Sendable {
    case information
    case warning
    case error
}

public enum DiagnosticCode: String, Codable, CaseIterable, Sendable {
    case partialParse
    case resourceLimit
    case unsupportedConstruct
    case internalInvariant
}

public struct AnalysisDiagnostic: Codable, Hashable, Sendable, Identifiable {
    public let id: StableID
    public let severity: DiagnosticSeverity
    public let code: DiagnosticCode
    public let message: String
    public let path: String?
    public let range: SourceRange?

    public init(
        severity: DiagnosticSeverity,
        code: DiagnosticCode,
        message: String,
        path: String? = nil,
        range: SourceRange? = nil
    ) {
        id = StableID(
            namespace: "diagnostic",
            components: [severity.rawValue, code.rawValue, path ?? "", message]
        )
        self.severity = severity
        self.code = code
        self.message = message
        self.path = path
        self.range = range
    }
}

public struct AnalysisLimits: Codable, Hashable, Sendable {
    public var maximumChangedFiles: Int
    public var maximumBlobBytes: Int
    public var maximumSyntaxNodesPerFile: Int
    public var maximumSyntaxNodesPerEntity: Int
    public var maximumFlowNodesPerFunction: Int
    public var maximumFlowEdgesPerFunction: Int

    public init(
        maximumChangedFiles: Int = 500,
        maximumBlobBytes: Int = 2 * 1024 * 1024,
        maximumSyntaxNodesPerFile: Int = 100_000,
        maximumSyntaxNodesPerEntity: Int = 10000,
        maximumFlowNodesPerFunction: Int = 500,
        maximumFlowEdgesPerFunction: Int = 2000
    ) {
        self.maximumChangedFiles = maximumChangedFiles
        self.maximumBlobBytes = maximumBlobBytes
        self.maximumSyntaxNodesPerFile = maximumSyntaxNodesPerFile
        self.maximumSyntaxNodesPerEntity = maximumSyntaxNodesPerEntity
        self.maximumFlowNodesPerFunction = maximumFlowNodesPerFunction
        self.maximumFlowEdgesPerFunction = maximumFlowEdgesPerFunction
    }

    public static let `default` = AnalysisLimits()

    /// The deepest nesting of syntax nodes a file may have, counting its root as depth 1. Parsing a file with deeper
    /// nesting fails with `SourceSyntaxParserError.nestingLimitExceeded`, which the analysis reports as the file's
    /// `.resourceLimit` error; the other files are still analyzed.
    ///
    /// Many passes over a syntax tree recurse once per level, so the limit bounds their stack use whatever the input:
    /// at the limit an unoptimized build needs at most 4 MB of stack and an optimized one at most 1 MB, and the
    /// analyses run on threads with 16 MB. Hand-written code nests less: among some 44,000 Swift, Python, Go,
    /// TypeScript and JavaScript files, the deepest, a 130-line Go string concatenation, nests 142 levels, and the
    /// deepest Swift file 57. Each call nests a Swift argument four levels deeper, so 58 nested calls stay within the
    /// limit. Only generated tables nest deeper, and all but one of those found also exceed the default
    /// `maximumSyntaxNodesPerFile`. A full JSON report nests about twice as deep as its deepest syntax tree and JSON
    /// allows 512 levels, so a deeper limit would leave files that analyze but whose report cannot be written. The
    /// limit is a constant rather than a field because the stacks it protects do not grow with it.
    public static let maximumSyntaxDepth = 240
}
