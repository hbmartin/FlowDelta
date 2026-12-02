import FlowDeltaAnalysis

/// Wall times of a run's stages, which `--timings` writes to standard error as one JSON object.
struct StageTimings {
    /// When the run started; `total` is measured from here.
    let start: ContinuousClock.Instant
    /// Each stage's wall time so far.
    private(set) var durations: [String: Duration] = [:]

    init(start: ContinuousClock.Instant = .now) {
        self.start = start
    }

    /// Runs `body` and adds its wall time to `stage`, also when it throws.
    mutating func measure<Value>(_ stage: String, _ body: () throws -> Value) rethrows -> Value {
        let begin = ContinuousClock.now
        defer { record(stage, ContinuousClock.now - begin) }
        return try body()
    }

    /// Adds `duration` to `stage`.
    mutating func record(_ stage: String, _ duration: Duration) {
        durations[stage, default: .zero] += duration
    }

    /// Adds the stages of a streamed analysis.
    mutating func record(_ milestones: AnalysisMilestones) {
        for (stage, duration) in milestones.stages {
            record(stage, duration)
        }
    }

    /// The stages and `total`, the time from ``start`` to `end`, as one line of JSON: an object of milliseconds with
    /// microsecond precision and sorted keys.
    func json(end: ContinuousClock.Instant = .now) -> String {
        var stages = durations
        stages["total"] = end - start
        let fields = stages.sorted { $0.key < $1.key }.map { "\"\($0.key)\":\(Self.milliseconds($0.value))" }
        return "{" + fields.joined(separator: ",") + "}\n"
    }

    /// `duration` in milliseconds with three decimals, cut to whole microseconds; negative durations are zero.
    static func milliseconds(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        let microseconds = max(0, seconds * 1_000_000 + attoseconds / 1_000_000_000_000)
        let fraction = String(microseconds % 1000)
        return "\(microseconds / 1000)." + String(repeating: "0", count: 3 - fraction.count) + fraction
    }
}

/// When a streamed analysis (`FlowDeltaAnalyzer.analysisEvents`) reached each stage, as its events arrived.
struct AnalysisMilestones: Sendable {
    /// When the analysis was asked for.
    let start: ContinuousClock.Instant
    private var started: ContinuousClock.Instant?
    private var triaged: ContinuousClock.Instant?
    private var firstFunctionDelta: ContinuousClock.Instant?
    private var callGraph: ContinuousClock.Instant?
    private var finished: ContinuousClock.Instant?

    init(start: ContinuousClock.Instant = .now) {
        self.start = start
    }

    /// Notes that `event` arrived at `instant`.
    mutating func observe(_ event: FlowDeltaAnalysisEvent, at instant: ContinuousClock.Instant = .now) {
        switch event {
        case .started:
            started = instant
        case .fileTriaged:
            triaged = instant
        case .functionDelta:
            firstFunctionDelta = firstFunctionDelta ?? instant
        case .callGraph:
            callGraph = instant
        case .concerns:
            break
        case .finished:
            finished = instant
        }
    }

    /// The finished analysis's stages, empty until it finishes:
    ///
    /// - `analysis`: the whole analysis;
    /// - `parseAndTriage`: up to the last file triaged;
    /// - `functionDeltas`: from then until every function delta and the call graph, built alongside, are done;
    /// - `concerns`: from then until the report, with its concerns, is assembled;
    /// - `firstFunctionDelta`: from the start until the first function delta, when there is one.
    var stages: [String: Duration] {
        guard let finished else { return [:] }
        let triaged = triaged ?? started ?? start
        let callGraph = callGraph ?? finished
        var stages = [
            "analysis": finished - start,
            "parseAndTriage": triaged - start,
            "functionDeltas": callGraph - triaged,
            "concerns": finished - callGraph
        ]
        if let firstFunctionDelta {
            stages["firstFunctionDelta"] = firstFunctionDelta - start
        }
        return stages
    }
}
