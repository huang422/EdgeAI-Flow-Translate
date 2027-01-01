import Foundation

/// The instruction that turns a request into a `PromptIR`.
///
/// In `FlowTranslateCore` rather than beside the model host, for the same reason
/// as `TranscriptRepairPrompt`: what it promises can then be asserted on.
public enum CompilePrompt {

    /// Kept tight on purpose: this is re-prefilled on every compile, and prefill
    /// is the fixed cost of the call. The symbol catalogue carries only
    /// `SYMBOL — expansion`; the aliases stay on the Swift side, where
    /// `SymbolCompressor` uses them as a deterministic backstop for free.
    /// The catalogue is omitted entirely when symbols are switched off, which saves
    /// prefill and keeps the user's own wording.
    public static func system(
        language: PromptOutputLanguage,
        rulebook: PromptRulebook,
        symbolMode: PromptSymbolMode
    ) -> String {
        let usesSymbols = symbolMode != .off
        var prompt = """
        You turn a software request into one strict JSON object. Output ONLY that object — no prose, no code fence.

        Schema (omit any field you have nothing for):
        {"taskType":"new|refine|port|debug","goal":"","question":"","steps":[],"context":[],"constraints":[],\
        "scopeExclusions":[],"deliverables":[],"acceptance":[],"failureCases":[],\
        "references":[{"path":"","loadMode":"referenced"}],"suggestedTools":[]}

        Rules:
        - \(languageRule(language))
        - Keep identifiers, file names, paths, commands and technical terms exactly as given. Never translate them.
        - "question" is what the request ASKS — for an explanation, a comparison, a \
        recommendation, or where something should go. Copy it as a question. Never rewrite a \
        question into an instruction to build or change something.
        - "goal" and "question" are INDEPENDENT. A request may ask something, ask for work, or \
        both. Fill in whichever it contains and leave the other out. Never move one into the other.
        - When there is a question, "acceptance" is what a good ANSWER must contain.
        - "goal" is one imperative sentence, verb first, stating the outcome — not the steps.
        - "steps" holds the separate pieces of work IN ORDER, one item each, when the request \
        asks for more than one thing. Leave it out for a single-part request. The goal stays the \
        one-line summary; the steps carry the rest so none of them is lost.
        - An instruction about HOW to work — search the web first, read the existing code before \
        proposing, explain the plan before coding, report every finding — is a "constraint", not a \
        "goal" and not a "step". "steps" and "goal" are the work itself.\(usesSymbols ? """
             This matters: a directive filed as a step cannot be recognised as a rule, so \
            "先上網搜尋最佳做法" stayed a sentence instead of becoming WEB_SEARCH however often it \
            was asked for.
            """ : "")
        - Every list item is a short imperative fragment, never a paragraph.
        - "scopeExclusions" is what the request SAYS must not change. Only when it says so — \
        do not infer a boundary the request does not state.
        - "acceptance" must be checkable — a command that passes, a file that exists. Never "works well".
        - "references" are ONLY files the request itself names. Never copy a path from the examples \
        below, and never invent one — if the request names no file, omit "references" entirely. \
        Use loadMode "referenced" so the reader opens the file itself; never paste file contents.
        - Add nothing the request does not contain. Leave a field out rather than inventing it.
        - A constraint the request does not state is an invented constraint. Do not add \
        \(usesSymbols ? "NO_DEPS, TEST_PASS or any other rule" : "a rule") just because it is \
        common — only when the request actually says it. Many requests have no constraints at all; "constraints" is then absent.
        - Cover EVERY requirement in the request, including ones stated at the very end. A request \
        joined by commas or by words like "最後", "還要", "and also" contains several separate \
        requirements — emit one list item for each. Losing the last one is the most common failure; \
        re-read the request to the end before you finish.
        """

        // Omitted entirely for "keep my wording". The catalogue tells the model
        // to answer with `NO_DEPS` instead of the sentence, and the renderer then
        // expands that back into the rulebook's phrasing — so the one mode that
        // promises to preserve what you wrote was the one guaranteed to lose it.
        // Skipping the catalogue also saves the prefill.
        if usesSymbols, !rulebook.rules.isEmpty {
            let catalogue = rulebook.rules
                .map { "\($0.symbol) — \($0.description)" }
                .joined(separator: "\n")
            prompt += """


            If a constraint, exclusion or acceptance item means the same as one of these rules, output the \
            SYMBOL alone instead of the sentence:
            \(catalogue)
            """
        }
        prompt += "\n\n" + examples(language: language, usesSymbols: usesSymbols)
        return prompt
    }

    /// Worked examples, which are the difference between a 4B model that
    /// mostly emits the schema and one that reliably does.
    ///
    /// Rules alone are not enough: without these the model returns prose around
    /// the JSON, splits identifiers on their dots, drops `scopeExclusions`, and
    /// answers a Chinese request in Chinese regardless of the language rule. Each
    /// example is chosen for what it demonstrates rather than for coverage, since
    /// every token here is paid on every compile:
    ///
    /// - The first is English and shows a path surviving verbatim, a constraint
    ///   collapsing to a symbol, and — since the request names no boundary —
    ///   `scopeExclusions` left out entirely.
    /// - The second is a Chinese request with an English answer, which is the
    ///   rule the model breaks most often, and shows a code-switched identifier
    ///   (`uploadChunk`) left alone rather than translated, plus the *stated*
    ///   prohibition going where the rule says it goes.
    ///
    /// Neither example may infer an exclusion the request never made: every
    /// exclusion reaches the prompt as something the user said.
    ///
    /// Without symbols the examples spell each constraint out: a model answers in
    /// the shape it was shown, and the renderer would expand a symbol into the
    /// rulebook's words instead of the user's.
    static func examples(language: PromptOutputLanguage, usesSymbols: Bool) -> String {
        if language == .traditionalChinese {
            let noDeps = usesSymbols ? "NO_DEPS" : "不要新增套件"
            let testPass = usesSymbols ? "TEST_PASS" : "測試要過"
            let keepAPI = usesSymbols ? "KEEP_API" : "不要動到 public API"
            return """
            Example 1 — the request states no boundary, so "scopeExclusions" is absent.
            Request: So um I was wondering if you could add a retry with exponential backoff to the \
            uploader in Sources/Uploader.swift, it fails on transient 5xx errors. Don't add new dependencies.
            {"taskType":"refine","goal":"為上傳器加入指數退避重試","context":["Sources/Uploader.swift 遇到暫時性 5xx 即失敗"],\
            "constraints":["\(noDeps)"],\
            "references":[{"path":"Sources/Uploader.swift","loadMode":"referenced"}],\
            "acceptance":["暫時性 5xx 會重試而非直接失敗"]}

            Example 2 — "不要動到 public API" is a stated boundary, so it goes in "scopeExclusions".
            Request: 幫我 refactor 這個 uploadChunk function，不要動到 public API，然後測試要過。
            {"taskType":"refine","goal":"重構 uploadChunk 而不改變其行為","constraints":["\(testPass)"],\
            "scopeExclusions":["\(keepAPI)"],"acceptance":["現有測試全數通過"]}

            Example 3 — the request states no constraints, so there are none.
            Request: parser 在空輸入的時候會 index out of range，第 412 行，看一下為什麼。
            {"taskType":"debug","goal":"找出 parser 在空輸入時 index out of range 的原因",\
            "context":["第 412 行，輸入為空時發生"]}

            Example 4 — a QUESTION with no work attached, so "goal" is absent.
            Request: 如果我用這個方式，檔案要匯出放在哪裡 rulebook 跟壓縮才有用？
            {"taskType":"new","question":"檔案要匯出到哪裡，rulebook 與壓縮才會生效？",\
            "acceptance":["說明實際路徑與該工具讀取它的時機"]}

            Example 4b — asks AND instructs, so BOTH fields are filled.
            Request: 為何第二字幕會跳動？順便把 finalize 的問題修好。
            {"taskType":"debug","question":"為何第二字幕會跳動？",\
            "goal":"修好 finalize 造成第二字幕跳動的問題"}

            Example 5 — several separate pieces of work, so they go in "steps" in order.
            Request: 改成 XML 標籤輸出，讓使用者選 claude 或 codex，不要新增套件，最後測試要過。
            {"taskType":"refine","goal":"把輸出改成 XML 標籤並加上代理選項",\
            "steps":["改成 XML 標籤輸出","讓使用者選擇 claude 或 codex"],\
            "constraints":["\(noDeps)","\(testPass)"]}
            """
        }
        let noDeps = usesSymbols ? "NO_DEPS" : "Do not add dependencies"
        let testPass = usesSymbols ? "TEST_PASS" : "Tests must pass"
        let keepAPI = usesSymbols ? "KEEP_API" : "Do not touch the public API"
        return """
        Example 1 — the request states no boundary, so "scopeExclusions" is absent.
        Request: So um I was wondering if you could add a retry with exponential backoff to the \
        uploader in Sources/Uploader.swift, it fails on transient 5xx errors. Don't add new dependencies.
        {"taskType":"refine","goal":"Add exponential-backoff retry to the uploader",\
        "context":["Sources/Uploader.swift fails on transient 5xx"],"constraints":["\(noDeps)"],\
        "references":[{"path":"Sources/Uploader.swift","loadMode":"referenced"}],\
        "acceptance":["Transient 5xx is retried rather than failing"]}

        Example 2 — "不要動到 public API" is a stated boundary, so it goes in "scopeExclusions".
        Request: 幫我 refactor 這個 uploadChunk function，不要動到 public API，然後測試要過。
        {"taskType":"refine","goal":"Refactor uploadChunk without changing its behaviour",\
        "constraints":["\(testPass)"],\
        "scopeExclusions":["\(keepAPI)"],\
        "acceptance":["Existing tests pass"]}

        Example 3 — the request states no constraints, so there are none.
        Request: The parser throws index out of range on empty input, line 412. Find out why.
        {"taskType":"debug","goal":"Find why the parser throws index out of range on empty input",\
        "context":["Line 412, triggered when the input is empty"]}

        Example 4 — a QUESTION with no work attached, so "goal" is absent.
        Request: Where do the exported files have to go for the rulebook and the compression to work?
        {"taskType":"new","question":"Where must the exported files go for the rulebook and \
        compression to take effect?","acceptance":["Names the actual path and when the tool reads it"]}

        Example 4b — asks AND instructs, so BOTH fields are filled.
        Request: Why does the second caption flicker? And fix the finalize bug while you're there.
        {"taskType":"debug","question":"Why does the second caption flicker?",\
        "goal":"Fix the finalize bug behind the second-caption flicker"}

        Example 5 — several separate pieces of work, so they go in "steps" in order.
        Request: Rewrite the renderer to emit XML tags, let the user pick claude or codex, don't \
        add dependencies, and make sure the tests pass.
        {"taskType":"refine","goal":"Rewrite the renderer to emit XML tags with an agent choice",\
        "steps":["Rewrite the renderer to emit XML tags","Let the user pick claude or codex mode"],\
        "constraints":["\(noDeps)","\(testPass)"]}
        """
    }

    static func languageRule(_ language: PromptOutputLanguage) -> String {
        switch language {
        case .traditionalChinese:
            return "Write every value in Traditional Chinese as used in Taiwan (台灣正體中文). Never use Simplified characters."
        case .english:
            return "Write every value in English, even when the request is in another language."
        }
    }

    public static func user(_ request: String) -> String {
        "Request:\n\(request)"
    }
}
