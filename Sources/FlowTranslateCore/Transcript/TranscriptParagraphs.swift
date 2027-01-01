import Foundation

public extension Array where Element == TranscriptSegment {
    /// Neighbouring sentences of one speaker joined into one entry, for the exports that are
    /// read as text and for the summary.
    ///
    /// An entry covers about a minute at most, so that a long talk keeps its times.
    func joinedBySpeaker() -> [TranscriptSegment] {
        reduce(into: []) { entries, sentence in
            guard var last = entries.last,
                  last.source == sentence.source, last.speakerLabel == sentence.speakerLabel,
                  // Inside an entry, a missing translation would no longer show.
                  (last.translatedText == nil) == (sentence.translatedText == nil),
                  sentence.createdAt.timeIntervalSince(last.createdAt) < 60
            else { return entries.append(sentence) }
            last.sourceText = Self.join(last.sourceText, sentence.sourceText)
            if let left = last.translatedText, let right = sentence.translatedText {
                last.translatedText = Self.join(left, right)
            }
            last.endTime = sentence.endTime
            entries[entries.count - 1] = last
        }
    }

    /// Many sentences end at a pause without punctuation, so Chinese gets a space there too.
    private static func join(_ left: String, _ right: String) -> String {
        let hasFullWidthMark = left.last.map { $0.isPunctuation && TokenEstimator.isCJK($0) } == true
        return hasFullWidthMark ? left + right : "\(left) \(right)"
    }
}
