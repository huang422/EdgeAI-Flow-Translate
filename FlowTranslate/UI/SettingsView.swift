import AppKit
import SwiftUI
import FlowTranslateCore

/// Caption / language settings (US3) + overlay presentation (redesign §4). Bound to
/// the live `CaptionSettings`, applied immediately and persisted.
struct SettingsView: View {
    /// Which half of the app the settings are about.
    enum Pane: Hashable { case captions, prompt }

    @Binding var settings: CaptionSettings
    @ObservedObject var vm: CaptureViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmUninstall = false
    @State private var confirmRulebookReset = false
    /// Result of the last dictation-permissions reset, or nil if not run yet.
    /// `tccutil` reports success or failure per service and the user cannot see
    /// either otherwise — the entries it removes are invisible until the next
    /// launch.
    @State private var promptPermissionsReset: Permissions.ResetReport?
    /// The same, for the captions page's own reset.
    @State private var captionPermissionsReset: Permissions.ResetReport?
    /// "N rules · N lines · ≈N tokens", recomputed only when
    /// the inputs to it change.
    @State private var rulebookCost = ""
    /// Whether the built-in recognizer is usable, held in state so the row
    /// updates when the probe finishes.
    ///
    /// `DictationEngineFactory.builtInAvailable` is a plain static — reading it
    /// from a view body creates no dependency, so a sheet opened before the probe
    /// completed showed "unavailable" forever.
    @State private var builtInEngineAvailable = DictationEngineFactory.builtInAvailable
    /// Opens on the pane matching the tab the user came from. Landing on
    /// caption settings after pressing ⌘, from the Prompt tab means finding the
    /// right pane before reading anything, every time.
    @State private var pane: Pane
    private let presentationSize: CGSize

    init(settings: Binding<CaptionSettings>, vm: CaptureViewModel, initialPane: Pane = .captions,
         presentationSize: CGSize = CGSize(width: 560, height: 660)) {
        self._settings = settings
        self.vm = vm
        self._pane = State(initialValue: initialPane)
        self.presentationSize = presentationSize
    }

    /// Latency tiers whose model is already on disk for the selected language.
    /// `nil` until the first check, so the row never flashes "needs download"
    /// before it knows. Recomputed only when the language changes: the check
    /// hits the filesystem and a Form body re-renders on every slider tick.
    @State private var cachedTiers: Set<String>?

    private static let tiers = ["560ms", "1120ms", "2240ms"]

    /// Which tiers would cost a download, for the CURRENT language. Every latency tier is
    /// a separate model, and Latin and multilingual are separate sets again, so switching
    /// language changes every answer here.
    private var tierStatus: (text: String, isProblem: Bool)? {
        guard let cachedTiers else { return nil }
        let missing = Self.tiers.filter { !cachedTiers.contains($0) }
        guard !missing.isEmpty else {
            return ("這個語言的三種模型都已下載。\nAll three models for this language are downloaded.", false)
        }
        let isNeeded = missing.contains(settings.asrTier)
        let names = missing.joined(separator: ", ")
        return (isNeeded
            ? "\(settings.asrTier) 尚未下載，約 650 MB，下次開始時下載。\n\(settings.asrTier) is not downloaded. The next Start fetches about 650 MB."
            : "未下載：\(names)，選用時各約 650 MB。\nNot downloaded: \(names). About 650 MB each when picked.", isNeeded)
    }

    /// Segmented "visible lines" (1/2/3) maps to `overlayHistoryCount` (0/1/2 = now + N).
    private var visibleLines: Binding<Int> {
        Binding(get: { settings.overlayHistoryCount + 1 },
                set: { settings.overlayHistoryCount = max(0, min(2, $0 - 1)) })
    }

    /// One short line in each language. Details belong in the README.
    private func note(_ chinese: String, _ english: String) -> some View { note(chinese + "\n" + english) }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    /// Explains the active translation-engine behavior for the current settings.
    private var engineHint: some View {
        if settings.firstLanguage == "auto" {
            return note("自動偵測語言時固定使用 Qwen，每句說完才翻譯。",
                        "Auto-detect always translates with Qwen, after each sentence.")
        }
        switch settings.translationEngine {
        case .system:
            return note("邊說邊翻，句子結束後換成較準的譯文（macOS 26.4 起）。不支援的語言改用 Qwen。",
                        "Follows the speech, then refines each finished sentence once (macOS 26.4+). Falls back to Qwen.")
        case .qwen:
            return note("每句說完才翻譯，會參考前文，約占 2.3 GB 記憶體。",
                        "Translates each finished sentence with its context. Uses about 2.3 GB of memory.")
        }
    }

    /// Rules per category, for the book that will actually be installed: the user's
    /// edited one, not `PromptStdlib.all`.
    @State private var ruleCounts: [RuleCategory: Int] = [:]

    private func refreshRulebookCost() {
        // Read the book ONCE: it is decoded out of `UserDefaults` when the Prompt
        // tab has never been opened, and this runs on appear and on three
        // separate `onChange` handlers.
        let book = vm.activePromptRulebookIgnoringCategories
        let selected = book.filtered(to: settings.promptRuleCategories)
        // Rendered for the selected agent too: Claude's fuller phrasing and
        // Codex's short declaratives are different files with different costs,
        // and this is the number that says how much every session pays.
        let file = PromptRenderer.renderRulebook(
            selected, language: settings.promptOutputLanguage,
            backend: settings.promptLayout.backend
        ).content
        rulebookCost = "共 \(selected.rules.count) 條規則 rules · \(file.components(separatedBy: "\n").count) 行 lines · "
            + "每次 session ≈\(TokenEstimator.estimate(file)) tokens"
        // The unfiltered book, so each row shows how many rules that category
        // would add rather than how many are switched on right now.
        ruleCounts = Dictionary(
            uniqueKeysWithValues: RuleCategory.allCases.map { ($0, book.rules(in: $0).count) }
        )
    }

    /// Chooses which rule categories get installed into the project.
    ///
    /// `.claude/rules/` loads at **every** session start, so an unused category
    /// is not a one-off cost — it is a tax on every conversation in that
    /// project. Narrowing the set is safe: the renderer detects any symbol the
    /// project cannot resolve and writes that constraint out in full instead, so
    /// deselecting a category can make a prompt longer but never leaves it with
    /// an identifier nothing defines.
    @ViewBuilder private var ruleCategoryPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(RuleCategory.allCases) { category in
                let count = ruleCounts[category] ?? 0
                Toggle(isOn: Binding(
                    get: { settings.promptRuleCategories.contains(category) },
                    set: { on in
                        if on { settings.promptRuleCategories.insert(category) }
                        else { settings.promptRuleCategories.remove(category) }
                    }
                )) {
                    HStack {
                        Text(category.displayName).font(.caption)
                        Spacer()
                        Text("\(count) 條 rules").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }

            // Computed on change, not on every body pass: it renders the whole
            // 52-rule markdown file, which takes about 1 ms, and this body is rebuilt
            // at the caption rate while a meeting runs.
            Text(rulebookCost)
                .font(.caption2).foregroundStyle(.secondary)
            note("每次 Claude Code session 都會載入這個檔。取消的分類改以完整句子寫出，功能不變。",
                 "Every Claude Code session loads this file. Unticked rules are written out in full instead.")
        }
    }

    /// Grades the whole prompt pipeline against the real model.
    ///
    /// Lives in Settings rather than the Prompt tab because it is a diagnostic,
    /// not a feature: it spends minutes of GPU time and blocks every other model
    /// path while it runs. The scorecard is selectable so it can be pasted into
    /// an issue — a claim that the feature got better or worse is worth little
    /// without one.
    @ViewBuilder private var evalRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("品質評量 Quality test").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let progress = vm.promptEval.progress {
                    Text("\(progress.done)/\(progress.total) · \(progress.currentCase)")
                        .font(.caption2).foregroundStyle(.secondary)
                    Button("停止 Stop") { vm.promptEval.cancel() }.font(.caption)
                } else {
                    Button("執行 Run") { vm.promptEval.run() }
                        .font(.caption)
                }
            }
            note("用真實模型測試 \(PromptEvalCases.all.count) 題，需要幾分鐘，期間不能產生摘要；開始會議會中止測試。",
                 "Runs \(PromptEvalCases.all.count) requests through the real model. Takes minutes and blocks summaries; starting a meeting stops it.")

            if !vm.promptEval.tokenAccuracy.isEmpty {
                Text(vm.promptEval.tokenAccuracy)
                    .font(.caption2).textSelection(.enabled)
                    .foregroundStyle(.secondary)
            }
            if !vm.promptEval.statusMessage.isEmpty {
                Text(vm.promptEval.statusMessage).font(.caption2).foregroundStyle(.orange)
            }
            if let scorecard = vm.promptEval.pasteableReport {
                ScrollView {
                    Text(scorecard)
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 150)
                HStack {
                    Spacer()
                    Button("複製 Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(scorecard, forType: .string)
                    }
                    .font(.caption)
                }
            }
        }
    }

    /// Says which recognizer dictation will actually use, and what that costs.
    ///
    /// The resolved engine, not the setting: `automatic` means two different
    /// things on two different systems, and the one thing a user needs from this
    /// row is which one they are getting.
    private var engineHintForDictation: some View {
        guard builtInEngineAvailable else {
            // Two different reasons, two different fixes. Saying "needs macOS 26"
            // on a macOS 26 machine — which happens whenever no dictation
            // language is set up, because `supportedLocales` is then empty —
            // sent the user looking for an OS upgrade they already have.
            let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
            guard major >= 26 else {
                return note("內建辨識器需要 macOS 26，目前使用 Nemotron。",
                            "The built-in recognizer needs macOS 26, so dictation uses Nemotron.")
            }
            return note("內建辨識器沒有可用語言，目前使用 Nemotron。到 系統設定 → 鍵盤 → 聽寫 新增語言，再重開此視窗。",
                        "The built-in recognizer has no language, so dictation uses Nemotron. Add one in System Settings > Keyboard > Dictation, then reopen this window.")
        }
        return DictationEngineFactory.resolved(settings) == .appleSpeech
            ? note("目前使用 macOS 內建辨識器。字幕固定使用 Nemotron。",
                   "Uses the built-in macOS recognizer. Captions always use Nemotron.")
            : note("目前使用 Nemotron，與字幕相同的辨識引擎。",
                   "Uses Nemotron, the recognizer the captions use.")
    }

    /// Explains what the chosen dictation language actually costs.
    ///
    /// Engine-aware, because the two answers have nothing in common. For Nemotron, the
    /// cost depends on whether dictation and captions land in the same model file.
    private var dictationLanguageHint: some View {
        guard DictationEngineFactory.resolved(settings) == .nemotron else {
            return note("語言檔由 macOS 下載一次，尚未下載的在 Prompt 分頁標 ⬇。一次只辨識一種語言，中英混說請用 Nemotron。",
                        "macOS downloads each language once (⬇ = missing). For mixed speech, pick Nemotron.")
        }
        let dictation = PromptDictation.language(for: settings)
        let captionShip = NemotronStreamingService.shipDirectory(for: settings.firstLanguage)
        let dictationShip = NemotronStreamingService.shipDirectory(for: dictation)
        if captionShip == dictationShip, settings.asrTier == PromptDictation.tier {
            return note("與字幕共用同一個模型，不需另外下載。",
                        "Shares the model file with the captions, no extra download.")
        }
        return note("口述使用另一個模型（\(dictationShip)，\(PromptDictation.tier)），第一次使用時下載約 650 MB。",
                    "Dictation uses another model file (\(dictationShip), \(PromptDictation.tier)), about 650 MB on first use.")
    }

    /// Without numbers, which would drift from `SegmentationTuning`.
    private var scenarioHint: some View {
        switch settings.scenario {
        case .video:
            return note("剪輯過的影片停頓短，較快收尾。下次開始時生效，麥克風固定用會議節奏。",
                        "Edited speech: short pauses close a sentence. From the next Start; the mic always uses Meeting.")
        case .meeting:
            return note("真人會邊想邊說，停頓久一點才收尾。下次開始時生效。",
                        "Live speech: a sentence waits longer for the speaker to go on. From the next Start.")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("設定分類 Settings section", selection: $pane) {
                Text("即時字幕 Captions").tag(Pane.captions)
                Text("提示詞編譯 Prompts").tag(Pane.prompt)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(12)
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)

            Group {
                switch pane {
                case .captions: captionsPane
                case .prompt: promptPane
                }
            }
            .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            Divider()

            HStack {
                Spacer()
                Button("完成 Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)
        }
        .frame(minWidth: 0, idealWidth: presentationSize.width, maxWidth: presentationSize.width,
               minHeight: 0, idealHeight: presentationSize.height, maxHeight: presentationSize.height)
        .onAppear {
            refreshRulebookCost()
        }
        .task {
            // Re-probed rather than trusted: the first probe runs at launch, and
            // a language added in System Settings since then changes the answer.
            await DictationEngineFactory.refreshAvailability()
            builtInEngineAvailable = DictationEngineFactory.builtInAvailable
        }
        .onChange(of: settings.promptRuleCategories) { _, _ in refreshRulebookCost() }
        .onChange(of: settings.promptOutputLanguage) { _, _ in refreshRulebookCost() }
        // The agent decides which phrasing of each rule is written, so it decides
        // the file's size too.
        .onChange(of: settings.promptLayout) { _, _ in refreshRulebookCost() }
        .onReceive(
            NotificationCenter.default.publisher(
                for: NSApplication.didBecomeActiveNotification
            )
        ) { _ in refreshRulebookCost() }
        .confirmationDialog("解除安裝 FlowTranslate？ Uninstall FlowTranslate?", isPresented: $confirmUninstall, titleVisibility: .visible) {
            Button("移除 App 與私有資料 Uninstall") { vm.uninstall() }
            Button("取消 Cancel", role: .cancel) {}
        } message: {
            Text("""
            所有會議紀錄（逐字稿與摘要）會永久刪除，需要的請先匯出。Qwen 模型、設定與權限也會移除，App 移到垃圾桶；與其他 App 共用的語音模型會保留。

            All stored meetings (transcripts and summaries) are deleted for good, so export what you need first. The Qwen model, settings and permissions go too, and the app moves to the Trash. Speech models, which other apps may share, are kept.
            """)
        }
    }

    /// Everything about capturing and translating speech.
    ///
    /// Split from the prompt settings because the two features share nothing but
    /// the models underneath: someone tuning caption latency is never also
    /// choosing a target coding agent, and one scrolling column of nine sections
    /// made both harder to find.
    private var captionsPane: some View {
        Form {
            Section("使用情境 Scenario") {
                Picker(selection: $settings.scenario) {
                    Text("🎬 影片 Video").tag(CaptureScenario.video)
                    Text("👥 會議 Meeting").tag(CaptureScenario.meeting)
                } label: { Text("系統聲的內容 System audio is") }
                .pickerStyle(.segmented)
                scenarioHint
            }

            Section("辨識 Recognition") {
                Picker("第一字幕：原文 Original", selection: $settings.firstLanguage) {
                    Text("自動 Auto").tag("auto")
                    ForEach(SupportedASRLanguages.all) { locale in
                        Text("\(locale.displayName) (\(locale.code))").tag(locale.code)
                    }
                }
                .disabled(vm.asrState != .idle)
                if settings.firstLanguage == "auto" {
                    note("只有混用多種語言時才需要自動偵測；指定語言後，辨識不會中途跳到別的語言。",
                         "Only for speech that mixes languages. A named language cannot be mistaken for another one midway.")
                }
                Picker("延遲層級 Latency", selection: $settings.asrTier) {
                    Text("560 ms 建議 Best").tag("560ms")
                    Text("1120 ms").tag("1120ms")
                    Text("2240 ms").tag("2240ms")
                }
                .pickerStyle(.segmented)
                .disabled(vm.asrState != .idle)
                // Re-checked whenever the language changes — Latin and
                // multilingual ships have independent per-tier caches.
                .task(id: settings.firstLanguage) {
                    cachedTiers = Set(Self.tiers.filter {
                        NemotronStreamingService.variantPresent(
                            language: settings.firstLanguage, tier: $0)
                    })
                }
                note("560 ms 字幕最快。中文、日文若常認錯可試 2240 ms，字幕會較慢。",
                     "560 ms shows words soonest. If Chinese or Japanese is often misheard, try 2240 ms, which is slower.")
                if let tierStatus {
                    Text(tierStatus.text)
                        .font(.caption)
                        .foregroundStyle(tierStatus.isProblem ? Color.orange : .secondary)
                }
                if vm.asrState != .idle { note("語言與延遲層級在會議結束後才能變更。", "Language and latency can be changed after the meeting.") }
                Toggle(isOn: $settings.diarizationEnabled) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("講者名稱 Speaker names")
                        note("依聲音為每句標上主要講者，名稱是隨機的代號。模型約 14 MB，下次開始時生效。",
                             "Labels each sentence with a made-up speaker name. 14 MB model, from the next Start.")
                    }
                }
                if settings.diarizationEnabled {
                    // Exposed rather than fixed: the two ways diarization goes
                    // wrong need opposite corrections, and which one a user hits
                    // depends on their room. Two people on one microphone
                    // over-segment; five on a conference call under-segment.
                    Picker(selection: $settings.diarizationSensitivity) {
                        ForEach(DiarizationSensitivity.allCases) { Text($0.displayName).tag($0) }
                    } label: {
                        Text("分辨靈敏度 Sensitivity")
                    }
                    .pickerStyle(.segmented)
                    note(settings.diarizationSensitivity.explanation)
                }
            }

            Section("麥克風與系統聲 Microphone + system audio") {
                Toggle("播放系統聲時抑制麥克風 Suppress microphone during playback",
                       isOn: $settings.suppressMicDuringSystemAudio)
                note("用喇叭時開啟，同一句話不會出現兩次；播放期間你說的話也不會辨識。用耳機請關閉。",
                     "For loudspeakers: nothing appears twice, but your own words are skipped meanwhile. Off with headphones.")
            }

            Section("翻譯 Translation") {
                Toggle("第二字幕：翻譯 Translation", isOn: $settings.secondCaptionEnabled)
                Picker("翻譯目標 Target", selection: $settings.secondLanguage) {
                    ForEach(SecondCaptionLanguage.allCases) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                .disabled(!settings.secondCaptionEnabled)
                Picker("翻譯引擎 Engine", selection: $settings.translationEngine) {
                    ForEach(TranslationEngine.allCases) { engine in
                        Text(engine.displayName).tag(engine)
                    }
                }
                .disabled(!settings.secondCaptionEnabled || settings.firstLanguage == "auto")
                engineHint
            }

            Section("逐字稿 Transcript") {
                Toggle(isOn: $settings.transcriptCorrectionEnabled) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("AI 校正逐字稿 AI transcript correction")
                        note("用 Qwen 修正逐字稿的同音字、人名與標點，浮動字幕不變。會議中多占約 2.3 GB 記憶體。",
                             "Qwen repairs the transcript, not the floating captions. Uses about 2.3 GB more memory.")
                    }
                }
            }

            Section("浮動字幕 Overlay") {
                note("快捷鍵 Shortcuts：⌃⌥C 顯示 Show · ⌃⌥P 釘選 Pin · ⌃⌥= / ⌃⌥− 字級 Font size")

                Picker(selection: $settings.primaryLineOnTop) {
                    Text("原文 Original").tag(PrimaryLine.original)
                    Text("翻譯 Translation").tag(PrimaryLine.translation)
                } label: { Text("哪個語言在上面 Primary line") }
                .pickerStyle(.segmented)

                Picker(selection: visibleLines) {
                    Text("1").tag(1); Text("2").tag(2); Text("3").tag(3)
                } label: { Text("同時顯示句數 Visible captions") }
                .pickerStyle(.segmented)

                note("包含正在說的那一句。高度隨文字調整，下緣固定。",
                     "Includes the sentence being spoken. The height follows the text, the lower edge stays.")

                Picker(selection: $settings.interimStyle) {
                    Text("顯示 Show").tag(InterimStyle.markedWithCaret)
                    Text("隱藏 Hide").tag(InterimStyle.hidden)
                } label: { Text("正在說的句子 Unfinished sentence") }
                .pickerStyle(.segmented)

                HStack {
                    Text("字級 Font size")
                    Slider(value: $settings.overlayFontSize,
                           in: CaptionTheme.Metric.fontMin...CaptionTheme.Metric.fontMax, step: 1)
                    Text("\(Int(settings.overlayFontSize))pt").monospacedDigit().foregroundStyle(.secondary)
                }

                HStack {
                    Text("背景透明度 Opacity")
                    Slider(value: $settings.overlayOpacity,
                           in: CaptionTheme.Metric.opacityMin...CaptionTheme.Metric.opacityMax)
                    Text("\(Int(settings.overlayOpacity * 100))%").monospacedDigit().foregroundStyle(.secondary)
                }

                Toggle(isOn: $settings.clickThrough) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("點擊穿透 Click-through")
                        note("點擊會落在字幕後面的 App。字幕太長時，釘選後可捲動。",
                             "Clicks reach the app behind. Pin captions that are too long, then scroll them.")
                    }
                }

                Toggle(isOn: $settings.autoCloseOverlayOnStop) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("停止後自動關閉 Auto-close on stop")
                        note("按「結束」後隱藏浮動字幕。", "Hides the floating captions after Stop.")
                    }
                }
            }

            Section("音訊輸入 Audio input") {
                Toggle(isOn: $settings.autoGainEnabled) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("自動增益 Auto-gain")
                        note("自動放大太小的聲音。", "Raises quiet voices by itself.")
                    }
                }
                HStack {
                    Text("系統聲增益 System gain")
                    Slider(value: $settings.systemInputGainDb, in: 0...CaptionSettings.maxInputGainDb, step: 1)
                    Text("+\(Int(settings.systemInputGainDb)) dB").monospacedDigit().foregroundStyle(.secondary)
                }
                HStack {
                    Text("麥克風增益 Mic gain")
                    Slider(value: $settings.micInputGainDb, in: 0...CaptionSettings.maxInputGainDb, step: 1)
                    Text("+\(Int(settings.micInputGainDb)) dB").monospacedDigit().foregroundStyle(.secondary)
                }
                note("有人聲音太小而漏字時調高。限幅器會防止破音。",
                     "Raise it when a quiet voice is missed. A limiter prevents clipping.")
            }

            Section {
                Label {
                    note("聲音與文字都留在這台 Mac，只有下載模型與語言包時需要網路。",
                         "Audio and text stay on this Mac. Only model and language downloads use the internet.")
                } icon: {
                    Image(systemName: "lock.fill").foregroundStyle(CaptionTheme.Palette.privacy)
                }
            }
            // Same title and the same order as the Prompt pane's: settings
            // resets first, then the app-level action, then the privacy reset
            // last. See that section for why.
            Section("維護 Maintenance") {
                VStack(alignment: .leading, spacing: 3) {
                    Button("重設 Reset caption settings") {
                        settings.resetCaptionSettings()
                    }
                    .disabled(vm.asrState != .idle)
                    note("字幕、翻譯、浮動字幕與音訊設定恢復預設，Prompt 設定不變。",
                         "Captions, translation, overlay and audio go back to their defaults. Prompt settings stay.")
                }

                VStack(alignment: .leading, spacing: 3) {
                    Button("解除安裝 Uninstall") { confirmUninstall = true }
                    note("刪除所有會議紀錄、Qwen 模型與設定，App 移到垃圾桶。",
                         "Deletes all stored meetings, the Qwen model and the settings, and moves the app to the Trash.")
                }

                VStack(alignment: .leading, spacing: 3) {
                    // No `dismiss()`: the report below names which services
                    // `tccutil` cleared and why any of them failed.
                    Button("重設權限 Reset permissions") {
                        Task { captionPermissionsReset = await vm.resetPrivacyPermissions() }
                    }
                    .disabled(vm.isResettingPermissions)
                    note("更新 App 後，權限看似開啟卻不能用時使用。重設後重新啟動，再授權一次。",
                         "When a permission looks on but does not work after an update. Then relaunch and allow it again.")
                    if let report = captionPermissionsReset {
                        Text(report.summary)
                            .font(.caption)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .foregroundStyle(report.isCompleteSuccess
                                             ? CaptionTheme.Palette.mic : .orange)
                    }
                }
            }

            PermissionsIndicator()
        }
        .formStyle(.grouped)
    }

    /// Everything about turning speech or typing into a prompt.
    private var promptPane: some View {
        Form {
            Section("關於 About") {
                note("把口述或打字的需求編譯成給 Claude Code 或 Codex 的提示詞。與字幕共用模型，會議中不能使用。",
                     "Turns a request into a prompt for Claude Code or Codex. Not available during a meeting.")
                // Target agent, output language, dictation language, symbol mode
                // and the hotkey toggle all live on the Prompt page: each is a
                // per-request decision made while looking at the result. Only the
                // explanation stays here.
                dictationLanguageHint
            }

            Section("辨識引擎 Recognizer") {
                // The built-in recognizer is macOS 26+, and only once the system
                // has a dictation language set up. When it is not there, the
                // *row* says so and the picker stays usable, because Automatic and
                // Nemotron still work. `resolved` falls back for every choice.
                Picker("口述引擎 Dictation engine", selection: $settings.promptDictationEngine) {
                    ForEach(DictationEngineChoice.allCases) { choice in
                        Text(choice == .appleSpeech && !builtInEngineAvailable
                             ? "\(choice.displayName)（此 Mac 不可用 Unavailable）"
                             : choice.displayName)
                            .tag(choice)
                    }
                }
                engineHintForDictation
            }

            // The agent and language pickers live on the Prompt page itself:
            // both are per-request choices made while looking at the result, not
            // preferences set once and forgotten. The sync destination follows the
            // agent, because neither ecosystem reads the other's file.
            Section("輸出格式 Output format") {
                // Why there is no picker for it: see `CompressionProfile.balanced`.
                note("自動精簡用詞，英文約少 20%，中文約少 8%。約束與檔案路徑不變。",
                     "About 20% shorter in English, 8% in Chinese. Constraints and file paths stay as they are.")

                Picker(selection: $settings.promptQuickInsertMode) {
                    ForEach(PromptQuickInsertMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                } label: { Text("⌃⌥Space 插入內容 Hotkey inserts") }
                note(settings.promptQuickInsertMode.explanation)
            }

            // The project folder and "sync rules" both live on the Prompt page:
            // each changes what a compile produces, so they belong beside the
            // button rather than behind ⌘,.
            Section("規則本 Rulebook") {
                ruleCategoryPicker
            }

            Section("診斷 Diagnostics") {
                evalRow
            }

            // Titled and ordered like the captions page's own: settings resets
            // first, and last the permission reset, which needs a relaunch and is
            // the furthest from anything routine.
            Section("維護 Maintenance") {
                VStack(alignment: .leading, spacing: 3) {
                    Button("重設 Reset prompt settings") {
                        settings.resetPromptSettings()
                    }
                    note("Prompt 的語言、格式、專案與規則分類恢復預設。字幕設定與你改過的規則本不變。",
                         "Prompt settings go back to their defaults. Caption settings and your edited rulebook stay.")
                    Button("重設規則本 Reset rulebook") { confirmRulebookReset = true }
                        .confirmationDialog("重設規則本？ Reset rulebook?", isPresented: $confirmRulebookReset, titleVisibility: .visible) {
                            Button("重設 Reset", role: .destructive) {
                                vm.resetRulebook()
                                refreshRulebookCost()
                            }
                            Button("取消 Cancel", role: .cancel) {}
                        } message: {
                            Text("你改過或新增的規則會全部刪除，無法復原。Your edited and added rules are deleted. This cannot be undone.")
                        }
                    note("刪除你的修改，恢復內建規則。", "Deletes your edits and restores the built-in rules.")

                    // Last on the page, matching the captions pane. It is a
                    // repair tool, not part of setting the feature up, and a
                    // destructive-sounding button in the middle of the controls
                    // you use every day invites a press nobody wanted.
                    //
                    // Dictation depends on two grants — Microphone to hear,
                    // Accessibility to type at the cursor — and both are keyed to
                    // the app's code signature, so after a rebuild or a reinstall
                    // the toggle reads ON while the permission silently fails.
                    // Screen Recording is deliberately left alone: dictation does
                    // not use it, and taking it away from this page would revoke
                    // something this page never asked for.
                    Button("重設口述權限 Reset dictation permissions") {
                        Task {
                            promptPermissionsReset = await vm.resetPrivacyPermissions(
                                services: Permissions.dictationServices)
                        }
                    }
                    .disabled(vm.isResettingPermissions)
                    note("重設麥克風與輔助使用。重新啟動後再授權一次。",
                         "Resets Microphone and Accessibility. Relaunch and allow them again.")
                    if let report = promptPermissionsReset {
                        // The report's own words, including `tccutil`'s reason for
                        // any service that failed.
                        Text(report.summary)
                            .font(.caption)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .foregroundStyle(report.isCompleteSuccess
                                             ? CaptionTheme.Palette.mic : .orange)
                    }
                }
            }

            PermissionsIndicator()
        }
        .formStyle(.grouped)
    }
}
