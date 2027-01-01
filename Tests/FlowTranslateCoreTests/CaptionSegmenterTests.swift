import Testing
@testable import FlowTranslateCore

@Suite struct CaptionSegmenterTests {

    /// Words 0.25 s apart; "(1.2)" after a word makes that pause before the next one.
    private func words(_ text: String, wordLength: Double = 0.25) -> [CaptionSegmenter.Word] {
        var time = 0.0, words: [CaptionSegmenter.Word] = []
        for item in text.split(separator: " ") {
            if item.hasPrefix("("), let pause = Double(item.dropFirst().dropLast()) {
                time += pause - wordLength * 0.4
                continue
            }
            words.append(.init(text: String(item), start: time, end: time + wordLength * 0.6))
            time += wordLength
        }
        return words
    }

    private func characters(_ text: String) -> [CaptionSegmenter.Word] {
        text.enumerated().map { .init(text: String($1), start: Double($0) * 0.18, end: Double($0) * 0.18) }
    }

    /// The first caption cut from `open`, with every word complete and nothing on screen yet.
    private func firstCaption(_ open: [CaptionSegmenter.Word], script: CaptionSegmenter.Script = .english,
                              shown: Int = 0, silence: Double = 0.1) -> String? {
        let end = open[open.count - 1].end
        return CaptionSegmenter(script: script)
            .finishedCount(in: open, shown: shown, now: end + silence, lastArrival: end + silence - 0.56, chunk: 0.56)
            .map { open.prefix($0).map(\.text).joined(separator: script == .english ? " " : "") }
    }

    // MARK: - English

    @Test func breaksWherePauseAndGrammarAgree() {
        #expect(firstCaption(words("we moved the launch to the first week of June (0.6) so the team has more time"))
            == "we moved the launch to the first week of June")
        #expect(firstCaption(words("we moved the launch to the (0.6) first week of June")) == nil)
    }

    @Test func andBreaksOnlyBeforeAClause() {
        let caption = "we moved the launch to June"
        #expect(firstCaption(words(caption + " (0.4) and we should tell the team")) == caption)
        #expect(firstCaption(words(caption + " (0.4) and July for the team")) == nil)
    }

    @Test func aQuestionOpensASentence() {
        let caption = "thanks for joining the meeting today"
        #expect(firstCaption(words(caption + " (0.6) can you see my screen")) == caption)
        #expect(firstCaption(words(caption + " (0.6) can wait my screen")) == nil)
    }

    @Test func recognizedFullStopBreaksWithoutAPause() {
        #expect(firstCaption(words("we moved the launch to June. it gives the team more time"))
            == "we moved the launch to June.")
    }

    @Test func periodsOfTitlesAndAbbreviationsEndNothing() {
        #expect(firstCaption(words("yesterday we met with Dr. Smith at the clinic")) == nil)
        #expect(firstCaption(words("yesterday we talked to Mr. (1.0) No about the plan")) == nil)
        #expect(firstCaption(words("we opened two offices in the U.S. market this year")) == nil)
    }

    @Test func listsStayInOneCaption() {
        #expect(firstCaption(words("the shop is open on Monday, (0.4) Wednesday, (0.4) and Friday (0.3) every week")) == nil)
        #expect(firstCaption(words("please bring your new badge (0.9) your laptop and the charger")) == nil)
        #expect(firstCaption(words("please bring your new badge (0.9) our office opens at nine")) == "please bring your new badge")
    }

    @Test func hesitationDoesNotHideTheNextSentence() {
        let caption = "we agreed to move the launch to June"
        #expect(firstCaption(words(caption + " (0.5) um so the team has more time")) == caption)
        #expect(firstCaption(words(caption + " (0.5) um table with the numbers")) == nil)
    }

    @Test func aPauseIsMeasuredInWordLengths() {
        let text = "I called them about the broken printer (0.3) they said it takes a week"
        #expect(firstCaption(words(text, wordLength: 0.18)) == "I called them about the broken printer")
        #expect(firstCaption(words(text, wordLength: 0.45)) == nil)
    }

    // MARK: - Limits

    @Test func atMostFiveShownWordsMove() {
        let open = words("we moved the launch to June. it gives the whole team more time")
        #expect(firstCaption(open, shown: 11) == "we moved the launch to June.")
        #expect(firstCaption(open, shown: 12) == nil)
    }

    @Test func theNewestWordWaitsOneChunk() {
        let open = words("we moved the launch to June. it"), segmenter = CaptionSegmenter(script: .english)
        for chunk in [0.56, 1.12, 2.24] {
            func count(after wait: Double) -> Int? {
                segmenter.finishedCount(in: open, shown: 0, now: 2 + wait, lastArrival: 2, chunk: chunk)
            }
            #expect(count(after: 0) == nil)
            #expect(count(after: chunk / 2) == nil)
            #expect(count(after: chunk) == 6)
        }
    }

    @Test func silenceClosesAFinishedSentenceOnly() {
        let finished = words("we moved the launch to June.")
        #expect(firstCaption(finished, silence: 0.7) == nil)
        #expect(firstCaption(finished, silence: 0.8) == "we moved the launch to June.")
        #expect(firstCaption(words("we moved the launch to the"), silence: 5) == nil)
        #expect(firstCaption(words("oh nice."), silence: 5) == nil)
    }

    @Test func aLongSentenceAcceptsAWeakerBreak() {
        let caption = "we moved the launch to June", rest = " (0.3) our plan of the new office of the old part of the town"
        #expect(firstCaption(words(caption + rest)) == nil)
        #expect(firstCaption(words(caption + rest + rest.replacingOccurrences(of: "(0.3) ", with: "of "))) == caption)
        let clause = "我们在公司里面讨论那个客户", more = "但是昨天下午发给公司的那个文件里面写着很多东西"
        #expect(firstCaption(characters(clause + more.prefix(7)), script: .chinese) == nil)
        #expect(firstCaption(characters(clause + more), script: .chinese) == clause)
    }

    @Test func fortyWordsAlwaysEnd() {
        // A word that never ends a sentence, so only the length can close it.
        let open = words(Array(repeating: "the", count: 41).joined(separator: " "))
        #expect(firstCaption(Array(open.dropLast()), shown: 38) == nil)
        #expect(firstCaption(open, shown: 38) != nil)
    }

    // MARK: - Other scripts

    @Test func chineseBreaksBetweenWordsOnly() {
        let text = "我们上个礼拜把那个新的功能上线了然后有几个客户说按钮点了没有反应"
        let ends = CaptionLexicon.chineseWordEnds(text.map(String.init))
        #expect(!ends.contains(text.distance(from: text.startIndex, to: text.firstIndex(of: "客")!)))
        for shown in stride(from: 0, through: text.count, by: 3) {
            guard let caption = firstCaption(characters(text), script: .chinese, shown: shown) else { continue }
            #expect(ends.contains(caption.count - 1), "\(caption)")
        }
    }

    @Test func chineseCommaEndsAClause() {
        #expect(firstCaption(characters("我们上个礼拜把新的功能上线了，然后有几个客户说没有反应"), script: .chinese)
            == "我们上个礼拜把新的功能上线了，")
    }

    @Test func traditionalAndSimplifiedPhrasesScoreAlike() {
        #expect(CaptionLexicon.chineseEnd("他說因為") == CaptionLexicon.chineseEnd("他说因为"))
        #expect(CaptionLexicon.chineseStart("雖然下雨") == CaptionLexicon.chineseStart("虽然下雨"))
        #expect(CaptionLexicon.chineseStart("虽然下雨") > 0)
    }

    @Test func otherLanguagesUsePunctuationAndPause() {
        for (caption, next) in [("mañana vamos a la playa con los niños.", "hace mucho calor aquí"),
                                ("आज हम नई योजना के बारे में बात करेंगे।", "पानी की समस्या है"),
                                ("هل يستطيع أحد منكم المساعدة يوم السبت؟", "المشكلة هي الماء")] {
            #expect(firstCaption(words(caption + " (0.5) " + next), script: .spaced) == caption.filter { $0 != " " })
            #expect(firstCaption(words(caption.dropLast() + " (0.5) " + next), script: .spaced) == nil)
        }
    }
}
