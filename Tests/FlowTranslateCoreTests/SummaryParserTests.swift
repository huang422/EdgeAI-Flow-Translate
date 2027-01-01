import Foundation
import Testing
@testable import FlowTranslateCore

/// What a 4-bit model really returns, and what must never reach the user: JSON
/// shown as if it were the overview.
@Suite("Summary parsing")
struct SummaryParserTests {

    private func parse(_ raw: String) -> Summary? {
        SummaryParser.summary(from: raw, sessionId: UUID(), modelName: "test")
    }

    @Test func aCompleteObjectKeepsEveryField() {
        let summary = parse("""
            Here is the JSON:
            ```json
            {"title":"Sync","overview":"We met.","keyPoints":["a","a"," "],"decisions":["ship"],
             "actionItems":[{"text":"test it","owner":"Ann","due":"null"}],
             "qa":[{"question":"When?","answer":"None."}],
             "glossary":[{"term":"ASR","definition":"speech to text"}]}
            ```
            """)
        #expect(summary?.overview == "【Sync】\nWe met.")
        #expect(summary?.keyPoints == ["a"])
        #expect(summary?.decisions == ["ship"])
        #expect(summary?.actionItems == [ActionItem(text: "test it", owner: "Ann")])
        #expect(summary?.qa == [QAPair(question: "When?", answer: "None.")])
        #expect(summary?.glossary == [GlossaryTerm(term: "ASR", definition: "speech to text")])
    }

    /// Generation stops at the token cap in the middle of a field.
    @Test func aCutOffObjectKeepsWhatArrived() {
        let summary = parse("""
            {"title":"Sync","overview":"We met.","keyPoints":["a","b"],
             "actionItems":[{"text":"test it","owner":"Ann"},{"text":"write the re
            """)
        #expect(summary?.overview == "【Sync】\nWe met.")
        #expect(summary?.keyPoints == ["a", "b"])
        #expect(summary?.actionItems == [ActionItem(text: "test it", owner: "Ann")])
    }

    @Test(arguments: [
        #""qa":[{"question":"Why?","answer":null}]"#,
        #""actionItems":[{"text":"test it","due":5}]"#,
        #""actionItems":["test it","write it"]"#,
        #""decisions":"none""#,
        #""decisions":"Ship on Friday""#,
        #""keyPoints":[1,{"x":2},"a"]"#,
        #""glossary":{"ASR":"speech to text"}"#,
    ])
    func aMistypedFieldCostsOnlyItself(_ field: String) {
        let summary = parse("{\"overview\":\"We met.\",\(field)}")
        #expect(summary?.overview == "We met.", "\(field)")
    }

    @Test func theReadableHalfOfAMistypedFieldIsKept() {
        #expect(parse(#"{"qa":[{"question":"Why?","answer":null}]}"#)?.qa
            == [QAPair(question: "Why?", answer: "")])
        #expect(parse(#"{"actionItems":[{"text":"test it","due":5},{"owner":"Ann"}]}"#)?.actionItems
            == [ActionItem(text: "test it")])
        #expect(parse(#"{"actionItems":["test it","write it"]}"#)?.actionItems
            == [ActionItem(text: "test it"), ActionItem(text: "write it")])
        #expect(parse(#"{"decisions":"Ship on Friday"}"#)?.decisions == ["Ship on Friday"])
        #expect(parse(#"{"overview":"We met.","decisions":"none"}"#)?.decisions == [])
    }

    @Test(arguments: [
        #"{"title":"Syn"#,
        #"{"overview":"We met.","keyPoints":["a" "b"]}"#,
        "{title: Sync, overview: We met.}",
        "Here is the JSON:\n{\"overview\": \"We met.\" \"keyPoints\": []}",
        "```json\n[\"a\", \"b\"\n```",
        "```\n```",
    ])
    func unreadableJSONNeverBecomesTheOverview(_ raw: String) {
        #expect(parse(raw) == nil)
    }

    @Test func proseBecomesTheOverview() {
        #expect(parse("```\nThe team agreed to ship on Friday.\n```")?.overview
            == "The team agreed to ship on Friday.")
    }
}
