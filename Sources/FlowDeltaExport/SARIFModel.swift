/// The SARIF 2.1.0 objects ``SARIFExporter`` writes, with only the properties it sets, named as the standard names
/// them. A nil property is left out of the JSON.
///
/// The properties follow the OASIS SARIF 2.1.0 standard and its JSON schema (``schema``).
public enum SARIF {
    /// The SARIF version a log declares.
    public static let version = "2.1.0"
    /// The JSON schema a log declares.
    public static let schema = "https://docs.oasis-open.org/sarif/sarif/v2.1.0/errata01/os/schemas/sarif-schema-2.1.0.json"

    /// A SARIF file: its schema (`$schema`), version and runs.
    public struct Log: Codable, Hashable, Sendable {
        public var schema: String
        public var version: String
        public var runs: [Run]

        init(schema: String, version: String, runs: [Run]) {
            self.schema = schema
            self.version = version
            self.runs = runs
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: SARIFLogKey.self)
            schema = try container.decode(String.self, forKey: .schema)
            version = try container.decode(String.self, forKey: .version)
            runs = try container.decode([Run].self, forKey: .runs)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: SARIFLogKey.self)
            try container.encode(schema, forKey: .schema)
            try container.encode(version, forKey: .version)
            try container.encode(runs, forKey: .runs)
        }
    }

    /// One analysis: the tool that ran, its results and how columns are counted.
    public struct Run: Codable, Hashable, Sendable {
        public var tool: Tool
        public var columnKind: ColumnKind?
        public var results: [Result]
        public var properties: [String: FlowDeltaJSONValue]?
    }

    /// How a region's columns are counted.
    public enum ColumnKind: String, Codable, Hashable, Sendable {
        case utf16CodeUnits
        case unicodeCodePoints
    }

    public struct Tool: Codable, Hashable, Sendable {
        public var driver: ToolComponent
    }

    /// The analysis tool and the rules it reports.
    public struct ToolComponent: Codable, Hashable, Sendable {
        public var name: String
        public var version: String?
        public var informationUri: String?
        public var rules: [ReportingDescriptor]?
    }

    /// A rule.
    public struct ReportingDescriptor: Codable, Hashable, Sendable {
        public var id: String
        public var name: String?
        public var shortDescription: MultiformatMessageString?
        public var fullDescription: MultiformatMessageString?
        public var defaultConfiguration: ReportingConfiguration?
    }

    public struct MultiformatMessageString: Codable, Hashable, Sendable {
        public var text: String
    }

    public struct ReportingConfiguration: Codable, Hashable, Sendable {
        public var level: Level?
    }

    /// A result's severity.
    public enum Level: String, Codable, Hashable, Sendable {
        case none
        case note
        case warning
        case error
    }

    /// One finding: its rule, message and where it is.
    public struct Result: Codable, Hashable, Sendable {
        public var ruleId: String?
        /// The rule's index in the driver's `rules`.
        public var ruleIndex: Int?
        public var level: Level?
        public var message: Message
        public var locations: [Location]?
        public var relatedLocations: [Location]?
        public var codeFlows: [CodeFlow]?
        /// Hashes that identify the result across revisions, keyed by hash name and version.
        public var partialFingerprints: [String: String]?
        public var properties: [String: FlowDeltaJSONValue]?
    }

    public struct Message: Codable, Hashable, Sendable {
        public var text: String
    }

    /// A place in a file and, optionally, the code element there.
    public struct Location: Codable, Hashable, Sendable {
        /// The location's number among a result's related locations, which messages can link to.
        public var id: Int?
        public var physicalLocation: PhysicalLocation?
        public var logicalLocations: [LogicalLocation]?
        public var message: Message?
        public var properties: [String: FlowDeltaJSONValue]?
    }

    public struct PhysicalLocation: Codable, Hashable, Sendable {
        public var artifactLocation: ArtifactLocation
        public var region: Region?
    }

    /// A file, by URI.
    public struct ArtifactLocation: Codable, Hashable, Sendable {
        /// The file's URI, or a URI reference relative to `uriBaseId`.
        public var uri: String
        /// The base a relative `uri` is resolved against, such as `%SRCROOT%`.
        public var uriBaseId: String?
    }

    /// Part of a file. Lines and columns are 1-based; `endColumn` is the column after the region's last character.
    public struct Region: Codable, Hashable, Sendable {
        public var startLine: Int
        public var startColumn: Int?
        public var endLine: Int?
        public var endColumn: Int?

        public init(startLine: Int, startColumn: Int? = nil, endLine: Int? = nil, endColumn: Int? = nil) {
            self.startLine = startLine
            self.startColumn = startColumn
            self.endLine = endLine
            self.endColumn = endColumn
        }
    }

    /// A code element, such as a function, by name.
    public struct LogicalLocation: Codable, Hashable, Sendable {
        public var name: String?
        public var fullyQualifiedName: String?
        public var kind: String?
    }

    /// A sequence of locations that shows how a result comes about.
    public struct CodeFlow: Codable, Hashable, Sendable {
        public var message: Message?
        public var threadFlows: [ThreadFlow]
    }

    public struct ThreadFlow: Codable, Hashable, Sendable {
        public var locations: [ThreadFlowLocation]
    }

    public struct ThreadFlowLocation: Codable, Hashable, Sendable {
        public var location: Location?
    }
}

/// The keys of a SARIF log, whose schema key is `$schema`.
private enum SARIFLogKey: String, CodingKey {
    case schema = "$schema"
    case version
    case runs
}
