import Foundation

/// Keeps the live translation of a growing sentence readable.
///
/// Every retranslation may reword the sentence. What is on screen therefore grows only to
/// what two translations in a row agree on, without the last few characters, which change
/// most. It is replaced only when two in a row agree on something else that is at least as
/// long, and only after it stood long enough to be read.
///
/// Pure value type: the caller passes the time in.
public struct PrefixStableText: Equatable, Sendable {
    /// The text that should currently be displayed.
    public private(set) var displayed = ""

    private var last = ""
    private var lastChange: TimeInterval = 0
    private let holdBack: Int
    private let replaceAfter: TimeInterval

    public init(holdBack: Int = 5, replaceAfter: TimeInterval = 2) {
        self.holdBack = holdBack
        self.replaceAfter = replaceAfter
    }

    /// Drop all state (new sentence).
    public mutating func reset() {
        self = Self(holdBack: holdBack, replaceAfter: replaceAfter)
    }

    /// Feed a new translation of the whole sentence so far; returns the text to display.
    @discardableResult
    public mutating func update(candidate: String, at now: TimeInterval) -> String {
        let candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return displayed }
        let agreed = Self.agreed(last.isEmpty ? candidate : last, candidate, holdBack: holdBack)
        last = candidate
        let extends = agreed.hasPrefix(displayed)
        if extends ? agreed.count > displayed.count
            : agreed.count >= displayed.count && now - lastChange >= replaceAfter {
            displayed = agreed
            lastChange = now
        }
        return displayed
    }

    /// The part of a live sentence worth translating, or nil when there is too little. The
    /// recognizer may still be in the middle of the last word ("Philli").
    public static func settledSource(_ text: String) -> String? {
        guard let last = text.last else { return nil }
        if TokenEstimator.isWrittenWithoutSpaces(last) { return text }
        var words = text.split(separator: " ")
        if last.isLetter || last.isNumber { words.removeLast() }
        return words.count < 3 ? nil : words.joined(separator: " ")
    }

    /// The common start of both texts, without the last `holdBack` characters of the newer
    /// one, and never ending inside a word of a spaced script ("compu" of "computer").
    static func agreed(_ older: String, _ newer: String, holdBack: Int) -> String {
        let limit = newer.dropLast(holdBack).endIndex
        var a = older.startIndex, b = newer.startIndex
        while a < older.endIndex, b < limit, older[a] == newer[b] {
            a = older.index(after: a)
            b = newer.index(after: b)
        }
        let prefix = newer[..<b]
        guard let last = prefix.last, b < newer.endIndex, !last.isWhitespace, !newer[b].isWhitespace,
              !TokenEstimator.isCJK(last), !TokenEstimator.isCJK(newer[b]) else { return String(prefix) }
        return String(prefix[..<(prefix.lastIndex(where: \.isWhitespace) ?? prefix.startIndex)])
    }
}
