import Foundation

/// Finds the git repository that holds a directory.
public enum RepositoryLocator {
    /// The top level of the work tree that contains `directory`, or nil when it is not in one or git is missing.
    public static func topLevel(containing directory: URL) -> URL? {
        guard let git = ProcessRunner.locate("git"),
              let result = try? ProcessRunner.run(git, ["-C", directory.path, "rev-parse", "--show-toplevel"]),
              result.status == 0
        else { return nil }
        let path = result.standardOutputText.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true)
    }
}
