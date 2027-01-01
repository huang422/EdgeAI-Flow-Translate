import Foundation

/// Decides when enough was said to learn the first voice from.
///
/// A voice learned from one short sentence does not match the same voice later, so the
/// opening of a meeting would get one name and everything after it another.
public enum FirstVoice {
    /// In recordings of six voices, 3 s still gave two of them a second name, and 4 s none.
    public static let neededSpeech: TimeInterval = 5

    /// How many sentences to name together, and where the `length` seconds to analyze end.
    /// Nil while there is too little speech, unless nothing more will come.
    public static func window(
        for sentences: [(start: TimeInterval, end: TimeInterval)], length: TimeInterval, isLast: Bool
    ) -> (count: Int, end: TimeInterval)? {
        var speech: TimeInterval = 0
        let enough = sentences.firstIndex {
            speech += $0.end - $0.start
            return speech >= neededSpeech
        }
        guard let last = enough ?? (isLast ? sentences.indices.last : nil) else { return nil }
        // From the first word on, so that the first sentence gets its name too. After a long
        // silence that would be too little speech, and the newest seconds count instead.
        let end = min(sentences[last].end, sentences[0].start + length)
        let opening = sentences[...last].reduce(0) { $0 + max(0, min($1.end, end) - $1.start) }
        return (last + 1, opening >= neededSpeech ? end : sentences[last].end)
    }
}
