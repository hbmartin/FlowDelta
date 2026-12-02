import FlowDeltaCommandLine
import Foundation

BrokenPipeSignal.ignore()
exit(CommandRunner(context: .live()).run(Array(CommandLine.arguments.dropFirst())))
