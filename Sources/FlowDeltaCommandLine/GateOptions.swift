@preconcurrency import ArgumentParser
import FlowDeltaCore
import FlowDeltaExport

extension FlowDeltaGate.Condition: ExpressibleByArgument {}

/// The `--fail-on` gate: conditions that make a run exit with status 2 once every output is written.
struct GateOptions: ParsableArguments {
    @Option(
        name: .customLong("fail-on"),
        parsing: .singleValue,
        help: ArgumentHelp(
            "Exit with status 2, after writing every output, when the report has this kind of change: added, "
                + "removed, modified, affected, behavioral, tangled, or any. The --noise policy applies. Repeatable.",
            valueName: "condition"
        )
    )
    var failOn: [FlowDeltaGate.Condition] = []

    /// The gate's conditions `report` trips once `noise` hides what it hides, in `Condition.allCases` order.
    func trippedConditions(in report: RevisionFlowDeltaReport, noise: FlowNoisePolicy) -> [FlowDeltaGate.Condition] {
        FlowDeltaGate(conditions: Set(failOn)).evaluate(report, noise: noise)
    }

    /// The line standard error gets when `tripped` is not empty.
    static func message(for tripped: [FlowDeltaGate.Condition]) -> String {
        "--fail-on tripped: \(tripped.map(\.rawValue).joined(separator: ", "))\n"
    }
}
