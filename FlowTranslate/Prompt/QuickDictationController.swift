import AppKit
import Carbon.HIToolbox
import Foundation
import FlowTranslateCore
import os

/// The recognizer tier and locale dictation runs in, for both entry points.
enum PromptDictation {
    /// The recognizer tier dictation runs at, regardless of the caption setting.
    ///
    /// It runs on the CPU, so nothing has to compile for the Neural Engine first: ready in
    /// about 0.2 s, or 2.7 s on the first start after a macOS update. The later text does not
    /// matter, because nothing is inserted until you stop.
    ///
    /// Both entry points must agree on this value, or the tab and the hotkey load two
    /// different model files and switching costs a reload every time.
    static let tier = "1120ms"

    /// The recognizer locale for dictation, for whichever engine will run.
    @MainActor
    static func language(for settings: CaptionSettings) -> String {
        language(for: settings, engine: DictationEngineFactory.resolved(settings))
    }

    static func language(for settings: CaptionSettings, engine: ResolvedDictationEngine) -> String {
        engine.recognizerLanguage(stored: settings.promptDictationLanguage)
    }
}

/// The ⌃⌥Space flow: speak anywhere, get the result at the cursor.
///
/// Deliberately separate from the Prompt tab's view model so it never touches
/// the draft the user has open there. It shares the ASR service and Qwen host
/// through `DictationSession` and `QwenPromptCompiler`, so it adds no model
/// memory of its own.
@MainActor
final class QuickDictationController: ObservableObject {

    @Published private(set) var phase: DictationPhase = .idle
    @Published private(set) var transcript: String = ""
    @Published private(set) var interim: String = ""

    private let dictation: DictationSession
    private let compiler: QwenPromptCompiler
    private let repairer: PromptTextRepairer
    /// Drives the repair. Shared with the Prompt tab so both behave identically.
    private var tidier: TranscriptTidier {
        TranscriptTidier(repairer: repairer, prepareModel: preparingModelOnHUD)
    }

    /// `prepareModel`, with a real wait shown on the panel: the main window's status
    /// line is off screen while another app is in front.
    private func preparingModelOnHUD() async -> String? {
        guard !qwenHost.isLoaded else { return await prepareModel() }
        let waiting = phase
        set(.preparingModel(download: modelDownload()))
        // Asked for, because the download may have been started from another page.
        let progress = Task { [weak self] in
            while (try? await Task.sleep(for: .milliseconds(300))) != nil {
                guard let self, case let .preparingModel(shown) = self.phase else { return }
                let download = self.modelDownload()
                if download != shown { self.set(.preparingModel(download: download)) }
            }
        }
        let failure = await prepareModel()
        progress.cancel()
        if case .preparingModel = phase { set(waiting) }
        return failure
    }
    private let qwenHost: QwenModelHost
    private let cleaner = SpokenNoiseCleaner()
    private let hud = DictationHUDWindow()
    /// Names what is holding the shared models, or nil when nothing is.
    private let blockedBy: @MainActor () -> String?
    private var settingsProvider: @MainActor () -> CaptionSettings
    private var rulebookProvider: @MainActor () -> PromptRulebook
    /// Signals that the shared models are no longer needed.
    private let didFinishWork: @MainActor () -> Void
    /// Persists where the user dragged the HUD, so it reappears there.
    private let didMoveHUD: @MainActor (CGPoint) -> Void
    /// Persists a mode switched from the HUD itself.
    private let didChangeInsertMode: @MainActor (PromptQuickInsertMode) -> Void
    /// Loads the shared model through the owner, inheriting its failure budget,
    /// its single load task and its wait on the at-Start prefetch.
    private let prepareModel: @MainActor () async -> String?
    /// How much of the model's files is on disk, while they are being fetched.
    private let modelDownload: @MainActor () -> Double?
    private var work: Task<Void, Never>?

    private static let log = Logger(subsystem: "dev.flowtranslate.app", category: "prompt")

    init(
        asr: NemotronStreamingService,
        router: AudioRouter,
        qwenHost: QwenModelHost,
        blockedBy: @escaping @MainActor () -> String?,
        settings: @escaping @MainActor () -> CaptionSettings,
        rulebook: @escaping @MainActor () -> PromptRulebook,
        didFinishWork: @escaping @MainActor () -> Void = {},
        didMoveHUD: @escaping @MainActor (CGPoint) -> Void = { _ in },
        didChangeInsertMode: @escaping @MainActor (PromptQuickInsertMode) -> Void = { _ in },
        prepareModel: @escaping @MainActor () async -> String?,
        modelDownload: @escaping @MainActor () -> Double?
    ) {
        self.prepareModel = prepareModel
        self.modelDownload = modelDownload
        self.dictation = DictationSession(
            router: router, ensureMicrophone: { await Permissions.ensureMicrophone() }
        ) { [settings] in
            DictationEngineFactory.make(
                for: settings(), asr: asr, tier: PromptDictation.tier
            )
        }
        self.compiler = QwenPromptCompiler(host: qwenHost)
        self.repairer = PromptTextRepairer(host: qwenHost)
        self.qwenHost = qwenHost
        self.blockedBy = blockedBy
        self.settingsProvider = settings
        self.rulebookProvider = rulebook
        self.didFinishWork = didFinishWork
        self.didMoveHUD = didMoveHUD
        self.didChangeInsertMode = didChangeInsertMode

        hud.restore(origin: settings().promptHUDPosition)
        hud.onPositionChanged = { [weak self] origin in self?.didMoveHUD(origin) }
        // The mode is read at insert time, not at start, so switching it from the
        // HUD mid-dictation applies to the sentence being spoken.
        hud.insertMode = { [weak self] in
            // The fallback matches `PromptQuickInsertMode`'s own default; one that
            // disagreed would only ever be visible once it was wrong.
            self?.settingsProvider().promptQuickInsertMode ?? .tidiedTranscript
        }
        hud.onInsertModeChanged = { [weak self] mode in self?.didChangeInsertMode(mode) }
        hud.onCancel = { [weak self] in self?.cancel() }

        dictation.onDownloadProgress = { [weak self] fraction in
            guard let self, self.phase == .warming || self.isDownloading else { return }
            // **A finished download is not a finished preparation.** The fraction
            // reaches 1 when the files are on disk; the Core ML load that follows
            // reports no progress at all. `.warming` says "loading" where a frozen
            // 100% says nothing.
            if fraction >= 1 {
                self.set(.warming)
            } else {
                self.set(.downloading(fraction: fraction))
            }
        }
        dictation.onInterim = { [weak self] text in self?.setInterim(text) }
        dictation.onFinalized = { [weak self] text in self?.appendFinalized(text) }
        dictation.onFailure = { [weak self] cause in self?.listeningEnded(by: cause) }
        dictation.onStateChange = { [weak self] state in
            guard let self else { return }
            switch state {
            case .warming: self.set(.warming)
            case .listening:
                // Said as soon as the model is loaded and the stream is open,
                // rather than held until a first result arrives: otherwise a
                // session nobody has spoken into yet is indistinguishable from one
                // still downloading, and resident weights look like a cold start.
                // Nothing is lost by saying it — `NemotronStreamingService` buffers
                // and replays chunks that arrive while the pipeline is still being
                // built, and the built-in recognizer finishes setup inside
                // `prepare`.
                self.set(.listening)
            case .idle: break   // the compile step decides what comes next
            }
        }
    }

    /// Whether a session is genuinely occupying the shared models.
    ///
    /// `.failed` is excluded: it is a short message, not work, and counting it
    /// would disable the Prompt tab and the Summary button for a workload that
    /// never started.
    var isRunning: Bool {
        switch phase {
        case .idle, .failed: return false
        default: return true
        }
    }

    /// Whether the shared model may be resident because of this controller, so its
    /// release still has to be scheduled. Kept until `dismiss()` does that.
    private var owesModelRelease = false

    private var isDownloading: Bool {
        if case .downloading = phase { return true }
        return false
    }

    /// The last un-finalized text once the microphone is closed, in case the drain
    /// never finalizes it.
    private var carriedInterim = ""
    /// The transcript's length at that moment; growth means the drain did.
    private var lengthBeforeDrain = 0

    /// Everything heard so far.
    private var heard: String {
        DictationTranscriptAssembler.assemble(
            transcript: transcript, carriedInterim: carriedInterim,
            drainProducedText: transcript.count > lengthBeforeDrain,
            segmentsCarryOwnSpacing: dictation.segmentsCarryOwnSpacing)
    }

    /// ⌃⌥Space. `DictationPhase.press` decides what it does.
    func toggle() {
        Self.log.info("hotkey toggle: phase=\(String(describing: self.phase), privacy: .public)")
        switch phase.press {
        case .start: start()
        case .finish: finish()
        case .cancel: cancel()
        case .ignore: break
        }
    }

    // MARK: - Lifecycle

    /// ⎋ and the panel's ✕. Nothing is inserted; `DictationPhase.escape` decides
    /// whether the words are kept on the clipboard.
    func cancel() {
        let escape = phase.escape
        switch escape {
        case .ignore: return
        case .closeNote: dismiss(); return
        case .discard, .keepWords: break
        }
        Self.log.info("cancelled at phase=\(String(describing: self.phase), privacy: .public)")
        silenceWatchdog?.cancel()
        let ending = work
        let waits = phase.holdsLanguageModel
        ending?.cancel()
        dictation.stop()
        set(.cancelling)
        work = Task { [weak self] in
            if waits { await ending?.value }
            guard let self else { return }
            if escape == .keepWords, !self.heard.isEmpty {
                self.rescue(self.heard, reason: "已取消 Cancelled")
            } else {
                self.flashFailure("已取消 Cancelled", seconds: 1.2)
            }
        }
    }

    private func start() {
        clearText()
        interimCount = 0
        installCancelKeys()
        // Show the panel BEFORE anything can fail: `flashFailure` only writes into
        // the HUD, so a blocked start would explain itself into a window that had
        // never been ordered in.
        hud.show(near: NSEvent.mouseLocation)
        if let blocker = blockedBy() {
            Self.log.info("start blocked: \(blocker, privacy: .public)")
            flashFailure(blocker)
            return
        }
        // Ask for the permission the result depends on before recording rather
        // than after. Recording starts either way — without it the text lands on
        // the clipboard instead of at the cursor, a degraded result rather than
        // none. `…Once` because the dialog reappears on every call while the
        // process still reads as untrusted.
        Permissions.requestAccessibilityOnce()
        // Claim the phase synchronously: `isRunning` false across the whole
        // `dictation.start` suspension lets a second consumer onto the shared
        // models during exactly the window when this one is loading them.
        set(.warming)
        work = Task { [weak self] in
            guard let self else { return }
            // Fail before asking for speech, not after. The compiler makes the
            // same check, but by then a paragraph has been dictated into a
            // pipeline that could never have produced anything.
            if self.settingsProvider().promptQuickInsertMode.needsLanguageModel,
               !self.qwenHost.isComplete, await !NetworkCheck.isOnline() {
                guard !Task.isCancelled else { return }
                self.flashFailure("模型尚未下載且離線 Model not downloaded, offline")
                return
            }
            do {
                let language = PromptDictation.language(for: self.settingsProvider())
                Self.log.info("session start: language=\(language, privacy: .public)")
                try await self.dictation.start(language: language)
                Self.log.notice("""
                    session listening, ownSpacing=\(self.dictation.segmentsCarryOwnSpacing, privacy: .public)
                    """)
                self.watchForSilentCapture()
                self.preloadModel()
            } catch is CancellationError {
                // Whoever cancelled has already said so on the panel.
                Self.log.info("session start cancelled")
            } catch DictationSession.StartError.microphoneDenied {
                self.flashFailure(
                    "需要麥克風權限 Microphone permission required", seconds: 8, offering: .microphone)
            } catch {
                self.flashFailure(error.localizedDescription, seconds: 4)
            }
        }
    }

    /// Load the language model while the user is still speaking. Not part of `work`,
    /// so finishing or cancelling never waits for it.
    private func preloadModel() {
        guard settingsProvider().promptQuickInsertMode.needsLanguageModel,
              qwenHost.isComplete, !qwenHost.isLoaded else { return }
        owesModelRelease = true
        Task { _ = await prepareModel() }
    }

    /// Say so when a capture that started cleanly is delivering no audio.
    ///
    /// `router.enable(.microphone)` returning without throwing means the tap went
    /// on and the engine started; it does not mean buffers are arriving. Silence
    /// then looks exactly like a wedged hotkey.
    ///
    /// Only ever *adds* a message, and only in the phases where no word has been
    /// recognized: a session producing text is by definition receiving audio, and
    /// a finished one must not have its result replaced by a warning.
    private func watchForSilentCapture() {
        silenceWatchdog?.cancel()
        silenceWatchdog = Task { [weak self] in
            try? await Task.sleep(for: DictationSession.silentStartGrace)
            guard let self, !Task.isCancelled,
                  !self.dictation.isReceivingAudio, self.phase == .listening
            else { return }
            Self.log.notice("no audio after \(DictationSession.silentStartGrace, privacy: .public)")
            self.hud.update(
                phase: self.phase,
                text: "沒有收到麥克風聲音，請檢查輸入裝置 No sound from the microphone. Check the input device.",
                live: ""
            )
        }
    }

    /// Cancelled whenever the session ends, so it cannot fire over a later one.
    private var silenceWatchdog: Task<Void, Never>?

    /// Keep the words heard before the interruption for the next press.
    private func listeningEnded(by cause: DictationSession.Interruption) {
        guard phase == .listening else { return }
        Self.log.error("dictation interrupted: \(cause.message, privacy: .public)")
        carryInterim()
        if heard.isEmpty {
            dictation.stop()
            flashFailure(cause.message)
        } else {
            set(.interrupted)
        }
    }

    private func carryInterim() {
        carriedInterim = interim
        lengthBeforeDrain = transcript.count
        interim = ""
    }

    private func finish() {
        silenceWatchdog?.cancel()
        // In this turn: the recording indicator going out is how the user knows the
        // key registered.
        dictation.closeInput()
        if phase == .listening { carryInterim() }
        set(.finishing)
        work = Task { [weak self] in
            guard let self, await self.dictation.settle(), !Task.isCancelled else { return }
            let spoken = self.heard
            Self.log.info("""
                finish: captured \(spoken.count, privacy: .public) chars, interim=\(self.interimCount, privacy: .public), mode=\(self.settingsProvider().promptQuickInsertMode.rawValue, privacy: .public)
                """)
            guard !spoken.isEmpty else {
                self.flashFailure("沒有聽到內容 Nothing was heard")
                return
            }
            await self.compileAndInsert(spoken)
        }
    }

    /// Repair the dictated transcript.
    ///
    /// One driver shared with the Prompt tab's 整理 button, so a mis-hearing is
    /// fixed once, in one place, with one set of safety checks.
    private func tidy(_ text: String) async -> TranscriptTidier.Report {
        set(.tidying(fraction: 0))
        let report = await tidier.tidy(
            text, origin: .speech, mergesSelfCorrections: true,
            onProgress: { [weak self] fraction in
                guard let self, case .tidying = self.phase else { return }
                self.set(.tidying(fraction: fraction))
            }
        )
        // `notice`, because macOS does not store `info`. Counts only: the log must
        // never hold what was said.
        Self.log.notice("""
            tidy in=\(text.count, privacy: .public) out=\(report.text.count, privacy: .public) \(report.summary, privacy: .public)
            """)
        return report
    }

    /// A one-line note when the repair did not do what the mode promises, or nil.
    ///
    /// A gate that silently rejected everything is indistinguishable from a model
    /// with nothing to fix, so every outcome gets words — including "found nothing
    /// to fix". Shown *after* the insert: the text landing is the important part
    /// and it should not wait on an explanation.
    private func tidyNote(_ report: TranscriptTidier.Report) -> String? {
        if report.modelSilent { return "模型無法使用，已插入原文 Model unavailable — raw text inserted" }
        if report.fallbacks.isEmpty, !report.changedAnything, report.passagesUnchanged > 0 {
            return "整理完成，沒有需要修改的地方 Nothing to fix"
        }
        guard !report.fallbacks.isEmpty else { return nil }
        let reason = PromptComposerViewModel.describe(report.fallbacks[0])
        return report.changedAnything
            ? "只整理了一部分：\(reason.chinese) Partly tidied: \(reason.english)"
            : "已插入原文：\(reason.chinese) Raw text inserted: \(reason.english)"
    }

    private func compileAndInsert(_ spoken: String) async {
        let settings = settingsProvider()
        if settings.promptQuickInsertMode.needsLanguageModel { owesModelRelease = true }
        let text: String
        /// Something to say once the text has landed, or nil.
        var note: String?

        switch settings.promptQuickInsertMode {
        case .rawTranscript:
            // Verbatim, including hesitations: this is the mode that answers "what
            // did the recognizer actually hear?", which is the question asked when
            // Tidied gets a term wrong. The layer that removes an "um" is the same
            // layer that can remove a word the user chose, so nothing runs here.
            text = spoken
        case .tidiedTranscript:
            // The repair pass and nothing else: the sentences the user said,
            // spelled correctly, self-corrections merged, structure preserved.
            //
            // The cleaner still runs: hesitations are acoustic artifacts rather
            // than words, and removing them deterministically before the model
            // sees them is cheaper and safer than asking it to.
            let report = await tidy(cleaner.cleanup(spoken, origin: .speech))
            guard !Task.isCancelled else { return }
            text = report.text
            note = tidyNote(report)
        case .compiledPrompt:
            // Repair before compiling, as the Prompt tab does. Dictation is
            // precisely where mis-heard terms come from, and a mangled identifier
            // survives compilation and lands in the editor looking deliberate.
            let cleaned = await tidy(cleaner.cleanup(spoken, origin: .speech)).text
            guard !Task.isCancelled else { return }
            set(.compiling(tokens: 0))
            let result = await compiler.compile(
                request: cleaned,
                language: settings.promptOutputLanguage,
                rulebook: rulebookProvider(),
                symbolMode: settings.promptSymbolMode,
                onProgress: { [weak self] produced in
                    Task { @MainActor in
                        guard let self, case .compiling = self.phase else { return }
                        self.set(.compiling(tokens: produced))
                    }
                },
                prepareModel: preparingModelOnHUD
            )
            guard !Task.isCancelled else { return }
            // A compile that cannot run is a reason to hand the transcript back,
            // not to lose it.
            if case let .modelUnavailable(reason) = result.outcome {
                rescue(cleaned, reason: reason)
                return
            }
            // `autoFix`, not just `optimize`: the tab applies the mechanical
            // lint fixes during compile, and a prompt inserted at the cursor has
            // even less chance of being reviewed first.
            let optimized = PromptOptimizer.autoFix(
                PromptOptimizer.optimize(
                    result.ir,
                    repoRoot: settings.promptTargetProjectPath,
                    request: cleaned
                )
            ).ir
            let synced = settings.promptTargetProjectPath.map {
                PromptArtifactWriter.allSyncedSymbols(inProjectAt: $0)
            } ?? []
            text = PromptRenderer.render(
                optimized,
                options: PromptRenderOptions(
                    kind: .prompt,
                    language: settings.promptOutputLanguage,
                    symbolMode: settings.promptSymbolMode,
                    rulebook: rulebookProvider(),
                    syncedSymbols: synced,
                    layout: settings.promptLayout,
                    detail: settings.promptDetailLevel
                )
            ).content
        }

        // Empty output from a non-empty dictation is a pipeline failure, not an
        // empty dictation — `finish()` has already returned early when nothing was
        // heard — so the words are handed back rather than dropped.
        guard !text.isEmpty else {
            rescue(spoken, reason: "整理後沒有內容 The pass produced nothing")
            return
        }

        set(.inserting)
        // **Nothing is copied before the insert**, and that ordering is
        // load-bearing: `CursorTextInserter` snapshots the pasteboard on entry to
        // restore it afterwards, so copying first would make that snapshot our own
        // text and keep it on the clipboard after every successful insert.
        Self.log.info("""
            inserting \(text.count, privacy: .public) chars, \
            accessibility=\(Permissions.accessibilityAuthorized, privacy: .public)
            """)
        do {
            try await CursorTextInserter.insert(text)
            // **And onto the clipboard, after the insert.** `insert` restores the
            // user's own clipboard on its way out, so this has to come afterwards
            // to win. Both, deliberately: the cursor is not always where it should
            // have gone, and a transcript cannot be reproduced — it was spoken.
            let copied = Self.copyToPasteboard(text)
            Self.log.notice("insert ok, copied=\(copied, privacy: .public)")
            // Only once the text is in is there room to say the repair was
            // skipped; before it, the note delays what the key was pressed for.
            if let note { flashFailure(note) } else { dismiss() }
        } catch CursorTextInserter.InsertError.notTrusted {
            Self.log.error("insert refused: accessibility not granted")
            // This branch throws before the inserter touches the pasteboard, so
            // the copy has to happen here. **Verified**, because the message below
            // promises it: `setString` can be refused, and saying the words are
            // safe on the clipboard when they are not loses the whole dictation.
            let copied = Self.copyToPasteboard(text)
            flashFailure(
                copied ? "已複製，需輔助使用權限 Copied · needs Accessibility"
                       : "無法複製，需輔助使用權限 Not copied · needs Accessibility",
                seconds: 8, offering: .accessibility)
        } catch {
            // The inserter restores the user's pasteboard on its own error paths
            // before rethrowing, so the transcript is not on it here either.
            let copied = Self.copyToPasteboard(text)
            flashFailure(copied
                ? "已複製到剪貼簿 Copied to clipboard"
                : "插入與複製都失敗 Insert and clipboard both failed")
            Self.log.error("""
                cursor insert failed: \(error.localizedDescription, privacy: .public), \
                copied=\(copied, privacy: .public)
                """)
        }
    }

    /// Hand the words back when the pipeline after recognition cannot deliver
    /// them to the cursor.
    ///
    /// The transcript cannot be re-said, so every failure downstream of it — a
    /// model that will not load, a repair that returns nothing, a render that
    /// produces an empty prompt — gives the words back rather than closing the
    /// panel with nothing anywhere. Verified, and reported honestly either way.
    private func rescue(_ text: String, reason: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { flashFailure(reason); return }
        let copied = Self.copyToPasteboard(trimmed)
        Self.log.notice("""
            rescued \(trimmed.count, privacy: .public) chars to the clipboard: \
            copied=\(copied, privacy: .public), reason=\(reason, privacy: .public)
            """)
        flashFailure(
            copied ? "逐字稿已複製 Copied · \(reason)"
                   : "無法複製 Not copied · \(reason)",
            seconds: 4
        )
    }

    /// Put `text` on the pasteboard and confirm it is there.
    ///
    /// Both halves matter: `setString` reports whether the write was accepted,
    /// reading it back reports whether what came out is what went in. Callers turn
    /// the answer into the difference between "one ⌘V away" and "gone".
    static func copyToPasteboard(_ text: String) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else { return false }
        return pasteboard.string(forType: .string) == text
    }

    /// Cancel everything and release the shared models' claim. Called before a
    /// meeting starts. Text already on its way to the cursor is let through.
    func cancelAndDrain() async {
        // Nobody pressed ⎋ to throw the words away, so they end up on the clipboard.
        if phase == .listening {
            carryInterim()
            if !heard.isEmpty { set(.interrupted) }
        }
        cancel()
        await work?.value
    }

    // MARK: - State plumbing

    /// Everything the recognizer produces passes through here.
    ///
    /// The app writes Traditional Chinese or English and nothing else, but the
    /// mixed-language build (the dictation default) emits Simplified for Mandarin.
    /// Normalizing at the point of entry covers every mode including `Raw`, which
    /// stays verbatim in *words* — this changes how a character is written, never
    /// which word it is.
    private static func normalized(_ text: String) -> String {
        TraditionalChineseGuard.normalizingScript(text)
    }

    /// How many interim revisions arrived this session. Counted rather than
    /// logged per event — they arrive several times a second, and the only
    /// question is whether streaming revision reaches this flow at all.
    private var interimCount = 0

    private func setInterim(_ text: String) {
        interimCount += 1
        interim = Self.normalized(text)
        // The microphone is closed, but the last sentence can still be revised without being finalized.
        if phase == .finishing || phase == .interrupted { carryInterim() }
        hud.update(phase: phase, text: displayText, live: interim)
    }

    private func appendFinalized(_ text: String) {
        interim = ""
        let text = Self.normalized(text)
        Self.log.info("finalized segment: \(text.count, privacy: .public) chars")
        transcript = joined(transcript, text)
        hud.update(phase: phase, text: displayText, live: interim)
    }

    private var displayText: String { interim.isEmpty ? heard : joined(transcript, interim) }

    private func joined(_ left: String, _ right: String) -> String {
        DictationTranscriptAssembler.join(
            left, right, segmentsCarryOwnSpacing: dictation.segmentsCarryOwnSpacing)
    }

    private func set(_ next: DictationPhase, offering pane: PermissionPane? = nil) {
        phase = next
        hud.update(phase: next, text: displayText, live: interim, offering: pane)
    }

    private func dismiss() {
        silenceWatchdog?.cancel()
        noteTimer?.cancel()
        phase = .idle
        if owesModelRelease {
            owesModelRelease = false
            didFinishWork()
        }
        clearText()
        releaseCancelKeys()
        hud.hide()
    }

    private func clearText() {
        transcript = ""
        interim = ""
        carriedInterim = ""
        lengthBeforeDrain = 0
    }

    /// Closes the note on the panel. One handle, so an earlier note cannot close a
    /// later one.
    private var noteTimer: Task<Void, Never>?

    /// Say why it stopped, then close. `pane` puts a button to that permission on
    /// the panel.
    private func flashFailure(
        _ message: String, seconds: Double = 2.5, offering pane: PermissionPane? = nil
    ) {
        set(.failed(message), offering: pane)
        noteTimer?.cancel()
        noteTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled, case .failed = self.phase else { return }
            self.dismiss()
        }
    }

    // MARK: - Escape

    /// The name ⎋ is registered under for the length of a session.
    private static let cancelHotkeyName = "prompt.dictation.cancel"

    /// Claim ⎋ for the length of this session.
    ///
    /// **A Carbon hot key, because it is the only path that needs no permission.**
    /// ⎋ has to work while the user is in *another* application — that is what the
    /// dictation hotkey is for — and an `NSEvent` monitor cannot serve there: a
    /// local one only receives events routed to this app, and the HUD is a
    /// `.nonactivatingPanel` that never takes focus. `RegisterEventHotKey` is
    /// dispatched by the window server, so it is indifferent to which application
    /// is in front and to which display anything is on. It is how ⌃⌥Space works.
    ///
    /// The cost is that ⎋ does not reach the frontmost application while the panel
    /// is up; pressing it ends the session and gives the key back through
    /// `releaseCancelKeys`. The panel's ✕ covers the case where the registration
    /// is refused because another process already owns the key.
    private func installCancelKeys() {
        GlobalHotKeyCenter.shared.register(
            Self.cancelHotkeyName, keyCode: kVK_Escape, modifiers: 0
        ) { [weak self] in
            Task { @MainActor in self?.cancel() }
        }
    }

    /// Give ⎋ back to the system. Reached from `dismiss()`, which every ending
    /// runs through.
    private func releaseCancelKeys() {
        GlobalHotKeyCenter.shared.unregister(Self.cancelHotkeyName)
    }

}
