import Testing
@testable import FlowTranslateCore

@Suite struct SentenceStreamTests {

    private let chunk = 8_960
    private var step: Double { Double(chunk) / 16_000 }

    /// Tokens as the recognizer writes them: "▁" starts a word, one token every 0.12 s.
    private func tokens(_ pieces: String, from start: Double = 0) -> [TimedTextToken] {
        pieces.split(separator: " ").enumerated().map {
            TimedTextToken(text: String($1), startTime: start + Double($0) * 0.12)
        }
    }

    /// Feeds `tokens` in whole chunks, then closes, as the recognizer service does.
    private func run(_ stream: inout SentenceStream, _ tokens: [TimedTextToken], step: Double,
                     each: (SentenceStream, [SentenceStream.Sentence]) -> Void = { _, _ in }) -> [SentenceStream.Sentence] {
        var sentences: [SentenceStream.Sentence] = [], waiting = tokens[...], now = 0.0
        while !waiting.isEmpty {
            now += step
            let arrived = waiting.prefix { $0.startTime < now }
            waiting = waiting.dropFirst(arrived.count)
            let finished = stream.ingest(Array(arrived), now: now)
            sentences += finished
            each(stream, finished)
        }
        return sentences + [stream.close()].compactMap { $0 }
    }

    private let english = "▁we ▁mov ed ▁the ▁launch ▁to ▁June . ▁it ▁give s ▁the ▁team ▁more ▁time . ▁I ▁don ' t ▁know "
        + "▁if ▁the ▁bank ▁can ▁answer ▁in ▁three ▁day s . ▁so ▁we ▁should ▁ ask ▁them ▁today"

    private func letters(_ text: String) -> String { text.filter { $0.isLetter || $0.isNumber } }

    // MARK: - Nothing lost, nothing rewritten

    @Test func joinedSentencesEqualJoinedTokensForAnySplit() {
        let expected = english.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "▁", with: " ")
        let characters = Array(expected.replacingOccurrences(of: " ", with: "▁"))
        var random = SeededRandom(state: 7)
        for _ in 0..<40 {
            var pieces: [String] = [], piece = ""
            for character in characters {
                if character == "▁" || Int.random(in: 0..<3, using: &random) == 0, !piece.isEmpty {
                    pieces.append(piece)
                    piece = ""
                }
                piece.append(character)
            }
            pieces.append(piece)
            var stream = SentenceStream(language: "en-US", chunkSamples: chunk), shown: [SentenceStream.Sentence.ID: String] = [:]
            let sentences = run(&stream, tokens(pieces.joined(separator: " ")), step: step) { stream, finished in
                for sentence in finished {
                    let before = shown[sentence.id] ?? ""
                    #expect(before.hasPrefix(sentence.text) || sentence.text.hasPrefix(before))
                }
                #expect(stream.tail.hasPrefix(shown[stream.openID] ?? ""))
                shown[stream.openID] = stream.tail
            }
            // A mark decoded after its sentence was committed is dropped, a letter never is.
            #expect(sentences.map { letters($0.text) }.joined() == letters(expected))
            #expect(zip(sentences, sentences.dropFirst()).allSatisfy { $0.start < $0.end && $0.end <= $1.start + 0.08 })
        }
    }

    @Test func theOpenIDBecomesTheCommittedID() {
        var stream = SentenceStream(language: "en-US", chunkSamples: chunk), previous = stream.openID
        _ = run(&stream, tokens(english), step: step) { stream, finished in
            if let first = finished.first { #expect(first.id == previous) }
            #expect(!finished.contains { $0.id == stream.openID })
            previous = stream.openID
        }
        #expect(stream.openID != previous)
        #expect(stream.tail.isEmpty)
    }

    @Test func silenceCommitsAndLatePunctuationIsDropped() {
        var stream = SentenceStream(language: "en-US", chunkSamples: chunk)
        #expect(stream.ingest(tokens("▁we ▁can ▁start ▁the ▁meeting"), now: 0.56).isEmpty)
        #expect(stream.ingest([], now: 1.12).isEmpty)
        let sentence = stream.ingest([], now: 2.24).first
        #expect(sentence?.text == "we can start the meeting")
        #expect(sentence.map { abs($0.end - 0.56) < 0.001 } == true)
        #expect(stream.ingest(tokens(". ▁great", from: 2.3), now: 2.8).isEmpty)
        #expect(stream.tail == "great")
    }

    @Test func aLateWordPieceStartsTheNextSentence() {
        var stream = SentenceStream(language: "en-US", chunkSamples: chunk)
        _ = stream.ingest(tokens("▁we ▁can ▁start ▁the ▁meet"), now: 0.56)
        #expect(stream.ingest([], now: 2.24).map(\.text) == ["we can start the meet"])
        _ = stream.ingest(tokens("ing ▁now", from: 2.3), now: 2.8)
        #expect(stream.close()?.text == "ing now")
    }

    @Test func anOpeningMarkBelongsToTheNextWord() {
        var stream = SentenceStream(language: "es-ES", chunkSamples: chunk)
        let first = "▁plant amos ▁ve inte ▁ár bol es ▁en ▁el ▁par que .", second = "▁ ¿ Qui én ▁puede ▁ayudar ?"
        let sentences = run(&stream, tokens(first) + tokens(second, from: 2.2), step: step)
        #expect(sentences.map(\.text) == ["plantamos veinte árboles en el parque.", "¿Quién puede ayudar?"])
    }

    @Test func closeCommitsTheRestAndTheStreamGoesOn() {
        var stream = SentenceStream(language: "en-US", chunkSamples: chunk)
        _ = stream.ingest(tokens("▁and ▁then ▁the"), now: 0.56)
        #expect(stream.close()?.text == "and then the")
        #expect(stream.close() == nil)
        #expect(stream.ingest([], now: 0.6).isEmpty)
        // After a decoder reset the first token may come without its word mark.
        _ = stream.ingest(tokens("next ▁word", from: 3), now: 3.36)
        #expect(stream.tail == "next word")
    }

    // MARK: - Live tail

    @Test func visibleTailWaitsBehindAProbableBreakAndNeverShrinks() {
        var stream = SentenceStream(language: "en-US", chunkSamples: chunk), id = stream.openID, shown = ""
        // "and" is on screen before "we" makes the break in front of it probable.
        let spoken = tokens("▁we ▁moved ▁the ▁launch ▁to ▁June . ▁it ▁gives ▁the ▁team ▁more ▁time")
            + tokens("▁and ▁we ▁should ▁tell ▁them", from: 1.7)
        _ = run(&stream, spoken, step: 0.12) { stream, _ in
            #expect(stream.tail.hasPrefix(stream.visibleTail))
            if stream.openID == id { #expect(stream.visibleTail.hasPrefix(shown)) }
            (id, shown) = (stream.openID, stream.visibleTail)
        }
        _ = stream.ingest(tokens("▁we ▁moved ▁the ▁launch ▁to ▁June . ▁it", from: 5), now: 6)
        #expect(stream.visibleTail == "we moved the launch to June.")
        #expect(stream.tail == "we moved the launch to June. it")
    }

    @Test func aCommitMovesAtMostFiveVisibleWords() {
        // The best break stays after "June" while the sentence grows far past it.
        let spoken = tokens("▁we ▁moved ▁the ▁launch ▁to ▁the ▁first ▁week ▁of ▁June")
            + tokens(Array(repeating: "▁the ▁plan ▁of ▁the ▁new ▁office ▁of", count: 6).joined(separator: " "), from: 1.4)
        var stream = SentenceStream(language: "en-US", chunkSamples: chunk), visible = 0
        let sentences = run(&stream, spoken, step: step) { stream, finished in
            if let first = finished.first { #expect(visible - first.text.split(separator: " ").count <= 5) }
            visible = stream.visibleTail.split(separator: " ").count
        }
        #expect(sentences.count > 1)
    }

    // MARK: - Tiers

    @Test func onlyWholeChunksCountAsDecoded() {
        for tier in [8_960, 17_920, 35_840] {
            let stream = SentenceStream(language: "en-US", chunkSamples: tier)
            #expect(stream.decodedSamples(of: tier - 1) == 0)
            #expect(stream.decodedSamples(of: tier) == tier)
            #expect(stream.decodedSamples(of: tier * 3 + 640) == tier * 3)
        }
    }

    @Test func largerChunksGiveTheSameSentences() {
        let results = [1, 2, 4].map { tier in
            var stream = SentenceStream(language: "en-US", chunkSamples: chunk * tier)
            return run(&stream, tokens(english), step: step * Double(tier)).map(\.text)
        }
        #expect(results[0] == [
            "we moved the launch to June.", "it gives the team more time.",
            "I don't know if the bank can answer in three days.", "so we should ask them today",
        ])
        #expect(results[1] == results[0])
        #expect(results[2] == results[0])
    }

    @Test func theLookAheadIsOneChunkOfTheTier() {
        for tier in [1, 2, 4] {
            var stream = SentenceStream(language: "en-US", chunkSamples: chunk * tier)
            _ = stream.ingest(tokens("▁we ▁moved ▁the ▁launch ▁to ▁June . ▁it"), now: 2.24)
            #expect(stream.ingest([], now: 2.24 + step * Double(tier) * 0.9).isEmpty)
            #expect(stream.ingest([], now: 2.24 + step * Double(tier)).map(\.text) == ["we moved the launch to June."])
        }
    }

    // MARK: - Languages

    @Test func anEnglishWordInsideChineseStaysWhole() {
        var stream = SentenceStream(language: "zh-CN", chunkSamples: chunk)
        _ = stream.ingest(tokens("▁我 们 在 G it H ub 上 ▁P R 2 0 2 4"), now: 2)
        #expect(stream.tail == "我们在GitHub上 PR2024")
        #expect(stream.visibleTail == stream.tail)
        let chinese = "我 们 上 个 礼 拜 把 新 的 A P I 上 线 了 ， 然 后 有 几 个 客 户 说 没 有 反 应"
        var second = SentenceStream(language: "zh-CN", chunkSamples: chunk)
        #expect(run(&second, tokens(chinese), step: step).first?.text == "我们上个礼拜把新的API上线了，")
    }

    @Test func autoFollowsTheSpokenLanguage() {
        // Only the word lists of the right language see these breaks.
        for (first, second) in [("▁we ▁moved ▁the ▁launch ▁to ▁June", "▁so ▁the ▁team ▁has ▁more ▁time"),
                                ("我 们 上 个 礼 拜 去 看 了 新 房 子", "但 是 太 贵 了 没 有 买")] {
            var stream = SentenceStream(language: "auto", chunkSamples: chunk)
            let start = Double(first.split(separator: " ").count) * 0.12 + 0.5
            #expect(run(&stream, tokens(first) + tokens(second, from: start), step: step).count == 2)
        }
    }
}

/// SplitMix64, so a failing split can be replayed.
private struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
