import Foundation

/// Reads the summary object a local model wrote, keeping whatever part is usable.
///
/// A 4-bit model stops mid-object at the token cap, writes `null` where a string
/// belongs, or answers one string where a list was asked for. Each of those
/// costs its own field here, never the whole summary.
public enum SummaryParser {

    /// The summary in `raw`: its JSON object, or the text itself when the model
    /// answered in prose. `nil` when it wrote JSON that cannot be read, because
    /// raw JSON must never be shown as an overview.
    public static func summary(from raw: String, sessionId: UUID, modelName: String) -> Summary? {
        let truncated = PromptIRParser.closingTruncatedObject(in: raw)
        for json in PromptIRParser.jsonObjects(in: raw) + [truncated].compactMap({ $0 }) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
                  let fields = object as? [String: Any],
                  let summary = summary(of: fields, sessionId: sessionId, modelName: modelName)
            else { continue }
            return summary
        }

        let prose = raw
            .replacingOccurrences(of: "```(json)?", with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let holdsJSON = prose.hasPrefix("{")
            || prose.range(of: "[{\\[]\\s*\"", options: .regularExpression) != nil
        guard !prose.isEmpty, !holdsJSON else { return nil }
        return Summary(sessionId: sessionId, overview: prose, modelName: modelName)
    }

    /// `nil` when the object says nothing, like a `{"note": "…"}` preamble.
    private static func summary(
        of fields: [String: Any], sessionId: UUID, modelName: String
    ) -> Summary? {
        let title = text(fields["title"]), overview = text(fields["overview"])
        let heading = title.map { overview == nil ? $0 : "【\($0)】" }
        let summary = Summary(
            sessionId: sessionId,
            overview: [heading, overview].compactMap { $0 }.joined(separator: "\n"),
            keyPoints: PromptIR.normalize(list(fields["keyPoints"]).compactMap(text)),
            decisions: PromptIR.normalize(list(fields["decisions"]).compactMap(text)),
            actionItems: list(fields["actionItems"]).compactMap { item in
                let task = item as? [String: Any]
                return text(task?["text"] ?? item).map {
                    ActionItem(text: $0, owner: named(task?["owner"]), due: named(task?["due"]))
                }
            },
            qa: list(fields["qa"]).compactMap { item in
                let pair = item as? [String: Any]
                let question = text(pair?["question"]), answer = text(pair?["answer"])
                guard question != nil || answer != nil else { return nil }
                return QAPair(question: question ?? "", answer: answer ?? "")
            },
            glossary: list(fields["glossary"]).compactMap { item in
                let entry = item as? [String: Any]
                return text(entry?["term"]).map {
                    GlossaryTerm(term: $0, definition: text(entry?["definition"]) ?? "")
                }
            },
            modelName: modelName
        )
        let isBlank = summary.overview.isEmpty && summary.keyPoints.isEmpty
            && summary.decisions.isEmpty && summary.actionItems.isEmpty
            && summary.qa.isEmpty && summary.glossary.isEmpty
        return isBlank ? nil : summary
    }

    private static func text(_ value: Any?) -> String? {
        let trimmed = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    /// A list, or the single value a model wrote in place of one.
    private static func list(_ value: Any?) -> [Any] {
        if let items = value as? [Any] { return items }
        return named(value).map { [$0] } ?? (value as? [String: Any]).map { [$0] } ?? []
    }

    /// A value that names something, rather than saying in words that nothing does.
    private static func named(_ value: Any?) -> String? {
        text(value).flatMap { ["null", "none", "n/a", "無", "沒有"].contains($0.lowercased()) ? nil : $0 }
    }
}
