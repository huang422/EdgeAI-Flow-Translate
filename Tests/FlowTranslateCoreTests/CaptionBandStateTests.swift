import XCTest
@testable import FlowTranslateCore

final class CaptionBandStateTests: XCTestCase {

    private let u1 = UUID(), u2 = UUID(), u3 = UUID()

    // MARK: - Interim → in-place commit (the anti-jump core)

    func testInterimCreatesSlot() {
        var band = CaptionBandState(historyLimit: 1)
        band.interim(id: u1, source: .system, english: "hello", chinese: nil, expectsTranslation: true)
        XCTAssertEqual(band.slot?.id, u1)
        XCTAssertEqual(band.slot?.english, "hello")
        XCTAssertFalse(band.slot?.isFinal ?? true)
    }

    func testInterimUpdatesSameSlotIdentity() {
        var band = CaptionBandState(historyLimit: 1)
        band.interim(id: u1, source: .system, english: "hello", chinese: nil, expectsTranslation: true)
        band.interim(id: u1, source: .system, english: "hello world", chinese: "哈囉", expectsTranslation: true)
        XCTAssertEqual(band.slot?.id, u1)                       // identity stable → no view jump
        XCTAssertEqual(band.slot?.english, "hello world")
        XCTAssertEqual(band.slot?.chinese, "哈囉")
    }

    func testCommitMorphsSlotInPlace() {
        var band = CaptionBandState(historyLimit: 1)
        band.interim(id: u1, source: .system, english: "so um hello world", chinese: nil, expectsTranslation: true)
        band.commit(id: u1, source: .system,
                    english: "So hello world.", expectsTranslation: true)
        XCTAssertEqual(band.slot?.id, u1)                       // SAME identity after finalize
        XCTAssertEqual(band.slot?.english, "So hello world.")   // cleaned text morphed in
        XCTAssertTrue(band.slot?.isFinal ?? false)
        XCTAssertTrue(band.committed.isEmpty)                   // nothing rolled up yet
    }

    // MARK: - Roll-up on next utterance

    func testRollUpKeepsWholeBilingualParagraphIdentityAndText() {
        var band = CaptionBandState(historyLimit: 2)
        let translation = "第一個段落要整段往上推，這是不能消失的完整句尾。"
        band.interim(id: u1, source: .system, english: "First paragraph.",
                     chinese: translation, expectsTranslation: true)
        band.commit(id: u1, source: .system,
                    english: "First paragraph.", expectsTranslation: true)
        let paragraph = band.slot
        band.interim(id: u2, source: .system, english: "Next paragraph.",
                     chinese: nil, expectsTranslation: true)
        XCTAssertEqual(band.committed.last, paragraph)
        // An unfinished translation is still allowed to finish in history;
        // stability must not freeze an incomplete provisional translation.
        band.translation(id: u1, text: translation + "晚到的完整補譯。")
        XCTAssertEqual(band.committed.last?.id, paragraph?.id)
        XCTAssertEqual(band.committed.last?.chinese, translation + "晚到的完整補譯。")
    }

    func testNewUtteranceRollsUpFinalizedSlot() {
        var band = CaptionBandState(historyLimit: 2)
        band.interim(id: u1, source: .system, english: "one", chinese: nil, expectsTranslation: false)
        band.commit(id: u1, source: .system, english: "One.", expectsTranslation: false)
        // The finalized sentence stays in the slot until the NEXT utterance starts.
        band.interim(id: u2, source: .system, english: "two", chinese: nil, expectsTranslation: false)
        XCTAssertEqual(band.committed.map(\.english), ["One."])
        XCTAssertEqual(band.slot?.id, u2)
        XCTAssertEqual(band.slot?.english, "two")
    }

    func testNewSourceRollsUpUnfinalizedTextWithoutChangingIt() {
        var band = CaptionBandState(historyLimit: 2)
        band.interim(id: u1, source: .system, english: "half a sent", chinese: nil, expectsTranslation: false)
        band.interim(id: u2, source: .microphone, english: "mic talks", chinese: nil, expectsTranslation: false)
        XCTAssertEqual(band.committed.map(\.english), ["half a sent"])
        XCTAssertFalse(band.committed[0].isOpen)
        XCTAssertTrue(band.visibleLines(showInterim: false).isEmpty)
        XCTAssertEqual(band.slot?.id, u2)
    }

    func testCommittingStartsTheNextLineWithOnlyTheRemainingWords() {
        var band = CaptionBandState(historyLimit: 2)
        band.interim(id: u1, source: .system, english: "We moved the launch. it gives", chinese: nil,
                     expectsTranslation: false)
        band.commit(id: u1, source: .system, english: "We moved the launch.", expectsTranslation: false)
        band.interim(id: u2, source: .system, english: "it gives us", chinese: nil, expectsTranslation: false)
        XCTAssertEqual(band.visibleLines(showInterim: true).map(\.originalRows.rows),
                       [["We moved the launch."], ["it gives us"]])
        XCTAssertEqual(band.visibleLines(showInterim: true).map(\.id), [u1, u2])
    }

    func testALateSpeakerNameChangesOnlyTheLabel() {
        var band = CaptionBandState(historyLimit: 2)
        band.interim(id: u1, source: .system, english: "We can ship.", chinese: "可以出貨。", expectsTranslation: true)
        band.commit(id: u1, source: .system, english: "We can ship.", expectsTranslation: true)
        band.interim(id: u2, source: .system, english: "Ready", chinese: nil, expectsTranslation: true)
        var expected = band.visibleLines(showInterim: true)
        band.setSpeaker(id: u1, label: "Claude Mango")
        expected[0].speakerLabel = "Claude Mango"
        XCTAssertEqual(band.visibleLines(showInterim: true), expected)
        band.setSpeaker(id: UUID(), label: "Nobody")            // evicted meanwhile → no-op
        XCTAssertEqual(band.visibleLines(showInterim: true), expected)
    }

    func testReturningSourceGoesOnWhereItsSentenceWasRead() {
        var band = CaptionBandState(historyLimit: 2)
        band.interim(id: u1, source: .system, english: "We checked", chinese: nil, expectsTranslation: false)
        band.interim(id: u2, source: .microphone, english: "Right", chinese: nil, expectsTranslation: false)
        band.interim(id: u1, source: .system, english: "We checked the report", chinese: nil, expectsTranslation: false)
        XCTAssertEqual(band.visibleLines(showInterim: true).map(\.english), ["We checked the report", "Right"])
        band.commit(id: u1, source: .system, english: "We checked the report yesterday.", expectsTranslation: false)
        XCTAssertEqual(band.committed.map(\.english), ["We checked the report yesterday."])
        XCTAssertEqual(band.committed.map(\.isFinal), [true])
        XCTAssertEqual(band.slot?.english, "Right")
    }

    func testHistoryEviction() {
        var band = CaptionBandState(historyLimit: 1)
        band.interim(id: u1, source: .system, english: "1", chinese: nil, expectsTranslation: false)
        band.commit(id: u1, source: .system, english: "One.", expectsTranslation: false)
        band.interim(id: u2, source: .system, english: "2", chinese: nil, expectsTranslation: false)
        band.commit(id: u2, source: .system, english: "Two.", expectsTranslation: false)
        band.interim(id: u3, source: .system, english: "3", chinese: nil, expectsTranslation: false)
        XCTAssertEqual(band.committed.map(\.english), ["Two."])   // "One." evicted
        XCTAssertEqual(band.slot?.english, "3")
    }

    // MARK: - Background-source commit

    func testBackgroundCommitInsertsIntoHistory() {
        var band = CaptionBandState(historyLimit: 2)
        band.interim(id: u1, source: .system, english: "video talks", chinese: nil, expectsTranslation: false)
        // Mic utterance finalizes but was never the displayed interim.
        band.commit(id: u2, source: .microphone,
                    english: "Mic sentence.", expectsTranslation: false)
        XCTAssertEqual(band.committed.map(\.english), ["Mic sentence."])
        XCTAssertEqual(band.slot?.english, "video talks")       // slot untouched
        XCTAssertFalse(band.slot?.isFinal ?? true)
    }

    func testBackgroundCommitRollsUpFinalizedSlotFirst() {
        var band = CaptionBandState(historyLimit: 3)
        band.interim(id: u1, source: .system, english: "one", chinese: nil, expectsTranslation: false)
        band.commit(id: u1, source: .system, english: "One.", expectsTranslation: false)
        band.commit(id: u2, source: .microphone, english: "Mic.", expectsTranslation: false)
        // Chronological: One. then Mic. — and the slot is free.
        XCTAssertEqual(band.committed.map(\.english), ["One.", "Mic."])
        XCTAssertNil(band.slot)
    }

    // MARK: - Translation routing

    func testTranslationRoutesToSlotAndHistory() {
        var band = CaptionBandState(historyLimit: 2)
        band.commit(id: u1, source: .system, english: "First.", expectsTranslation: true)
        band.interim(id: u2, source: .system, english: "b", chinese: "乙", expectsTranslation: true)
        band.commit(id: u2, source: .system, english: "Second.", expectsTranslation: true)
        XCTAssertEqual(band.slot?.chinese, "乙")                 // no blank while the accurate one is on its way
        band.translation(id: u1, text: "第一句。")
        band.translation(id: u2, text: "第二句。")
        XCTAssertEqual(band.committed.first?.chinese, "第一句。")
        XCTAssertEqual(band.slot?.chinese, "第二句。")
    }

    func testInterimTranslationOnlyTouchesLiveSlot() {
        var band = CaptionBandState(historyLimit: 1)
        band.interim(id: u1, source: .system, english: "a", chinese: nil, expectsTranslation: true)
        band.interimTranslation(id: u1, text: "甲")
        XCTAssertEqual(band.slot?.chinese, "甲")
        band.commit(id: u1, source: .system, english: "A.", expectsTranslation: true)
        band.interimTranslation(id: u1, text: "乙")   // finalized → ignored
        XCTAssertEqual(band.slot?.chinese, "甲")
    }

    // MARK: - Discard (filler-only utterances)

    func testDiscardDropsUnfinalizedSlot() {
        var band = CaptionBandState(historyLimit: 1)
        band.interim(id: u1, source: .system, english: "um", chinese: nil, expectsTranslation: false)
        band.discard(id: u1)
        XCTAssertNil(band.slot)
        XCTAssertFalse(band.hasContent)
    }

    func testDiscardNeverTouchesFinalizedSlotOrOtherUtterance() {
        var band = CaptionBandState(historyLimit: 1)
        band.interim(id: u1, source: .system, english: "one", chinese: nil, expectsTranslation: false)
        band.commit(id: u1, source: .system, english: "One.", expectsTranslation: false)
        band.discard(id: u1)                          // finalized → keep
        XCTAssertEqual(band.slot?.english, "One.")
        band.interim(id: u2, source: .system, english: "two", chinese: nil, expectsTranslation: false)
        band.discard(id: u1)                          // stale id → no-op
        XCTAssertEqual(band.slot?.english, "two")
    }

    // MARK: - Pin

    func testPinFreezesDisplayAndCountsCommits() {
        var band = CaptionBandState(historyLimit: 2)
        band.interim(id: u1, source: .system, english: "one", chinese: nil, expectsTranslation: false)
        band.commit(id: u1, source: .system, english: "One.", expectsTranslation: false)
        band.pin()
        XCTAssertEqual(band.visibleSlot?.english, "One.")
        // Two sentences arrive while pinned.
        for (id, text) in [(u2, "Two."), (u3, "Three.")] {
            band.interim(id: id, source: .system, english: "x", chinese: nil, expectsTranslation: false)
            band.commit(id: id, source: .system, english: text, expectsTranslation: false)
        }
        XCTAssertEqual(band.pendingWhilePinned, 2)              // counts EVENTS, not array diffs
        XCTAssertEqual(band.visibleSlot?.english, "One.")       // frozen view
        XCTAssertEqual(band.slot?.english, "Three.")            // live state advanced
        band.unpin()
        XCTAssertEqual(band.pendingWhilePinned, 0)
        XCTAssertEqual(band.visibleSlot?.english, "Three.")
    }

    /// The buffer is capped, so the badge has to count events and not its length.
    func testPendingCountKeepsCountingPastHistoryLimit() {
        var band = CaptionBandState(historyLimit: 1)
        for i in 0..<8 {
            let uid = UUID()
            band.interim(id: uid, source: .system, english: "s\(i)", chinese: nil, expectsTranslation: false)
            band.commit(id: uid, source: .system, english: "S\(i).", expectsTranslation: false)
        }
        band.pin()
        for i in 8..<14 {
            let uid = UUID()
            band.interim(id: uid, source: .system, english: "s\(i)", chinese: nil, expectsTranslation: false)
            band.commit(id: uid, source: .system, english: "S\(i).", expectsTranslation: false)
        }
        XCTAssertEqual(band.pendingWhilePinned, 6)
    }

    // MARK: - Lifecycle

    func testClearResetsEverything() {
        var band = CaptionBandState(historyLimit: 2)
        band.interim(id: u1, source: .system, english: "a", chinese: nil, expectsTranslation: false)
        band.commit(id: u1, source: .system, english: "A.", expectsTranslation: false)
        band.pin()
        band.clear()
        XCTAssertFalse(band.hasContent)
        XCTAssertFalse(band.isPinned)
    }
}
