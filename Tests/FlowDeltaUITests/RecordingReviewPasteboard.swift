@MainActor
final class RecordingReviewPasteboard {
    private(set) var contents: String?

    func write(_ text: String) {
        contents = text
    }
}
