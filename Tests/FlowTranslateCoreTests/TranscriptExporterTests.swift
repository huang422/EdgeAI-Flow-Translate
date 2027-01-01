import Testing
import Foundation
@testable import FlowTranslateCore

@Suite struct TranscriptExporterTests {
    private func sampleSession() -> Session {
        Session(endedAt: Date(), title: "Standup")
    }

    private func sampleSegments(_ session: Session) -> [TranscriptSegment] {
        [
            TranscriptSegment(sessionId: session.id, index: 0, startTime: 0, endTime: 2.5,
                              source: .system, speakerLabel: "Speaker A",
                              sourceText: "Hello everyone", translatedText: "大家好"),
            TranscriptSegment(sessionId: session.id, index: 1, startTime: 2.5, endTime: 5,
                              source: .microphone,
                              sourceText: "Let's begin", translatedText: "我們開始吧")
        ]
    }

    @Test func srtTimeFormat() {
        let exporter = TranscriptExporter()
        #expect(exporter.srtTime(0) == "00:00:00,000")
        #expect(exporter.srtTime(3661.5) == "01:01:01,500")
    }

    @Test func vttTimeFormat() {
        let exporter = TranscriptExporter()
        #expect(exporter.vttTime(3661.5) == "01:01:01.500")
    }

    @Test func exportSRTContainsBilingual() throws {
        let exporter = TranscriptExporter()
        let session = sampleSession()
        let data = try exporter.export(session: session, segments: sampleSegments(session),
                                       summary: nil, format: .srt)
        let str = String(data: data, encoding: .utf8) ?? ""
        #expect(str.contains("Hello everyone"))
        #expect(str.contains("大家好"))
        #expect(str.contains("00:00:00,000 --> 00:00:02,500"))
        #expect(str.contains("[Speaker A] Hello everyone"))
    }

    @Test func exportVTTHeader() throws {
        let exporter = TranscriptExporter()
        let session = sampleSession()
        let data = try exporter.export(session: session, segments: sampleSegments(session),
                                       summary: nil, format: .vtt)
        let str = String(data: data, encoding: .utf8) ?? ""
        #expect(str.hasPrefix("WEBVTT"))
        #expect(str.contains("[Speaker A] Hello everyone"))
    }

    @Test func exportMarkdownWithSummaryAndSpeaker() throws {
        let exporter = TranscriptExporter()
        let session = sampleSession()
        let summary = Summary(sessionId: session.id, overview: "簡短會議",
                              keyPoints: ["重點一"], decisions: ["決議一"],
                              actionItems: [ActionItem(text: "待辦一", owner: "Tom")])
        let data = try exporter.export(session: session, segments: sampleSegments(session),
                                       summary: summary, format: .markdown)
        let str = String(data: data, encoding: .utf8) ?? ""
        #expect(str.contains("Speaker A"))
        #expect(str.contains("## Summary"))
        #expect(str.contains("重點一"))
        #expect(str.contains("待辦一"))
        #expect(str.contains("負責 Owner: Tom"))
    }

    @Test func exportJSONDecodable() throws {
        let exporter = TranscriptExporter()
        let session = sampleSession()
        let data = try exporter.export(session: session, segments: sampleSegments(session),
                                       summary: nil, format: .json)
        #expect(!data.isEmpty)
        let obj = try JSONSerialization.jsonObject(with: data)
        #expect(obj is [String: Any])
    }

    // MARK: - Subtitles

    private func segment(_ start: TimeInterval, _ end: TimeInterval, _ text: String, zh: String? = nil,
                         source: AudioSourceType = .system, speaker: String? = nil,
                         at seconds: TimeInterval = 0) -> TranscriptSegment {
        TranscriptSegment(sessionId: UUID(), index: 0, startTime: start, endTime: end, source: source,
                          speakerLabel: speaker, sourceText: text, translatedText: zh,
                          createdAt: Date(timeIntervalSince1970: 1_800_000_000 + seconds))
    }

    private func export(_ segments: [TranscriptSegment], _ format: ExportFormat,
                        summary: Summary? = nil) throws -> String {
        String(decoding: try TranscriptExporter().export(
            session: Session(), segments: segments, summary: summary, format: format), as: UTF8.self)
    }

    private func times(_ text: String) -> [String] {
        text.split(separator: "\n").filter { $0.contains("-->") }.map(String.init)
    }

    /// The microphone sentence was committed first, because the longer system sentence was still open.
    private var overlapping: [TranscriptSegment] {
        [segment(3, 4, "Right", source: .microphone, speaker: "Claude Mango"),
         segment(1, 9, "We moved the launch to Friday", zh: "我們把發布移到週五", speaker: "Qwen Peach"),
         segment(9.6, 11, "Any questions?")]
    }

    @Test func subtitlesOfTwoSourcesAreSortedByStart() throws {
        let srt = try export(overlapping, .srt)
        #expect(srt == """
        1
        00:00:01,000 --> 00:00:09,000
        [Qwen Peach] We moved the launch to Friday
        我們把發布移到週五

        2
        00:00:03,000 --> 00:00:04,300
        [Claude Mango] Right

        3
        00:00:09,600 --> 00:00:11,300
        Any questions?


        """)
        #expect(try export(overlapping, .vtt) == "WEBVTT\n\n" + srt.replacing(",", with: "."))
    }

    /// The stored end is the last word's, so a one-word sentence lasts under 0.1 s.
    @Test func aShortSubtitleStaysReadableWithoutCoveringTheNext() throws {
        let cues = try times(export([segment(0, 0.08, "Yes"), segment(5, 5.08, "No"), segment(5.4, 8, "Not yet"),
                                     segment(8.1, 9, "Fine")], .srt))
        #expect(cues == ["00:00:00,000 --> 00:00:01,000", "00:00:05,000 --> 00:00:05,400",
                         "00:00:05,400 --> 00:00:08,100", "00:00:08,100 --> 00:00:09,300"])
    }

    // MARK: - Reading formats

    @Test func neighbouringSentencesOfOneSpeakerBecomeOneEntry() throws {
        let segments = [
            segment(0, 2, "We moved the launch.", zh: "我們延後了發布。", speaker: "Claude Mango"),
            segment(2, 4, "It is on Friday.", zh: "改到週五。", speaker: "Claude Mango", at: 2),
            segment(4, 5, "Why?", zh: "為什麼？", speaker: "Qwen Peach", at: 4),
            segment(5, 6, "Hello", zh: "你好", source: .microphone, at: 6),
            segment(6, 7, "there", zh: "各位", source: .microphone, at: 7)]
        let markdown = try export(segments, .markdown)
        #expect(markdown.contains("[Claude Mango] (system)**\n\n- We moved the launch. It is on Friday.\n- 我們延後了發布。改到週五。\n\n"))
        #expect(markdown.contains("[Qwen Peach] (system)**\n\n- Why?\n"))
        #expect(markdown.contains("(microphone)**\n\n- Hello there\n- 你好 各位\n\n"))
        #expect(markdown.components(separatedBy: "Claude Mango").count == 2)
        #expect(try export(segments, .plainText).contains(
            "SYS | We moved the launch. It is on Friday.\n  ZH: 我們延後了發布。改到週五。\n"))
        // Subtitles stay one sentence each.
        #expect(try times(export(segments, .srt)).count == 5)
    }

    @Test func aLongTalkKeepsATimeForEveryMinute() {
        let talk = (0..<30).map { segment(Double($0) * 6, Double($0) * 6 + 5, "Sentence \($0).", at: Double($0) * 6) }
        let entries = talk.joinedBySpeaker()
        #expect(entries.map(\.startTime) == [0, 60, 120])
        #expect(entries.map(\.endTime) == [59, 119, 179])
        #expect(entries.map(\.sourceText).joined(separator: " ") == talk.map(\.sourceText).joined(separator: " "))
    }

    /// Joined into its neighbours, a sentence without a name or a translation would look as if it had one.
    @Test func aSentenceWithoutANameOrTranslationStaysOnItsOwn() {
        let entries = [segment(0, 1, "one", zh: "一", speaker: "Claude Mango"),
                       segment(1, 2, "two", zh: "二"),
                       segment(2, 3, "three", speaker: "Claude Mango"),
                       segment(3, 4, "four", zh: "四", speaker: "Claude Mango")].joinedBySpeaker()
        #expect(entries.map(\.sourceText) == ["one", "two", "three", "four"])
    }

    @Test func plainTextNamesTheTranslationByItsLanguage() throws {
        // A meeting that started without a second caption has no language to name.
        for (target, label) in [("en", "EN"), ("zh-Hant", "ZH"), ("", "TR")] {
            let session = Session(firstLanguage: "ja-JP", secondLanguage: target)
            let data = try TranscriptExporter().export(
                session: session, segments: [segment(0, 1, "はい。", zh: "Yes.")], summary: nil, format: .plainText)
            #expect(String(decoding: data, as: UTF8.self).contains("\n  \(label): Yes.\n"))
        }
    }

    @Test func markdownNamesOnlyTheLanguagesOfTheMeeting() throws {
        for (target, line) in [("zh-Hant", "- Languages: en-US → zh-Hant\n"), ("", "- Languages: en-US\n")] {
            let data = try TranscriptExporter().export(
                session: Session(firstLanguage: "en-US", secondLanguage: target), segments: [], summary: nil, format: .markdown)
            #expect(String(decoding: data, as: UTF8.self).contains(line))
        }
    }

    @Test func plainTextHoldsTheWholeSummary() throws {
        let summary = Summary(
            sessionId: UUID(), overview: "發布移到週五", keyPoints: ["時程有變"], decisions: ["週五發布"],
            actionItems: [ActionItem(text: "通知客戶", owner: "Tom", due: "週四"), ActionItem(text: "更新文件")],
            qa: [QAPair(question: "為什麼延後？", answer: "測試未完成")],
            glossary: [GlossaryTerm(term: "RC", definition: "候選版本")])
        let text = try export([], .plainText, summary: summary)
        #expect(text.hasSuffix("""
        === 摘要 (繁體中文) ===

        發布移到週五

        重點 Key Points

        - 時程有變

        決議 Decisions

        - 週五發布

        待辦 Action Items

        - 通知客戶 (負責 Owner: Tom) (期限 Due: 週四)
        - 更新文件

        Q&A

        - Q: 為什麼延後？
          - A: 測試未完成

        名詞表 Glossary

        - RC: 候選版本


        """))
        let markdown = try export([], .markdown, summary: summary)
        #expect(markdown.contains("### Q&A\n\n- **Q:** 為什麼延後？\n  - **A:** 測試未完成\n"))
        #expect(markdown.contains("- **RC**: 候選版本"))
    }
}
