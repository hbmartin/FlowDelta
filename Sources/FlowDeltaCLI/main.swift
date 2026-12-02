import FlowDeltaCommandLine
import Foundation

exit(CommandRunner(context: .live()).run(Array(CommandLine.arguments.dropFirst())))
