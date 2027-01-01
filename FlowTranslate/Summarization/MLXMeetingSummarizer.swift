import Foundation
import FlowTranslateCore

/// On-demand content summarizer backed by the shared MLX 4-bit Qwen model
/// (`QwenModelHost`, `mlx-community/Qwen3-4B-Instruct-2507-4bit`) on the Apple
/// Silicon GPU.
///
/// The transcript is **content-agnostic**: it may be a meeting, a lecture, a
/// video, a podcast, an interview or a casual conversation — the prompts adapt to
/// whatever the audio actually is instead of assuming "meeting minutes".
///
/// Design for a small (4-bit, 4B) model:
/// * **Map-reduce** — long transcripts are condensed chunk-by-chunk first.
/// * **One language per call** — English and Traditional Chinese are produced by
///   two separate generations. A single, focused task gives a small model far
///   better language adherence and structure than asking for both at once.
/// * **Tolerant parsing** — the model is asked for JSON, and `SummaryParser` keeps
///   every field it can read. Prose becomes the overview; a language whose JSON
///   is unreadable gets the built-in summary.
///
/// It shares the one `QwenModelHost` with live translation, so the model is loaded
/// at most once; the owner (`CaptureViewModel`) frees it after the summary.
public final class MLXMeetingSummarizer: MeetingSummarizing {
    private let host: QwenModelHost
    private let chunkCharBudget: Int
    private var modelId: String { host.modelId }

    init(host: QwenModelHost, chunkCharBudget: Int = 5000) {
        self.host = host
        self.chunkCharBudget = chunkCharBudget
    }

    private enum Lang {
        case english, chinese
    }

    public func summarizeBilingual(
        session: Session,
        segments: [TranscriptSegment],
        progress: ((Double) -> Void)?
    ) async throws -> (english: Summary, chinese: Summary) {
        let lines = transcriptLines(segments)
        guard !lines.isEmpty else {
            let en = Summary(sessionId: session.id, overview: "No content to summarize.", modelName: modelId)
            let zh = Summary(sessionId: session.id, overview: "沒有可摘要的內容。", modelName: modelId)
            return (en, zh)
        }

        progress?(0.05)
        // Load (or reuse) the shared Qwen model. Its memory is freed by the owner
        // (CaptureViewModel) after the summary — translation may already have it.
        try await host.ensureLoaded { p in progress?(0.05 + 0.1 * p) }

        // ---- Map: condense the transcript into compact English notes ----
        let condensed = try await condense(lines) { p in progress?(0.15 + 0.45 * p) }
        try Task.checkCancellation()
        progress?(0.6)

        // ---- Reduce: one structured summary per language ----
        let english = await summarizeOne(condensed, language: .english, sessionId: session.id)
        try Task.checkCancellation()
        progress?(0.8)
        let chinese = await summarizeOne(condensed, language: .chinese, sessionId: session.id)
        try Task.checkCancellation()
        guard english != nil || chinese != nil else { throw SummarizerError.invalidOutput }
        // One unreadable answer must not cost the other language its summary.
        let builtIn = try await ExtractiveSummarizer()
            .summarizeBilingual(session: session, segments: segments, progress: nil)
        progress?(1.0)
        return (english ?? builtIn.english, chinese ?? builtIn.chinese)
    }

    // MARK: - Map (condense)

    /// Collapse the transcript to compact English working notes. Short transcripts
    /// pass through untouched; long ones are summarized chunk-by-chunk so the final
    /// reduce step always fits the model's context.
    private func condense(_ lines: [String], progress: (Double) -> Void) async throws -> String {
        let chunks = chunked(lines, budget: chunkCharBudget)
        guard chunks.count > 1 else { progress(1); return chunks[0] }

        var notes: [String] = []
        for (i, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            // On a per-chunk failure keep the raw chunk rather than aborting the
            // whole summary.
            let note = await host.generate(
                system: Self.mapSystemPrompt, user: chunk, maxTokens: 700, temperature: 0.3
            )
            notes.append(note?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? chunk)
            progress(Double(i + 1) / Double(chunks.count))
        }
        return notes.joined(separator: "\n")
    }

    // MARK: - Reduce (one language)

    /// Generate a structured summary for a single language, or `nil` when the model
    /// produced nothing (load/OOM) or something that cannot be read.
    private func summarizeOne(_ condensed: String, language: Lang, sessionId: UUID) async -> Summary? {
        let user = condensed + "\n\n———\n" + Self.reduceReminder(language)
        guard let raw = await host.generate(
            system: Self.reduceSystemPrompt(language), user: user,
            maxTokens: 1600, temperature: 0.4
        ) else { return nil }
        return SummaryParser.summary(from: raw, sessionId: sessionId, modelName: modelId)
    }

    // MARK: - Transcript shaping

    private func transcriptLines(_ segments: [TranscriptSegment]) -> [String] {
        // Repeating a name before every sentence would use up the text budget.
        segments.joinedBySpeaker().compactMap { seg in
            let src = seg.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !src.isEmpty else { return nil }
            let speaker = seg.speakerLabel.map { "\($0): " } ?? ""
            if let zh = seg.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines), !zh.isEmpty, zh != src {
                return "\(speaker)\(src) / \(zh)"
            }
            return "\(speaker)\(src)"
        }
    }

    private func chunked(_ lines: [String], budget: Int) -> [String] {
        var chunks: [String] = []
        var current = ""
        for line in lines {
            if current.count + line.count + 1 > budget, !current.isEmpty {
                chunks.append(current); current = ""
            }
            current += (current.isEmpty ? "" : "\n") + line
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks.isEmpty ? [""] : chunks
    }

    public enum SummarizerError: Error { case invalidOutput }

    // MARK: - Prompts

    /// The speaker-label clause is not decoration.
    ///
    /// Speakers are labelled `Claude Mango`, `Gemini Peach` — randomly paired
    /// placeholders, because a name is easier to follow across a meeting than
    /// `Speaker 1`. The half drawn from model names is a real hazard for *this*
    /// app's users specifically: a technical meeting that genuinely discusses
    /// Claude or Gemini reads to a 4B model exactly like a transcript prefixed
    /// with those words, and the notes come back describing the tool instead of
    /// the person. Saying what the prefix is costs a dozen tokens per chunk and
    /// removes the ambiguity.
    private static let mapSystemPrompt = """
    You are an expert note-taker. Below is part of a transcript of spoken audio — it \
    may be a meeting, lecture, video, podcast, interview or casual conversation. Write \
    concise, factual bullet notes in English that capture the topics, key information, \
    names, numbers, decisions and any action items. Keep every concrete detail and drop \
    filler. Output only the notes.

    A line beginning "Name: " is a SPEAKER LABEL. These names are randomly assigned \
    placeholders for the people talking — they are never the subject of the discussion, \
    even when they look like the name of a product or a model. Attribute the words to \
    them; never write notes about them.
    """

    private static func reduceSystemPrompt(_ language: Lang) -> String {
        let languageRule: String
        switch language {
        case .english:
            languageRule = "Write every value in English."
        case .chinese:
            languageRule = "Write every value in Traditional Chinese only (繁體中文／台灣正體字). "
                + "You MUST use Traditional Chinese characters and must NEVER output any Simplified Chinese character."
        }
        return """
        You are an expert at summarizing transcribed audio. The content may be a meeting, \
        lecture, video, podcast, interview or conversation — adapt to whatever it actually \
        is rather than assuming a meeting.

        Return ONLY a single JSON object — no markdown, no code fences, no commentary before \
        or after — in exactly this shape:
        {
          "title": "a short descriptive title for the content",
          "overview": "a clear 2-5 sentence summary of what the content is about and its main takeaways",
          "keyPoints": ["the most important points, topics or facts, one per item"],
          "decisions": ["concrete decisions or conclusions reached, if any"],
          "actionItems": [{"text": "a task or next step", "owner": "who or null", "due": "when or null"}],
          "qa": [{"question": "a notable question raised", "answer": "the answer given"}],
          "glossary": [{"term": "a key term, name or acronym", "definition": "a brief explanation"}]
        }
        A name before a colon, such as "Claude Mango:", is a made-up label for a real person who \
        spoke, never an AI product or model. \
        Use an empty array [] for any section that does not apply to this content. Base \
        everything strictly on the transcript and do not invent facts. \(languageRule)
        """
    }

    private static func reduceReminder(_ language: Lang) -> String {
        switch language {
        case .english:
            return "Now output ONLY the JSON object described above, with all values in English."
        case .chinese:
            return "現在只輸出上述 JSON 物件，所有文字值必須是繁體中文（台灣正體字），"
                + "絕對不可出現任何簡體字，也不要加上任何說明或程式碼框。"
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
