@preconcurrency import ArgumentParser
import FlowDeltaExport
import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// What a run knows of the terminals its output reaches, read from a ``CommandContext``: whether standard output
/// and standard error are terminals, standard output's width, and the environment variables that change how a
/// terminal is written to.
struct Terminal: Hashable {
    /// Whether standard output is a terminal.
    var standardOutputIsTerminal = false
    /// Whether standard error is a terminal.
    var standardErrorIsTerminal = false
    /// The width of standard output's terminal in columns, as `TIOCGWINSZ` reports it.
    var standardOutputColumns: Int?
    /// The width of standard error's terminal in columns, as `TIOCGWINSZ` reports it.
    var standardErrorColumns: Int?
    /// `COLUMNS`, when it is a positive number.
    var columnsVariable: Int?
    /// Whether `NO_COLOR` is set to anything but the empty string.
    var forbidsColor = false
    /// Whether `TERM` is `dumb`, a terminal without colors or cursor movement.
    var isDumb = false

    /// A run whose output reaches no terminal.
    static let none = Terminal()

    init() {}

    init(context: CommandContext) {
        standardOutputIsTerminal = context.standardOutputIsTerminal
        standardErrorIsTerminal = context.standardErrorIsTerminal
        standardOutputColumns = context.standardOutputColumns.flatMap { $0 > 0 ? $0 : nil }
        standardErrorColumns = context.standardErrorColumns.flatMap { $0 > 0 ? $0 : nil }
        columnsVariable = context.environment["COLUMNS"].flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil }
        forbidsColor = context.environment["NO_COLOR"].map { !$0.isEmpty } ?? false
        isDumb = context.environment["TERM"] == "dumb"
    }

    /// Whether `--color auto` colors standard output: it is a terminal, `NO_COLOR` is unset or empty, and `TERM`
    /// is not `dumb`.
    var colorsStandardOutput: Bool {
        standardOutputIsTerminal && !forbidsColor && !isDumb
    }

    /// The width a table written to standard output fits without `--width`: on a terminal, its width, then
    /// `COLUMNS`. Output redirected to a file or a pipe has no limit, as in git and ripgrep, even when `COLUMNS` is
    /// exported.
    var standardOutputWidth: Int? {
        guard standardOutputIsTerminal else { return nil }
        return standardOutputColumns ?? columnsVariable
    }

    /// The width of standard error's terminal, for a progress line: as the terminal reports it, then `COLUMNS`, then
    /// 80 columns.
    var standardErrorWidth: Int {
        standardErrorColumns ?? columnsVariable ?? 80
    }

    /// Whether standard error can show a progress line: it is a terminal that is not `dumb`.
    var standardErrorShowsProgress: Bool {
        standardErrorIsTerminal && !isDumb
    }

    /// The width in columns of the terminal `descriptor` is open on, or nil when it is not a terminal or reports no
    /// width.
    static func columns(of descriptor: Int32) -> Int? {
        var size = winsize()
        // The request's type differs by C library: unsigned long in Darwin and glibc, int in musl.
        let status = withUnsafeMutablePointer(to: &size) { ioctl(descriptor, numericCast(TIOCGWINSZ), $0) }
        guard status == 0, size.ws_col > 0 else { return nil }
        return Int(size.ws_col)
    }
}

/// When table output is colored.
enum ColorMode: String, CaseIterable, ExpressibleByArgument {
    /// Only on a terminal standard output, unless `NO_COLOR` is set or `TERM` is `dumb`.
    case auto
    case always
    case never

    /// The style of a table written to standard output when `toStandardOutput` is true, or else to a file.
    func style(toStandardOutput: Bool, terminal: Terminal) -> TerminalStyle {
        switch self {
        case .auto: toStandardOutput && terminal.colorsStandardOutput ? .ansi : .plain
        case .always: .ansi
        case .never: .plain
        }
    }
}
