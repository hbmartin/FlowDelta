public extension GitUnifiedDiffCommand {
    /// The arguments that diff a renamed file's two blobs, `oldObjectID` and `newObjectID`, as `git diff --raw` names
    /// them, with the options of every unified diff. Git exits with status 0, and with no output when the blobs are
    /// the same.
    ///
    /// `arguments(base:target:path:oldPath:)` gives git only the file's two paths, which also name the files under a
    /// directory of either name, so git can pair the paths otherwise than the whole comparison did: when a file is
    /// renamed and a directory takes its old path, a file in that directory can look more like the old file, and the
    /// renamed file then reads as new. Comparing the blobs keeps the comparison's pairing.
    /// `patch(relabeling:oldPath:newPath:)` names the file's paths in the output's headers, which name the blobs.
    ///
    /// Both blobs must be in the object database, as those of a commit or the index are. The working tree's are not:
    /// `git diff --raw` names a file there that differs from the index by zeros, or by the hash of its text, which
    /// was never stored. Diff a file renamed in the working tree with `arguments(base:target:path:oldPath:)`.
    static func blobArguments(oldObjectID: String, newObjectID: String) -> [String] {
        globalOptions + blobDiffArguments(oldObjectID: oldObjectID, newObjectID: newObjectID)
    }

    /// `output`, which git printed for `blobArguments(oldObjectID:newObjectID:)`, with its headers naming the file at
    /// `oldPath` before the change and at `newPath` after it, as a diff of the two paths names them: the
    /// `diff --git`, `---` and `+++` lines, and the `Binary files` line of a binary file. Each path is written as git
    /// writes it by default: with its side's `a/` or `b/` prefix, in C-style double quotes when it holds a double
    /// quote, a backslash, a control character or a byte outside ASCII, and followed by a tab on the `---` and `+++`
    /// lines when it holds a space. The hunks are left as they are.
    static func patch(relabeling output: String, oldPath: String, newPath: String) -> String {
        let old = headerPath(prefix: "a/", path: oldPath)
        let new = headerPath(prefix: "b/", path: newPath)
        // Git ends a `---` or `+++` path that holds a space with a tab.
        let oldTab = oldPath.utf8.contains(UInt8(ascii: " ")) ? "\t" : ""
        let newTab = newPath.utf8.contains(UInt8(ascii: " ")) ? "\t" : ""
        var isInHeader = true
        return output.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map { bytes in
            let line = Substring(bytes)
            isInHeader = isInHeader && !line.hasPrefix("@@")
            guard isInHeader else { return String(line) }
            if line.droppingPrefixBytes("diff --git ") != nil {
                return "diff --git \(old) \(new)"
            } else if line.droppingPrefixBytes("--- ") != nil {
                return "--- \(old)\(oldTab)"
            } else if line.droppingPrefixBytes("+++ ") != nil {
                return "+++ \(new)\(newTab)"
            } else if line.droppingPrefixBytes("Binary files ") != nil {
                return "Binary files \(old) and \(new) differ"
            }
            return String(line)
        }.joined(separator: "\n")
    }

    /// `blobArguments(oldObjectID:newObjectID:)` without the global options.
    internal static func blobDiffArguments(oldObjectID: String, newObjectID: String) -> [String] {
        ["diff"] + options + [oldObjectID, newObjectID, "--"]
    }

    /// `prefix` and `path` as git's `quote_two` writes them in a patch header, with `core.quotePath` at its default.
    private static func headerPath(prefix: String, path: String) -> String {
        let bytes = Array((prefix + path).utf8)
        guard bytes.contains(where: mustQuote) else { return prefix + path }
        var quoted = "\""
        for byte in bytes {
            if let escape = escapes[byte] {
                quoted += "\\\(escape)"
            } else if mustQuote(byte) {
                quoted += "\\" + String(byte, radix: 8).leftPadded(to: 3)
            } else {
                quoted.unicodeScalars.append(Unicode.Scalar(byte))
            }
        }
        return quoted + "\""
    }

    /// Whether git quotes a path that holds `byte`: a control character, a double quote, a backslash, DEL, or a byte
    /// outside ASCII.
    private static func mustQuote(_ byte: UInt8) -> Bool {
        byte < 0x20 || byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "\\") || byte >= 0x7F
    }

    /// The letter of each byte git writes as a one-letter escape in a quoted path.
    private static let escapes: [UInt8: Character] = [
        0x07: "a", 0x08: "b", 0x09: "t", 0x0A: "n", 0x0B: "v", 0x0C: "f", 0x0D: "r", UInt8(ascii: "\""): "\"",
        UInt8(ascii: "\\"): "\\"
    ]
}

private extension String {
    /// The text after enough zeros to make it `width` characters long.
    func leftPadded(to width: Int) -> String {
        String(repeating: "0", count: max(0, width - count)) + self
    }
}
