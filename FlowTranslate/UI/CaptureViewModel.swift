import Foundation
import Combine
import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers
import OSLog
import FlowTranslateCore

struct CaptionLine: Identifiable, Equatable {
    let id: UUID
    var english: String
    var chinese: String?
    /// Which audio source produced this line (drives the leading source-colour dot).
    var source: AudioSourceType = .system
    /// Wall-clock time the line was finalized (shown as a transcript timestamp).
    var timestamp: Date = Date()
    /// Diarized speaker label ("Speaker 1"…), when speaker diarization is on.
    var speakerLabel: String?
}

/// Wires audio capture → Nemotron ASR → translation → bilingual captions /
/// transcript / summary (P1–P4 integration).
@MainActor
final class CaptureViewModel: ObservableObject {
    static let log = Logger(subsystem: "dev.flowtranslate.app", category: "model")

    // Audio sources: whether each device is open. What the user picked is in `settings`.
    @Published private(set) var micEnabled = false { didSet { syncOverlayState() } }
    @Published private(set) var systemEnabled = false { didSet { syncOverlayState() } }
    /// Input levels, in their own observable object.
    ///
    /// Separate because they update at 12 Hz **per source**: on the view model
    /// they invalidate every observing view ~24 times a second while a meeting
    /// runs, including the whole Settings window — one block of which renders the
    /// 52-rule markdown to show a token count.
    ///
    /// Only the two meters observe this, so a level change now repaints two small
    /// views and nothing else.
    let levels = LevelMeters()

    // Recognition / captions
    @Published var asrState: ASRState = .idle {
        didSet { syncOverlayState() }
    }
    /// True from pressing Stop until the last sentence is stored.
    @Published private(set) var isStopping = false
    /// Stop came before the speech model was ready: it waits, then transcribes what was said.
    @Published private(set) var isCatchingUp = false
    @Published var interimText = ""
    @Published var interimChinese = ""
    @Published var lines: [CaptionLine] = []
    /// Lives here, not in the view, because it decides which old lines may go.
    @Published private(set) var follow = TranscriptFollow()
    /// Clearing `statusAction` here rather than at every write site: this is set
    /// from dozens of places and only two of them offer a button, so a stale
    /// "開啟設定" would otherwise outlive the message that justified it and sit
    /// beside something unrelated.
    @Published var statusMessage: StatusLine = "待命 Idle" {
        didSet { statusAction = nil }
    }
    /// A privacy pane offered alongside `statusMessage`, or nil. Set *after* the
    /// message it belongs to.
    @Published var statusAction: PermissionPane?

    // Meeting / summary / overlay
    /// Single source of truth for overlay visibility. Both the UI switch and the
    /// ⌃⌥C hotkey set this; `didSet` shows/hides the (single, reused) panel — so the
    /// switch and hotkey can never desync or stack two overlays.
    @Published var overlayOn = false {
        didSet {
            guard oldValue != overlayOn else { return }
            if overlayOn { overlay.show() } else { overlay.hide() }
        }
    }
    @Published var summaryText = ""
    @Published var isSummarizing = false

    /// Human-readable second-caption status (language pair + translation method).
    @Published var translationStatus: StatusLine = ""

    /// Model download/prefetch status (e.g. the Qwen model fetched at Start).
    @Published var modelStatus: StatusLine = ""
    /// Identifies the most recent auto-clearing message, so a later one can't be
    /// wiped by an older one's timer.
    private var modelStatusFlash = UUID()

    /// Show a status line that clears itself. A one-off success ("ready",
    /// "downloaded") that never clears sits in the footer for the rest of the
    /// meeting pretending to be current state. Problems still use `modelStatus`
    /// directly and stay put until something replaces them.
    private func flashModelStatus(_ line: StatusLine, seconds: Double = 4) {
        modelStatus = line
        let token = UUID()
        modelStatusFlash = token
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, self.modelStatusFlash == token, self.modelStatus == line else { return }
            self.modelStatus = ""
        }
    }

    /// True when a required model is missing at launch — the UI shows a one-time
    /// download prompt so the first meeting isn't blocked by a surprise download.
    @Published var showModelDownloadPrompt = false
    /// True while the launch-time bulk download runs.
    @Published var isDownloadingModels = false

    enum TranslationMethod { case none, apple, mlx }
    private var translationMethod: TranslationMethod = .apple
    /// Single shared Qwen model, reused by live translation and the post-meeting
    /// summary — loaded into memory at most once.
    private let qwenHost = QwenModelHost()

    /// Everything that currently owns the shared ASR service or the Qwen host,
    /// other than the prompt features themselves.
    ///
    /// `asrState != .idle` alone is **not** enough. `generateSummary()` runs at
    /// `.idle` and calls `releaseQwen()` → `unload()` → `MLXMemory.reclaim()`;
    /// a prompt compile generating at that moment is exactly the
    /// `GPU.clearCache()`-mid-generation crash the rest of this file is written
    /// to avoid. `downloadAllModels()` also runs at `.idle` and drives the same
    /// `MLXModelDownloader` a compile would.
    private var isSharedModelBusy: Bool {
        isClosingResources || asrState != .idle || isSummarizing || isDownloadingModels
    }

    /// The three prompt workloads that contend for the shared model.
    enum PromptWorkload { case composer, hotkey, eval }

    /// Names what is holding the shared models, or nil when nothing is.
    ///
    /// A bare "models are busy" reads as a stuck UI: the one thing the user needs
    /// in order to unblock themselves is *which* work to stop, and that is
    /// exactly what the message left out.
    private func sharedModelBlocker(excluding consumer: PromptWorkload) -> String? {
        if isClosingResources { return "正在釋放模型 Closing" }
        if isResettingPermissions { return "重設權限中 Resetting permissions" }
        if asrState != .idle { return "會議進行中 Meeting in progress" }
        if isSummarizing { return "產生摘要中 Generating summary" }
        if isDownloadingModels { return "下載模型中 Downloading models" }
        if consumer != .composer, isComposerLoaded, composer.isBusy {
            return "Prompt 分頁工作中 Prompt tab is working"
        }
        if consumer != .hotkey, isQuickDictationLoaded, quickDictation.isRunning {
            return "快捷鍵口述中 Hotkey dictation running"
        }
        if consumer != .eval, isPromptEvalLoaded, promptEval.isRunning {
            return "評測進行中 Eval running"
        }
        return nil
    }

    /// Whether the composer has been built yet, so settings changes can reach it
    /// without being the thing that creates it.
    private var isComposerLoaded = false
    /// The settings as they were at the last `applySettings`, so the composer can
    /// tell what actually changed.
    private var previousSettings = CaptionSettings()

    /// The three prompt workloads are separate `ObservableObject`s, and the busy
    /// banner is derived from all three at once: the Prompt tab is blocked while
    /// the hotkey or the eval runs, and vice versa. A view observing one of them
    /// is not redrawn when another changes, so each child's *phase* (not its text,
    /// which changes per keystroke) is re-emitted through this object.
    private var workloadObservers: [AnyCancellable] = []

    /// Delivery is deferred by one hop because a child's `objectWillChange` can
    /// fire while SwiftUI is evaluating a body, and sending ours synchronously
    /// from there is the "Publishing changes from within view updates" trap.
    private func republishPhase<P: Publisher>(_ publisher: P) where P.Failure == Never {
        publisher
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &workloadObservers)
    }

    /// The Prompt tab's view model. Shares this object's ASR service and Qwen host,
    /// so no model is in memory twice. `lazy` because it captures `self`.
    lazy var composer: PromptComposerViewModel = {
        isComposerLoaded = true
        return makeComposer()
    }()

    private func makeComposer() -> PromptComposerViewModel {
        let composer = PromptComposerViewModel(
            asr: asr,
            router: router,
            qwenHost: qwenHost,
            settings: { [weak self] in self?.settings ?? CaptionSettings() },
            // Also blocked by the hotkey flow: both borrow `asr.onEvent` and open
            // a `MicCapture`, so running them together corrupts the handler chain.
            blockedBy: { [weak self] in
                guard let self else { return "已結束 Cancelled" }
                return self.sharedModelBlocker(excluding: .composer)
            },
            didFinishWork: { [weak self] in self?.schedulePromptModelRelease() },
            // Not `self?.method() ?? default`, which collapses BOTH optionals: the
            // method returns nil for success.
            prepareModel: { [weak self] in
                guard let self else { return "已結束 Cancelled" }
                return await self.ensureQwenReadyForPrompt()
            }
        )
        republishPhase(composer.$phase)
        return composer
    }

    /// The ⌃⌥Space flow. Kept separate from `composer` so a hotkey dictation
    /// never overwrites a draft the user has open in the Prompt tab.
    lazy var quickDictation: QuickDictationController = {
        isQuickDictationLoaded = true
        let controller = makeQuickDictation()
        republishPhase(controller.$phase)
        return controller
    }()

    /// Whether `quickDictation` has ever been built, so a check that only needs
    /// to know "is one running" does not construct one to find out — the same
    /// guard `isComposerLoaded` provides. Reading the lazy value opens a
    /// `MicCapture` for a user who may never press the key.
    private var isQuickDictationLoaded = false

    private func makeQuickDictation() -> QuickDictationController { QuickDictationController(
        asr: asr,
        router: router,
        qwenHost: qwenHost,
        blockedBy: { [weak self] in
            guard let self else { return "已結束 Cancelled" }
            return self.sharedModelBlocker(excluding: .hotkey)
        },
        settings: { [weak self] in self?.settings ?? CaptionSettings() },
        rulebook: { [weak self] in self?.activePromptRulebook ?? PromptStdlib.all },
        didFinishWork: { [weak self] in
            self?.schedulePromptModelRelease()
            self?.prepareForCaptions(refresh: true)
        },
        didMoveHUD: { [weak self] origin in self?.settings.promptHUDPosition = origin },
        didChangeInsertMode: { [weak self] mode in self?.settings.promptQuickInsertMode = mode },
        prepareModel: { [weak self] in
            guard let self else { return "已結束 Cancelled" }
            return await self.ensureQwenReadyForPrompt()
        },
        modelDownload: { [weak self] in self?.qwenDownloadPct.map { Double($0) / 100 } }
    ) }

    /// Grades the prompt pipeline against the real model. Shares the same host,
    /// and is mutually exclusive with everything else that uses it.
    lazy var promptEval: PromptEvalRunner = {
        isPromptEvalLoaded = true
        let runner = makePromptEval()
        republishPhase(runner.$progress)
        return runner
    }()

    /// Whether `promptEval` has ever been built.
    private var isPromptEvalLoaded = false

    /// Ask each prompt workload whether it is busy **without building it**.
    ///
    /// Every one of these objects is expensive to exist: a
    /// `PromptComposerViewModel` is a `DictationSession` plus a 52-rule
    /// `RulebookStore.load()` decode, and a `QuickDictationController` adds a
    /// second session and an `NSPanel`. They are `lazy` for that reason, so a user
    /// who never opens the Prompt tab must not pay for them — one accessor, so a
    /// future check cannot forget the guard.
    private var busyPromptWorkloads: Bool {
        (isComposerLoaded && composer.isBusy)
            || (isQuickDictationLoaded && quickDictation.isRunning)
            || (isPromptEvalLoaded && promptEval.isRunning)
    }

    /// The rulebook that will actually be installed, read without building the
    /// composer to get it.
    ///
    /// The user's edited book, never `PromptStdlib.all`, so Settings, the Prompt
    /// page and the file on disk cannot give three answers for one file. Filtered
    /// by the enabled categories: a category that is off does not exist for this
    /// project. Falls back to the store rather than the composer — the hotkey, the
    /// eval and Settings all need this, and none is a reason to build one.
    var activePromptRulebook: PromptRulebook {
        activePromptRulebookIgnoringCategories.filtered(to: settings.promptRuleCategories)
    }

    /// The same book with every category still in it — what the category picker
    /// needs in order to say how many rules each row would add.
    var activePromptRulebookIgnoringCategories: PromptRulebook {
        isComposerLoaded ? composer.rulebook : RulebookStore.load()
    }

    /// Back to the bundled rules. The composer holds its own copy, and would save
    /// it over the reset at the next edit.
    func resetRulebook() {
        RulebookStore.reset()
        if isComposerLoaded { composer.rulebook = PromptStdlib.all }
    }

    /// Cancel and await whatever prompt work exists. Never builds one to cancel
    /// it: an object that does not exist has nothing on the GPU.
    private func drainPromptWorkloads() async {
        if isComposerLoaded { await composer.cancelAndDrain() }
        if isQuickDictationLoaded { await quickDictation.cancelAndDrain() }
        if isPromptEvalLoaded { await promptEval.cancelAndDrain() }
    }

    private func makePromptEval() -> PromptEvalRunner { PromptEvalRunner(
        qwenHost: qwenHost,
        blockedBy: { [weak self] in
            guard let self else { return "已結束 Cancelled" }
            return self.sharedModelBlocker(excluding: .eval)
        },
        settings: { [weak self] in self?.settings ?? CaptionSettings() },
        rulebook: { [weak self] in self?.activePromptRulebook ?? PromptStdlib.all },
        didFinishWork: { [weak self] in self?.schedulePromptModelRelease() },
        prepareModel: { [weak self] in
            guard let self else { return "已結束 Cancelled" }
            return await self.ensureQwenReadyForPrompt()
        }
    ) }

    /// Debounced release of the shared Qwen model after prompt work goes idle.
    private var promptIdleReleaseTask: Task<Void, Never>?

    private lazy var mlxTranslator = MLXTranslator(host: qwenHost)
    /// Rolling bilingual context (source→translation pairs) for the on-device Qwen
    /// translator so the second caption stays coherent across lines (pronouns,
    /// recurring terms translated the same way). Reset at the start of each
    /// session and when the language pair changes. The last waiting sentence still
    /// needs the two before it, after the one running and a full queue.
    private lazy var mlxContext = BilingualContextBuffer(capacity: mlxQueueLimit + 3)

    // In-flight on-device (Qwen/MLX) translations, keyed by sentence id. Tracked so
    // `endMeeting()` can wait for any running GPU generation to finish BEFORE the
    // shared Qwen model is unloaded — otherwise `MLXMemory.reclaim()` would call
    // `GPU.clearCache()` mid-generation (a documented crash hazard). `accepting-
    // Translations` gates new ones so none can start once the meeting is stopping.
    private var inflightTranslations: [UUID: Task<Void, Never>] = [:]
    /// Finished sentences whose final Apple translation has not arrived yet.
    private var awaitingApple: [UUID: AppleRequest] = [:]
    private struct AppleRequest {
        let asked = ContinuousClock.now
        /// The live translation holds words that went to the next sentence.
        let liveIsTooLong: Bool
        var draftIsShown = false
    }
    private var acceptingTranslations = true

    // Bounded Qwen translation queue: the model generates ONE sentence at a time,
    // so during fast speech sentences would otherwise pile up and the second
    // caption would drift ever further behind the audio. At most one sentence runs
    // on the GPU and up to `mlxQueueLimit` wait; beyond that the OLDEST waiting
    // sentence is dropped (its line simply keeps the source text — that caption
    // has usually scrolled away anyway). Freshness beats completeness here.
    private struct PendingMLXSentence { let id: UUID; let text: String }
    private var mlxQueue: [PendingMLXSentence] = []
    private var mlxRunning = false
    private let mlxQueueLimit = 8

    // Transcript correction (accurate track). Deliberately a SEPARATE, lower
    // priority queue from translation: a correction is never on screen, so it
    // must never make a viewer wait for a subtitle. It only runs while the
    // translation queue is idle, and its own backlog is bounded the same way —
    // beyond `correctionQueueLimit` the oldest waiting sentence is dropped and
    // keeps its raw ASR text.
    private struct PendingCorrection { let id: UUID; let text: String }
    private lazy var corrector = QwenCorrector(host: qwenHost)
    private var correctionQueue: [PendingCorrection] = []
    private var correctionRunning = false
    private var inflightCorrection: Task<Void, Never>?
    private var acceptingCorrections = false
    private let correctionQueueLimit = 12

    // Echo suppression: when system audio is playing through speakers, the mic
    // mostly hears that same audio → skip mic input to avoid garbled double
    // captions. (Accessed from the audio threads, so lock-protected — including
    // `systemSourceOn`, which the UI thread toggles.)
    private let echoLock = NSLock()
    private var lastSystemVoiceAt = Date.distantPast
    private var systemSourceOn = false
    private var micSuppressionEnabled = false

    // Level-meter throttle: post to the MainActor at most ~12 Hz per source
    // instead of once per audio chunk (dozens/sec × 2 sources of UI churn).
    private let levelLock = NSLock()
    private var lastLevelPost: [AudioSourceType: Date] = [:]

    // Serializes translation-backend resolution (avoids overlapping availability
    // checks when settings change rapidly).
    private var availabilityTask: Task<Void, Never>?
    // Lazy Qwen memory-load: started by the first sentence that needs the model
    // (during a meeting), never at app launch. Shared so concurrent sentences
    // load it once. The files are pre-downloaded to disk at meeting Start.
    private var qwenLoadTask: Task<Void, Never>?
    // Consecutive Qwen memory-load failures. The task handle is cleared after one,
    // so the NEXT sentence retries, up to `qwenLoadFailureLimit` attempts before
    // translation is disabled.
    private var qwenLoadFailures = 0
    private let qwenLoadFailureLimit = 2
    // Background download-to-disk of the Qwen model, kicked off at meeting Start
    // (like the ASR model) so there's no surprise download mid-meeting.
    private var qwenPrefetchTask: Task<Void, Never>?

    // Download percentages surfaced during the Start sequence, composed into ONE
    // status line ("準備模型：ASR 42% · Qwen 背景下載 12%") instead of two
    // independently animating footer rows.
    private var asrDownloadPct: Int?
    private var qwenDownloadPct: Int?

    /// Release the shared Qwen model from **memory**. Safe from any call site.
    ///
    /// Two things must hold before the model can go:
    ///
    /// 1. **Nothing may still be generating.** `unload()` → `MLXMemory.reclaim()`
    ///    → `GPU.clearCache()` during a live generation is a documented crash.
    /// 2. **No other consumer may still need it.** Transcript correction shares
    ///    the same host, so the model stays resident while correction is live —
    ///    including mid-generation after the setting has just been switched off,
    ///    which a setting-only check would miss.
    ///
    /// The disk prefetch is deliberately left running: the summary needs those
    /// files even after translation switches to Apple or the meeting ends.
    private func releaseQwen(summaryFinished: Bool = false) async {
        guard !isSummarizing || summaryFinished else { return }
        mlxQueue.removeAll()
        // Only a consumer that will still be GIVEN work keeps the model. A
        // generation merely running right now must not block the release —
        // draining it is what the calls below are for — or 2.3 GB stays resident
        // forever whenever a meeting ends mid-repair.
        guard !(settings.transcriptCorrectionEnabled && acceptingCorrections) else { return }
        // The prompt features hold this same host, and unloading under a live
        // compile is the `GPU.clearCache` hazard above.
        let loading = qwenLoadTask
        loading?.cancel()
        await drainPromptWorkloads()
        await drainInflightTranslations()
        await drainCorrections()
        await loading?.value
        qwenHost.unload()         // frees the container + returns the MLX cache to the OS
    }

    /// Translation needs no Qwen any more. A release ends every dictation and compile, and
    /// changing a caption setting is no reason to throw spoken words away.
    private func releaseQwenAfterTranslation() async {
        if busyPromptWorkloads { schedulePromptModelRelease() } else { await releaseQwen() }
    }

    /// Free the shared Qwen model once the prompt features have been idle for a
    /// while.
    ///
    /// Without this, a user who only ever uses the Prompt tab loads ~2.3 GB on
    /// their first compile and it stays resident until the app quits. Debounced
    /// rather than immediate because compiling twice in a row is the normal case, and
    /// reloading between them would cost more than it saves.
    func schedulePromptModelRelease() {
        promptIdleReleaseTask?.cancel()
        promptIdleReleaseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(90))
            guard !Task.isCancelled, let self else { return }
            // A meeting that does not translate with Qwen has no use for it either.
            guard self.asrState == .idle || self.translationMethod != .mlx,
                  !self.isSummarizing, !self.isDownloadingModels, !self.busyPromptWorkloads
            else {
                self.schedulePromptModelRelease()
                return
            }
            await self.releaseQwen()
            if self.asrState == .idle { self.modelStatus = "" }
        }
    }

    /// Cancel and await every in-flight on-device translation so no GPU generation
    /// is still running when the Qwen model is unloaded and its MLX cache cleared.
    private func drainInflightTranslations() async {
        mlxQueue.removeAll()
        let tasks = Array(inflightTranslations.values)
        inflightTranslations.removeAll()
        for t in tasks { t.cancel() }
        for t in tasks { await t.value }
    }

    /// What the prompt features can say about the shared model right now.
    ///
    /// Two stages, and they are not the same wait: entering the tab downloads
    /// ~2.3 GB to disk, and the first compile loads it into memory. Compiling
    /// without either is possible — the compile does both — but it turns a
    /// button press into a multi-minute silence, which is why the state is
    /// surfaced rather than hidden inside the first compile.
    enum PromptModelState: Equatable {
        case downloading(Double?)
        case onDisk
        case loaded
        case unavailable(String)
    }

    var promptModelState: PromptModelState {
        if qwenHost.isLoaded { return .loaded }
        if qwenPrefetchTask != nil || qwenDownloadPct != nil {
            return .downloading(qwenDownloadPct.map { Double($0) / 100 })
        }
        if !qwenHost.isComplete { return .unavailable("模型尚未下載 Model not downloaded") }
        return .onDisk
    }

    /// The `"<engine>|<language>|<tier>"` the dictation variant was last prepared
    /// for. Keyed, not latched: the variant is derived from settings the user can
    /// edit between visits to the Prompt tab, so a "done once per launch" flag
    /// leaves the new variant unfetched.
    private var prewarmedDictationKey: String?

    /// Prepare the selected dictation variant while idle. Same-variant weights
    /// are reused; changing language/tier replaces them. The service rejects a
    /// late prewarm result if a newer preparation or stream has begun.
    private func prewarmDictationASR() {
        guard !isDownloadingModels, asrState == .idle else { return }
        // **Whichever engine is selected.** The built-in recognizer's assets are
        // the system's, but the system fetches them on first use — and first use
        // is the user waiting.
        let engine = DictationEngineFactory.resolved(settings)
        let language = PromptDictation.language(for: settings, engine: engine)
        // Merely visiting Prompt must not displace the selected caption preload.
        if engine == .nemotron, asr.isWarm || captionPrewarmInProgress { return }
        let key = "\(engine.rawValue)|\(language)|\(PromptDictation.tier)"
        guard key != prewarmedDictationKey else { return }
        prewarmedDictationKey = key
        Task { [weak self] in
            guard let self else { return }
            switch engine {
            case .nemotron:
                // Fetches the variant *and* loads the weights, which then stay
                // resident between dictations, so this is paid once per tab visit
                // rather than once per sentence.
                await self.asr.prewarmVariant(language: language, tier: PromptDictation.tier)
            case .appleSpeech:
                if #available(macOS 26.0, *) {
                    await AppleDictationEngine.prewarm(language: language)
                }
            }
        }
    }

    func prepareForPromptWork() {
        guard !AppEnvironment.isUIFixture else { return }
        guard !isSharedModelBusy else { return }
        prewarmDictationASR()
        // Restarted, not stopped: opening the tab is no promise to use the model.
        if qwenHost.isLoaded { schedulePromptModelRelease() }
        prefetchQwen()
    }

    private func prefetchQwen() {
        guard !qwenHost.isComplete, qwenPrefetchTask == nil else { return }
        qwenPrefetchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Clear the handle when done so a later Start can resume an incomplete
            // download (the downloader skips files already fetched at full size).
            defer { self.qwenPrefetchTask = nil }
            do {
                try await self.qwenHost.prefetch { p in
                    Task { @MainActor in
                        self.qwenDownloadPct = Int(p * 100)
                        if self.asrState == .loading {
                            // During Start, fold into the single composed line.
                            self.composeLoadingStatus()
                        } else {
                            self.modelStatus = "下載 Qwen 模型 Downloading the Qwen model… \(Int(p * 100))%"
                        }
                    }
                }
                self.qwenDownloadPct = nil
                self.flashModelStatus("Qwen 模型已下載 Qwen model downloaded")
            } catch {
                Self.log.error("Qwen prefetch failed: \(String(reflecting: error), privacy: .public)")
                self.qwenDownloadPct = nil
                self.modelStatus = .problem("Qwen 模型下載失敗 Qwen download failed: \(Self.humanizeError(error))")
            }
        }
    }

    /// How a shared-Qwen memory load is progressing. Translation and transcript
    /// correction both wait on the same load but describe it differently (and in
    /// different status lines), so each maps these phases to its own wording.
    enum QwenLoadPhase { case loading(Double?), ready, failedRetryable, failedFinal }

    /// Load the Qwen model into memory on demand (guarded so it loads exactly
    /// once), reporting progress through `report`. Files are normally already on
    /// disk (fetched at Start), so this is just a memory load. Returns whether the
    /// model is ready.
    ///
    /// Every consumer — live translation and the transcript corrector — comes
    /// through here, so the ~2.3 GB model is loaded once regardless of which one
    /// needs it first.
    ///
    /// A failed load clears the task handle so the NEXT sentence retries, because
    /// momentary memory pressure must not end translation for the whole meeting. After `qwenLoadFailureLimit`
    /// consecutive failures the feature stays off with a persistent status.
    private func ensureQwenReady(
        report: @escaping @MainActor (QwenLoadPhase) -> Void
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        if qwenHost.isLoaded { return true }
        guard qwenLoadFailures < qwenLoadFailureLimit else { return false }
        if qwenLoadTask == nil {
            qwenLoadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                report(.loading(nil))
                // Wait for the at-Start disk prefetch (if any) so we don't download twice.
                do {
                    if let prefetch = self.qwenPrefetchTask {
                        _ = await CancellableTaskWait.wait(for: prefetch)
                    }
                    try Task.checkCancellation()
                    try await self.qwenHost.ensureLoaded { p in
                        Task { @MainActor in
                            self.qwenDownloadPct = p < 1 ? Int(p * 100) : nil
                            report(.loading(p))
                        }
                    }
                    self.qwenLoadFailures = 0
                    // Clear on success too. A finished task left in the handle
                    // makes the next caller `await` something already done and
                    // then read `isLoaded` — which is false if anything unloaded
                    // the model in between, so the load is never re-attempted.
                    self.qwenLoadTask = nil
                    report(.ready)
                } catch is CancellationError {
                    self.qwenDownloadPct = nil
                    self.qwenLoadTask = nil
                } catch {
                    Self.log.error("Qwen load failed: \(String(reflecting: error), privacy: .public)")
                    self.qwenDownloadPct = nil
                    self.qwenLoadFailures += 1
                    // Clear the handle so the next sentence can retry the load.
                    self.qwenLoadTask = nil
                    report(self.qwenLoadFailures >= self.qwenLoadFailureLimit
                           ? .failedFinal : .failedRetryable)
                }
            }
        }
        if let loading = qwenLoadTask {
            _ = await CancellableTaskWait.wait(for: loading)
        }
        return !Task.isCancelled && qwenHost.isLoaded
    }

    /// Await the shared model for a live translation, narrating on `translationStatus`.
    private func ensureQwenReadyForTranslation(srcName: String, tgtName: String) async -> Bool {
        await ensureQwenReady { [weak self] phase in
            guard let self else { return }
            let pair = "翻譯 Translation: \(srcName) → \(tgtName)"
            switch phase {
            case .loading(nil):        self.translationStatus = "\(pair) · 載入 Qwen 模型 Loading Qwen…"
            case .loading(let p?):     self.translationStatus = "\(pair) · 載入 Qwen 模型 Loading Qwen… \(Int(p * 100))%"
            case .ready:               self.translationStatus = "\(pair) · Qwen（說完一句後 after each sentence）"
            case .failedRetryable:
                self.translationStatus = .problem("Qwen 載入失敗，下一句再試 Qwen did not load, trying again with the next sentence")
            case .failedFinal:
                self.translationStatus = .problem("Qwen 無法載入，本場沒有翻譯，原文字幕照常 Qwen cannot load: no translation in this meeting, captions go on")
            }
        }
    }

    /// Whether the shared model is resident **right now**. Never blocks: if it
    /// isn't, the load is kicked off in the background and this sentence is
    /// skipped. See the call site for why correction must not await the load.
    private func qwenReadyForCorrection() -> Bool {
        if qwenHost.isLoaded { return true }
        guard qwenLoadFailures < qwenLoadFailureLimit, qwenLoadTask == nil else { return false }
        Task { @MainActor [weak self] in
            guard let self, self.acceptingCorrections, !self.isClosingResources else { return }
            _ = await self.ensureQwenReadyForCorrection()
        }
        return false
    }

    /// Load the shared model for a prompt compile, narrating on `modelStatus`.
    ///
    /// Returns `nil` on success, or a message to show when the model cannot be
    /// had. Routed through `ensureQwenReady` like every other consumer, so the
    /// prompt features inherit the consecutive-failure budget, the single shared
    /// load task, and the wait on the at-Start prefetch.
    func ensureQwenReadyForPrompt() async -> String? {
        // A user-initiated compile is a retry request. The budget only exists to stop
        // a broken install being retried on every caption of a meeting.
        if !qwenHost.isLoaded, qwenLoadFailures >= qwenLoadFailureLimit {
            qwenLoadFailures = 0
        }
        var failure: String?
        let ready = await ensureQwenReady { [weak self] phase in
            guard let self else { return }
            switch phase {
            case .loading(nil):    self.modelStatus = "載入 Qwen 模型 Loading Qwen…"
            case .loading(let p?): self.modelStatus = "載入 Qwen 模型 Loading Qwen… \(Int(p * 100))%"
            case .ready:           self.flashModelStatus("Qwen 模型已就緒 Qwen is ready")
            case .failedRetryable:
                failure = "模型載入失敗，可再試一次 Model load failed, try again"
                self.modelStatus = .problem("Qwen 載入失敗，可再試一次 Qwen did not load, try again")
            case .failedFinal:
                failure = "模型連續載入失敗 Model load failed repeatedly"
                self.modelStatus = .problem("Qwen 連續載入失敗，請檢查網路與磁碟空間 Qwen keeps failing to load. Check the network and disk space.")
            }
        }
        if ready { return nil }
        // A budget already spent reports no phase at all, so give the caller a
        // reason rather than a silent nil-success.
        return failure ?? "模型無法載入 Model unavailable"
    }

    /// Await the shared model for transcript correction. Reported on `modelStatus`,
    /// not `translationStatus`: correction can be on while Apple handles
    /// translation, and a translation-flavoured message would be a lie there.
    private func ensureQwenReadyForCorrection() async -> Bool {
        await ensureQwenReady { [weak self] phase in
            guard let self else { return }
            switch phase {
            case .loading(nil):        self.modelStatus = "AI 校正 AI correction: 載入模型 Loading…"
            case .loading(let p?):     self.modelStatus = "AI 校正 AI correction: 載入模型 Loading… \(Int(p * 100))%"
            case .ready:               self.flashModelStatus("AI 校正已就緒 AI correction is ready")
            case .failedRetryable:
                self.modelStatus = .problem("AI 校正載入失敗，下一句再試 AI correction did not load, trying again with the next sentence")
            case .failedFinal:
                self.modelStatus = .problem("AI 校正無法載入，本場逐字稿保留原文 AI correction cannot load, so this transcript stays as recognized")
            }
        }
    }

    // User settings (persisted). Applied to the live pipeline on change.
    @Published var settings: CaptionSettings = SettingsStore.load() {
        didSet { applySettings() }
    }

    enum ASRState: Equatable {
        case idle, loading, warming, listening

        /// Map to the overlay's status so the idle pill reflects reality instead of
        /// always claiming "Listening".
        var overlayListenState: OverlayListenState {
            switch self {
            case .idle:      return .idle
            case .loading:   return .loading
            case .warming:   return .warming
            case .listening: return .listening
            }
        }

        /// Whether a meeting is in progress (audio is being captured/buffered).
        /// `.warming` counts: the model is still loading into memory but incoming
        /// audio is already buffered and replayed, so events must be accepted.
        var isMeetingActive: Bool { self == .listening || self == .warming }
    }

    // Dependencies
    private let router = AudioRouter()
    private let asr = NemotronStreamingService()
    let translation = TranslationService()
    let overlay = OverlayController()
    private let store: TranscriptStoring
    private let cleaner = BasicTextCleaner()
    // MLX Qwen3-4B summarizer (on-demand), with the pure-Swift extractive
    // summarizer as an offline / failure fallback.
    private lazy var mlxSummarizer = MLXMeetingSummarizer(host: qwenHost)
    private let fallbackSummarizer = ExtractiveSummarizer()
    private var segmentIndex = 0
    private var lastSummaryEN: Summary?
    private var lastSummaryZH: Summary?
    // Live (interim) translation: translate the in-progress sentence on a
    // throttle so the second caption updates in real time, not only on finalize.
    private var currentInterimId: UUID?
    /// What the newest live translation was made from.
    private var sentInterimText = ""
    private var pendingInterimText: String?
    private var lastInterimTranslateAt: Date = .distantPast
    private var interimThrottleTask: Task<Void, Never>?
    private var interimInFlight = false
    private let interimTranslateInterval: TimeInterval = 0.2
    /// The sentence shown live, or nil between sentences.
    private var liveSentence: UUID?
    /// Audio source of the current interim line (drives the overlay source dot).
    private var currentInterimSource: AudioSourceType = .system
    /// Read-only accessor for the UI (updates alongside the published `interimText`).
    var currentInterimSourceForUI: AudioSourceType { currentInterimSource }

    // Per-source interim state: both pipelines produce partials, but only ONE
    // owns the display (arbiter with hysteresis) — two sources overwriting a
    // single interim line was a major caption-flicker source in meetings.
    private var openSentences: [AudioSourceType: (id: UUID, text: String)] = [:]
    private var interimArbiter = InterimSourceArbiter()
    /// What the first source said while the second was still opening.
    private var earlyEvents: [TranscriptEvent] = []
    /// Decides what of each live translation is worth showing.
    private var interimZhStable = PrefixStableText()

    /// Turns the diarizer's `Speaker 1` into `Claude Mango`.
    ///
    /// Lives here, at the point where labels are *consumed*, rather than inside
    /// either source pipeline. Mic and system audio keep separate speaker
    /// databases on purpose — the same voice on both would otherwise merge — so
    /// each pipeline numbers its speakers from 1 independently, and only this
    /// object sees both. Naming per pipeline would hand two different people the
    /// same name. The key carries the source for exactly that reason.
    private var speakerNamer = SpeakerNamer()

    /// The named form of a raw diarizer label, or nil when there is none.
    private func speakerName(for rawLabel: String?, source: AudioSourceType) -> SpeakerName? {
        guard let rawLabel, !rawLabel.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return speakerNamer.name(for: "\(source.rawValue)#\(rawLabel)")
    }

    init() {
        // Bound the MLX Metal cache up front so freed Qwen weights / KV caches are
        // returned to the OS instead of lingering (the main memory-bloat fix).
        if !AppEnvironment.isUIFixture { MLXMemory.configureAtLaunch() }

        // Persist the transcript to Application Support so an unexpected close
        // does not lose accumulated segments (FR-008).
        let dir = AppEnvironment.dataDirectory
        store = (try? FileTranscriptStore(directory: dir)) ?? InMemoryTranscriptStore()

        router.onChunk = { [weak self] chunk in
            guard let self else { return }
            let rms = AudioMath.rms(chunk.samples)
            // Update the level meter, throttled per source (independent of recognition).
            let shouldPostLevel = self.levelLock.withLock {
                let now = Date()
                guard now.timeIntervalSince(self.lastLevelPost[chunk.source] ?? .distantPast) >= 0.08
                else { return false }
                self.lastLevelPost[chunk.source] = now
                return true
            }
            if shouldPostLevel {
                Task { @MainActor in self.updateLevel(chunk.source, rms) }
            }

            let voiced = rms >= 0.012
            if chunk.source == .system {
                if voiced { self.echoLock.withLock { self.lastSystemVoiceAt = Date() } }
                self.asr.feed(chunk)
            } else {
                // Microphone: while system audio is actively playing, what the mic
                // hears is mostly the speakers (echo) → drop it so the same content
                // isn't transcribed twice / garbled. Use the system track instead.
                // Both flags read under the lock (`systemSourceOn` is written by
                // the UI thread in setSource).
                let suppress = self.echoLock.withLock {
                    self.micSuppressionEnabled && self.systemSourceOn
                        && Date().timeIntervalSince(self.lastSystemVoiceAt) < 0.8
                }
                if suppress { return }
                self.asr.feed(chunk)
            }
        }
        router.onSourceStopped = { [weak self] source, byUser in
            Task { @MainActor in await self?.sourceStopped(source, byUser: byUser) }
        }
        asr.onEvent = { [weak self] event in
            self?.handle(event)
        }
        asr.onModelStage = { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.modelStage = self.asr.modelStage
                self.refreshWarmingState()
                if self.captionPrewarmInProgress, self.asrState == .idle,
                   let failure = self.asr.modelLoadFailure {
                    Self.log.error("speech model preload failed: \(failure, privacy: .public)")
                    self.statusMessage = .problem("語音模型載入失敗，可按「開始」重試 "
                        + "The speech model failed to load. Press Start to try again.")
                }
                if self.asr.isWarm || self.asr.modelLoadFailure != nil {
                    self.captionPrewarmInProgress = false
                }
            }
        }
        asr.onAudioLost = { [weak self] in
            Task { @MainActor in
                guard let self, self.asrState.isMeetingActive, !self.didReportLostAudio else { return }
                self.didReportLostAudio = true
                self.statusMessage = .problem("辨識落後超過 30 秒，已略過最早的一段聲音 "
                    + "Recognition is over 30 s behind, so the oldest audio was skipped")
            }
        }
        asr.onVadUnavailable = { [weak self] _ in
            Task { @MainActor in
                self?.statusMessage = .problem("語音偵測無法使用，字幕照常，斷句可能較差 No voice detection: captions go on, but breaks may be worse")
            }
        }
        asr.onDiarizationLoadProgress = { [weak self] p in
            Task { @MainActor in
                self?.modelStatus = p < 1
                    ? "下載講者模型 Downloading the speaker model… \(Int(p * 100))%" : ""
            }
        }
        asr.onDiarizationUnavailable = { [weak self] msg in
            Task { @MainActor in
                self?.modelStatus = ""
                Self.log.error("speaker model: \(msg, privacy: .public)")
                self?.statusMessage = .problem("沒有講者名稱，字幕照常 No speaker names, captions go on")
            }
        }
        translation.onResult = { [weak self] id, zh, stage in
            self?.applyTranslation(id: id, chinese: zh, stage: stage)
        }
        translation.onFailure = { [weak self] id in
            self?.translationFailed(id: id)
        }
        translation.onUnavailable = { [weak self] in
            self?.statusMessage = .problem("缺少翻譯語言包：請允許下載，或到 系統設定 → 一般 → 語言與地區 → 翻譯語言 "
                + "Language pack missing: allow the download, or see System Settings > General > Language & Region > Translation Languages")
        }
        // Persist what the overlay's own hover controls change.
        overlay.onPositionChanged = { [weak self] origin in
            self?.settings.overlayBottomAnchor = origin
        }
        overlay.onReset = { [weak self] in
            self?.settings.overlayBottomAnchor = nil
        }
        if AppEnvironment.isUIFixture {
            translationStatus = "翻譯 Translation: en-US → 繁體中文 · Apple（即時 live）"
            statusMessage = "隔離 UI 測試：音訊、模型與全域快捷鍵停用。請使用 /Applications/FlowTranslate.app 操作正式功能。"
            if AppEnvironment.fixtureScenario == "summary" {
                summaryText = String(repeating: "會議摘要 Meeting summary — decisions and follow-up actions.\n", count: 20)
            }
            return
        }
        applySettings()
        registerGlobalShortcuts()
    }

    /// Global shortcuts (work even while another app like Zoom is focused).
    /// ⌃⌥C overlay · ⌃⌥= / ⌃⌥- font size · ⌃⌥P pin (spec §2.8).
    private func registerGlobalShortcuts() {
        let mod = controlKey | optionKey
        let center = GlobalHotKeyCenter.shared
        var failed: [String] = []
        func register(_ name: String, keyCode: Int, label: String, handler: @escaping () -> Void) {
            if !center.register(name, keyCode: keyCode, modifiers: mod, handler: handler) {
                failed.append(label)
            }
        }
        register("overlay.toggle", keyCode: kVK_ANSI_C, label: "⌃⌥C") { [weak self] in
            Task { @MainActor in self?.toggleOverlay() }
        }
        register("overlay.font.increase", keyCode: kVK_ANSI_Equal, label: "⌃⌥=") { [weak self] in
            Task { @MainActor in self?.stepOverlayFont(1) }
        }
        register("overlay.font.decrease", keyCode: kVK_ANSI_Minus, label: "⌃⌥−") { [weak self] in
            Task { @MainActor in self?.stepOverlayFont(-1) }
        }
        register("overlay.pin", keyCode: kVK_ANSI_P, label: "⌃⌥P") { [weak self] in
            Task { @MainActor in self?.overlay.togglePin() }
        }
        // ⌃⌥Space is the one shortcut with a switch, so `applySettings` registers it
        // too. Checking the setting on dispatch is not enough: a Carbon hot key
        // swallows the combination in every other application while it is registered.
        applyDictationHotkey()
        if !failed.isEmpty {
            statusMessage = .problem("快捷鍵 Shortcuts \(failed.joined(separator: " ")) 已被占用，請關閉使用它們的 App 再重新啟動 "
                + "are taken by another app. Close it, then relaunch.")
        }
    }

    /// The name the dictation shortcut is registered under.
    private static let dictationHotkeyName = "prompt.dictation"

    /// Whether the "⌃⌥Space is taken" message has already been shown this launch,
    /// so a failing registration reports once instead of on every settings write.
    private var didReportHotkeyConflict = false

    /// Hold or release ⌃⌥Space to match the setting.
    private func applyDictationHotkey() {
        let center = GlobalHotKeyCenter.shared
        guard settings.promptHotkeyEnabled else {
            center.unregister(Self.dictationHotkeyName)
            didReportHotkeyConflict = false
            // A session running right now could no longer be finished — the key
            // that finishes it has just been handed back to the system — so it is
            // cancelled rather than left holding the microphone with no way to
            // stop it. Cancelled, not finished: inserting text at the cursor is
            // not what switching a feature off asks for.
            if isQuickDictationLoaded, quickDictation.isRunning {
                Task { [weak self] in await self?.quickDictation.cancelAndDrain() }
            }
            return
        }
        guard !center.isRegistered(Self.dictationHotkeyName) else { return }
        // Carbon hot keys only deliver key-down, so this toggles rather than
        // being push-to-talk.
        let registered = center.register(
            Self.dictationHotkeyName, keyCode: kVK_Space, modifiers: controlKey | optionKey
        ) { [weak self] in
            Task { @MainActor in self?.toggleQuickDictation() }
        }
        // Said out loud, because the failure is otherwise invisible and looks
        // exactly like a broken feature: `RegisterEventHotKey` refuses a
        // combination another process already owns, and ⌃⌥Space is a popular one.
        // The switch then reads ON while the key does nothing at all, with the
        // app's own logs the only place the refusal was recorded.
        guard !registered else {
            didReportHotkeyConflict = false
            return
        }
        guard !didReportHotkeyConflict else { return }
        didReportHotkeyConflict = true
        statusMessage = .problem("⌃⌥Space 已被其他 App 占用，口述快捷鍵無法使用 ⌃⌥Space is taken by another app")
    }

    /// Turn the ⌃⌥Space hotkey on or off, asking for what it needs **on the way
    /// on**.
    ///
    /// The same shape as `toggleSource`: the user presses the control, the control
    /// checks what it needs, and a missing permission is asked for there and then.
    /// Bound to the switch rather than reached from `applySettings`, because only a
    /// press is a moment the user is expecting to be asked — `applySettings` also
    /// runs at launch and on every unrelated settings write.
    ///
    /// Asked here rather than at the first ⌃⌥Space because that key is pressed
    /// from *another* application, with this one in the background: TCC's dialog
    /// then opens behind whatever the user is looking at, which is the same as not
    /// asking at all.
    func setDictationHotkey(_ on: Bool) {
        guard !AppEnvironment.isUIFixture else { return }
        settings.promptHotkeyEnabled = on
        guard on else { return }
        Permissions.requestAccessibilityOnce()
        if !Permissions.accessibilityAuthorized {
            statusMessage = .problem("口述插入游標需要「輔助使用」權限，開啟後若仍無效請重新啟動 App "
                + "Accessibility required. Relaunch if it still does not work.")
            statusAction = .accessibility
        }
    }

    /// Start or finish a hotkey dictation. Ignored while a meeting is running,
    /// for the same mutual-exclusion reason the Prompt tab's buttons are.
    func toggleQuickDictation() {
        guard settings.promptHotkeyEnabled else { return }
        quickDictation.toggle()
    }

    /// Step the overlay font size by ±2pt (clamped), persisting via settings.
    func stepOverlayFont(_ delta: Int) {
        let next = (settings.overlayFontSize + Double(delta) * 2)
        let clamped = min(max(next, CaptionTheme.Metric.fontMin), CaptionTheme.Metric.fontMax)
        guard clamped != settings.overlayFontSize else { return }
        settings.overlayFontSize = clamped
    }

    // MARK: - Settings

    /// "<language>|<tier>" the ASR-variant presence hint was last checked for,
    /// so the check runs once per change instead of on every settings tick.
    private var lastVariantKey = ""
    /// Translation-relevant settings snapshot: the (async) backend-availability
    /// resolution only re-runs when one of THESE fields changes, so an overlay
    /// font/opacity slider tick does not cancel and relaunch it on every step.
    private var lastTranslationKey = ""

    private func applySettings() {
        guard !AppEnvironment.isUIFixture else { return }
        echoLock.withLock { micSuppressionEnabled = settings.suppressMicDuringSystemAudio }
        // Push the live input-gain config so a quiet source is boosted before ASR.
        router.setGain(
            system: GainConfig(
                manualGainDb: settings.systemInputGainDb,
                autoEnabled: settings.autoGainEnabled),
            mic: GainConfig(
                manualGainDb: settings.micInputGainDb,
                autoEnabled: settings.autoGainEnabled))
        overlay.applySettings(settings)
        applyDictationHotkey()
        // Only if it already exists. `applySettings()` runs from `init`, so an
        // unconditional call would construct the composer — a `MicCapture`, an
        // `AVAudioEngine` and a rulebook decode — at launch for a user who may
        // never open the Prompt tab. Values are read live through a closure, so
        // this is only a re-render nudge.
        if isComposerLoaded { composer.apply(previous: previousSettings) }
        previousSettings = settings
        // Turning correction off mid-meeting drops the backlog so it can't keep
        // the model busy. A generation already in flight is left to finish and
        // land — it is a valid repair, and cancelling it would waste the work.
        if !settings.transcriptCorrectionEnabled { correctionQueue.removeAll() }
        SettingsStore.save(settings)
        let translationKey = [
            settings.firstLanguage, settings.secondLanguage.rawValue,
            String(settings.secondCaptionEnabled), settings.translationEngine.rawValue
        ].joined(separator: "|")
        if translationKey != lastTranslationKey {
            lastTranslationKey = translationKey
            availabilityTask?.cancel()
            availabilityTask = Task { await updateTranslationAvailability() }
        }
        warnIfSelectedVariantMissing()
        prepareForCaptions()
    }

    @Published private(set) var captionPrewarmInProgress = false
    private var captionWarmSelection: String?

    func prepareForCaptions(refresh: Bool = false) {
        guard !AppEnvironment.isUIFixture, !controlWindowClosed, !isSharedModelBusy,
              !audioSourcesLocked else { return }
        let language = settings.firstLanguage
        let tier = settings.asrTier
        let speakers = settings.diarizationEnabled
        let selection = "\(language)|\(tier)|\(speakers)"
        guard refresh || captionWarmSelection != selection else { return }
        captionWarmSelection = selection
        let accepted = asr.prewarmCachedVariant(language: language, tier: tier, speakers: speakers)
        captionPrewarmInProgress = accepted && !asr.isWarm && asr.modelLoadFailure == nil
    }

    /// After the first-caption language or ASR tier changes, tell the user right
    /// away when the newly selected variant isn't on disk, or the next Start would
    /// begin with a surprise download.
    private func warnIfSelectedVariantMissing() {
        let key = "\(settings.firstLanguage)|\(settings.asrTier)"
        guard key != lastVariantKey else { return }
        let isFirstCheck = lastVariantKey.isEmpty
        lastVariantKey = key
        clearMissingVariantNote()
        // The dialog may still be waiting behind Settings, with the old selection in its list.
        showModelDownloadPrompt = false
        // Launch-time presence is handled by `preflightModels()`; only warn on
        // an actual change made from Settings while idle.
        guard !isFirstCheck, asrState == .idle,
              !NemotronStreamingService.variantPresent(
                  language: settings.firstLanguage, tier: settings.asrTier)
        else { return }
        // Say WHICH combination is missing: "the model for this language" alone reads as
        // a bug when the tier is what changed.
        missingVariantNote = .problem("「\(settings.firstLanguage) · \(settings.asrTier)」的語音模型尚未下載 This speech model is not downloaded yet")
        modelStatus = missingVariantNote
        offerModelDownload()
    }

    private var missingVariantNote: StatusLine = ""

    /// Once that model is here, or another one is picked.
    private func clearMissingVariantNote() {
        if modelStatus == missingVariantNote { modelStatus = "" }
    }

    /// Pick the translation backend for the current language pair and update the
    /// live status line. **Apple** (fast, on-device) for a specific source it
    /// supports; the **MLX Qwen** model for "auto" (Apple can't auto-detect) and
    /// for specific pairs Apple doesn't support.
    private func updateTranslationAvailability() async {
        let tgtName = settings.secondLanguage.displayName

        // Off vs. same-language: distinct, clear messages.
        guard settings.secondCaptionEnabled else {
            translationMethod = .none; setTranslationRoute(nil)
            translationStatus = "翻譯 Translation: 關閉 Off"
            await releaseQwenAfterTranslation()
            return
        }
        guard settings.needsTranslation else {
            translationMethod = .none; setTranslationRoute(nil)
            translationStatus = "原文已是\(tgtName)，不需翻譯 The speech is already in the target language"
            await releaseQwenAfterTranslation()
            return
        }

        // Choose the backend. Apple needs a KNOWN source: for "auto" it can't,
        // and pops up a system "choose a language" sheet, so auto ALWAYS uses the
        // on-device Qwen model (regardless of the engine setting). For a specific
        // language the engine setting decides: `.qwen` forces the Qwen model;
        // `.system` uses Apple when it supports the pair (covers most languages
        // on macOS 26), else falls back to Qwen.
        let srcName = settings.firstLanguage == "auto" ? "自動 Auto" : settings.firstLanguage
        var route: TranslationRoute?
        if settings.firstLanguage != "auto", settings.translationEngine != .qwen {
            route = await .resolve(source: String(settings.firstLanguage.prefix(2)),
                                   target: settings.secondLanguage.rawValue)
            // Newer settings have started their own lookup.
            guard !Task.isCancelled else { return }
        }

        if let route {
            translationMethod = .apple
            setTranslationRoute(route)
            let pace = route.live == nil ? "說完一句後 after each sentence" : "即時 live"
            translationStatus = "翻譯 Translation: \(srcName) → \(tgtName) · Apple（\(pace)）"
            await releaseQwenAfterTranslation()
            return
        }

        // On-device Qwen model. Selected now, but loaded into memory LAZILY — only
        // when the first sentence actually needs translating (files are fetched to
        // disk at meeting Start). Never loaded at app launch / while idle.
        setTranslationRoute(nil)
        translationMethod = .mlx
        translationStatus = "翻譯 Translation: \(srcName) → \(tgtName) · Qwen（說完一句後 after each sentence）"
    }

    private func setTranslationRoute(_ route: TranslationRoute?) {
        guard route != translation.route else { return }
        translation.setRoute(route)
        // The old models will not answer what they were asked.
        resetInterimTranslationPipeline()
        guard let route else { return }
        let models = "live \(route.live?.rawValue ?? "none"), finished \(route.final.rawValue)"
        Self.log.notice("Apple translation \(route.source, privacy: .public) to \(route.target, privacy: .public): \(models, privacy: .public)")
    }

    /// Route one finalized sentence to the active translation backend.
    private func translateSentence(id: UUID, text: String, liveIsTooLong: Bool) {
        switch translationMethod {
        case .apple:
            awaitingApple[id] = AppleRequest(liveIsTooLong: liveIsTooLong)
            translation.translateSentence(id: id, text: text)
        case .mlx:
            // Don't start new GPU generations once the meeting is stopping — a late
            // one could run while the model is being unloaded (clearCache crash) or
            // reload the whole 2.3 GB model after we just freed it.
            guard acceptingTranslations else { return }
            // Common short utterances ("Okay.", "Can you hear me?") are answered
            // instantly from a lookup table — 0 ms, no GPU, no queue slot — and
            // still recorded as context for the following sentences.
            if let instant = InstantPhraseTranslations.lookup(text, target: settings.secondLanguage) {
                mlxContext.append(id: id, source: text)
                applyTranslation(id: id, chinese: instant, stage: .final)
                return
            }
            // Record the sentence for future context, enqueue it, and bound the
            // queue by dropping the oldest waiting sentence (freshness first).
            mlxContext.append(id: id, source: text)
            mlxQueue.append(PendingMLXSentence(id: id, text: text))
            if mlxQueue.count > mlxQueueLimit {
                mlxQueue.removeFirst(mlxQueue.count - mlxQueueLimit)
            }
            // A viewer waits for this. Nobody waits for the repair.
            inflightCorrection?.cancel()
            pumpMLXQueue()
        case .none:
            break
        }
    }

    /// Start the next queued Qwen translation if the GPU is free. Exactly one
    /// generation runs at a time; each completion pumps the next, so the queue
    /// drains in order and `drainInflightTranslations()` only ever has to await
    /// a single running task.
    private func pumpMLXQueue() {
        guard !mlxRunning, acceptingTranslations, translationMethod == .mlx,
              !mlxQueue.isEmpty else { return }
        let next = mlxQueue.removeFirst()
        mlxRunning = true
        let target = settings.secondLanguage                   // the selected language
        let srcName = settings.firstLanguage == "auto" ? "自動 Auto" : settings.firstLanguage
        let tgtName = settings.secondLanguage.displayName
        // Context = the sentences BEFORE this one (with any translations that have
        // already come back). Taken at dequeue time so it's as complete as possible.
        let recent = mlxContext.recent
        let context: [BilingualContextBuffer.Entry]
        if let idx = recent.firstIndex(where: { $0.id == next.id }) {
            context = Array(recent[..<idx])
        } else {
            context = []   // evicted from the buffer while waiting (rare)
        }
        let task = Task { [weak self] in
            guard let self else { return }
            // Always deregister and pump the next sentence, even on early return.
            defer {
                self.inflightTranslations[next.id] = nil
                self.mlxRunning = false
                self.pumpMLXQueue()
                // Translation just freed the model; if nothing took its place the
                // correction backlog finally gets a turn.
                self.pumpCorrectionQueue()
            }
            // Load the model into memory on first use (already on disk from Start).
            guard await self.ensureQwenReadyForTranslation(srcName: srcName, tgtName: tgtName) else { return }
            guard !Task.isCancelled else { return }
            guard let translated = await self.mlxTranslator.translate(
                next.text, target: target, context: context) else { return }
            self.applyTranslation(id: next.id, chinese: translated, stage: .final)
        }
        inflightTranslations[next.id] = task
    }

    // MARK: - Transcript correction (accurate track)

    /// Queue a finalized sentence for LLM repair. Sentences too short to hold a
    /// repairable error are filtered out here rather than costing a generation.
    private func enqueueCorrection(id: UUID, text: String) {
        guard settings.transcriptCorrectionEnabled, acceptingCorrections,
              TranscriptCorrectionGate.shouldAttempt(text) else { return }
        correctionQueue.append(PendingCorrection(id: id, text: text))
        if correctionQueue.count > correctionQueueLimit {
            correctionQueue.removeFirst(correctionQueue.count - correctionQueueLimit)
        }
        pumpCorrectionQueue()
    }

    /// Start the next queued correction — but only while no translation is
    /// running or waiting. Live captions always win the model; a correction is
    /// never on screen, so making a viewer wait for one would be indefensible.
    /// Starved corrections are simply dropped by the queue bound.
    private func pumpCorrectionQueue() {
        guard !correctionRunning, acceptingCorrections,
              settings.transcriptCorrectionEnabled, !correctionQueue.isEmpty,
              !mlxRunning, mlxQueue.isEmpty else { return }
        let next = correctionQueue.removeFirst()
        correctionRunning = true
        // The surrounding lines carry the recurring names this sentence may
        // repeat. Corrections lag the live captions, so these are usually the
        // sentences AFTER it — later context is just as good for a proper noun.
        let context = lines.suffix(6).filter { $0.id != next.id }.map(\.english)
        inflightCorrection = Task { [weak self] in
            guard let self else { return }
            defer {
                self.inflightCorrection = nil
                self.correctionRunning = false
                self.pumpCorrectionQueue()
            }
            // Never WAIT for the model here. Correction is the low-priority track: if the
            // model isn't resident it starts the load and skips this sentence,
            // and the next one lands once it's warm.
            guard self.qwenReadyForCorrection() else { return }
            let repaired = Task.isCancelled ? nil : await self.corrector.correct(next.text, context: context)
            guard !Task.isCancelled else {
                // A translation took the model over, so this repair tries again later.
                if self.acceptingCorrections, self.settings.transcriptCorrectionEnabled {
                    self.correctionQueue.insert(next, at: 0)
                }
                return
            }
            if let repaired { self.applyCorrection(id: next.id, corrected: repaired) }
        }
    }

    /// Land a repair on the accurate track ONLY: the transcript window, the
    /// stored session, and everything downstream of it (summary, exports).
    ///
    /// The floating overlay is deliberately left alone — that line has already
    /// been read, and rewriting it under the viewer's eyes is exactly the jitter
    /// the caption-band design exists to prevent.
    ///
    /// The second caption is NOT re-translated: it was produced from the raw
    /// recognition and stays that way. Re-translating would mean a second
    /// generation per repaired sentence, competing with live subtitles for the
    /// one model — the record gains the corrected source text, and the
    /// translation of a repaired homophone rarely changes meaning.
    private func applyCorrection(id: UUID, corrected: String) {
        if let i = lines.firstIndex(where: { $0.id == id }) {
            lines[i].english = corrected
        }
        store.updateSourceText(segmentId: id, corrected: corrected)
    }

    /// Cancel and await any running correction, then drop the backlog — so no
    /// generation is still on the GPU when the shared Qwen model is unloaded.
    private func drainCorrections() async {
        correctionQueue.removeAll()
        let task = inflightCorrection
        inflightCorrection = nil
        task?.cancel()
        await task?.value   // its `defer` clears `correctionRunning`
    }

    // MARK: - ASR events

    private func handle(_ event: TranscriptEvent) {
        if asrState == .loading { earlyEvents.append(event); return }
        // Drop events that arrive after the meeting ended (the pipeline's trailing
        // finalize can land late) so they can't repopulate the UI or write into an
        // already-ended session. `.warming` still accepts: buffered audio replays
        // while the model finishes loading.
        guard asrState.isMeetingActive else { return }
        switch event {
        case .interim(let text, let source, _, let id):
            handleInterim(id: id, text: text, source: source)
        case .finalized(let segment):
            handleFinalized(segment)
        case .speaker(let id, let label, let source):
            handleSpeaker(id: id, label: label, source: source)
        case .paused(let source):
            let next = interimArbiter.end(source, at: Date().timeIntervalSinceReferenceDate)
            promoteNextInterim(next)
        }
    }

    /// Live and finished text go through the same cleanup, or words would move when a
    /// sentence ends. The model has one Mandarin tag and writes Simplified, so the script
    /// is part of it.
    private func cleaned(_ text: String) -> String {
        TraditionalChineseGuard.normalizingScript(cleaner.cleanup(text))
    }

    /// Live text. Both sources record theirs; only the arbiter's owner
    /// drives the displayed interim (main window + overlay slot).
    private func handleInterim(id: UUID, text: String, source: AudioSourceType) {
        let text = cleaned(text)
        guard !text.isEmpty else { return }
        openSentences[source] = (id, text)
        guard interimArbiter.interim(from: source, at: Date().timeIntervalSinceReferenceDate) == source else { return }
        showLive(id: id, text: text, source: source)
    }

    private func showLive(id: UUID, text: String, source: AudioSourceType) {
        // A late live translation of the sentence before must not land on this one.
        if liveSentence != id { resetInterimTranslationPipeline() }
        liveSentence = id
        interimText = text
        currentInterimSource = source
        overlay.model.applyInterim(
            id: id, source: source, english: text,
            chinese: interimChinese,
            expectsTranslation: settings.needsTranslation)
        scheduleInterimTranslation(text)
    }

    /// One finished sentence. It keeps the id of its live text, so every view
    /// updates the line in place.
    private func handleFinalized(_ segment: ASRSegment) {
        // No active session (extreme timing edge) → nothing to attribute the
        // segment to; never invent a random session id (FR-008 integrity).
        guard let session = currentSession else { return }
        let id = segment.id, source = segment.source
        if openSentences[source]?.id == id { openSentences[source] = nil }
        let recognized = cleaned(segment.text)
        var provisional: String?, liveIsTooLong = false
        if liveSentence == id {
            provisional = interimChinese.isEmpty ? nil : interimChinese
            liveIsTooLong = sentInterimText.count > recognized.count
            clearDisplayedInterim()
        }
        guard !SentenceSplitter.split(recognized).isEmpty else {
            // Nothing usable — pure filler, or punctuation the recognizer emitted
            // with no words behind it. Otherwise a caret line would linger forever.
            overlay.model.applyDiscard(id: id)
            return
        }

        lines.append(CaptionLine(id: id, english: recognized, chinese: provisional,
                                 source: source, timestamp: Date()))
        store.append(TranscriptSegment(
            id: id, sessionId: session.id, index: segmentIndex,
            startTime: segment.startTime, endTime: segment.endTime,
            source: source, sourceText: recognized))
        segmentIndex += 1
        let dropped = follow.lineAdded(total: lines.count)
        if dropped > 0 { lines.removeFirst(dropped) }
        // Before translating: a cached translation or an instant phrase returns at once.
        overlay.model.applyCommit(id: id, source: source, english: recognized,
                                  expectsTranslation: settings.needsTranslation)
        translateSentence(id: id, text: recognized, liveIsTooLong: liveIsTooLong)
        enqueueCorrection(id: id, text: recognized)
    }

    /// The name arrives after the sentence, in the space every line keeps for it.
    private func handleSpeaker(id: UUID, label: String, source: AudioSourceType) {
        guard let name = speakerName(for: label, source: source)?.full else { return }
        if let i = lines.lastIndex(where: { $0.id == id }) { lines[i].speakerLabel = name }
        store.updateSpeaker(segmentId: id, label: name)
        overlay.model.applySpeaker(id: id, label: name)
    }

    /// Clear the displayed interim line (main window) and its translation state.
    private func clearDisplayedInterim() {
        resetInterimTranslationPipeline()
        liveSentence = nil
        interimText = ""
    }

    /// After the displayed source fell silent, hand the live line to the other
    /// source if it has been talking (its words were recorded but not displayed),
    /// so its sentence-in-progress appears instead of a blank line.
    private func promoteNextInterim(_ owner: AudioSourceType?) {
        guard let owner, let open = openSentences[owner], open.id != liveSentence else { return }
        showLive(id: open.id, text: open.text, source: owner)
    }

    /// Reset every piece of in-flight live-translation state for the displayed
    /// interim (throttle task, single-flight token, prefix-freeze). Used when a
    /// NEW sentence takes over the display — a late result from the previous
    /// sentence must not leak into the new slot.
    private func resetInterimTranslationPipeline() {
        interimThrottleTask?.cancel(); interimThrottleTask = nil
        currentInterimId = nil
        sentInterimText = ""
        pendingInterimText = nil
        interimInFlight = false
        interimZhStable.reset()
        interimChinese = ""
    }

    /// How long a finished sentence waits for its accurate translation before the draft is shown.
    private static let draftDeadline = Duration.seconds(2.5)

    private func applyTranslation(id: UUID, chinese: String, stage: TranslationService.Stage) {
        if stage == .live {
            guard id == currentInterimId, let liveSentence else { return }
            interimInFlight = false
            let shown = interimZhStable.update(candidate: chinese, at: Date().timeIntervalSinceReferenceDate)
            if shown != interimChinese {
                interimChinese = shown
                overlay.model.applyInterimTranslation(id: liveSentence, text: shown)
            }
            tryFireInterim()   // send the next pending interim, if any
            return
        }
        // Drafts too, so that Stop or Quit loses nothing.
        store.updateTranslation(segmentId: id, translated: chinese)
        guard stage == .final else {
            guard let request = awaitingApple[id], !request.liveIsTooLong else {
                return showDraft(id: id, chinese: chinese)
            }
            // The accurate text gets a moment, so that the wording changes once and not twice.
            Task { [weak self] in
                try? await Task.sleep(until: request.asked + Self.draftDeadline, clock: .continuous)
                guard let self, self.awaitingApple[id] != nil else { return }
                self.showDraft(id: id, chinese: chinese)
            }
            return
        }
        let request = awaitingApple.removeValue(forKey: id)
        // Back-fill the bilingual context so the NEXT Qwen translation sees this
        // source→translation pair (no-op for Apple-translated / evicted lines).
        mlxContext.setTranslation(chinese, for: id)
        if let i = lines.lastIndex(where: { $0.id == id }) { lines[i].chinese = chinese }
        // By now the draft on the overlay has been read. Only the transcript still improves.
        if let request, request.draftIsShown, request.asked.duration(to: .now) > Self.draftDeadline { return }
        overlay.model.applyTranslation(id: id, text: chinese)
    }

    private func showDraft(id: UUID, chinese: String) {
        awaitingApple[id]?.draftIsShown = true
        if let i = lines.lastIndex(where: { $0.id == id }) { lines[i].chinese = chinese }
        overlay.model.applyTranslation(id: id, text: chinese)
    }

    private func translationFailed(id: UUID) {
        awaitingApple[id] = nil
        guard id == currentInterimId else { return }
        interimInFlight = false
        sentInterimText = ""
        tryFireInterim()
    }

    /// Translate the in-progress (interim) sentence so the second caption updates
    /// in real time. Throttled (≤ one per `interimTranslateInterval`) AND limited
    /// to a single request in flight, so a finalized sentence's accurate
    /// translation is never stuck behind a backlog of interim ones.
    private func scheduleInterimTranslation(_ text: String) {
        // Live interim translation is Apple-only (the model is too slow per word).
        guard translationMethod == .apple, let text = PrefixStableText.settledSource(text),
              text != sentInterimText else { return }
        pendingInterimText = text
        tryFireInterim()
    }

    private func tryFireInterim() {
        guard !interimInFlight, let text = pendingInterimText else { return }
        let elapsed = Date().timeIntervalSince(lastInterimTranslateAt)
        if elapsed >= interimTranslateInterval {
            fireInterim(text)
        } else if interimThrottleTask == nil {
            let delay = interimTranslateInterval - elapsed
            interimThrottleTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.interimThrottleTask = nil
                self.tryFireInterim()
            }
        }
    }

    private func fireInterim(_ text: String) {
        let id = UUID()
        guard translation.translateLive(id: id, text: text) else { return }
        pendingInterimText = nil
        sentInterimText = text
        interimInFlight = true
        lastInterimTranslateAt = Date()
        currentInterimId = id
    }

    /// Clear all live-caption / live-translation bookkeeping.
    private func resetLiveCaptionState() {
        resetInterimTranslationPipeline()
        liveSentence = nil
        lastInterimTranslateAt = .distantPast
        openSentences = [:]
        speakerNamer.reset()
        interimArbiter.reset()
        // Someone who goes on talking can leave their live text unchanged for two updates.
        // A pause hands the line over at once.
        let update = Double(NemotronStreamingService.chunkMs(for: settings.asrTier)) / 1_000
        interimArbiter.holdInterval = max(2, update * 2.5)
        mlxContext.reset()
        mlxQueue.removeAll()
    }

    // MARK: - Recognition / meeting lifecycle

    @Published private(set) var modelStage = ModelStage.idle

    /// Why captions are waiting, or what goes on behind them. Empty when there is nothing to say.
    var modelStageNote: String {
        switch modelStage {
        case .idle, .ready: ""
        case .waiting:
            "等待上一個模型編譯完成，最多約 20 秒 Waiting for the previous model to finish, up to 20 s"
        case .preparing:
            "首次啟動或 macOS 更新後準備語音模型，約 5 秒 Preparing the speech model after an update, about 5 s"
        case .loading: "載入語音模型 Loading speech model"
        case .optimizing: "背景最佳化中，不影響使用 Optimizing in the background"
        }
    }

    /// The recognizer keeps 30 s of audio, longer than any of these waits.
    private static let talkAlready = "可以開始說話，字幕隨後補上 You can talk already, captions will follow"
    private var warmingMessage: String { modelStageNote + " · " + Self.talkAlready }
    private static let listeningMessage = "聆聽中 Listening"
    /// The last status line about the model. Only that one may be replaced by the
    /// next, so a message about a missing source stays readable.
    private var shownModelMessage = ""

    private func updateModelMessage(_ text: String) {
        if statusMessage.text == shownModelMessage { statusMessage = "\(text)" }
        shownModelMessage = text
    }

    var captionModelLoadFailed: Bool { asrState == .warming && asr.modelLoadFailure != nil }

    /// Readiness belongs to the current shared load, never an accumulated count
    /// of obsolete loads. A failed load must not report Listening.
    private func refreshWarmingState() {
        switch asrState {
        case .warming where isStopping:
            guard isCatchingUp, asr.modelLoadFailure == nil else { return }
            let next = asr.isWarm ? "正在辨識剛才說的話 Transcribing what was said"
                : modelStageNote + " · 完成後辨識剛才說的話 What was said is transcribed next"
            statusMessage = "\(next)"
            overlay.model.warmingNote = next
        case .warming:
            if asr.isWarm {
                asrState = .listening
                updateModelMessage(Self.listeningMessage)
            } else if let failure = asr.modelLoadFailure {
                Self.log.error("speech model load failed: \(failure, privacy: .public)")
                statusMessage = .problem("語音模型載入失敗，請按「結束」再開始 The speech model did not load. Press Stop, then Start.")
                closeSources()
                overlay.model.listenState = .failed
            } else {
                updateModelMessage(warmingMessage)
                overlay.model.warmingNote = modelStageNote + "\n" + Self.talkAlready
            }
        case .listening:
            if !asr.isWarm {
                // A later load (e.g. the second audio source's pipeline) — show
                // the honest warming state again; its audio is buffered meanwhile.
                asrState = .warming
                updateModelMessage(warmingMessage)
            }
        case .idle, .loading:
            break
        }
    }

    /// One composed status line for the Start sequence (ASR download/verify plus
    /// the background Qwen fetch), so the footer doesn't animate two rows at once.
    private func composeLoadingStatus() {
        guard asrState == .loading else { return }
        var parts: [String] = []
        if let a = asrDownloadPct { parts.append("語音 Speech \(a)%") }
        if let q = qwenDownloadPct, q < 100 { parts.append("Qwen \(q)%") }
        statusMessage = "準備模型 Preparing models… \(parts.joined(separator: " · "))"
    }

    /// What the user can do about a failed model load or download. The caller logs
    /// the error itself.
    static func humanizeError(_ error: Error) -> String {
        let ns = error as NSError
        switch (ns.domain, ns.code) {
        case (NSURLErrorDomain, NSURLErrorTimedOut):
            return "連線逾時 The connection timed out"
        case (NSURLErrorDomain, _):
            return "無法連上網路，請檢查連線 No connection, check the network"
        case (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError), (NSPOSIXErrorDomain, Int(ENOSPC)):
            return "磁碟空間不足 The disk is full"
        default:
            return "模型檔案不完整或無法下載 The model files are incomplete or could not be downloaded"
        }
    }

    private var recognitionStartTask: Task<Void, Never>?
    private var recognitionGeneration: UInt64 = 0
    private var didReportLostAudio = false

    func startRecognition() async {
        // Idle only — and never while a summary is running (its `releaseQwen()`
        // would race a new meeting's translations: GPU.clearCache hazard) or
        // while the launch-time bulk download runs (two concurrent downloads of
        // the same ASR variant would corrupt the cache).
        guard !isClosingResources, recognitionStartTask == nil, asrState == .idle, !isSummarizing,
              !isDownloadingModels, !isResettingPermissions else { return }
        let chosen = AudioSourceType.allCases.filter(isChosen)
        guard let first = chosen.first else {
            statusMessage = .problem("請先開啟音訊來源：系統聲或麥克風 Turn on a source first: System or Mic")
            return
        }
        guard chosen.contains(where: { Self.permission(for: $0).isGranted }) else {
            reportMissingPermission(first)
            return
        }
        recognitionGeneration &+= 1
        let startupToken = recognitionGeneration
        asrState = .loading
        let task = Task { [self] in await prepareRecognition(startupToken: startupToken) }
        recognitionStartTask = task
        await task.value
        if recognitionStartTask == task { recognitionStartTask = nil }
    }

    private func prepareRecognition(startupToken: UInt64) async {
        let began = ContinuousClock.now
        // The Prompt tab shares this ASR service and the Qwen host, so a compile
        // in flight has to be cancelled AND awaited before the meeting touches
        // either — unloading the Qwen container mid-generation is the known
        // GPU.clearCache crash, and the composer also owns `asr.onEvent` while
        // it dictates. The eval runner too: it runs one generation after another on
        // the same host.
        await drainPromptWorkloads()
        guard startupToken == recognitionGeneration, !Task.isCancelled, !isResettingPermissions else { return }
        Self.log.notice("Caption startup prompt cleanup: \(String(describing: ContinuousClock.now - began), privacy: .public)")
        asrDownloadPct = nil
        composeLoadingStatus()
        // Fail fast when the selected variant needs downloading but we're offline
        // (a clear message instead of a 60 s+ URLSession hang at "0%").
        if !NemotronStreamingService.variantPresent(
            language: settings.firstLanguage, tier: settings.asrTier) {
            let online = await NetworkCheck.isOnline()
            guard startupToken == recognitionGeneration, !Task.isCancelled, !isResettingPermissions else { return }
            guard online else {
                asrState = .idle
                statusMessage = .problem("目前離線，語音模型尚未下載，請連上網路後再按「開始」 "
                    + "Offline, and the speech model is not downloaded yet. Connect, then press Start.")
                return
            }
        }
        do {
            // Start the Qwen download now (in parallel with the ASR model download),
            // both triggered by the "Start meeting" button.
            prefetchQwen()
            // Apply the selected first-caption language and scenario (video vs.
            // meeting segmentation timing) before loading the model.
            asr.currentLanguage = settings.firstLanguage
            asr.scenario = settings.scenario
            asr.diarizationEnabled = settings.diarizationEnabled
            asr.diarizationSensitivity = settings.diarizationSensitivity
            asr.onLoadProgress = { [weak self] p in
                Task { @MainActor in
                    guard let self, self.recognitionGeneration == startupToken else { return }
                    self.asrDownloadPct = Int(p * 100)
                    self.composeLoadingStatus()
                }
            }
            try await asr.loadModels(tier: settings.asrTier)
            guard startupToken == recognitionGeneration, !Task.isCancelled, !isResettingPermissions else { return }
            clearMissingVariantNote()
            Self.log.notice("Caption startup disk preparation finished at \(String(describing: ContinuousClock.now - began), privacy: .public)")
            router.beginSession()
            earlyEvents.removeAll()
            try await asr.startStream()
            guard startupToken == recognitionGeneration, !Task.isCancelled, !isResettingPermissions else { return }
            // Opened only now: a dictation that just closed would switch the microphone
            // off again, and audio is dropped until the stream runs.
            var sourceProblem: (message: StatusLine, action: PermissionPane?)?
            for source in AudioSourceType.allCases where isChosen(source) {
                if Self.permission(for: source).isGranted {
                    if await openSource(source) { continue }
                    guard startupToken == recognitionGeneration, !Task.isCancelled,
                          !isResettingPermissions else { return }
                } else {
                    reportMissingPermission(source)
                }
                sourceProblem = (statusMessage, statusAction)
            }
            guard micEnabled || systemEnabled else {
                asr.cancelStream(keepModelsResident: true)
                asrState = .idle
                return
            }
            currentSession = store.beginSession(settings: settings)
            Self.log.notice("Caption startup transcript ready at \(String(describing: ContinuousClock.now - began), privacy: .public)")
            segmentIndex = 0
            follow = TranscriptFollow()
            lines.removeAll()
            summaryText = ""
            lastSummaryEN = nil
            lastSummaryZH = nil
            interimText = ""
            acceptingTranslations = true
            acceptingCorrections = true
            correctionQueue.removeAll()
            qwenLoadFailures = 0
            didReportLostAudio = false
            asrDownloadPct = nil
            resetLiveCaptionState()
            overlay.model.clear()
            // Honest state: the files are on disk but the model memory-load runs
            // in the background (startStream kicked it off). `refreshWarmingState`
            // flips to listening once it is resident, at once if it already is.
            modelStage = asr.modelStage
            shownModelMessage = warmingMessage
            statusMessage = "\(shownModelMessage)"
            asrState = .warming
            refreshWarmingState()
            earlyEvents.forEach(handle)
            earlyEvents.removeAll()
            if let sourceProblem, !captionModelLoadFailed {
                statusMessage = sourceProblem.message
                statusAction = sourceProblem.action
            }
        } catch {
            guard startupToken == recognitionGeneration, !Task.isCancelled else { return }
            Self.log.error("Caption startup failed: \(String(reflecting: error), privacy: .public)")
            asrState = .idle
            asrDownloadPct = nil
            statusMessage = .problem("語音模型無法使用 Speech model unavailable: \(Self.humanizeError(error))"
                + " · 按「開始」重試 Press Start to try again")
        }
    }

    private func cancelRecognitionStartup() {
        recognitionGeneration &+= 1
        recognitionStartTask?.cancel()
        recognitionStartTask = nil
        closeSources()
        asr.cancelStream(keepModelsResident: true)
        asrState = .idle
    }

    // MARK: - Model preflight / uninstall

    /// What the current settings still have to download, with the size in MB. Checked for the
    /// **selected** language and tier: each of the six speech models is its own download.
    private var missingModels: [(name: String, megabytes: Int)] {
        let speech = NemotronStreamingService.variantPresent(
            language: settings.firstLanguage, tier: settings.asrTier)
        let speakers = !settings.diarizationEnabled || NemotronStreamingService.diarizationModelPresent
        let all = [
            (speech, "語音辨識 Speech recognition (\(settings.firstLanguage), \(settings.asrTier))", 650),
            (NemotronStreamingService.vadModelPresent, "語音偵測 Voice detection", 1),
            (speakers, "講者名稱 Speaker names", 14),
            (qwenHost.isComplete, "翻譯、摘要、提示詞 Translation, summaries, prompts (Qwen)", 2_300),
        ]
        return all.filter { !$0.0 || AppEnvironment.isUIFixture }.map { ($0.1, $0.2) }
    }

    /// The list in the download dialog, read from disk once when it opens.
    private(set) var modelDownloadList = ""

    func offerModelDownload() {
        let missing = missingModels
        let size = { ($0 as Int) < 1_000 ? "\($0) MB" : String(format: "%.1f GB", Double($0) / 1_000) }
        modelDownloadList = missing.map { "• \($0.name): \(size($0.megabytes))" }.joined(separator: "\n")
        if missing.count > 1 {
            modelDownloadList += "\n合計約 Total about \(size(missing.reduce(0) { $0 + $1.megabytes }))"
        }
        showModelDownloadPrompt = true
    }

    /// At launch: if any model is missing, prompt the user to download up front
    /// (instead of stalling the first meeting). No-op once everything is cached.
    func preflightModels() {
        if !missingModels.isEmpty { offerModelDownload() }
    }

    // MARK: - Meeting history (FR-008)

    private var fileStore: FileTranscriptStore? { store as? FileTranscriptStore }
    /// Nil when the data folder cannot be used and the transcript is only in memory.
    var history: MeetingHistory? { fileStore?.history }
    var openMeetingFile: URL? { fileStore?.fileURL }
    var openMeetingID: UUID? { currentSession?.id }

    /// Anything still running could write into the meeting that is being opened.
    var canSwitchMeeting: Bool { asrState == .idle && !isSummarizing && !isClosingResources }

    /// At launch: a meeting without an end time means the app died during it. It
    /// is already kept, so one line, once, is enough. A second window runs this too,
    /// and a live meeting must not be mistaken for an interrupted one.
    func reportInterruptedMeeting() async {
        guard asrState == .idle, currentSession == nil, let history else { return }
        let latest = await Task.detached(priority: .utility) { history.latest() }.value
        guard let latest, latest.session.isActive, asrState == .idle, currentSession == nil else { return }
        let reportedKey = "FlowTranslate.ReportedInterruptedMeeting"
        let id = latest.session.id.uuidString
        guard AppEnvironment.preferences.string(forKey: reportedKey) != id else { return }
        AppEnvironment.preferences.set(id, forKey: reportedKey)
        statusMessage = "上次會議未正常結束，已保留在「紀錄」 The last meeting was interrupted. It is kept in History."
    }

    /// Show a stored meeting, so that Summary and Export work on it as after a meeting.
    func openMeeting(_ item: MeetingListItem) throws {
        guard canSwitchMeeting, let fileStore else { return }
        show(try fileStore.open(item.url))
        statusMessage = "已開啟會議紀錄（\(item.sentenceCount) 句） Opened from History"
    }

    /// `report` also gets the outcome, because History covers the status line.
    func exportMeeting(_ item: MeetingListItem, report: @escaping (StatusLine) -> Void) throws {
        guard let fileStore else { return }
        fileStore.flush()
        export(try fileStore.history.load(item.url), report: report)
    }

    /// To the Trash, so a wrong click can be undone in Finder.
    func deleteMeeting(_ item: MeetingListItem) throws {
        if item.url == openMeetingFile {
            guard canSwitchMeeting else { return }
            fileStore?.close()
            show(nil)
            statusMessage = "待命 Idle"
        }
        try FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
    }

    private func show(_ record: MeetingRecord?) {
        currentSession = record?.session
        // Reading starts at the top, not at the end like a live meeting.
        follow = TranscriptFollow(isFollowing: record == nil)
        lines = (record?.segments ?? []).map { segment in
            CaptionLine(id: segment.id, english: segment.sourceText, chinese: segment.translatedText,
                        source: segment.source, timestamp: segment.createdAt,
                        speakerLabel: segment.speakerLabel)
        }
        showSummary(english: record?.summaryEnglish, chinese: record?.summaryChinese)
    }

    // MARK: - Transcript scrolling

    func transcriptScrolled(distanceToEnd: Double) {
        var next = follow
        next.userScrolled(distanceToEnd: distanceToEnd)
        if next != follow { follow = next }
    }

    func followLatest() { follow.jumpToLatest() }

    // MARK: - Termination

    /// Called from `applicationShouldTerminate` (Cmd+Q, logout, shutdown): make
    /// the transcript durable before the process dies. Await the same stop/drain
    /// as the Stop button before flushing and replying to the OS.
    func prepareForTermination() async {
        terminationRequested = true
        await beginClosingResources().value
    }

    /// Download every model now (ASR variant, Silero VAD, Qwen, and the pyannote
    /// diarization pair when that setting is on), with progress.
    /// Idle-only: running this concurrently with a meeting's `loadModels` would
    /// double-download the same ASR variant into the same directory.
    func downloadAllModels() async {
        guard !isClosingResources, !isDownloadingModels, asrState == .idle else { return }
        guard await NetworkCheck.isOnline() else {
            statusMessage = .problem("目前離線，無法下載模型，請連上網路後再試 Offline. Connect, then try again.")
            return
        }
        guard !isClosingResources, !controlWindowClosed, !isDownloadingModels,
              asrState == .idle else { return }
        isDownloadingModels = true
        showModelDownloadPrompt = false
        statusMessage = "下載模型中 Downloading models…"
        prefetchQwen()
        asr.currentLanguage = settings.firstLanguage
        asr.onLoadProgress = { [weak self] p in
            Task { @MainActor in self?.statusMessage = "下載語音模型 Downloading the speech model… \(Int(p * 100))%" }
        }
        var failure = ""
        do {
            try await asr.loadModels(tier: settings.asrTier)
            clearMissingVariantNote()
        } catch {
            Self.log.error("Speech model download failed: \(String(reflecting: error), privacy: .public)")
            failure = ": " + Self.humanizeError(error)
        }
        _ = await asr.prefetchVAD()
        if settings.diarizationEnabled { await asr.prefetchSpeakerModels() }
        await qwenPrefetchTask?.value
        isDownloadingModels = false
        prepareForCaptions(refresh: true)
        statusMessage = missingModels.isEmpty
            ? "模型已就緒 Models ready"
            : .problem("部分模型未下載，請檢查網路再試 Some models are missing. Check the network and try again\(failure)")
    }

    /// Delete private models + app data, remove the app's privacy (TCC)
    /// entries so a reinstall prompts fresh instead of hitting a stale toggle,
    /// move the app to the Trash, and quit.
    func uninstall() {
        guard !AppEnvironment.isUIFixture else { return }
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // FluidAudio is shared with other apps. Uninstall must not remove its
        // ASR/VAD/speaker cache or unrelated models owned by another project.
        try? fm.removeItem(at: appSupport.appendingPathComponent("FlowTranslate", isDirectory: true))
        if let bundleId = Bundle.main.bundleIdentifier {
            // Core ML keeps the compiled models there, more than 1 GB for each variant.
            let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            try? fm.removeItem(at: caches.appendingPathComponent(bundleId, isDirectory: true))
            UserDefaults.standard.removePersistentDomain(forName: bundleId)
        } else {
            UserDefaults.standard.removeObject(forKey: "FlowTranslate.CaptionSettings")
        }
        Permissions.resetPrivacyPermissions()
        try? fm.trashItem(at: Bundle.main.bundleURL, resultingItemURL: nil)
        AppDelegate.requestTermination()
    }

    /// Manually clear this app's privacy entries — Microphone, Screen Recording
    /// and Accessibility (Settings → Maintenance). Fixes the
    /// stale-permission state after replacing the app with a new build: the
    /// Privacy toggle looks ON but capture fails until the old entry is removed.
    /// Stops active sources first, since their grants are being revoked.
    @discardableResult
    func resetPrivacyPermissions(services: [String]? = nil) async -> Permissions.ResetReport {
        if let task = permissionResetTask { return await task.value }
        isResettingPermissions = true
        let resetsMic = services?.contains("Microphone") ?? true
        let resetsSystem = services?.contains("ScreenCapture") ?? true
        if resetsMic { sourceGenerations[.microphone, default: 0] &+= 1 }
        if resetsSystem { sourceGenerations[.system, default: 0] &+= 1 }
        let task = Task { [self] in
            if asrState == .loading { cancelRecognitionStartup() }
            // A dictation may own the microphone while micEnabled is false.
            // Return its lease before disabling capture, without calling the
            // user toggles (which intentionally reject changes during dictation).
            await drainPromptWorkloads()
            await endMeeting()
            // Unpicked too, because only flipping a switch may ask for permission again.
            if resetsMic {
                closeSource(.microphone)
                settings.captureMicrophone = false
            }
            if resetsSystem {
                closeSource(.system)
                settings.captureSystemAudio = false
            }
            let report = AppEnvironment.isUIFixture
                ? Permissions.ResetReport()
                : Permissions.resetPrivacyPermissions(services: services)
            statusMessage = report.isCompleteSuccess ? "\(report.summary)" : .problem(report.summary)
            return report
        }
        permissionResetTask = task
        // Returned as well as posted to the status line: the caller is a sheet
        // that stays open, and the status line is on the window behind it.
        let report = await task.value
        permissionResetTask = nil
        isResettingPermissions = false
        return report
    }

    @Published private(set) var isResettingPermissions = false
    private var permissionResetTask: Task<Permissions.ResetReport, Never>?
    private var sourceGenerations: [AudioSourceType: UInt64] = [:]

    /// Every Stop/window-close/Quit caller awaits the same completion.
    private let meetingStop = MeetingStopCoordinator()

    func endMeeting() async {
        if asrState == .loading {
            cancelRecognitionStartup()
            statusMessage = "已取消準備 Cancelled"
            return
        }
        guard asrState.isMeetingActive || meetingStop.isRunning else { return }
        // Quit and a closed window do not wait for a model.
        if isClosingResources, !asr.isWarm { discardUntranscribed() }
        await meetingStop.run { [self] in await finishMeeting() }
    }

    /// End now, without what was said before the speech model was ready.
    func discardUntranscribed() {
        guard isCatchingUp else { return }
        isCatchingUp = false
        // Keeps the running load, so the next Start does not begin a second one.
        asr.cancelStream(keepModelsResident: true)
    }

    private func finishMeeting() async {
        let startedCold = !asr.isWarm && asr.modelLoadFailure == nil
        isStopping = true
        isCatchingUp = startedCold
        defer { isStopping = false }
        closeSources()
        statusMessage = "結束中… Stopping"
        refreshWarmingState()
        // Includes pending cold-start audio, final decoding and delivery on the
        // MainActor. Keep the session active until the last event is stored.
        asr.stopStream(keepModelsResident: true)
        if isClosingResources { discardUntranscribed() }
        await asr.drain()
        let isDiscarded = startedCold && !isCatchingUp
        isCatchingUp = false
        let modelLoadFailed = asr.modelLoadFailure != nil
        acceptingCorrections = false
        // The ASR's last final can just have queued a translation. Complete
        // accepted final sentences instead of cancelling them during unload.
        // New live audio has stopped, so this cannot grow without bound.
        if translationMethod == .mlx {
            statusMessage = "完成最後翻譯中… Finishing translations"
            while !mlxQueue.isEmpty || !inflightTranslations.isEmpty {
                pumpMLXQueue()
                let tasks = Array(inflightTranslations.values)
                guard !tasks.isEmpty else { break } // backend changed/unavailable
                for task in tasks { await task.value }
            }
        } else {
            await waitForAppleTranslations()
        }
        // Stop accepting new work first, so nothing can be queued behind the
        // drain that `releaseQwen()` performs before it frees the model.
        acceptingTranslations = false
        await releaseQwen()       // drains both queues, then frees the model
        store.endSession()
        currentSession?.endedAt = Date()
        asrState = .idle
        interimText = ""
        interimChinese = ""
        resetLiveCaptionState()
        // Pinned text is being read. It goes when it is unpinned or at the next Start.
        if !overlay.model.isPinned { overlay.model.clear() }
        prepareForCaptions()
        if settings.autoCloseOverlayOnStop { overlayOn = false }   // opt-in (Settings)
        // Keep `lines` (the transcript) so it can be summarized / exported on demand.
        if modelLoadFailed {
            statusMessage = .problem("語音模型載入失敗，剛才說的話沒有辨識，可按「開始」重試 "
                + "The speech model failed to load, so what was said is not transcribed. Press Start to try again.")
        } else {
            statusMessage = switch (isDiscarded, lines.isEmpty) {
            case (true, true): "已放棄，剛才說的話沒有辨識 Discarded. What was said is not transcribed."
            case (true, false): "已放棄，其餘的話沒有辨識 Discarded. The rest of what was said is not transcribed."
            case (false, true): "已結束，沒有聽到說話 Done. No speech was heard."
            case (false, false): "已結束，可按「摘要」產生摘要 Done. Press Summary for a summary."
            }
        }
    }

    /// A translation not back within five seconds of being asked for has failed.
    /// The translator lives in the window, so nothing can arrive once that is closed.
    private func waitForAppleTranslations() async {
        defer { awaitingApple.removeAll() }
        if !awaitingApple.isEmpty { statusMessage = "完成最後翻譯中… Finishing translations" }
        while !controlWindowClosed, awaitingApple.values.contains(where: { $0.asked.duration(to: .now) < .seconds(5) }) {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
        }
    }

    /// Whether a finished-meeting transcript is available to summarize on demand
    /// (drives the Summary button: only after a meeting has ended, with content).
    var canSummarize: Bool {
        // The prompt features hold the same Qwen host, and summarizing while one is
        // generating would unload the container mid-flight.
        guard !isClosingResources, asrState == .idle, !isSummarizing, currentSession != nil, !lines.isEmpty
        else { return false }
        return !busyPromptWorkloads
    }

    /// Manually generate the bilingual summary for the just-ended meeting. Loads the
    /// Qwen model on demand and frees it afterwards, so the heavy summary never runs
    /// (and never slows a new real-time session) unless the user asks for it.
    func generateSummary() async {
        guard canSummarize else { return }
        isSummarizing = true
        let task = Task { [self] in await runSummary() }
        summaryTask = task
        await task.value
    }

    private var summaryTask: Task<Void, Never>?

    private func runSummary() async {
        defer {
            summaryTask = nil
            isSummarizing = false
            prepareForCaptions(refresh: true)
        }
        asr.releaseModels()       // summary needs memory; idle meetings reuse ASR weights
        captionPrewarmInProgress = false
        statusMessage = "產生摘要中 Generating the summary…"
        await summarize()
        if !isClosingResources { await releaseQwen(summaryFinished: true) }
        guard !Task.isCancelled else { return }
        // Honest completion status: `summarize()` can fail on both backends.
        statusMessage = summaryText.isEmpty
            ? .problem("摘要失敗，請再試一次 The summary failed, please try again")
            : "摘要完成 Summary ready"
    }

    private func summarize() async {
        guard let session = currentSession else { return }
        var pair: (english: Summary, chinese: Summary)?
        do {
            // Make sure the at-Start disk prefetch finished so the summarizer loads
            // from cache instead of starting its own concurrent download.
            if let prefetch = qwenPrefetchTask {
                _ = await CancellableTaskWait.wait(for: prefetch)
            }
            try Task.checkCancellation()
            pair = try await mlxSummarizer.summarizeBilingual(session: session, segments: store.segments) { p in
                Task { @MainActor in self.statusMessage = "產生摘要中 Generating the summary… \(Int(p * 100))%" }
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            // MLX unavailable (offline / first-run download failed / low memory):
            // fall back to the on-device extractive summary so the user still gets one.
            Self.log.error("Qwen summary failed: \(String(reflecting: error), privacy: .public)")
            modelStatus = .problem("Qwen 無法產生摘要，改用較簡單的內建摘要 Qwen could not summarize, so this is the simpler built-in summary")
            pair = try? await fallbackSummarizer.summarizeBilingual(session: session, segments: store.segments, progress: nil)
        }

        guard let pair, !Task.isCancelled else { return }
        showSummary(english: pair.english, chinese: pair.chinese)
        fileStore?.saveSummary(english: pair.english, chinese: pair.chinese)
    }

    /// Show English and Traditional Chinese as separate sections.
    private func showSummary(english: Summary?, chinese: Summary?) {
        lastSummaryEN = english
        lastSummaryZH = chinese
        summaryText = [english.map { "🇬🇧 English\n" + Self.renderSummary($0) },
                       chinese.map { "🇹🇼 繁體中文\n" + Self.renderSummary($0) }]
            .compactMap(\.self).joined(separator: "\n\n")
    }

    /// Render a single-language summary as a readable text block.
    private static func renderSummary(_ s: Summary) -> String {
        var text = s.overview
        if !s.keyPoints.isEmpty {
            text += "\n\n重點 Key Points:\n• " + s.keyPoints.joined(separator: "\n• ")
        }
        if !s.decisions.isEmpty {
            text += "\n\n決議／結論 Decisions:\n• " + s.decisions.joined(separator: "\n• ")
        }
        if !s.actionItems.isEmpty {
            text += "\n\n待辦／後續 Action Items:\n• " + s.actionItems.map { item -> String in
                var line = item.text
                if let o = item.owner { line += "（\(o)）" }
                if let d = item.due { line += "［\(d)］" }
                return line
            }.joined(separator: "\n• ")
        }
        if !s.qa.isEmpty {
            text += "\n\nQ&A:\n" + s.qa.map { "• Q: \($0.question)\n  A: \($0.answer)" }.joined(separator: "\n")
        }
        if !s.glossary.isEmpty {
            text += "\n\n名詞 Glossary:\n• " + s.glossary.map { "\($0.term): \($0.definition)" }.joined(separator: "\n• ")
        }
        return text
    }

    // MARK: - Overlay

    func toggleOverlay() { overlayOn.toggle() }   // didSet on overlayOn shows/hides

    // MARK: - Window lifecycle

    private weak var boundWindow: NSWindow?
    private let controlWindows = NSHashTable<NSWindow>.weakObjects()
    private var windowCloseObserver: NSObjectProtocol?
    private var controlWindowClosed = false
    private var terminationRequested = false
    private var closeResourcesTask: Task<Void, Never>?
    private var isClosingResources: Bool { terminationRequested || closeResourcesTask != nil }

    var audioSourcesLocked: Bool { isClosingResources || busyPromptWorkloads || isResettingPermissions }

    /// Capture the presenting window once. NSApp.mainWindow can become the
    /// sheet itself, causing its dimensions to shrink on subsequent refreshes.
    var settingsPresentationSize: CGSize {
        let available = boundWindow?.contentLayoutRect.size
            ?? NSScreen.main?.visibleFrame.size ?? CGSize(width: 640, height: 740)
        return CGSize(width: min(560, max(320, available.width - 40)),
                      height: min(660, max(320, available.height - 40)))
    }

    /// Observe the main control window's close so that closing it stops capturing and
    /// hides the overlay (the app stays running for a quick reopen). Filtered to the
    /// exact window, so closing the Settings sheet doesn't trigger it.
    func bindMainWindow(_ window: NSWindow?) {
        guard let window, !controlWindows.contains(window),
              !controlWindowClosed || window.isVisible else { return }
        let reopening = controlWindowClosed
        controlWindowClosed = false
        boundWindow = window
        controlWindows.add(window)
        if let visible = window.screen?.visibleFrame {
            var frame = window.frame
            frame.size.width = min(frame.width, visible.width)
            frame.size.height = min(frame.height, visible.height)
            frame.origin.x = max(visible.minX, min(frame.minX, visible.maxX - frame.width))
            frame.origin.y = max(visible.minY, min(frame.minY, visible.maxY - frame.height))
            if frame != window.frame { window.setFrame(frame, display: true) }
        }
        if windowCloseObserver == nil {
            windowCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: nil, queue: .main
            ) { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let self, let closing = notification.object as? NSWindow,
                          self.controlWindows.contains(closing) else { return }
                    self.controlWindows.remove(closing)
                    if self.boundWindow === closing { self.boundWindow = self.controlWindows.anyObject }
                    if self.controlWindows.count == 0 { self.handleWindowClosed() }
                }
            }
        }
        if reopening { prepareForCaptions(refresh: true) }
    }

    private func handleWindowClosed() {
        controlWindowClosed = true
        boundWindow = nil
        _ = beginClosingResources()
    }

    private func beginClosingResources() -> Task<Void, Never> {
        if let closeResourcesTask { return closeResourcesTask }
        overlayOn = false
        captionPrewarmInProgress = false
        summaryTask?.cancel()
        closeSources()

        let task = Task { [self] in
            await endMeeting()
            await summaryTask?.value
            acceptingTranslations = false
            acceptingCorrections = false
            await releaseQwen()
            // A dictation lease may restore a previously enabled mic as it drains.
            for source in AudioSourceType.allCases { router.disable(source) }
            asr.releaseModels()
            (store as? FileTranscriptStore)?.flush()
            Self.log.notice("Control resources released: ASR resident=\(self.asr.isWarm), Qwen resident=\(self.qwenHost.isLoaded), active sources=\(self.router.activeSources.count)")
            closeResourcesTask = nil
            prepareForCaptions(refresh: true)
        }
        closeResourcesTask = task
        return task
    }

    // MARK: - Export

    private static func fileExtension(_ format: ExportFormat) -> String {
        switch format {
        case .markdown:  return "md"
        case .plainText: return "txt"
        case .srt:       return "srt"
        case .vtt:       return "vtt"
        case .json:      return "json"
        }
    }

    /// Export the transcript. The format follows the extension the user picks in
    /// the save panel, so all five `TranscriptExporter` produces are reachable.
    func exportTranscript() {
        guard let session = currentSession else { return }
        export(MeetingRecord(session: session, segments: store.segments,
                             summaryEnglish: lastSummaryEN, summaryChinese: lastSummaryZH))
    }

    private func export(_ record: MeetingRecord, report: @escaping (StatusLine) -> Void = { _ in }) {
        let panel = NSSavePanel()
        let stamp = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd-HHmm"; return f.string(from: record.session.startedAt) }()
        panel.nameFieldStringValue = "FlowTranslate-\(stamp).md"
        panel.canCreateDirectories = true
        panel.title = "匯出逐字稿 Export transcript"
        panel.message = "副檔名決定格式 The extension picks the format: "
            + ExportFormat.allCases.map(Self.fileExtension).joined(separator: " · ")
        panel.allowedContentTypes = ExportFormat.allCases.compactMap {
            UTType(filenameExtension: Self.fileExtension($0))
        }
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            // Map the chosen extension back to a format; anything unexpected
            // falls back to Markdown rather than failing the export.
            let chosen = url.pathExtension.lowercased()
            let format = ExportFormat.allCases.first { Self.fileExtension($0) == chosen } ?? .markdown
            do {
                let data = try TranscriptExporter().exportBilingual(
                    session: record.session, segments: record.segments,
                    chinese: record.summaryChinese, english: record.summaryEnglish, format: format)
                try data.write(to: url)
                self.statusMessage = "已匯出 Exported: \(url.lastPathComponent)"
            } catch {
                Self.log.error("export failed: \(String(reflecting: error), privacy: .public)")
                self.statusMessage = .problem("匯出失敗，請換一個位置再試 Not exported. Try another folder.")
            }
            report(self.statusMessage)
        }
    }

    // MARK: - Audio sources

    /// Off while a change could race the start or the stop of a meeting.
    var canToggleSources: Bool {
        !audioSourcesLocked && asrState != .loading && !isStopping && !captionModelLoadFailed
    }

    /// Why a chosen source is not being heard right now.
    var closedSourceNote: String {
        asrState.isMeetingActive && canToggleSources
            ? "沒有收音，請重新開關 Not capturing, switch off and on"
            : "按「開始」後收音 Starts with the meeting"
    }

    /// The only place that may raise a permission dialog.
    func toggleSource(_ source: AudioSourceType) async {
        guard canToggleSources else { return }
        if isChosen(source) {
            choose(source, false)
            closeSource(source)
            statusMessage = "\(Self.name(of: source)) 已關閉 Off"
            return
        }
        let token = sourceGenerations[source, default: 0]
        let askedBefore = Permissions.didPromptScreenRecording
        let granted = switch source {
        case .microphone: await Permissions.ensureMicrophone()
        case .system: await Permissions.requestScreenRecordingOnce()
        }
        guard token == sourceGenerations[source, default: 0] else { return }
        guard granted else {
            reportMissingPermission(source, askedBefore: askedBefore)
            return
        }
        choose(source, true)
        if !asrState.isMeetingActive {
            statusMessage = "\(Self.name(of: source))：按「開始」後收音 Starts with the meeting"
        } else if await openSource(source) {
            statusMessage = "\(Self.name(of: source)) 已開啟 On"
        }
    }

    private static func name(of source: AudioSourceType) -> String {
        source == .microphone ? "麥克風 Mic" : "系統聲 System audio"
    }

    private static func permission(for source: AudioSourceType) -> PermissionPane {
        source == .microphone ? .microphone : .screenRecording
    }

    private func isChosen(_ source: AudioSourceType) -> Bool {
        source == .microphone ? settings.captureMicrophone : settings.captureSystemAudio
    }

    private func choose(_ source: AudioSourceType, _ chosen: Bool) {
        switch source {
        case .microphone: settings.captureMicrophone = chosen
        case .system: settings.captureSystemAudio = chosen
        }
    }

    /// Offered, not opened: going to System Settings is the user's decision.
    private func reportMissingPermission(_ source: AudioSourceType, askedBefore: Bool = false) {
        switch source {
        case .microphone where Permissions.microphoneStatus == .notDetermined:
            statusMessage = .problem("麥克風尚未授權，請把開關關掉再打開 Mic is not allowed yet: switch it off and on to be asked")
        case .microphone:
            statusMessage = .problem("沒有麥克風權限，請在設定中允許 The microphone is not allowed. Allow it in Settings.")
            statusAction = .microphone
        case .system:
            statusMessage = .problem(Permissions.screenRecordingHint(askedBefore: askedBefore))
            statusAction = .screenRecording
        }
    }

    /// Returns whether the source is open. Never asks for permission.
    private func openSource(_ source: AudioSourceType) async -> Bool {
        let token = sourceGenerations[source, default: 0]
        do {
            try await router.enable(source)
            guard token == sourceGenerations[source, default: 0] else { return false }
            setSource(source, open: true)
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard token == sourceGenerations[source, default: 0] else { return false }
            statusMessage = .problem("\(Self.name(of: source)): \(error.localizedDescription)")
            if source == .system { statusAction = .screenRecording }
            return false
        }
    }

    private func closeSource(_ source: AudioSourceType) {
        sourceGenerations[source, default: 0] &+= 1
        router.disable(source)
        setSource(source, open: false)
    }

    private func closeSources() { AudioSourceType.allCases.forEach(closeSource) }

    private func setSource(_ source: AudioSourceType, open: Bool) {
        switch source {
        case .microphone:
            micEnabled = open
            if !open { levels.mic = 0 }
        case .system:
            systemEnabled = open
            echoLock.withLock { systemSourceOn = open }
            if !open { levels.system = 0 }
        }
    }

    /// macOS ended a capture. Reopen it once, unless the user stopped it from the
    /// menu bar. Three times within 30 seconds means the device is not coming back.
    private func sourceStopped(_ source: AudioSourceType, byUser: Bool) async {
        guard !router.activeSources.contains(source) else { return }
        setSource(source, open: false)
        guard asrState != .idle, !isStopping else { return }
        let token = sourceGenerations[source, default: 0]
        let recent = (reopenedAt[source] ?? []).filter { $0.duration(to: .now) < .seconds(30) }
        if !byUser, recent.count < 3 {
            reopenedAt[source] = recent + [.now]
            // A device that just appeared needs a moment before it reports a format.
            try? await Task.sleep(for: .milliseconds(500))
            guard token == sourceGenerations[source, default: 0] else { return }
            if await openSource(source) { return }
            guard token == sourceGenerations[source, default: 0] else { return }
        }
        statusMessage = .problem("音訊來源中斷：\(Self.name(of: source))，請重新開關 Audio source stopped. Switch it off and on.")
    }

    private var reopenedAt: [AudioSourceType: [ContinuousClock.Instant]] = [:]

    /// Listening needs something to listen to.
    var hasNoSource: Bool { asrState == .listening && !isStopping && !micEnabled && !systemEnabled }

    private func syncOverlayState() {
        overlay.model.listenState = captionModelLoadFailed ? .failed
            : hasNoSource ? .noSource : asrState.overlayListenState
    }

    private func updateLevel(_ source: AudioSourceType, _ rms: Float) {
        switch source {
        case .microphone: levels.mic = rms
        case .system: levels.system = rms
        }
    }

    // MARK: - Session bookkeeping

    private var currentSession: Session?

    private var fixtureReplay: Task<Void, Never>?

    /// Exercise the real transcript and overlay views without capture, model
    /// loading or production data. Available only in isolated fixture bundles.
    func replayCaptionUIFixture() {
        guard AppEnvironment.isUIFixture else { return }
        fixtureReplay?.cancel()
        summaryText = ""
        lines = (1...100).map { index in
            CaptionLine(id: UUID(), english: "Sentence \(index): bilingual caption replay.",
                        chinese: "第 \(index) 句：雙語字幕版面測試。")
        }
        overlayOn = true
        overlay.model.clear()
        fixtureReplay = Task { [weak self] in
            for index in 101...110 {
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                guard let self else { return }
                self.lines.append(CaptionLine(id: UUID(), english: "LATEST \(index): automatically following new captions.",
                                              chinese: "最新第 \(index) 句：字幕應自動捲到這裡。"))
            }
            for index in 1...8 {
                guard let self else { return }
                let id = UUID()
                self.overlay.model.applyInterim(id: id, source: .system,
                                               english: "Live sentence \(index)", chinese: "即時字幕第 \(index) 句",
                                               expectsTranslation: true)
                do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
                self.overlay.model.applyCommit(id: id, source: .system, english: "Final sentence \(index)",
                                              expectsTranslation: true)
                self.overlay.model.applyTranslation(id: id, text: "完整字幕第 \(index) 句")
            }
        }
    }
}
