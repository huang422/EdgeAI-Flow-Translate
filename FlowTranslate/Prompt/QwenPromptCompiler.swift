import Foundation
import FlowTranslateCore

/// Turns a spoken or typed request into a `PromptIR` — the one stage of the
/// prompt pipeline that needs a language model.
///
/// Everything downstream (optimization, symbolic compression, lint, all four
/// output backends) is deterministic Swift in `FlowTranslateCore`. Confining the
/// model to a single structured-extraction call is what makes the rest testable,
/// and it is also the performance decision: on an M1 Pro the bottleneck is
/// decode, and an IR of bullet fragments is far shorter than the finished prompt
/// it will be rendered into.
///
/// Holds no model of its own — it reuses the single `QwenModelHost` shared with
/// live translation, transcript correction and the meeting summarizer, so this
/// feature adds no resident model memory at all.
final class QwenPromptCompiler {
    private let host: QwenModelHost

    init(host: QwenModelHost) { self.host = host }

    /// Why a compile ended the way it did.
    ///
    /// Kept apart, because "you are offline" and "the model's output was
    /// unparseable" are different problems with different fixes.
    enum Outcome: Sendable, Equatable {
        /// The model ran and produced a usable IR.
        case compiled
        /// The model ran, but nothing it returned parsed. The IR was rebuilt
        /// from the raw request.
        case salvaged
        /// Generation stopped mid-object because it hit the token budget, and
        /// not even the completed part could be recovered. The IR was rebuilt
        /// from the raw request: nothing was lost, but the structure was, and the
        /// cause is a budget rather than the model.
        case truncated
        /// Generation stopped mid-object, but everything written before the cut
        /// was recovered. Only the field in progress is missing — usually the
        /// last bullet of the last section.
        case recovered
        /// The model never ran. The IR was rebuilt from the raw request.
        case modelUnavailable(reason: String)
    }

    struct Result: Sendable {
        var ir: PromptIR
        var outcome: Outcome
    }

    /// Compile one request. Never throws: even a failed model yields a thin,
    /// editable IR rather than a dead end — but `outcome` always says which
    /// happened.
    ///
    /// `onProgress` receives generated-token counts from the model's execution
    /// context — hop to the MainActor before touching UI.
    func compile(
        request: String,
        language: PromptOutputLanguage,
        rulebook: PromptRulebook,
        symbolMode: PromptSymbolMode,
        onProgress: (@Sendable (Int) -> Void)? = nil,
        prepareModel: @MainActor () async -> String?
    ) async -> Result {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Result(ir: PromptIR(), outcome: .compiled) }

        // Nothing to restructure. A request of two or three words is already a
        // goal, and running it through the model can only paraphrase it, down to
        // losing the one word the user said. Below the floor the request is the
        // goal, verbatim — no latency, no drift.
        if Self.isTooShortToRestructure(trimmed) {
            return Result(ir: PromptIRParser.salvage(from: trimmed), outcome: .compiled)
        }

        if !host.isComplete, await !NetworkCheck.isOnline() {
            return Result(
                ir: PromptIRParser.salvage(from: trimmed),
                outcome: .modelUnavailable(
                    reason: "模型尚未下載且離線 Model not downloaded, offline"
                )
            )
        }
        // Through the owner, never `host.ensureLoaded`: only the owner has the failure
        // budget, the one shared load and the wait on a download already running.
        if let failure = await prepareModel() {
            return Result(
                ir: PromptIRParser.salvage(from: trimmed),
                outcome: .modelUnavailable(reason: failure)
            )
        }

        let resolved = language.resolved(for: trimmed)
        let system = CompilePrompt.system(language: resolved, rulebook: rulebook, symbolMode: symbolMode)
        let cap = Self.tokenCap(for: trimmed)

        let raw: String?
        if let onProgress {
            raw = await host.generateStreaming(
                system: system, user: CompilePrompt.user(trimmed), maxTokens: cap,
                temperature: 0.15, topP: 0.9, repetitionPenalty: 1.05,
                onProgress: onProgress
            )
        } else {
            raw = await host.generate(
                system: system, user: CompilePrompt.user(trimmed), maxTokens: cap,
                temperature: 0.15, topP: 0.9, repetitionPenalty: 1.05
            )
        }

        guard let raw else {
            return Result(
                ir: PromptIRParser.salvage(from: trimmed),
                outcome: .modelUnavailable(reason: "模型生成失敗 Generation failed")
            )
        }
        if let parsed = PromptIRParser.parse(raw) {
            return Result(ir: Self.classified(parsed, from: trimmed), outcome: .compiled)
        }
        // A run that hit the cap left an object that never closed. Keep the part
        // that did arrive rather than discarding a whole generation because of
        // its last half-written field.
        if PromptIRParser.looksTruncated(raw) {
            if let recovered = PromptIRParser.recoverTruncated(raw) {
                return Result(ir: Self.classified(recovered, from: trimmed), outcome: .recovered)
            }
            return Result(
                ir: Self.classified(PromptIRParser.salvage(from: trimmed), from: trimmed),
                outcome: .truncated
            )
        }
        return Result(
            ir: Self.classified(PromptIRParser.salvage(from: trimmed), from: trimmed),
            outcome: .salvaged
        )
    }

    /// Delegates to `PromptIRParser.classifying`, which lives in the core
    /// library so the rule can be tested — this target is not reachable from the
    /// test bundle, and the classification is the one step whose failure inverts
    /// a prompt's meaning rather than degrading it.
    static func classified(_ ir: PromptIR, from request: String) -> PromptIR {
        PromptIRParser.classifying(ir, from: request)
    }

    /// Whether a request is short enough that compiling it can only lose.
    ///
    /// Deliberately a very low floor. "Add a retry to Uploader.swift" is five
    /// words and genuinely benefits from being compiled — it has a file, an
    /// implied scope boundary and an acceptance criterion the model can surface.
    /// "Ship it" has none of those, and the only thing a compile can do to it is
    /// choose different words.
    ///
    /// Counted per script, because three words of Chinese is a different amount
    /// of request from three words of English: CJK has no word spaces, so it is
    /// measured in characters instead.
    static func isTooShortToRestructure(_ text: String) -> Bool {
        if TokenEstimator.isCJKDominant(text) {
            return text.count { !$0.isWhitespace } <= 6
        }
        return text.split(whereSeparator: \.isWhitespace).count <= 3
    }

    /// Decode cap for one request.
    ///
    /// Driven by the *number of separate requirements*, not the character count:
    /// "改成 X，讓使用者選 Y，最後測試要過" is three constraints, three acceptance
    /// items and a goal in barely a line, while a rambling paragraph asking for
    /// one thing needs almost nothing. Scaling on length gave the dense request
    /// the smaller budget — exactly backwards.
    ///
    /// **One pass, not two.** A second compile runs without the first half's
    /// context, so the goal is restated twice and the scope boundary inferred
    /// from half the evidence. The ceiling is therefore set where a maximal
    /// request still fits: ~1,200 tokens for the widest IR the schema can produce
    /// (CJK costs about one token per character; see `TokenEstimator`).
    ///
    /// Raising it is cheap — generation stops at EOS, so the cap only bounds a
    /// *runaway*, and `recoverTruncated` keeps whatever was written before a cut.
    static func tokenCap(for text: String) -> Int {
        let byLength = SpokenTextMetrics.units(text) * 4
        let byRequirements = 160 + requirementCount(text) * 80
        return min(1600, max(160, max(byLength, byRequirements)))
    }

    /// How many separate things the request asks for.
    ///
    /// Counts clause boundaries rather than parsing: every comma, semicolon and
    /// full stop in either script, plus the enumerating words that introduce a
    /// further requirement. Approximate on purpose — it only needs to be right
    /// about "one thing" versus "several".
    static func requirementCount(_ text: String) -> Int {
        let separators: Set<Character> = [
            ",", ";", ".", "，", "、", "；", "。", "\n",
        ]
        var count = text.reduce(into: 0) { total, character in
            if separators.contains(character) { total += 1 }
        }
        let connectives = ["並且", "而且", "還要", "然後", "最後", "另外", "同時", "以及",
                           " and ", " also ", " then ", " finally ", " plus "]
        let lowered = text.lowercased()
        for connective in connectives where lowered.contains(connective.lowercased()) {
            count += 1
        }
        return min(12, count)
    }
}
