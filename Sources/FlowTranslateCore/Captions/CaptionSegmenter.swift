import Foundation
import NaturalLanguage

/// Decides where the words being spoken break into caption sentences.
///
/// Every word boundary gets a score from the pause, the punctuation and the grammar around it. A break
/// needs a high score while the sentence is short and a lower one as it grows, so nothing is ever cut
/// by a clock.
struct CaptionSegmenter: Sendable {

    struct Word: Sendable, Equatable {
        /// As recognized, with leading space and trailing punctuation. In Chinese and Japanese, one character.
        var text: String
        /// Times of the first and last piece.
        var start, end: TimeInterval
    }

    enum Script: Sendable {
        case english, chinese
        /// Languages without word lists: only punctuation, pause and length count.
        case spaced, unspaced
    }

    let script: Script
    private let rules: Rules

    init(script: Script) {
        self.script = script
        rules = script == .chinese || script == .unspaced ? .characters : .words
    }

    /// How many leading words of `open` form a finished sentence, or nil to keep waiting.
    /// - Parameters:
    ///   - shown: how many of the words are already on screen.
    ///   - now: decoded audio time.
    ///   - lastArrival: the update that brought the newest piece.
    ///   - chunk: time between updates.
    func finishedCount(in open: [Word], shown: Int, now: TimeInterval, lastArrival: TimeInterval,
                       chunk: TimeInterval) -> Int? {
        guard !open.isEmpty else { return nil }
        // The newest word may still grow until one more update has passed.
        let isSettled = now >= lastArrival + chunk - 0.001
        let words = open.prefix(isSettled ? open.count : open.count - 1).map { CaptionLexicon.Token($0.text) }
        guard !words.isEmpty else { return nil }
        let tags = script == .english ? Self.wordClasses(of: words) : []
        let wordEnds = rules.countsCharacters ? CaptionLexicon.chineseWordEnds(words.map(\.bare)) : []

        // A fast speaker also pauses for less time, so a pause counts in word lengths.
        let wordLength = max(0.08, open[open.count - 1].start - open[0].start) / Double(max(1, open.count - 1))

        var best: (score: Double, count: Int)?
        for i in words.indices.dropLast() where shown - i - 1 <= Self.maxMovedWords {
            let count = i + 1, pause = open[i + 1].start - open[i].end
            guard count >= rules.minWords || pause >= Self.longPause,
                  !rules.countsCharacters || wordEnds.contains(i) || words[i].mark > 0 else { continue }
            let score = breakEvidence(words, tags, after: i)
                + min(Self.maxPausePoints, (pause / wordLength / 0.4).rounded()) + Self.longPausePoints(pause)
                - rules.shortPenalty(count)
            if score >= Self.threshold { return count }
            if count >= rules.minRelaxedWords, score > best?.score ?? -.infinity { best = (score, count) }
        }
        if let best, best.score >= rules.relaxedThreshold(open.count) { return best.count }

        let silence = now - open[open.count - 1].end
        guard isSettled, silence >= Self.longPause, open.count >= rules.minWords else { return nil }
        let score = endEvidence(words, tags, at: words.count - 1) + Self.maxPausePoints + Self.longPausePoints(silence)
        return score >= rules.silenceThreshold ? open.count : nil
    }

    // MARK: - Evidence

    /// The score that breaks a sentence of ordinary length.
    private static let threshold = 9.0
    private static let maxPausePoints = 7.0
    /// A break moves at most this many words that are already on screen to the next caption.
    private static let maxMovedWords = 5
    /// Long enough to close a one-word reply, or a sentence nothing follows.
    private static let longPause: TimeInterval = 0.8

    private func breakEvidence(_ words: [CaptionLexicon.Token], _ tags: [NLTag?], after i: Int) -> Double {
        switch script {
        case .english:
            return CaptionLexicon.englishBreak(words, tags, after: i)
        case .chinese:
            let following = words[(i + 1)..<min(words.count, i + 5)].map(\.bare).joined()
            return endEvidence(words, tags, at: i) + CaptionLexicon.chineseStart(following)
        case .spaced, .unspaced:
            return markEvidence(words[i])
        }
    }

    /// Evidence that a sentence can stop after `i`, whatever follows.
    private func endEvidence(_ words: [CaptionLexicon.Token], _ tags: [NLTag?], at i: Int) -> Double {
        let mark = markEvidence(words[i])
        switch script {
        case .english: return mark + CaptionLexicon.englishEnd(words, tags, i)
        case .chinese: return mark + CaptionLexicon.chineseEnd(words[max(0, i - 3)...i].map(\.bare).joined())
        case .spaced, .unspaced: return mark
        }
    }

    /// Recognized Chinese commas fall on clause ends, so they count like a full stop.
    private func markEvidence(_ word: CaptionLexicon.Token) -> Double {
        rules.countsCharacters && word.mark > 0 ? 6 : word.mark
    }

    /// Pauses this long say more than their word lengths do.
    private static func longPausePoints(_ pause: TimeInterval) -> Double {
        Double([0.8, 1.2, 1.6].count { pause >= $0 })
    }

    private static func wordClasses(of words: [CaptionLexicon.Token]) -> [NLTag?] {
        let text = words.map(\.bare).joined(separator: " ")
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = text
        // Short live text is too little for language detection.
        tagger.setLanguage(.english, range: text.startIndex..<text.endIndex)
        var start = text.startIndex
        return words.map { word in
            let tag = word.bare.isEmpty ? nil : tagger.tag(at: start, unit: .word, scheme: .lexicalClass).0
            start = text.index(start, offsetBy: word.bare.count + 1, limitedBy: text.endIndex) ?? text.endIndex
            return tag
        }
    }
}

// MARK: - Rules

private extension CaptionSegmenter {
    /// Limits in words, or in characters for Chinese and Japanese, chosen on recorded meetings.
    struct Rules: Sendable {
        let countsCharacters: Bool
        let silenceThreshold: Double
        let minWords: Int
        let minRelaxedWords: Int
        let relaxAfter: Int
        let relaxPerWord: Double

        static let words = Rules(countsCharacters: false, silenceThreshold: 10, minWords: 3,
                                 minRelaxedWords: 4, relaxAfter: 22, relaxPerWord: 0.5)
        static let characters = Rules(countsCharacters: true, silenceThreshold: 8, minWords: 5,
                                      minRelaxedWords: 7, relaxAfter: 20, relaxPerWord: 0.25)

        func shortPenalty(_ count: Int) -> Double {
            Double(countsCharacters ? max(0, 10 - count) / 2 : max(0, 6 - count))
        }

        /// The score a break needs while `open` words wait. Past 40 the best break is taken whatever its score.
        func relaxedThreshold(_ open: Int) -> Double {
            if open > 40 { return -.infinity }
            return max(4, CaptionSegmenter.threshold - relaxPerWord * Double(max(0, open - relaxAfter)))
        }
    }
}
