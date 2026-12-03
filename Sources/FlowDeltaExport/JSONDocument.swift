import FlowDeltaCore

/// The JSON an export writes when it includes a walkthrough.
public struct FlowDeltaExportDocument: Codable, Hashable, Sendable {
    public let report: RevisionFlowDeltaReport
    public let walkthrough: [FlowWalkthroughStep]
}

/// A report in the JSON an export writes: the bare report, or the report and its walkthrough under `report` and
/// `walkthrough` (the shape of ``FlowDeltaExportDocument``). Either shape declares `schemaVersion` at its top level.
///
/// The bare shape writes `schemaVersion` beside the report's own keys, so a plain `RevisionFlowDeltaReport` decoder
/// still reads it. Decoding accepts either shape, with or without `schemaVersion`, so JSON from FlowDelta 0.3 and
/// earlier reads too. Either shape may also carry an `appendices` object at its top level (see ``appendices``).
/// A summary (``FlowDeltaJSONSummary``, `"detail": "summary"`) is not a document: decoding one throws
/// ``FlowDeltaJSONDetailError/summary``.
public struct FlowDeltaJSONDocument: Codable, Hashable, Sendable {
    /// The JSON schema version this build writes. It changes when a change to the JSON could break a reader.
    public static let currentSchemaVersion = 1

    /// The version the JSON declared, or nil for JSON written before versions existed. A new document has
    /// `currentSchemaVersion`.
    public let schemaVersion: Int?
    public let report: RevisionFlowDeltaReport
    /// The walkthrough steps, or nil for the bare-report shape.
    public let walkthrough: [FlowWalkthroughStep]?
    /// The JSON of each export appendix, keyed by ``FlowDeltaExportAppendix/key``, or nil when the export had none.
    /// It is written as a top-level `appendices` object in either shape, and is absent before 0.4.
    public let appendices: [String: FlowDeltaJSONValue]?

    public init(report: RevisionFlowDeltaReport, walkthrough: [FlowWalkthroughStep]? = nil) {
        self.init(report: report, walkthrough: walkthrough, appendices: nil)
    }

    /// A document with `appendices`. Empty appendices are stored as nil, so the JSON leaves the key out.
    public init(
        report: RevisionFlowDeltaReport,
        walkthrough: [FlowWalkthroughStep]? = nil,
        appendices: [String: FlowDeltaJSONValue]?
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.report = report
        self.walkthrough = walkthrough
        self.appendices = appendices?.isEmpty == false ? appendices : nil
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case report
        case walkthrough
        case appendices
        /// Read only to refuse a summary; a document never writes it.
        case detail
    }

    /// Reads the walkthrough shape when the top level has a `report` key, and the bare shape otherwise. Throws
    /// `DecodingError.dataCorrupted` for a `schemaVersion` newer than `currentSchemaVersion`, which this build
    /// cannot promise to read correctly, and ``FlowDeltaJSONDetailError/summary`` for a summary.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
        if let schemaVersion, schemaVersion > Self.currentSchemaVersion {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: container,
                debugDescription: "The JSON declares schemaVersion \(schemaVersion), but this FlowDelta reads up to "
                    + "schemaVersion \(Self.currentSchemaVersion)."
            )
        }
        if try container.decodeIfPresent(FlowDeltaJSONDetail.self, forKey: .detail) == .summary {
            throw FlowDeltaJSONDetailError.summary
        }
        if container.contains(.report) {
            report = try container.decode(RevisionFlowDeltaReport.self, forKey: .report)
            walkthrough = try container.decodeIfPresent([FlowWalkthroughStep].self, forKey: .walkthrough)
        } else {
            report = try RevisionFlowDeltaReport(from: decoder)
            walkthrough = nil
        }
        let appendices = try container.decodeIfPresent([String: FlowDeltaJSONValue].self, forKey: .appendices)
        self.appendices = appendices?.isEmpty == false ? appendices : nil
    }

    /// Writes the bare report without a walkthrough, and `report` and `walkthrough` with one. Either way it declares
    /// `currentSchemaVersion`, whatever version the document was read from, because it writes this build's shape,
    /// and writes `appendices` when there are any.
    public func encode(to encoder: any Encoder) throws {
        if let walkthrough {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(report, forKey: .report)
            try container.encode(walkthrough, forKey: .walkthrough)
            try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
            try container.encodeIfPresent(appendices, forKey: .appendices)
        } else {
            try report.encode(to: encoder)
            // A keyed container requested again at the same level adds to the object the report wrote.
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
            try container.encodeIfPresent(appendices, forKey: .appendices)
        }
    }
}
