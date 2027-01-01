import Foundation
import NaturalLanguage

/// Turns the recognizer's append-only tokens into finished sentences and a live tail.
///
/// Text leaves the tail only by being committed, so a committed sentence never changes. The stream keeps
/// its own words, so a decoder reset loses nothing.
public struct SentenceStream: Sendable {

    public struct Sentence: Sendable, Equatable, Identifiable {
        public let id: UUID
        public let text: String
        public let start, end: TimeInterval
    }

    /// The id the open sentence keeps when it is committed.
    public private(set) var openID = UUID()

    private let language: String
    private let chunkSamples: Int
    private var open: [CaptionSegmenter.Word] = []
    private var lastArrival: TimeInterval = 0
    private var startsWord = true
    /// Waits for the word it belongs to, such as "¿".
    private var openingMark = ""
    private var visibleCount = 0

    /// - Parameters:
    ///   - language: the recognition language, such as "en-US", or "auto".
    ///   - chunkSamples: 16 kHz samples the loaded recognizer tier decodes at a time.
    public init(language: String, chunkSamples: Int) {
        self.language = language
        self.chunkSamples = chunkSamples
    }

    /// Everything not committed yet.
    public var tail: String { Self.text(of: open[...]) }

    /// The tail without the words behind a probable break: they wait one update so they need not change lines.
    public var visibleTail: String { Self.text(of: open.prefix(visibleCount)) }

    /// Samples already decoded out of `fed` since the last decoder reset: the recognizer works in whole tier chunks.
    /// This is the clock for `ingest`, and the boundary where flushing the decoder adds no padding.
    public func decodedSamples(of fed: Int) -> Int { fed - fed % chunkSamples }

    /// Adds the tokens of one update and returns the sentences they finish.
    /// `now` is decoded audio time, not received time. Updates without tokens count too: they are the silence.
    public mutating func ingest(_ tokens: [TimedTextToken], now: TimeInterval) -> [Sentence] {
        for token in tokens { append(token, now: now) }
        let segmenter = CaptionSegmenter(script: script), chunk = Double(chunkSamples) / 16_000
        var finished: [Sentence] = []
        while let count = segmenter.finishedCount(in: open, shown: visibleCount, now: now,
                                                  lastArrival: lastArrival, chunk: chunk) {
            finished.append(commit(count))
        }
        let probable = segmenter.finishedCount(in: open, shown: visibleCount, now: now + chunk,
                                               lastArrival: now, chunk: chunk)
        visibleCount = max(visibleCount, probable ?? open.count)
        return finished
    }

    /// A real pause, an audio gap or Stop: whatever is open becomes a sentence.
    public mutating func close() -> Sentence? {
        startsWord = true
        openingMark = ""
        return open.isEmpty ? nil : commit(open.count)
    }

    private mutating func append(_ token: TimedTextToken, now: TimeInterval) {
        if token.text.hasPrefix("▁") { startsWord = true }
        let piece = token.text.replacingOccurrences(of: "▁", with: " ").trimmingCharacters(in: .whitespaces)
        guard piece.contains(where: Self.isContent) else {
            // Punctuation decoded after its sentence was committed has nothing to attach to.
            if startsWord, ["¿", "\"", "'"].contains(piece) {
                openingMark += piece
            } else if !open.isEmpty {
                open[open.count - 1].text += piece
            }
            return
        }
        for character in piece {
            if startsWord || open.isEmpty || Self.isContent(character) && isBoundary(before: character) {
                open.append(.init(text: (startsWord ? " " : "") + openingMark + String(character),
                                  start: token.startTime, end: token.startTime))
                openingMark = ""
            } else {
                open[open.count - 1].text.append(character)
                open[open.count - 1].end = token.startTime
            }
            startsWord = false
        }
        lastArrival = now
    }

    private mutating func commit(_ count: Int) -> Sentence {
        let words = open.prefix(count)
        let sentence = Sentence(id: openID, text: Self.text(of: words), start: words[0].start,
                                end: words[count - 1].end + Self.frame)
        open.removeFirst(count)
        openID = UUID()
        visibleCount = 0
        return sentence
    }

    /// A token time marks the start of one 80 ms decoder frame.
    private static let frame: TimeInterval = 0.08

    private var script: CaptionSegmenter.Script {
        let code = language == "auto" ? NLLanguageRecognizer.dominantLanguage(for: tail)?.rawValue : language
        switch code?.prefix(2) {
        case "en"?, nil: return .english
        case "zh"?: return .chinese
        case "ja"?: return .unspaced
        default: return .spaced
        }
    }

    /// Without spaces, each character is a word.
    private func isBoundary(before character: Character) -> Bool {
        TokenEstimator.isWrittenWithoutSpaces(character)
            || open.last?.text.last(where: Self.isContent).map(TokenEstimator.isWrittenWithoutSpaces) == true
    }

    private static func isContent(_ character: Character) -> Bool { character.isLetter || character.isNumber }

    private static func text(of words: ArraySlice<CaptionSegmenter.Word>) -> String {
        words.map(\.text).joined().trimmingCharacters(in: .whitespaces)
    }
}
