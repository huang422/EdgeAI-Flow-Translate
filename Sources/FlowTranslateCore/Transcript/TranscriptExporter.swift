import Foundation

/// Transcript exporter (contracts/transcript-store.md). Supports Markdown/TXT/SRT/VTT/JSON.
/// Can render separate English and Traditional Chinese meeting summaries.
public struct TranscriptExporter: TranscriptExporting {
    public init() {}

    /// Protocol entry point (single summary).
    public func export(
        session: Session,
        segments: [TranscriptSegment],
        summary: Summary?,
        format: ExportFormat
    ) throws -> Data {
        try render(session: session, segments: segments, chinese: summary, english: nil, format: format)
    }

    /// Bilingual export: separate English + Traditional Chinese summaries.
    public func exportBilingual(
        session: Session,
        segments: [TranscriptSegment],
        chinese: Summary?,
        english: Summary?,
        format: ExportFormat
    ) throws -> Data {
        try render(session: session, segments: segments, chinese: chinese, english: english, format: format)
    }

    public enum ExportError: Error { case encodingFailed }

    // MARK: - Dispatch

    private func render(
        session: Session, segments: [TranscriptSegment],
        chinese: Summary?, english: Summary?, format: ExportFormat
    ) throws -> Data {
        let string: String
        switch format {
        case .markdown:
            string = renderMarkdown(session: session, segments: segments, chinese: chinese, english: english)
        case .plainText:
            string = renderPlainText(session: session, segments: segments, chinese: chinese, english: english)
        case .srt:
            string = renderSRT(segments: segments)
        case .vtt:
            string = renderVTT(segments: segments)
        case .json:
            return try renderJSON(session: session, segments: segments, chinese: chinese, english: english)
        }
        guard let data = string.data(using: .utf8) else { throw ExportError.encodingFailed }
        return data
    }

    // MARK: - Renderers

    private func speakerPrefix(_ seg: TranscriptSegment) -> String {
        if let s = seg.speakerLabel { return "[\(s)] " }
        return ""
    }

    private func renderMarkdown(session: Session, segments: [TranscriptSegment], chinese: Summary?, english: Summary?) -> String {
        var out = "# \(session.title ?? "Meeting Transcript")\n\n"
        out += "- Started: \(iso(session.startedAt))\n"
        if let e = session.endedAt { out += "- Ended: \(iso(e))\n" }
        // Without a second caption there is no second language.
        let languages = [session.firstLanguage, session.secondLanguage].filter { !$0.isEmpty }
        out += "- Languages: \(languages.joined(separator: " → "))\n\n"
        out += "## Transcript\n\n"
        for seg in segments.joinedBySpeaker() {
            out += "**\(clockTime(seg.createdAt)) \(speakerPrefix(seg))(\(seg.source.rawValue))**\n\n"
            out += "- \(seg.sourceText)\n"
            if let t = seg.translatedText { out += "- \(t)\n" }
            out += "\n"
        }
        if let english { out += "## Summary (English)\n\n" + renderSummary(english, markdown: true) }
        if let chinese { out += "## Summary (繁體中文)\n\n" + renderSummary(chinese, markdown: true) }
        return out
    }

    private func renderSummary(_ summary: Summary, markdown: Bool) -> String {
        var out = summary.overview + "\n\n"
        func section(_ title: String, _ lines: [String]) {
            guard !lines.isEmpty else { return }
            out += (markdown ? "### \(title)" : title) + "\n\n" + lines.joined(separator: "\n") + "\n\n"
        }
        let strong = { markdown ? "**\($0)**" : $0 }
        section("重點 Key Points", summary.keyPoints.map { "- \($0)" })
        section("決議 Decisions", summary.decisions.map { "- \($0)" })
        section("待辦 Action Items", summary.actionItems.map { item in
            "- \(item.text)" + (item.owner.map { " (負責 Owner: \($0))" } ?? "") + (item.due.map { " (期限 Due: \($0))" } ?? "")
        })
        section("Q&A", summary.qa.map { "- \(strong("Q:")) \($0.question)\n  - \(strong("A:")) \($0.answer)" })
        section("名詞表 Glossary", summary.glossary.map { "- \(strong($0.term)): \($0.definition)" })
        return out
    }

    private func renderPlainText(session: Session, segments: [TranscriptSegment], chinese: Summary?, english: Summary?) -> String {
        var out = "\(session.title ?? "Meeting Transcript")\n\n"
        // Empty when the second caption was switched on in the middle of the meeting.
        let target = session.secondLanguage.isEmpty ? "TR" : session.secondLanguage.prefix(2).uppercased()
        for seg in segments.joinedBySpeaker() {
            out += "\(clockTime(seg.createdAt)) \(speakerPrefix(seg))(\(seg.source.rawValue))\n"
            out += "  \(seg.source == .microphone ? "MIC" : "SYS") | \(seg.sourceText)\n"
            if let t = seg.translatedText { out += "  \(target): \(t)\n" }
            out += "\n"
        }
        if let english { out += "=== Summary (English) ===\n\n" + renderSummary(english, markdown: false) }
        if let chinese { out += "=== 摘要 (繁體中文) ===\n\n" + renderSummary(chinese, markdown: false) }
        return out
    }

    private func renderSRT(segments: [TranscriptSegment]) -> String {
        cues(segments, time: srtTime)
    }

    private func renderVTT(segments: [TranscriptSegment]) -> String {
        "WEBVTT\n\n" + cues(segments, time: vttTime)
    }

    private func cues(_ segments: [TranscriptSegment], time: (TimeInterval) -> String) -> String {
        // Two sources finish their sentences out of start order.
        let sorted = segments.sorted { $0.startTime < $1.startTime }
        var out = ""
        for (i, seg) in sorted.enumerated() {
            // The stored end is the last word's, so without extra time a one-word cue only flashes.
            let held = max(seg.startTime + 1, seg.endTime + 0.3)
            let next = i + 1 < sorted.count ? sorted[i + 1].startTime : held
            out += "\(i + 1)\n"
            out += "\(time(seg.startTime)) --> \(time(max(seg.endTime, min(held, next))))\n"
            out += "\(speakerPrefix(seg))\(seg.sourceText)\n"
            if let t = seg.translatedText { out += "\(t)\n" }
            out += "\n"
        }
        return out
    }

    private func renderJSON(session: Session, segments: [TranscriptSegment], chinese: Summary?, english: Summary?) throws -> Data {
        struct Payload: Codable {
            let session: Session
            let segments: [TranscriptSegment]
            let summaryEnglish: Summary?
            let summaryChinese: Summary?
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(Payload(session: session, segments: segments,
                                          summaryEnglish: english, summaryChinese: chinese))
    }

    // MARK: - Time formatting

    /// Cached formatters — constructing them per segment made export O(n) in
    /// formatter allocations (they are notoriously expensive to build).
    /// `ISO8601DateFormatter` still needs `nonisolated(unsafe)` — it is documented
    /// thread-safe since macOS 10.9 but isn't annotated `Sendable`. `DateFormatter`
    /// now is, so the same annotation there would be redundant.
    nonisolated(unsafe) private static let isoFormatter = ISO8601DateFormatter()
    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private func iso(_ date: Date) -> String {
        Self.isoFormatter.string(from: date)
    }

    /// Wall-clock time of day (local system timezone) for the readable transcript.
    private func clockTime(_ date: Date) -> String {
        Self.clockFormatter.string(from: date)
    }

    /// SRT uses a comma before milliseconds: HH:MM:SS,mmm
    func srtTime(_ t: TimeInterval) -> String {
        let ms = Int((t * 1000).rounded())
        let h = ms / 3_600_000
        let m = (ms % 3_600_000) / 60_000
        let s = (ms % 60_000) / 1000
        let milli = ms % 1000
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, milli)
    }

    /// VTT uses a dot before milliseconds: HH:MM:SS.mmm
    func vttTime(_ t: TimeInterval) -> String {
        srtTime(t).replacingOccurrences(of: ",", with: ".")
    }
}
