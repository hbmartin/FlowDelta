import FlowDeltaAnalysis
import FlowDeltaExport

/// The text of a progress line for a streamed analysis: files parsed and triaged, then function deltas done.
struct AnalysisProgress {
    /// The analysis stage the line describes.
    enum Stage: Hashable {
        case parsing
        case triage
        case functions
        case grouping
    }

    private(set) var stage: Stage?
    private var fileCount = 0
    private var triaged = 0
    private var functions = 0

    /// Counts `event` and returns the line's new text, or nil when the line does not change.
    mutating func observe(_ event: FlowDeltaAnalysisEvent) -> String? {
        switch event {
        case let .started(count):
            fileCount = count
            stage = .parsing
            return "Parsing \(Self.files(count))…"
        case .fileTriaged:
            triaged += 1
            stage = .triage
            return "\(triaged) of \(Self.files(fileCount)) triaged"
        case .functionDelta:
            functions += 1
            stage = .functions
            return "\(Self.files(fileCount)) triaged, \(functions) function\(functions == 1 ? "" : "s") done"
        case .callGraph:
            stage = .grouping
            return "Grouping concerns…"
        case .concerns, .finished:
            return nil
        }
    }

    private static func files(_ count: Int) -> String {
        count == 1 ? "1 file" : "\(count) files"
    }
}

/// One line of analysis progress on an interactive standard error, redrawn in place and erased by ``clear()``.
/// Within a stage it is redrawn at most once per ``interval``, and it is cut to fit the terminal so it never wraps.
/// A write that fails is ignored: progress never ends a run.
struct ProgressLine {
    /// Returns to the start of the line and erases it.
    static let clearSequence = "\r\u{1B}[K"
    /// The least time between two drawings within one stage.
    static let interval = Duration.milliseconds(100)

    private let stream: CommandOutputStream
    private let columns: Int
    private var progress = AnalysisProgress()
    private var lastDrawing: ContinuousClock.Instant?
    private var isDrawn = false

    /// A line on `stream`, a terminal `columns` wide.
    init(stream: CommandOutputStream, columns: Int) {
        self.stream = stream
        self.columns = columns
    }

    /// Redraws the line for `event`, which arrived at `instant`, when its text changes and either its stage changed
    /// or ``interval`` has passed since the last drawing.
    mutating func observe(_ event: FlowDeltaAnalysisEvent, at instant: ContinuousClock.Instant = .now) {
        let stage = progress.stage
        guard let text = progress.observe(event) else { return }
        if progress.stage == stage, let lastDrawing, instant - lastDrawing < Self.interval {
            return
        }
        lastDrawing = instant
        // One column short of the width, so the line never reaches the last column and wraps.
        let clipped = DisplayWidth.truncate(text, toWidth: max(columns - 1, 1))
        if (try? stream.write("\r" + clipped + "\u{1B}[K")) != nil {
            isDrawn = true
        }
    }

    /// Erases the line, if it was drawn, leaving the cursor at the start of the empty line.
    mutating func clear() {
        guard isDrawn else { return }
        try? stream.write(Self.clearSequence)
        isDrawn = false
    }
}
