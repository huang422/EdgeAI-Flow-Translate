import Foundation

/// Display rows of one sentence. A row never changes once the next one is open, so
/// nothing already read moves. The transcript keeps the whole text.
public struct OriginalCaptionRows: Equatable, Sendable {
    public private(set) var rows: [String] = []
    /// Where each row begins, in characters. Live text only grows, so these stay valid.
    private var starts = [0]
    private var shownCount = 0

    public init() {}

    public mutating func update(_ text: String, fits: (String) -> Bool) {
        let text = Array(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !text.isEmpty else { return }
        // When a sentence ends, its last words can move on to the next one.
        starts.removeAll { $0 >= text.count }
        let shown = Self.completePrefixEnd(text, at: min(shownCount, text.count))
        while let next = Self.nextRowStart(in: text, after: starts[starts.count - 1], shown: shown, fits: fits) {
            starts.append(next)
        }
        rows = zip(starts, starts.dropFirst() + [text.count]).map {
            String(text[$0..<$1]).trimmingCharacters(in: .whitespaces)
        }
        shownCount = text.count
    }

    /// Where the row after the one at `start` begins, or nil when the rest fits.
    /// Prefer a clause break near the edge, then a word break. A single very
    /// wide token can wrap on grapheme boundaries without losing characters.
    private static func nextRowStart(
        in text: [Character], after start: Int, shown: Int, fits: (String) -> Bool
    ) -> Int? {
        guard !fits(String(text[start...])) else { return nil }
        var low = start + 1, high = text.count
        while low < high {
            let mid = low + (high - low + 1) / 2
            if fits(String(text[start..<mid])) { low = mid } else { high = mid - 1 }
        }
        let floor = min(low, max(start + 1, shown))
        let boundary = (floor...low).reversed().first { index in
            index < text.count && (text[index].isWhitespace
                || (TokenEstimator.isCJK(text[index - 1]) && !closingPunctuation.contains(text[index])))
        } ?? low
        let clause = (max(floor, start + max(1, (boundary - start) * 3 / 4))...boundary).reversed()
            .first { ",，、；;：:—".contains(text[$0 - 1]) }
        return text[(clause ?? boundary)...].firstIndex { !$0.isWhitespace }
    }

    private static let closingPunctuation = "，。！？；：、）】」』》,.;:?!)]}\u{201D}\u{2019}\""

    /// A last word that is still growing may move to the next row as a whole.
    private static func completePrefixEnd(_ chars: [Character], at end: Int) -> Int {
        guard end > 0, end < chars.count, chars[end].isLetter || chars[end].isNumber,
              chars[end - 1].isLetter || chars[end - 1].isNumber || ".'’".contains(chars[end - 1]),
              !TokenEstimator.isCJK(chars[end]), !TokenEstimator.isCJK(chars[end - 1])
        else { return end }
        return chars[..<end].lastIndex(where: { $0.isWhitespace }) ?? 0
    }
}
