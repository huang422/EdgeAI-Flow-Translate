import Foundation
import NaturalLanguage

/// Grammar evidence for caption breaks. One point is about 0.4 log-odds that a sentence ends there.
enum CaptionLexicon {

    /// One recognized word, reduced to what the scores need.
    struct Token {
        /// Lowercased, without punctuation.
        let bare: String
        /// Points for the recognizer's own punctuation.
        let mark: Double
        let hasComma: Bool

        init(_ text: String) {
            let text = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            bare = String(text.filter { $0.isLetter || $0.isNumber || $0 == "'" })
                .trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            hasComma = text.last.map { ",，、".contains($0) } ?? false
            // "Dr." and "U.S." carry a period that ends nothing.
            let isAbbreviation = text.last == "." && (titles.contains(bare) || text.dropLast().contains("."))
            switch text.last {
            case ".", "?", "!", "。", "？", "！", "।", "؟": mark = isAbbreviation || hardEnd.contains(bare) ? 0 : 6
            case ",", "，", "、", "،", ";", "；": mark = 3
            default: mark = 0
            }
        }
    }

    // MARK: - English

    /// How well a sentence can stop at `i`, before the next word is known.
    static func englishEnd(_ words: [Token], _ tags: [NLTag?], _ i: Int) -> Double {
        if hardEnd.contains(words[i].bare) { return -5 }
        if softEnd.contains(words[i].bare) { return -3 }
        switch tags[i] {
        case .determiner?, .conjunction?, .particle?, .preposition?: return -3
        case .verb?: return -1
        case .noun?: return 1
        default: return 0
        }
    }

    /// Evidence for a break after `i`, from both sides and without the pause.
    static func englishBreak(_ words: [Token], _ tags: [NLTag?], after i: Int) -> Double {
        let last = words[i].bare
        if titles.contains(last), words[i].mark == 0 { return -5 }

        // The word that opens the next clause may hide behind "um".
        var n = i + 1
        while n + 1 < words.count, fillers.contains(words[n].bare) { n += 1 }
        let next = words[n].bare, nextTag = tags[n]
        let second = n + 1 < words.count ? words[n + 1].bare : nil
        let secondOpensClause = second.map { subjects.contains($0) || strongStart.contains($0) } ?? false
        let isLink = next == "and" || next == "or"

        let canEnd = !hardEnd.contains(last) && !softEnd.contains(last)
        let endsOnContent = canEnd && [.noun, .adjective, .adverb].contains(tags[i])
        var score = englishEnd(words, tags, i)
        if isLink {
            // "and" opens a clause only before a subject, a connective or a verb; otherwise it joins a list.
            let opens = secondOpensClause || second.map(clauseOpeners.contains) == true
                || (second != nil && tags[n + 1] == .verb)
            score += opens ? 4 : 1
        } else if strongStart.contains(next) {
            score += 4
        } else {
            if noStart.contains(next) { score -= 3 } else if mediumStart.contains(next) { score += 1 }
            if [.noun, .number, .adjective, .verb, .particle].contains(nextTag) { score -= 2 }
            if endsOnContent, nextTag == .preposition { score -= 2 }
            // Inversion opens a question: "... everyone here | can you see".
            if canEnd, !subjects.contains(last), auxiliaries.contains(next), second.map(subjects.contains) == true,
               [.noun, .adjective, .adverb, .pronoun, .number].contains(tags[i]) { score += 5 }
        }
        if endsOnContent, [.determiner, .adverb, .interjection, .conjunction].contains(nextTag) { score += 1 }

        // Inside a list, commas and repeated openers ("your ..., your ...") separate items, not sentences.
        let opensClause = strongStart.contains(next) || (isLink && secondOpensClause)
        var mark = words[i].mark
        if !opensClause {
            if mark <= 3, words[max(0, i - 4)..<i].contains(where: \.hasComma) { mark = 0; score -= 3 }
            if [.determiner, .number].contains(nextTag) || next == "one",
               words[max(0, i - 3)...i].contains(where: { $0.bare == next }) { score -= 4 }
        }
        return score + mark
    }

    /// Words a sentence never ends on.
    static let hardEnd = words("""
        the a an my your our their his its every each very um uh er
        and or but because if although though unless while whereas than whether which whose
        of as at from with into gonna wanna gotta
        i we he she they i'm we're they're you're it's there's that's what's who's he's she's let's
        i've we've you've they've i'll we'll you'll they'll it'll i'd we'd you'd they'd he'd she'd
        """)
    /// Words a sentence seldom ends on.
    static let softEnd = words("""
        to in on for about over by per via during through between under before after until since
        is are was were be been being will would can could should may might must have has had do does did
        isn't aren't wasn't weren't won't wouldn't can't couldn't haven't hasn't don't doesn't didn't
        this these those that when where what who how why some any more
        so just even like not also then really almost only quite well maybe
        get got make take want need think mean guess say says said know
        """)
    /// Words that usually open a sentence.
    static let strongStart = words("""
        so well now okay ok yeah yes no anyway thanks thank let let's
        but because if unless although though however
        i i'm i'll i've i'd we we're we've we'll we'd they they're they've they'll they'd
        he he's he'd she she's she'd it's that's there's
        """)
    static let mediumStart = words("""
        it it'll you you're you've you'll you'd the this these those there my our
        one some somebody nobody everybody everyone when while which what what's how why who where
        first second third next last finally then since also maybe actually obviously basically exactly
        please again right sorry great cool sure today yesterday tomorrow
        """)
    /// Words that continue a sentence.
    static let noStart = words("""
        of to from than by with at about into up off out back ago too either me him us them
        be been being was were has have had going say says said more thing things way
        """)
    static let subjects = words("i you we they he she it this that there these those here")
    static let clauseOpeners = words("then when now also what how why where maybe just actually")
    static let auxiliaries = words("""
        can could do does did is are was were will would should have has am
        can't don't doesn't didn't isn't aren't
        """)
    static let titles = words("mr mrs ms dr prof rev st sr jr vs")
    static let fillers = words("um uh er erm hmm mm")

    // MARK: - Chinese

    /// Characters that end a word; a caption never breaks inside one.
    static func chineseWordEnds(_ characters: [String]) -> Set<Int> {
        let text = characters.joined()
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        tokenizer.setLanguage(.simplifiedChinese)
        var boundaries: Set<Int> = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            boundaries.insert(text.distance(from: text.startIndex, to: range.upperBound))
            return true
        }
        var offset = 0
        return Set(characters.indices.filter {
            offset += characters[$0].count
            return boundaries.contains(offset)
        })
    }

    static func chineseEnd(_ left: String) -> Double {
        if goodEnds.contains(where: left.hasSuffix) { return 2 }
        return openEnds.contains(where: left.hasSuffix) ? -4 : 0
    }

    static func chineseStart(_ right: String) -> Double {
        if strongStarts.contains(where: right.hasPrefix) { return 4 }
        return mediumStarts.contains(where: right.hasPrefix) ? 2 : 0
    }

    private static let goodEnds = phrases("了 嗎 吧 呢 啊 喔 哦 的話 的時候")
    /// Endings that leave the clause open.
    private static let openEnds = phrases("""
        因為 所以 但是 可是 不過 如果 雖然 然後 還有 或者 或是 以及 而且 就是 由於 為了 關於 接著 例如 比如
        一個 這個 那個 幾個 我們 你們 他們 自己的 可以 應該 需要
        跟 和 與 把 被 在 從 對 給 讓 比 很 太 最 更 也 都 就 還 又 不 沒 我 你 他 她 會 要 想 是 有 的
        """)
    private static let strongStarts = phrases("""
        所以 不過 但是 可是 如果 因為 然後 接下來 接著 最後 首先 另外 而且 還有 其實 雖然 後來
        現在 原本 最近 剛開始 那我們 第一 第二 第三 主要是 先 大家 沒有的話
        """)
    private static let mediumStarts = phrases("我 你 他 她 它 這 那 也 就 有的 上個 下個 以前 整 要 可以 大概 只 好")

    // MARK: - Lists

    private static func words(_ list: String) -> Set<String> {
        Set(list.split(whereSeparator: \.isWhitespace).map(String.init))
    }

    /// The recognizer writes Simplified, so each Traditional phrase also gets its Simplified form.
    private static func phrases(_ list: String) -> [String] {
        let simplified = list.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? list
        return words(list).union(words(simplified)).sorted()
    }
}
