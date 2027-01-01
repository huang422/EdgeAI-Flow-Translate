import Foundation

/// Assembles a dictation's final text out of the recognizer's finalized segments
/// and whatever was still volatile when the user stopped.
///
/// Pure value logic so it can be tested. Inside the dictation controller this
/// decision produced two text-corruption bugs — a spurious space inside every CJK
/// sentence, then a duplicated last sentence — both invisible to inspection and
/// both a three-line test.
public enum DictationTranscriptAssembler {

    /// Join two recognizer segments the way the running engine needs them joined.
    ///
    /// **The engine's contract decides, not a guess about the characters.**
    /// Apple's `DictationTranscriber` segments carry their own leading space, so
    /// adding a separator puts one inside a Chinese sentence; Nemotron's bare
    /// words need one, except between two Chinese or Japanese characters and after
    /// a full-width mark.
    ///
    /// A side that already ends or begins with whitespace has written the join
    /// itself, and a second separator on top of it is the same defect in the
    /// other direction — a typed draft ending in a space meeting a bare segment,
    /// or a segment following a line break that would gain a leading space.
    ///
    /// - Parameter startsDictation: `left` was there before this dictation, so no
    ///   engine has spaced this join and the script decides instead.
    public static func join(
        _ left: String,
        _ right: String,
        segmentsCarryOwnSpacing: Bool,
        startsDictation: Bool = false
    ) -> String {
        guard let last = left.last else { return right }
        guard let first = right.first else { return left }
        let isSpaced = segmentsCarryOwnSpacing && !startsDictation || last.isWhitespace || first.isWhitespace
        let needsNoSpace = TokenEstimator.isWrittenWithoutSpaces(last)
            && (TokenEstimator.isWrittenWithoutSpaces(first) || last.isPunctuation)
        return isSpaced || needsNoSpace ? left + right : "\(left) \(right)"
    }

    /// The text to insert, given the finalized transcript and the interim that was
    /// in flight when the user stopped.
    ///
    /// A dictation ends *while* the last utterance is still volatile, so the
    /// interim has to be kept — dropping it loses whole dictations, since a
    /// dictation is frequently only that one sentence. But the drain usually does
    /// finalize it, and then appending it duplicates it.
    ///
    /// - Parameter drainProducedText: whether any finalized segment arrived after
    ///   the interim was set aside. This, not a substring test, is what decides.
    ///   A volatile result and the final it becomes are *supposed* to differ —
    ///   finalizing is where wording, punctuation and capitalization get revised —
    ///   so a `contains` check fails precisely when the drain worked, and appends
    ///   a second, worse copy of the user's last sentence.
    public static func assemble(
        transcript: String,
        carriedInterim: String,
        drainProducedText: Bool,
        segmentsCarryOwnSpacing: Bool,
        startsDictation: Bool = false
    ) -> String {
        let spoken = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let carried = carriedInterim.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !carried.isEmpty else { return spoken }
        // The drain superseded it.
        guard !drainProducedText else { return spoken }
        // Nothing was finalized after the interim — but it may have been finalized
        // *before* the user pressed the key, and then the transcript ends with it.
        // The same words further up are only a phrase said twice. Words that were
        // there before the dictation prove nothing about it.
        guard startsDictation || !lettersAndDigits(spoken).hasSuffix(lettersAndDigits(carried))
        else { return spoken }
        // Untrimmed: its leading space may be the only join between two words, and so
        // may the line break that ends a draft.
        return join(startsDictation ? transcript : spoken, carriedInterim,
                    segmentsCarryOwnSpacing: segmentsCarryOwnSpacing, startsDictation: startsDictation)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Finalizing revises spacing and punctuation, so neither may decide the comparison.
    private static func lettersAndDigits(_ text: String) -> String {
        text.filter { $0.isLetter || $0.isNumber }
    }
}
