import Testing
@testable import FlowTranslateCore

@Suite("Dictation transcript assembly")
struct DictationTranscriptAssemblerTests {

    // MARK: - Joining

    @Test("Apple's segments concatenate — their leading space is the join")
    func appleSegmentsConcatenate() {
        let joined = DictationTranscriptAssembler.join(
            "Hello", " there", segmentsCarryOwnSpacing: true)
        #expect(joined == "Hello there")
    }

    @Test("No space is invented inside a Chinese sentence")
    func chineseSegmentsGetNoSeparator() {
        let joined = DictationTranscriptAssembler.join(
            "為何我開", "內建的", segmentsCarryOwnSpacing: true)
        #expect(joined == "為何我開內建的")
    }

    @Test("Nemotron's bare words get the separator they need")
    func bareWordsGetSeparator() {
        let joined = DictationTranscriptAssembler.join(
            "Hello", "there", segmentsCarryOwnSpacing: false)
        #expect(joined == "Hello there")
    }

    @Test("Bare sentences meet without a space inside Chinese or Japanese only", arguments: [
        ("我們把設定改好了", "然後再跑一次測試", "我們把設定改好了然後再跑一次測試"),
        ("數字正常。", "我們星期四上線", "數字正常。我們星期四上線"),
        ("設定を変えました", "もう一度試します", "設定を変えましたもう一度試します"),
        ("Let's ship it.", "然後通知客戶", "Let's ship it. 然後通知客戶"),
        ("回去看一下", "API 文件", "回去看一下 API 文件"),
        ("先修好。", "Then test", "先修好。Then test"),
        ("안녕하세요", "시작할까요", "안녕하세요 시작할까요"),
    ])
    func bareSentencesJoinByScript(_ left: String, _ right: String, _ joined: String) {
        #expect(DictationTranscriptAssembler.join(left, right, segmentsCarryOwnSpacing: false) == joined)
    }

    /// The Prompt tab joins a *typed draft* to a recognizer segment, and a draft
    /// that ends in a space has already written the join. Adding a second one is
    /// the same defect as the CJK space, just in the other direction.
    @Test("A side that already carries the separator does not get another")
    func existingWhitespaceIsNotDoubled() {
        #expect(DictationTranscriptAssembler.join(
            "Fix the uploader ", "it fails on 5xx", segmentsCarryOwnSpacing: false)
            == "Fix the uploader it fails on 5xx")
        #expect(DictationTranscriptAssembler.join(
            "Fix the uploader", " it fails on 5xx", segmentsCarryOwnSpacing: false)
            == "Fix the uploader it fails on 5xx")
    }

    /// A newline is whitespace too: a dictated list gets its next item on the
    /// next line, not on the next line after a stray leading space.
    @Test("A line break is a join, not something to add a space to")
    func lineBreaksAreLeftAlone() {
        #expect(DictationTranscriptAssembler.join(
            "First item\n", "second item", segmentsCarryOwnSpacing: false)
            == "First item\nsecond item")
    }

    /// The built-in engine's first segment starts without a space, because it never
    /// saw the text that was already in the box.
    @Test("The first segment is spaced from earlier text the way the script writes it", arguments: [
        ("typed", "Please", "typed Please"),
        ("Done.", "Please", "Done. Please"),
        ("typed", "請重試", "typed 請重試"),
        ("修好", "retry", "修好 retry"),
        ("先修好", "再測試", "先修好再測試"),
        ("先修好。", "Then test", "先修好。Then test"),
        ("안녕하세요", "시작할까요", "안녕하세요 시작할까요"),
        ("First item\n", "Second", "First item\nSecond"),
        ("typed", " Please", "typed Please"),
        ("", "Please", "Please"),
    ])
    func firstSegmentAfterEarlierText(_ draft: String, _ segment: String, _ expected: String) {
        for ownSpacing in [true, false] {
            #expect(DictationTranscriptAssembler.join(
                draft, segment, segmentsCarryOwnSpacing: ownSpacing, startsDictation: true) == expected)
        }
        #expect(DictationTranscriptAssembler.assemble(
            transcript: draft, carriedInterim: segment, drainProducedText: false,
            segmentsCarryOwnSpacing: true, startsDictation: true) == expected)
    }

    @Test("Words already in the box do not hide the same words when they are spoken")
    func spokenWordsThatRepeatTheDraftAreKept() {
        let assembled = DictationTranscriptAssembler.assemble(
            transcript: "Fix the uploader", carriedInterim: "uploader", drainProducedText: false,
            segmentsCarryOwnSpacing: true, startsDictation: true)
        #expect(assembled == "Fix the uploader uploader")
    }

    // MARK: - The duplication bug

    /// The regression this type exists for. The drain finalized the utterance and
    /// revised it while doing so, so a substring test could not see that the
    /// interim was already represented — and the user's last sentence was inserted
    /// twice.
    @Test("A revised final does not cause the interim to be appended again")
    func revisedFinalIsNotDuplicated() {
        let assembled = DictationTranscriptAssembler.assemble(
            transcript: "為何我開內建的 Mac，Mac 跟你做的辨識結果會不一樣",
            carriedInterim: "為何我開內建的",       // volatile, pre-revision
            drainProducedText: true,
            segmentsCarryOwnSpacing: true)
        #expect(assembled == "為何我開內建的 Mac，Mac 跟你做的辨識結果會不一樣")
    }

    @Test("Punctuation added during finalization does not cause duplication")
    func punctuationRevisionIsNotDuplicated() {
        let assembled = DictationTranscriptAssembler.assemble(
            transcript: "Let's ship the release build.",
            carriedInterim: "lets ship the release build",
            drainProducedText: true,
            segmentsCarryOwnSpacing: true)
        #expect(assembled == "Let's ship the release build.")
    }

    // MARK: - Keeping the interim when it is all there is

    /// The opposite failure, equally severe: a dictation is frequently one
    /// sentence that never finalizes, and discarding the interim loses all of it.
    @Test("An interim that never finalized is kept")
    func unfinalizedInterimIsKept() {
        let assembled = DictationTranscriptAssembler.assemble(
            transcript: "",
            carriedInterim: "幫我把這段話整理成一封信",
            drainProducedText: false,
            segmentsCarryOwnSpacing: true)
        #expect(assembled == "幫我把這段話整理成一封信")
    }

    @Test("An un-drained interim is appended to earlier finalized text")
    func unfinalizedInterimIsAppended() {
        let assembled = DictationTranscriptAssembler.assemble(
            transcript: "第一句已經完成。",
            carriedInterim: "第二句還在辨識中",
            drainProducedText: false,
            segmentsCarryOwnSpacing: true)
        #expect(assembled == "第一句已經完成。第二句還在辨識中")
    }

    @Test("The leading space of an un-drained segment survives", arguments: [true, false])
    func carriedLeadingSpaceIsTheJoin(ownSpacing: Bool) {
        let assembled = DictationTranscriptAssembler.assemble(
            transcript: "Please add a retry",
            carriedInterim: " to the uploader ",
            drainProducedText: false,
            segmentsCarryOwnSpacing: ownSpacing)
        #expect(assembled == "Please add a retry to the uploader")
    }

    // MARK: - The pre-drain containment case

    @Test("An interim already finalized before the key press is not repeated")
    func alreadyFinalizedInterimIsNotRepeated() {
        let assembled = DictationTranscriptAssembler.assemble(
            transcript: "幫我把這段話整理成一封信",
            carriedInterim: "整理成一封信",
            drainProducedText: false,
            segmentsCarryOwnSpacing: true)
        #expect(assembled == "幫我把這段話整理成一封信")
    }

    /// Spacing and punctuation differ between a final and its interim by design, so
    /// they must not be what decides the comparison.
    @Test("The comparison ignores spacing and punctuation", arguments: [
        ("為何我開內建的 Mac", "為何我開內建的Mac"),
        ("Add a retry to the uploader.", "to the uploader"),
    ])
    func comparisonIgnoresSpacingAndPunctuation(_ transcript: String, _ interim: String) {
        let assembled = DictationTranscriptAssembler.assemble(
            transcript: transcript, carriedInterim: interim, drainProducedText: false,
            segmentsCarryOwnSpacing: true)
        #expect(assembled == transcript)
    }

    @Test("A phrase said earlier does not hide the same words at the end")
    func repeatedPhraseIsKept() {
        let assembled = DictationTranscriptAssembler.assemble(
            transcript: "Fix the uploader. Add a retry to", carriedInterim: " the uploader",
            drainProducedText: false, segmentsCarryOwnSpacing: true)
        #expect(assembled == "Fix the uploader. Add a retry to the uploader")
    }

    // MARK: - Edges

    @Test("An empty interim changes nothing")
    func emptyInterimIsInert() {
        let assembled = DictationTranscriptAssembler.assemble(
            transcript: "完整的句子", carriedInterim: "   ",
            drainProducedText: false, segmentsCarryOwnSpacing: true)
        #expect(assembled == "完整的句子")
    }

    @Test("Nothing recognized yields nothing")
    func emptyEverythingIsEmpty() {
        let assembled = DictationTranscriptAssembler.assemble(
            transcript: "", carriedInterim: "",
            drainProducedText: false, segmentsCarryOwnSpacing: true)
        #expect(assembled.isEmpty)
    }
}
