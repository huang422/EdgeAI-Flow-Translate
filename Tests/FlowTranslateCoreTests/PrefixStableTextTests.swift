import XCTest
@testable import FlowTranslateCore

final class PrefixStableTextTests: XCTestCase {

    /// Feeds one candidate per second and returns what was shown after each.
    private func shown(_ candidates: [String], every step: TimeInterval = 1) -> [String] {
        var text = PrefixStableText()
        return candidates.enumerated().map { text.update(candidate: $1, at: Double($0) * step) }
    }

    // MARK: - Growing

    func testFirstCandidateShowsWithoutItsLastCharacters() {
        XCTAssertEqual(shown(["我們明天要去商店買東西"]), ["我們明天要去"])
    }

    func testTooShortOrEmptyCandidatesShowNothing() {
        XCTAssertEqual(shown(["", "   ", "我想要", "我想要去吧"]), ["", "", "", ""])
    }

    func testOnlyWhatTwoCandidatesAgreeOnIsAdded() {
        XCTAssertEqual(shown(["我們明天要去商店買東西", "我們明天要去商店買一些新鮮的水果", "我們明天要去商店買一些新鮮的水果和牛奶給你"]),
                       ["我們明天要去", "我們明天要去商店買", "我們明天要去商店買一些新鮮的水果"])
    }

    func testAShorterCandidateTakesNothingAway() {
        XCTAssertEqual(shown(["我們明天要去商店買東西", "我們明天要去"], every: 5), ["我們明天要去", "我們明天要去"])
    }

    // MARK: - Replacing

    private let first = "我們明天要去商店買東西", other = "明天我們會去商店買一些東西回來"

    func testOneDifferentCandidateChangesNothing() {
        XCTAssertEqual(shown([first, other], every: 60), ["我們明天要去", "我們明天要去"])
    }

    func testAgreedNewWordingReplacesOnceItWasReadLongEnough() {
        XCTAssertEqual(shown([first, other, other], every: 0.9).last, "我們明天要去")
        XCTAssertEqual(shown([first, other, other], every: 1).last, "明天我們會去商店買一")
    }

    func testReplacementWaitsForTwoSecondsAfterEveryChange() {
        var text = PrefixStableText()
        text.update(candidate: "我們明天要去商店買東西", at: 0)
        text.update(candidate: "我們明天要去商店買東西吃喝", at: 1.5)
        text.update(candidate: other, at: 2)
        XCTAssertEqual(text.update(candidate: other, at: 3.4), "我們明天要去商店")
        XCTAssertEqual(text.update(candidate: other, at: 3.5), "明天我們會去商店買一")
    }

    func testAShorterAgreementNeverReplaces() {
        let long = "我們明天要去商店買很多東西回來"
        XCTAssertEqual(shown([long, "明天去商店買些東西", "明天去商店買些東西"], every: 10).last, "我們明天要去商店買很")
    }

    func testResetForgetsTheLastSentence() {
        var text = PrefixStableText()
        text.update(candidate: first, at: 0)
        text.reset()
        XCTAssertEqual(text.displayed, "")
        XCTAssertEqual(text.update(candidate: other, at: 0.1), "明天我們會去商店買一")
    }

    // MARK: - Spaced scripts

    func testLatinTextNeverEndsInsideAWord() {
        XCTAssertEqual(PrefixStableText.agreed("I want to compute this", "I want to computer science", holdBack: 0), "I want to")
        XCTAssertEqual(PrefixStableText.agreed("I want to go home now", "I want to go home now", holdBack: 5), "I want to go")
        XCTAssertEqual(PrefixStableText.agreed("Hello", "Helmet on", holdBack: 0), "")
    }

    func testCJKAgreementStopsAtAnyCharacter() {
        XCTAssertEqual(PrefixStableText.agreed("我想要去商店", "我想要去學校", holdBack: 0), "我想要去")
        XCTAssertEqual(PrefixStableText.agreed("abc", "xyz", holdBack: 0), "")
    }

    // MARK: - What is sent to the translator

    func testTheLastWordWaitsUntilItIsComplete() {
        XCTAssertEqual(PrefixStableText.settledSource("Henry F Philli"), nil)
        XCTAssertEqual(PrefixStableText.settledSource("The screw was made by Philli"), "The screw was made by")
        XCTAssertEqual(PrefixStableText.settledSource("That is not true."), "That is not true.")
        XCTAssertEqual(PrefixStableText.settledSource("Yes, sure."), nil)
        XCTAssertEqual(PrefixStableText.settledSource(""), nil)
    }

    func testTextWithoutSpacesIsSentWhole() {
        XCTAssertEqual(PrefixStableText.settledSource("今日の会議"), "今日の会議")
        XCTAssertEqual(PrefixStableText.settledSource("오늘 회의에서 새로운 일정을"), "오늘 회의에서 새로운")
    }
}
