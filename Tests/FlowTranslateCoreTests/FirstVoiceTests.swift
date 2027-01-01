import Testing
@testable import FlowTranslateCore

@Suite struct FirstVoiceTests {
    private func window(_ sentences: [(Double, Double)], isLast: Bool = false) -> [Double]? {
        FirstVoice.window(for: sentences.map { (start: $0.0, end: $0.1) }, length: 10, isLast: isLast)
            .map { [Double($0.count), $0.end] }
    }

    @Test func aShortOpeningWaitsForMoreSpeech() {
        #expect(window([]) == nil)
        #expect(window([(0.2, 1.2)]) == nil)
        #expect(window([(0.2, 1.2), (1.7, 3.1)]) == nil)
        #expect(window([(0.2, 1.2), (1.7, 3.1), (3.7, 9.7)]) == [3, 9.7])
    }

    @Test func silenceIsNotSpeech() {
        #expect(window([(0, 1), (20, 21)]) == nil)
    }

    @Test func aLongSentenceDoesNotPushTheFirstOnesOut() {
        #expect(window([(0, 2), (2.3, 4.5), (5, 16)]) == [3, 10])
    }

    @Test func afterALongSilenceTheNewestSecondsCount() {
        #expect(window([(0, 1), (30, 36)]) == [2, 36])
    }

    @Test func aMeetingThatEndsEarlyStillGetsItsNames() {
        #expect(window([(0.2, 1.2), (1.7, 3.1)], isLast: true) == [2, 3.1])
        #expect(window([], isLast: true) == nil)
    }

    @Test func laterSentencesAreNamedOnTheirOwn() {
        #expect(window([(0, 6), (6.5, 8), (9, 12)]) == [1, 6])
    }
}
