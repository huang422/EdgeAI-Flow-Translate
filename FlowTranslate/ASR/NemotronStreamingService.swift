import AVFoundation
import CoreML
import FluidAudio
import FlowTranslateCore
import OSLog

/// What the speech model is busy with, so the UI can say why captions wait.
public enum ModelStage: Sendable {
    case idle
    /// An abandoned load is still running: Core ML loads one model at a time and cannot stop.
    case waiting
    /// First load of this variant since a macOS update, so nothing is compiled yet.
    case preparing
    case loading
    /// Captions run on the CPU while the Neural Engine version compiles.
    case optimizing
    case ready
}

/// Streaming ASR over FluidAudio's multilingual Nemotron‑3.5 model (CoreML/ANE).
///
/// Key design points:
/// - **One independent pipeline per audio source.** A streaming ASR keeps
///   continuous acoustic state, so feeding system audio and microphone audio into
///   a single model corrupts it (slow / garbled / no output). Each source gets its
///   own `StreamingNemotronMultilingualAsrManager` + Silero VAD + utterance state.
///   The heavy CoreML **weights are shared** between those managers, though: the
///   per-stream state (encoder state, caches, prediction buffers) is what must be
///   private, not the ~633 MB of read-only weights.
/// - **Memory policy.** The downloaded variant is cached on disk (no re-download),
///   and shared weights are reused between meetings. A summary or a changed
///   variant releases them (16 GB budget). Incoming audio is kept during a cold
///   load and replayed. `isWarm` + `onModelStage` let the UI show an honest
///   "model loading" state meanwhile.
/// - **Load order.** Core ML runs one load at a time per process, and a cold Neural
///   Engine compile takes about 20 s. Captions therefore start on the CPU version,
///   and each source moves to the Neural Engine one at a pause.
/// - **Language:** `setLanguage("en-US" / "sv-SE" / "auto" …)`. `en-US` (and other
///   Latin langs) use the lighter, faster "latin" ship; others/`auto` use the
///   "multilingual" ship. `auto` detects per sentence (mixed-language audio).
public final class NemotronStreamingService: ASRStreaming, @unchecked Sendable {
    private static let modelLog = Logger(subsystem: "dev.flowtranslate.app", category: "ModelStartup")
    public var onEvent: (@MainActor @Sendable (TranscriptEvent) -> Void)?
    private let delivery = TranscriptEventDelivery()
    private var creationTasks: [AudioSourceType: Task<Void, Never>] = [:]
    private var stopTask: Task<Void, Never>?
    private var stopping = false
    private var generation: UInt64 = 0
    private var weightsGeneration: UInt64 = 0
    private var configurationRequest: UInt64 = 0

    /// First-caption language hint (Nemotron locale, e.g. "en-US", or "auto").
    public var currentLanguage: String = SupportedASRLanguages.default

    /// What the system audio is (video vs. live meeting speech). Applied to each
    /// source pipeline at start/resume; the microphone always uses the meeting
    /// profile (see `SegmentationTuning.forSource`).
    public var scenario: CaptureScenario = .video

    /// Reports model load/download progress (0…1) during `loadModels`.
    public var onLoadProgress: ((Double) -> Void)?

    /// Called with an error message if the Silero VAD model fails to load. The
    /// pipeline still runs (silence in the text ends an utterance) but the caller should warn.
    public var onVadUnavailable: ((String) -> Void)?

    /// Called on every step from loading to ready. Read `modelStage` for the latest.
    public var onModelStage: ((ModelStage) -> Void)?

    /// Called with the audio time at which a source moved to the Neural Engine.
    var onModelSwitch: ((AudioSourceType, TimeInterval) -> Void)?

    /// Enables pyannote/speaker-diarization-3.1 for each active audio source.
    public var diarizationEnabled = false

    /// Reports pyannote/WeSpeaker download progress (0...1).
    public var onDiarizationLoadProgress: ((Double) -> Void)?

    /// Reports a recoverable diarization failure. ASR continues without labels.
    public var onDiarizationUnavailable: ((String) -> Void)?

    /// Called every time old audio is dropped because more than 30 s of it was waiting.
    public var onAudioLost: (() -> Void)?

    private var variantDir: URL?
    private var loadedKey: String?        // "<language>|<tier>" currently downloaded
    private var pipelines: [AudioSourceType: SourceASR] = [:]
    private var creating: Set<AudioSourceType> = []
    /// True once at least one streaming model is resident in memory (the warm
    /// preload or a pipeline load finished). Drives the UI's "warming" state so
    /// it can show an honest "model loading" instead of a premature "Listening".
    private var warm = false
    private var sharedLoadFailure: String?
    /// How readily the diarizer splits one voice into two. Applied on the next
    /// `loadModels`, like every other segmentation setting.
    public var diarizationSensitivity: DiarizationSensitivity = .balanced

    /// pyannote/WeSpeaker tuning.
    ///
    /// The two failure modes pull in opposite directions — over-segmentation
    /// ("two people, four speakers") and under-segmentation — so every value here
    /// stays at the library's default rather than half of it:
    ///
    /// - `minSpeechDuration: 1.0` gates *creating* a speaker. Half a second does
    ///   not produce a stable WeSpeaker embedding, and one that lands far from
    ///   everything mints a brand-new person. At 1.0 a segment that short returns
    ///   no speaker and inherits the previous label (`SpeakerContinuity`).
    /// - `minEmbeddingUpdateDuration: 2.0` so only substantial speech moves a
    ///   stored centroid. Letting second-long fragments drag it makes an
    ///   established speaker drift out from under their own later segments.
    /// - `chunkDuration: 10.0`, because pyannote 3.1's segmentation model is
    ///   trained on 10-second windows and halving that halves the context it has
    ///   for deciding where one voice stops and another starts.
    /// - `clusteringThreshold` comes from the sensitivity setting, because no
    ///   single value serves both rooms. FluidAudio derives the speaker-assignment
    ///   threshold from it, and its 0.7 default yields 0.84 — 29% looser than the
    ///   0.65 `SpeakerManager` documents, which crowds five voices into two.
    private var diarizerConfig: DiarizerConfig {
        DiarizerConfig(
            clusteringThreshold: diarizationSensitivity.clusteringThreshold,
            minSpeechDuration: 1.0,
            minEmbeddingUpdateDuration: 2.0,
            chunkDuration: 10.0)
    }
    private var diarizerModels: DiarizerModels?
    private var speakerTask: Task<Void, Never>?
    private var wantsSpeakers = false
    /// One voice detector for every source: the stream state travels with each call.
    private var vad: VadManager?
    /// Audio captured while a source's pipeline is still being created, replayed once ready.
    private var pendingAudio: [AudioSourceType: AudioBacklog] = [:]
    /// Background-preloaded CoreML weights, shared by every source's manager — so
    /// running mic + system audio together costs one copy of the model, not two.
    private var sharedTask: Task<SharedNemotronMultilingualModels?, Never>?
    /// Neural Engine weights that arrived after the CPU ones went into use.
    private var upgradedWeights: SharedNemotronMultilingualModels?
    // Core ML may finish a cancelled load before returning. The next variant
    // waits for that native work without blocking Start or keeping old weights.
    private var nativeLoadFence: Task<Void, Never>?
    private var stage = ModelStage.idle
    private var running = false
    private let lock = NSLock()

    /// Long enough for a cached Neural Engine load, which then needs no switch.
    private static let neuralEngineGrace: Duration = .milliseconds(600)

    public typealias SharedLoader =
        @Sendable (URL, MLComputeUnits) async throws -> SharedNemotronMultilingualModels
    private let sharedLoader: SharedLoader
    private let record: VariantRecord

    public init(sharedLoader: @escaping SharedLoader = { directory, units in
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        return try await StreamingNemotronMultilingualAsrManager.preloadShared(
            from: directory, configuration: configuration)
    }, defaults: UserDefaults = .standard) {
        self.sharedLoader = sharedLoader
        record = VariantRecord(defaults: defaults)
    }

    /// Whether at least one streaming model is loaded in memory. When `false`
    /// right after `startStream()`, the first captions will lag behind by the
    /// model-load time. Audio buffering during that load is bounded.
    public var isWarm: Bool { lock.withLock { warm } }
    public var modelStage: ModelStage { lock.withLock { stage } }
    public var modelLoadFailure: String? { lock.withLock { sharedLoadFailure } }

    // MARK: - ASRStreaming

    /// Ensure the model for the current language + tier is downloaded and valid
    /// (re-downloads a partial/corrupt cache). Fast when already cached. The model
    /// is loaded into memory lazily on first audio. No-op if already prepared.
    public func loadModels(tier: String) async throws {
        let request = lock.withLock { configurationRequest &+= 1; return configurationRequest }
        let language = currentLanguage
        await waitForStopUnlessCancelled()
        try Task.checkCancellation()
        guard lock.withLock({ configurationRequest == request }) else { throw CancellationError() }
        let key = "\(language)|\(tier)"
        if lock.withLock({ loadedKey == key && variantDir != nil }) { return }

        // Only DOWNLOAD here (fast when cached). The model is loaded into memory
        // behind Start, while incoming audio is buffered, so Start stays responsive.
        let directory = try await ensureVariant(lang: language, chunkMs: Self.chunkMs(for: tier))
        try Task.checkCancellation()
        guard selectVariant(directory: directory, key: key, request: request) else { throw CancellationError() }
        onLoadProgress?(1.0)
    }

    // MARK: - Speaker models

    /// Nil when no speaker names are wanted or the models are already here.
    private func speakerLoad() -> Task<Void, Never>? {
        lock.withLock {
            guard wantsSpeakers, diarizerModels == nil else { return nil }
            if let speakerTask { return speakerTask }
            let load = Task { [weak self] () -> Void in await self?.loadSpeakers() }
            speakerTask = load
            return load
        }
    }

    /// Optional, so captions never wait for it and a failure only costs the names.
    private func loadSpeakers() async {
        // FluidAudio reports progress for files that are already on disk too.
        let isDownload = !Self.diarizationModelPresent
        let progress: DownloadUtils.ProgressHandler = { [weak self] p in
            if isDownload { self?.onDiarizationLoadProgress?(p.fractionCompleted) }
        }
        do {
            let models = try await DiarizerModels.downloadIfNeeded(progressHandler: progress)
            let active = lock.withLock { () -> [SourceASR] in
                guard !Task.isCancelled else { return [] }
                diarizerModels = models
                speakerTask = nil
                return Array(pipelines.values)
            }
            for pipeline in active { pipeline.attachSpeakers(models, config: diarizerConfig) }
            // The first pass is slow, and the first sentence should not wait for it. Not
            // awaited, because the Neural Engine load waits for this function.
            Task.detached(priority: .utility) {
                let silence = [Float](repeating: 0, count: 160_000)
                let warmUp = DiarizerManager()
                warmUp.initialize(models: models)
                _ = try? warmUp.performCompleteDiarization(silence)
                _ = try? warmUp.extractSpeakerEmbedding(from: silence)
            }
        } catch {
            guard lock.withLock({
                guard !Task.isCancelled else { return false }
                speakerTask = nil
                return true
            }) else { return }
            onDiarizationUnavailable?(error.localizedDescription)
        }
    }

    /// Behind the recognizer, so that a cold start shows captions first and names later.
    private func loadSpeakersAfterWeights() {
        let weights = lock.withLock { sharedTask }
        Task { [weak self] in
            guard await weights?.value != nil else { return }
            await self?.speakerLoad()?.value
        }
    }

    /// Caller holds `lock`.
    private func dropSpeakersLocked() {
        speakerTask?.cancel()
        speakerTask = nil
        Self.freeInBackground(&diarizerModels)
    }

    /// Core ML frees a Neural Engine model only after a running compile, up to 20 s. Quit and
    /// the main thread must not wait for that.
    private static func freeInBackground<Model>(_ model: inout Model?) {
        let last = LastReference(model)
        model = nil
        Task.detached { last.model = nil }
    }

    private final class LastReference<Model>: @unchecked Sendable {
        var model: Model?
        init(_ model: Model?) { self.model = model }
    }

    // MARK: - Recognizer weights

    /// Load the weights in the background now, so they're ready by the time the
    /// user speaks (overlaps the multi-second load with user prep → less
    /// first-caption delay). Every source that needs a pipeline shares them.
    private func startBackgroundPreload() {
        lock.withLock {
            if sharedLoadFailure != nil {
                weightsGeneration &+= 1
                sharedLoadFailure = nil
                sharedTask = nil
            }
            guard sharedTask == nil, pipelines.isEmpty else { return }
            _ = sharedLoadLocked()
        }
    }

    /// Called under `lock`, so all sources and presets use one native loader.
    private func sharedLoadLocked() -> Task<SharedNemotronMultilingualModels?, Never> {
        if let sharedTask { return sharedTask }
        let previous = nativeLoadFence
        let token = weightsGeneration
        let load = Task { [weak self] () -> SharedNemotronMultilingualModels? in
            if let previous {
                self?.report(.waiting, for: token)
                await previous.value
            }
            guard !Task.isCancelled else { return nil }
            return await self?.loadShared()
        }
        sharedTask = load
        stage = previous == nil ? .loading : .waiting
        nativeLoadFence = Task { _ = await load.value }
        return load
    }

    /// Load the CoreML weights once, for every source to share. Respects task
    /// cancellation (a cancelled warm preload stops early instead of finishing a
    /// multi-second CoreML load whose result is discarded).
    private func loadShared() async -> SharedNemotronMultilingualModels? {
        let (directory, token) = lock.withLock { (variantDir, weightsGeneration) }
        guard let dir = directory, !Task.isCancelled else { return nil }
        let began = ContinuousClock.now
        let isFirstLoad = record.neuralEngineRejected(dir) == nil
        Self.modelLog.notice("Core ML weight load started")
        report(isFirstLoad ? .preparing : .loading, for: token)
        var weights: SharedNemotronMultilingualModels
        do {
            weights = try await sharedLoader(dir, .cpuOnly)
        } catch {
            guard !Task.isCancelled else { return nil }
            lock.withLock {
                if weightsGeneration == token { sharedLoadFailure = error.localizedDescription }
            }
            Self.modelLog.error("Core ML weight load failed after \(String(describing: ContinuousClock.now - began), privacy: .public): \(String(reflecting: error), privacy: .public)")
            report(.idle, for: token)
            return nil
        }
        // A preload must not start a download.
        if Self.vadModelPresent || lock.withLock({ running }) { _ = await sharedVAD() }
        guard !Task.isCancelled else { return nil }

        var compile = startNeuralEngineLoad(dir, cpu: weights, token: token)
        // On a first load nothing is cached, so waiting would only delay captions.
        if !isFirstLoad, let load = compile, await CancellableTaskWait.wait(for: load, timeout: Self.neuralEngineGrace) {
            if let native = await load.value { weights = native }
            compile = nil
        }
        // The first step reads the weights from disk, which took up to 3 s.
        _ = try? await NeuralEngineProbe.step(weights)

        guard !Task.isCancelled, lock.withLock({ () -> Bool in
            guard weightsGeneration == token else { return false }
            warm = true
            return true
        }) else { return nil }
        if isFirstLoad, record.neuralEngineRejected(dir) == nil {
            record.save(dir, neuralEngineRejected: false)
        }
        Self.modelLog.notice("Core ML weights ready after \(String(describing: ContinuousClock.now - began), privacy: .public)")
        report(compile == nil ? .ready : .optimizing, for: token)
        if let compile {
            Task { [weak self] in
                let native = await compile.value
                self?.upgrade(to: native, token: token)
            }
        }
        return weights
    }

    /// Goes last: every later Core ML load in this process waits until it ends,
    /// even after a cancel. The fence keeps a second one from piling up behind it.
    private func startNeuralEngineLoad(
        _ dir: URL, cpu: SharedNemotronMultilingualModels, token: UInt64
    ) -> Task<SharedNemotronMultilingualModels?, Never>? {
        let speakers = Self.diarizationModelPresent ? speakerLoad() : nil
        // The larger tiers fall back to the CPU after a 36 s load and then run four times slower.
        guard dir.lastPathComponent == "560ms", record.neuralEngineRejected(dir) != true else { return nil }
        return lock.withLock {
            guard weightsGeneration == token else { return nil }
            let load = Task { [weak self] () -> SharedNemotronMultilingualModels? in
                await speakers?.value
                return await self?.loadNeuralEngine(dir, cpu: cpu, token: token)
            }
            nativeLoadFence = Task { [previous = nativeLoadFence] in
                await previous?.value
                _ = await load.value
            }
            return load
        }
    }

    /// Nil when the load is obsolete or fails, or when Core ML quietly fell back to the CPU.
    private func loadNeuralEngine(
        _ dir: URL, cpu: SharedNemotronMultilingualModels, token: UInt64
    ) async -> SharedNemotronMultilingualModels? {
        let isCurrent = { [self] in lock.withLock { weightsGeneration == token } }
        guard isCurrent() else { return nil }
        let before = NeuralEngineProbe.memory()
        guard let native = try? await sharedLoader(dir, .cpuAndNeuralEngine), isCurrent() else { return nil }
        // Timing alone can blame a busy Mac, so it only confirms missing memory.
        if NeuralEngineProbe.memory() - before > NeuralEngineProbe.minimumGrowth { return native }
        if await NeuralEngineProbe.isFaster(native, than: cpu) { return native }
        record.save(dir, neuralEngineRejected: true)
        return nil
    }

    private func upgrade(to weights: SharedNemotronMultilingualModels?, token: UInt64) {
        if let weights {
            let active = lock.withLock { () -> [SourceASR] in
                guard weightsGeneration == token else { return [] }
                sharedTask = Task { weights }
                upgradedWeights = weights
                return Array(pipelines.values)
            }
            for pipeline in active { pipeline.offer(weights) }
        }
        Self.modelLog.notice("Neural Engine load finished, usable: \(weights != nil)")
        report(.ready, for: token)
    }

    private func report(_ stage: ModelStage, for token: UInt64) {
        guard lock.withLock({ () -> Bool in
            guard weightsGeneration == token else { return false }
            self.stage = stage
            return true
        }) else { return }
        onModelStage?(stage)
    }

    private func sharedVAD() async -> VadManager? {
        if let vad = lock.withLock({ vad }) { return vad }
        let loaded = await SileroEndpointer.loadModel()
        lock.withLock { vad = loaded }
        return loaded
    }

    /// Build + language-configure one streaming manager over the shared weights.
    /// `loadFromShared` adopts the `MLModel` references — which are safe for
    /// concurrent `prediction(from:)` — while giving this manager its own encoder
    /// state, caches and prediction buffers, so the two sources can never corrupt
    /// each other's acoustic state.
    private func makeManager(
        from shared: SharedNemotronMultilingualModels, language: String
    ) async -> StreamingNemotronMultilingualAsrManager? {
        let m = StreamingNemotronMultilingualAsrManager()
        do {
            try await m.loadFromShared(shared)
        } catch {
            return nil
        }
        await m.setLanguage(language)
        // Language lock (P0): when the user picked a SPECIFIC language, seed the
        // decoder with its lang-tag token (Whisper-style forced prefix) so the
        // multilingual model can't drift or mis-detect mid-meeting. "auto" keeps
        // per-sentence detection for mixed-language audio.
        if language != "auto" {
            await m.setForcedPrefix(true)
        }
        return m
    }

    /// Prepare a dictation variant only while idle. A newer preparation or
    /// stream invalidates this request, so a late download cannot reconfigure it.
    public func prewarmVariant(language: String, tier: String) async {
        guard let request = beginIdlePreparation() else { return }
        guard let dir = try? await ensureVariant(
            lang: language, chunkMs: Self.chunkMs(for: tier)
        ) else { return }
        // Files on disk are not the wait: loading the weights takes seconds, and
        // loading them here is what makes the hotkey ready. It is the same shared
        // load every source adopts, so a meeting started afterwards reuses it.
        //
        // `variantDir` and `loadedKey` are written together, to **this** variant.
        // They are one fact in two fields — the files, and the language/tier that
        // `loadModels` compares against.
        guard !Task.isCancelled,
              selectVariant(directory: dir, key: "\(language)|\(tier)", request: request) else { return }
        startBackgroundPreload()
    }

    /// Prepare the selected installed variant without starting capture.
    /// Missing files are handled by the app's download prompt.
    @discardableResult
    func prewarmCachedVariant(language: String, tier: String, speakers: Bool = false) -> Bool {
        let directory = Self.variantDirectory(language: language, tier: tier)
        guard Self.variantComplete(directory), let request = beginIdlePreparation(),
              selectVariant(directory: directory, key: "\(language)|\(tier)", request: request)
        else { return false }
        lock.withLock {
            wantsSpeakers = speakers && Self.diarizationModelPresent
            if !speakers { dropSpeakersLocked() }
        }
        startBackgroundPreload()
        loadSpeakersAfterWeights()
        return true
    }

    private func beginIdlePreparation() -> UInt64? {
        lock.withLock {
            guard !running, !stopping else { return nil }
            configurationRequest &+= 1
            return configurationRequest
        }
    }

    private func selectVariant(directory: URL, key: String, request: UInt64) -> Bool {
        let selection = lock.withLock { () -> (Bool, [SourceASR]) in
            guard configurationRequest == request, !running, !stopping else { return (false, []) }
            // Language selection belongs to each decoder. The on-disk variant
            // identifies the weights shared by languages in the same ship/tier.
            let old = variantDir != directory
                ? removePipelinesLocked(freeingWeights: true) : []
            variantDir = directory
            loadedKey = key
            return (true, old)
        }
        for pipeline in selection.1 { pipeline.stop() }
        return selection.0
    }

    /// Wait until the weights are resident, so a caller can say "ready" honestly.
    ///
    /// `loadModels` only fetches files. A meeting keeps the audio and catches up, but a
    /// dictation is often one sentence long, so its panel shows this wait instead.
    public func warmUpWeights() async {
        startBackgroundPreload()
        let task = lock.withLock { sharedTask }
        if let task, await CancellableTaskWait.wait(for: task), await task.value == nil {
            // A failed load is not a reusable model. Keep an in-progress load
            // on caller cancellation, but let the next attempt retry a failure.
            lock.withLock { if sharedTask == task { sharedTask = nil } }
        }
    }

    private func ensureVariant(lang: String, chunkMs: Int) async throws -> URL {
        let handler: DownloadUtils.ProgressHandler = { [weak self] p in
            self?.onLoadProgress?(0.97 * p.fractionCompleted)
        }
        var dir = try await StreamingNemotronMultilingualAsrManager.downloadVariant(
            languageCode: lang, chunkMs: chunkMs, progressHandler: handler)

        // A previously interrupted download can leave a partial variant (e.g. a
        // stub encoder with no weights). Detect that and re-download cleanly.
        if !Self.variantComplete(dir) {
            try? FileManager.default.removeItem(at: dir)
            dir = try await StreamingNemotronMultilingualAsrManager.downloadVariant(
                languageCode: lang, chunkMs: chunkMs, progressHandler: handler)
        }
        guard Self.variantComplete(dir) else { throw ASRServiceError.modelIncomplete }
        return dir
    }

    /// Whether a downloaded variant has all required files, including a fully
    /// downloaded encoder (the big ~538 MB file that gets cut off mid-download).
    static func variantComplete(_ dir: URL) -> Bool {
        let fm = FileManager.default
        func has(_ p: String) -> Bool { fm.fileExists(atPath: dir.appendingPathComponent(p).path) }
        guard has("metadata.json"), has("tokenizer.json"),
              has("preprocessor.mlmodelc"), has("encoder.mlmodelc") else { return false }
        let weights = dir.appendingPathComponent("encoder.mlmodelc/weights/weight.bin")
        let attrs = try? fm.attributesOfItem(atPath: weights.path)
        let size = (attrs?[.size] as? Int) ?? 0
        return size > 50_000_000   // full encoder ~538 MB; a stub is < 4 KB
    }

    /// FluidAudio's on-disk model root (ASR variants + Silero VAD live here).
    private static var fluidModels: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
    }

    /// Whether the variant for a SPECIFIC language + tier is fully cached.
    /// Another variant on disk proves nothing: after a change of language or tier the
    /// next Start may still need a ~650 MB download, and this check predicts it.
    public static func variantPresent(language: String, tier: String) -> Bool {
        variantComplete(variantDirectory(language: language, tier: tier))
    }

    private static func variantDirectory(language: String, tier: String) -> URL {
        fluidModels
            .appendingPathComponent("nemotron-multilingual", isDirectory: true)
            .appendingPathComponent(shipDirectory(for: language), isDirectory: true)
            .appendingPathComponent("\(chunkMs(for: tier))ms", isDirectory: true)
    }

    /// Mirror of FluidAudio's ship-selection rule (latin vs. multilingual), kept
    /// in sync with `StreamingNemotronMultilingualAsrManager.languageDirectory`.
    static func shipDirectory(for languageCode: String) -> String {
        let c = languageCode.lowercased()
        let latinPrefixes = ["en", "es", "fr", "it", "pt", "de"]
        return latinPrefixes.contains(where: { c.hasPrefix($0) }) ? "latin" : "multilingual"
    }

    /// True if the Silero VAD CoreML model is cached.
    public static var vadModelPresent: Bool {
        FileManager.default.fileExists(atPath: fluidModels
            .appendingPathComponent("silero-vad/silero-vad-unified-256ms-v6.0.0.mlmodelc").path)
    }

    /// True when the pyannote segmentation and WeSpeaker embedding models are cached.
    public static var diarizationModelPresent: Bool {
        let directory = DiarizerModels.defaultModelsDirectory()
        return DiarizerModels.requiredModelNames.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    /// Download the Silero VAD model now (no-op if cached). `false` on failure.
    /// The presence check avoids loading the whole CoreML model into memory (and
    /// immediately discarding it) just to prove the files are on disk.
    public func prefetchVAD() async -> Bool {
        if Self.vadModelPresent { return true }
        return await sharedVAD() != nil
    }

    /// Download the speaker models now (no-op if cached).
    public func prefetchSpeakerModels() async {
        guard !Self.diarizationModelPresent else { return }
        lock.withLock { wantsSpeakers = true }
        await speakerLoad()?.value
    }

    public func startStream() async throws {
        await waitForStopUnlessCancelled()
        try Task.checkCancellation()
        lock.withLock {
            stopTask = nil
            stopping = false
            generation &+= 1
            configurationRequest &+= 1
            running = true
            wantsSpeakers = diarizationEnabled
        }
        // Preload one model in the background so it's ready by the time the user
        // speaks (overlaps the multi-second load with user prep). Pipelines are
        // created lazily per source on the first audio chunk.
        startBackgroundPreload()
        loadSpeakersAfterWeights()
    }

    public func feed(_ chunk: AudioChunk) {
        var lost: TimeInterval = 0
        let pipeline: SourceASR? = lock.withLock {
            guard running, sharedLoadFailure == nil else { return nil }
            if let p = pipelines[chunk.source] { return p }
            lost = pendingAudio[chunk.source, default: AudioBacklog()].append(chunk)
            return nil
        }
        if let pipeline {
            lost = pipeline.feed(chunk)
        } else {
            ensurePipeline(for: chunk.source)
        }
        if lost > 0 {
            Self.modelLog.error("\(chunk.source.rawValue, privacy: .public): \(lost) s of audio dropped, the recognizer is too far behind")
            onAudioLost?()
        }
    }

    /// Release the in-memory ASR models (frees ~1 GB), e.g. before loading the
    /// summarization LLM. The next Start reloads them lazily; download is kept.
    public func releaseModels() {
        lock.withLock {
            configurationRequest &+= 1
            dropSpeakersLocked()
            Self.freeInBackground(&vad)
        }
        teardownAll()
    }

    /// Stop consuming audio.
    ///
    /// - Parameter keepModelsResident: leave the loaded weights in memory for the
    ///   next stream instead of freeing them.
    ///
    /// Interactive sessions retain shared weights to avoid another native load.
    /// Their per-source decoder state is always discarded after draining; a new
    /// variant, summary, or explicit release frees the shared weights as well.
    public func stopStream(keepModelsResident: Bool) {
        lock.withLock {
            guard stopTask == nil else { return }
            running = false
            stopping = true
            let token = generation
            for pipeline in pipelines.values { pipeline.finishInput() }
            stopTask = Task { [self] in
                // A cold pipeline may still own the opening audio. Let setup
                // finish and replay it before closing its consumer.
                let creating = lock.withLock { Array(creationTasks.values) }
                for task in creating {
                    // A cancelled stop must not wait for the native load behind this.
                    guard await CancellableTaskWait.wait(for: task) else { return }
                }
                guard !Task.isCancelled else { return }
                let active = lock.withLock { generation == token ? Array(pipelines.values) : [] }
                for pipeline in active { await pipeline.finishAndDrain() }
                await delivery.drain()
                teardownPipelines(freeingWeights: !keepModelsResident, expectedGeneration: token)
            }
        }
    }

    public func drain() async {
        let task = lock.withLock { stopTask }
        await task?.value
    }

    private func waitForStopUnlessCancelled() async {
        let task = lock.withLock { stopTask }
        if let task { _ = await CancellableTaskWait.wait(for: task) }
    }

    /// Cancellation discards abandoned input. It never joins a cold CoreML
    /// load, and generation checks reject every late pipeline/event from it.
    /// A `drain()` that is still waiting returns at once.
    public func cancelStream(keepModelsResident: Bool = false) {
        teardownPipelines(freeingWeights: !keepModelsResident, cancellingSession: true)
    }

    // MARK: - Pipelines

    private func ensurePipeline(for source: AudioSourceType) {
        lock.withLock {
            guard running, variantDir != nil, sharedLoadFailure == nil,
                  pipelines[source] == nil, !creating.contains(source) else {
                return
            }
            creating.insert(source)
            let token = generation
            creationTasks[source] = Task { [weak self] in
            guard let self else { return }
            // Every source awaits the SAME weight-load task: the first one starts
            // it (or reuses the warm preload), later ones adopt the result instead
            // of loading a second copy of the model.
            let load = self.lock.withLock { () -> Task<SharedNemotronMultilingualModels?, Never>? in
                guard !Task.isCancelled, self.generation == token else { return nil }
                return self.sharedLoadLocked()
            }
            guard let load else { return }
            let shared = await load.value
            guard !Task.isCancelled, self.lock.withLock({ self.generation == token }) else { return }
            let language = self.currentLanguage
            guard let shared, let manager = await self.makeManager(from: shared, language: language) else {
                self.lock.withLock {
                    if self.generation == token { _ = self.creating.remove(source) }
                }
                return
            }
            let vad = await self.sharedVAD()
            guard !Task.isCancelled, self.lock.withLock({ self.generation == token }) else { return }
            if vad == nil {
                self.onVadUnavailable?("Silero VAD unavailable — captions run in degraded mode.")
            }

            let pipeline = SourceASR(
                source: source, manager: manager, language: language,
                chunkSamples: shared.config.chunkSamples, vad: vad,
                tuning: .forSource(source, scenario: self.scenario),
                namesSpeakers: self.diarizationEnabled)
            if let speakers = self.lock.withLock({ self.diarizerModels }) {
                pipeline.attachSpeakers(speakers, config: self.diarizerConfig)
            }
            pipeline.onEvent = { [weak self] event in
                guard let self else { return }
                self.delivery.send(event) { [weak self] event in
                    guard let self, self.lock.withLock({ self.generation == token }),
                          let handler = self.onEvent else { return }
                    handler(event)
                }
            }
            pipeline.onModelSwitch = { [weak self] time in
                Self.modelLog.notice("\(source.rawValue, privacy: .public) moved to the Neural Engine")
                self?.onModelSwitch?(source, time)
            }
            await pipeline.start()
            guard !Task.isCancelled, self.lock.withLock({ self.generation == token }) else {
                pipeline.stop()
                return
            }

            // Replay audio buffered during setup, then publish the pipeline
            // atomically (so chunks stay in order and none are dropped).
            while true {
                let batch = self.lock.withLock {
                    self.generation == token ? self.pendingAudio[source]?.removeAll() ?? [] : []
                }
                if batch.isEmpty {
                    // Read together with publishing: models that arrive later find
                    // this pipeline in `pipelines` instead.
                    var upgraded: SharedNemotronMultilingualModels?
                    var speakers: DiarizerModels?
                    let done: Bool = self.lock.withLock {
                        guard self.generation == token else { return true }
                        guard self.pendingAudio[source]?.isEmpty ?? true else { return false }
                        if self.running || self.stopping { self.pipelines[source] = pipeline }
                        self.pendingAudio[source] = nil
                        self.creating.remove(source)
                        upgraded = self.upgradedWeights
                        speakers = self.diarizerModels
                        return true
                    }
                    if done {
                        if let upgraded, upgraded.encoder !== shared.encoder { pipeline.offer(upgraded) }
                        if let speakers { pipeline.attachSpeakers(speakers, config: self.diarizerConfig) }
                        let state = self.lock.withLock { (self.generation == token, self.running) }
                        if !state.0 { pipeline.stop() }
                        else if !state.1 { pipeline.finishInput() }
                        break
                    }
                } else {
                    for c in batch { pipeline.feed(c) }
                }
            }
        }
        }
    }

    /// Fully tear down all pipelines and free the weights.
    private func teardownAll() {
        teardownPipelines(freeingWeights: true)
    }

    /// Drop the per-source decoders, and optionally the weights behind them.
    ///
    /// The two are separable and it matters which is which. A **pipeline** holds
    /// one source's encoder state, caches and prediction buffers; it is cheap,
    /// and it must not survive from one session to the next or the next one
    /// starts mid-sentence in the previous one's acoustic context. The **shared
    /// weights** are the ~600 MB and the seconds of ANE compile; they are
    /// identical for every session on the same variant, so freeing them between
    /// two dictations is pure loss.
    private func teardownPipelines(freeingWeights: Bool = false,
                                   expectedGeneration: UInt64? = nil,
                                   cancellingSession: Bool = false) {
        let all = lock.withLock { () -> [SourceASR] in
            if let expectedGeneration, generation != expectedGeneration { return [] }
            generation &+= 1
            if cancellingSession {
                configurationRequest &+= 1
                running = false
                stopping = false
                stopTask?.cancel()
                stopTask = nil
            }
            if expectedGeneration != nil { stopping = false }
            return removePipelinesLocked(freeingWeights: freeingWeights)
        }
        for p in all { p.stop() }
        if freeingWeights { onModelStage?(modelStage) }
    }

    /// Caller holds `lock`; identity and the actual shared weights change as one
    /// operation. Prewarming must never relabel old weights as a new variant.
    private func removePipelinesLocked(freeingWeights: Bool) -> [SourceASR] {
        generation &+= 1
        let v = Array(pipelines.values)
        pipelines.removeAll()
        creating.removeAll()
        for task in creationTasks.values { task.cancel() }
        creationTasks.removeAll()
        pendingAudio.removeAll()
        if freeingWeights {
            weightsGeneration &+= 1
            sharedTask?.cancel()
            sharedTask = nil      // drops the shared weights → memory freed
            upgradedWeights = nil
            stage = .idle
            warm = false
            sharedLoadFailure = nil
        }
        return v
    }

    // MARK: - Helpers

    static func chunkMs(for tier: String) -> Int {
        switch tier {
        case "560ms": return 560
        case "2240ms": return 2240
        default: return 1120         // "1120ms" (and any legacy value) → balanced tier
        }
    }
}

public enum ASRServiceError: Error {
    case modelIncomplete
}

// MARK: - SourceASR (one streaming pipeline for a single audio source)

/// Independent streaming ASR for one audio source: owns a manager, a feed stream
/// and a consumer task. `SentenceStream` turns its tokens into sentences, and
/// Silero-VAD pauses decide when the recognizer forgets what it heard.
private final class SourceASR: @unchecked Sendable {
    let source: AudioSourceType
    var onEvent: ((TranscriptEvent) -> Void)?
    var onModelSwitch: ((TimeInterval) -> Void)?

    private let manager: StreamingNemotronMultilingualAsrManager
    private let language: String
    private var pendingWeights: SharedNemotronMultilingualModels?
    private var backlog = AudioBacklog()
    /// Tells the consumer about new audio. Nil once the source is stopped.
    private var wakeUp: AsyncStream<Void>.Continuation?
    private var task: Task<Void, Never>?
    /// Guards what other threads hand over: `backlog`, `wakeUp`, `pendingWeights` and
    /// `attachedDiarizer`.
    private let lock = NSLock()

    private var sentences: SentenceStream
    /// The live tail as last sent. A repeat would look like someone still talking.
    private var shownTail = ""

    // Utterances: Silero VAD drives starts/endpoints; the pure Endpointer drops
    // sub-minSpeech blips and waits for an unfinished thought. Timing comes from
    // the scenario tuning (video vs. meeting; mic = meeting).
    private let tuning: SegmentationTuning
    private var endpointer: Endpointer
    /// The detector heard this utterance start, so it will report its end too.
    private var isVoiced = false
    private let vad: VadManager?
    private var silero: SileroEndpointer?

    // The decoder's clock, which starts again at every reset.
    private let chunkSamples: Int
    /// Capture time of the first sample since the reset, and the samples fed since then.
    private var origin: TimeInterval = 0
    private var fed = 0
    /// `fed` at the last emptying of the token list, and the tokens read since then.
    private var flushedAt = 0
    private var tokensRead = 0
    private var history = AudioHistory()

    private var lastWordTime: TimeInterval = 0
    /// Speech heard since the last word.
    private var speechWithoutWords: TimeInterval = 0
    private var canReplay = true

    // Optional speaker diarization (pyannote 3.1 + WeSpeaker). Each source keeps
    // its own diarizer + speaker database so mic and system identities never mix.
    private let namesSpeakers: Bool
    private var attachedDiarizer: DiarizerManager?
    private var diarizer: DiarizerManager? { lock.withLock { attachedDiarizer } }
    private let speakerFinalizer = SpeakerFinalizationQueue()
    /// Sentences that wait for the speaker model, or for enough speech to learn a voice from.
    private var unnamed: [(sentence: SentenceStream.Sentence, audio: AudioHistory.Clip)] = []
    private var knowsVoice = false
    /// Holds the current speaker across a sentence pyannote could not label.
    private var continuity = SpeakerContinuity()

    /// Long enough speech without a word to call the decoder stuck. In 108 minutes of
    /// recordings the longest harmless stretch was 3.6 s.
    private static let stallLimit: TimeInterval = 5
    /// Bounds the work of one replay, so a stuck decoder never makes captions fall behind.
    private static let replayLimit: TimeInterval = 10
    /// Without a voice detector, or for speech too quiet for it, this long without a word
    /// counts as a pause.
    private static let wordlessPause: TimeInterval = 3
    private static let flushInterval = 600 * 16_000
    /// Anything longer starts a second, mostly empty diarizer window, which ruins the names.
    private static let speakerWindow: TimeInterval = 10

    init(source: AudioSourceType, manager: StreamingNemotronMultilingualAsrManager,
         language: String, chunkSamples: Int, vad: VadManager?, tuning: SegmentationTuning,
         namesSpeakers: Bool) {
        self.source = source
        self.manager = manager
        self.language = language
        self.chunkSamples = chunkSamples
        self.sentences = SentenceStream(language: language, chunkSamples: chunkSamples)
        self.vad = vad
        self.tuning = tuning
        self.namesSpeakers = namesSpeakers
        self.endpointer = Endpointer(
            config: .init(minSpeech: tuning.minSpeech,
                          semanticGrace: max(0.45, tuning.minSilence),
                          extendUnpunctuatedSpeech: tuning == .video))
    }

    func start() async {
        await manager.reset()   // clean streaming state before the first utterance
        if let vad { silero = await SileroEndpointer(vad: vad, tuning: tuning) }
        launchConsumer()
    }

    /// Returns the seconds of old audio that had to go.
    @discardableResult
    func feed(_ chunk: AudioChunk) -> TimeInterval {
        lock.withLock {
            guard let wakeUp else { return 0 }
            defer { wakeUp.yield() }
            return backlog.append(chunk)
        }
    }

    /// Each source pipeline owns its speaker database so labels remain stable
    /// without mixing microphone and system-audio identities. The models can
    /// arrive while captions are already running.
    func attachSpeakers(_ models: DiarizerModels, config: DiarizerConfig) {
        guard namesSpeakers, diarizer == nil else { return }
        let instance = DiarizerManager(config: config)
        instance.initialize(models: models)
        lock.withLock { attachedDiarizer = instance }
    }

    /// Use these weights from the next pause on.
    func offer(_ weights: SharedNemotronMultilingualModels) {
        lock.withLock { pendingWeights = weights }
    }

    /// Permanently stop and release. Audio still waiting is abandoned; a meeting's
    /// Stop has called `finishAndDrain` before.
    func stop() {
        finishInput()
        task?.cancel()
        task = nil
        speakerFinalizer.cancel()
    }

    func finishInput() {
        lock.withLock {
            wakeUp?.finish()
            wakeUp = nil
        }
    }

    func finishAndDrain() async {
        finishInput()
        await task?.value
        await speakerFinalizer.drain()
    }

    // MARK: - Private

    /// A real pause, a gap in the audio or Stop: everything said is committed and reported.
    private func endUtterance() async {
        if fed > 0, let rest = try? await manager.finishWithTokenTimings() { read(rest.timings) }
        if let last = sentences.close() { emit(last) }
        onEvent?(.paused(source))
        endpointer.reset()
        isVoiced = false
    }

    /// Makes the decoder forget what it heard, then plays it at most `seconds` again, from
    /// behind its last word. Token times start again too, so the clock moves with them.
    private func restartDecoder(hearingAgain seconds: TimeInterval) async {
        let end = history.endTime
        let audio = history.clip(endingAt: end, seconds: min(seconds, end - lastWordTime - 0.3))
        await manager.reset()
        fed = 0
        flushedAt = 0
        tokensRead = 0
        speechWithoutWords = 0
        await adoptPendingWeights()
        origin = audio.startTime
        await decode(audio.samples)
    }

    /// `loadFromShared` clears the acoustic state but keeps undecoded audio and the
    /// token clock, so it waits until nobody is talking.
    private func adoptPendingWeights() async {
        guard lock.withLock({ pendingWeights != nil }), await silero?.isSpeechLikely != true,
              let weights = lock.withLock({ () -> SharedNemotronMultilingualModels? in
                  defer { pendingWeights = nil }
                  return pendingWeights
              }) else { return }
        try? await manager.loadFromShared(weights)
        await manager.setLanguage(language)   // the call above went back to the default
        onModelSwitch?(history.endTime)
    }

    private func launchConsumer() {
        // One slot is enough: a signal means that there is audio, not how much.
        let (signals, wakeUp) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        lock.withLock { self.wakeUp = wakeUp }
        task = Task { [weak self] in await self?.consume(signals) }
    }

    private func consume(_ signals: AsyncStream<Void>) async {
        for await _ in signals { await processBacklog() }
        // Audio can still arrive between the last signal and the end.
        await processBacklog()
        guard !Task.isCancelled else { return }
        await endUtterance()
        nameSentences(isLast: true)
    }

    private func processBacklog() async {
        while !Task.isCancelled, let chunk = lock.withLock({ backlog.popFirst() }) { await process(chunk) }
    }

    private func process(_ chunk: AudioChunk) async {
        if !history.isContinued(by: chunk) {
            await endUtterance()
            await silero?.reset()
            history.resume(at: chunk.timestamp)
            lastWordTime = chunk.timestamp   // a replay must not reach back over the gap
            await restartDecoder(hearingAgain: 0)
        }
        history.append(chunk)

        // Before decoding, so that a model switch knows whether someone is talking.
        let speech = await silero?.events(for: chunk.samples) ?? []
        if !endpointer.inUtterance { await adoptPendingWeights() }
        if fed == 0 { origin = chunk.timestamp }
        await decode(chunk.samples)

        let duration = Double(chunk.samples.count) / 16_000
        if await silero?.isSpeech == true { speechWithoutWords += duration }
        if speechWithoutWords >= Self.stallLimit, canReplay {
            // The decoder can go silent in the middle of clear speech. Only once: speech in
            // another language leaves it silent however often it hears it.
            canReplay = false
            await restartDecoder(hearingAgain: Self.replayLimit)
        }

        // Decoded text opens an utterance too, for a detector that missed the start or is missing.
        let wasActive = endpointer.inUtterance
        if speech.contains(where: \.isStart) { isVoiced = true }
        let events = endpointer.process(
            speechStarted: speech.contains(where: \.isStart) || (!wasActive && !sentences.tail.isEmpty),
            speechEnded: speech.contains(where: \.isEnd)
                || (!isVoiced && history.endTime - lastWordTime >= Self.wordlessPause),
            partial: sentences.tail, dt: duration)
        if events.contains(.finalize) || (wasActive && !endpointer.inUtterance) {
            await endUtterance()
            // A decoder that starts right at a word often misses it, so it hears some silence first.
            await restartDecoder(hearingAgain: Double(chunkSamples) / 16_000)
        }
    }

    /// Feeds the decoder up to each of its chunk boundaries, so that every decoded chunk is
    /// read at its own time.
    private func decode(_ samples: [Float]) async {
        var rest = samples[...]
        while !rest.isEmpty {
            let part = rest.prefix(sentences.decodedSamples(of: fed) + chunkSamples - fed)
            rest = rest.dropFirst(part.count)
            _ = try? await manager.process(samples: Array(part))
            fed += part.count
            guard sentences.decodedSamples(of: fed) == fed else { return }
            // Only a silence leaves nothing open after a sentence, so someone who never
            // pauses long enough for a reset still gets the faster model.
            if read(await manager.getTokenTimings()), sentences.tail.isEmpty { await adoptPendingWeights() }
            if fed - flushedAt >= Self.flushInterval {
                // Nothing undecoded is left here, so this empties the token list and changes nothing else.
                _ = try? await manager.finishWithTokenTimings()
                flushedAt = fed
                tokensRead = 0
            }
        }
    }

    /// Passes the new tokens on. Returns whether they, or the silence, finished a sentence.
    @discardableResult
    private func read(_ timings: [TokenTiming]) -> Bool {
        let now = origin + Double(fed) / 16_000
        let new = timings.dropFirst(tokensRead).filter { $0.token != "<unk>" }.map {
            TimedTextToken(text: $0.token, startTime: origin + $0.startTime)
        }
        tokensRead = timings.count
        if let word = new.last(where: { $0.text.contains { $0.isLetter || $0.isNumber } }) {
            lastWordTime = word.startTime
            speechWithoutWords = 0
            canReplay = true
        }
        let finished = sentences.ingest(new, now: now)
        finished.forEach(emit)
        let tail = sentences.visibleTail
        if tail != shownTail, !tail.isEmpty {
            onEvent?(.interim(text: tail, source: source, at: now, id: sentences.openID))
        }
        shownTail = tail
        return !finished.isEmpty
    }

    private func emit(_ sentence: SentenceStream.Sentence) {
        shownTail = ""
        onEvent?(.finalized(ASRSegment(id: sentence.id, text: sentence.text, source: source,
                                       startTime: sentence.start, endTime: sentence.end)))
        guard namesSpeakers else { return }
        unnamed.append((sentence, history.clip(endingAt: sentence.end, seconds: Self.speakerWindow)))
        nameSentences()
    }

    private func nameSentences(isLast: Bool = false) {
        guard diarizer != nil else {
            if unnamed.count > 8 { unnamed.removeFirst() }
            return
        }
        if !knowsVoice {
            guard let window = FirstVoice.window(
                for: unnamed.map { ($0.sentence.start, $0.sentence.end) },
                length: Self.speakerWindow, isLast: isLast) else { return }
            knowsVoice = true
            let opening = unnamed.prefix(window.count), first = opening[0].sentence.start
            var audio = history.clip(endingAt: window.end, seconds: Self.speakerWindow)
            // A speaker model that took long to load finds the beginning gone.
            if audio.startTime > first { audio = opening[window.count - 1].audio }
            analyze(opening.map(\.sentence), in: audio)
            unnamed.removeFirst(window.count)
        }
        for (sentence, audio) in unnamed { analyze([sentence], in: audio) }
        unnamed.removeAll()
    }

    private func analyze(_ sentences: [SentenceStream.Sentence], in audio: AudioHistory.Clip) {
        speakerFinalizer.submit { [weak self] in self?.name(sentences, audio) }
    }

    /// One main speaker per sentence. The text is already on screen and never waits for this.
    private func name(_ sentences: [SentenceStream.Sentence], _ audio: AudioHistory.Clip) {
        guard let diarizer else { return }
        let result = try? diarizer.performCompleteDiarization(
            audio.samples, sampleRate: 16_000, atTime: audio.startTime)
        // Names are looked up first: compacting deletes the speakers it merges.
        let turns = (result?.segments ?? []).map {
            SpeakerTurn(label: diarizer.speakerManager.getSpeaker(for: $0.speakerId)?.name ?? "Speaker \($0.speakerId)",
                        startTime: Double($0.startTimeSeconds), endTime: Double($0.endTimeSeconds))
        }
        compactSpeakers(diarizer)
        for sentence in sentences {
            // A short reply the diarizer declined to label keeps the current speaker.
            let speaker = SpeakerTurn.mainSpeaker(in: turns, from: sentence.start, to: sentence.end)
            if let label = continuity.label(speaker, from: sentence.start, to: sentence.end) {
                onEvent?(.speaker(id: sentence.id, label: label, source: source))
            }
        }
    }

    /// Fold back together speakers that have since converged.
    ///
    /// Without this an over-segmentation is permanent: a phantom speaker minted
    /// from one bad embedding stays in the database for the whole meeting, even
    /// once its centroid has drifted onto the person it was split from and
    /// `findMergeablePairs` would say the two are the same voice. This is what
    /// lets a meeting recover from a bad first minute.
    ///
    /// Merging uses the **embedding** threshold, not the assignment one. They
    /// answer different questions: assignment asks whether one short segment
    /// belongs to a known voice, and is deliberately generous because the
    /// alternative is inventing a speaker. Merging asks whether two speakers who
    /// have each accumulated minutes of audio are the same person, and being
    /// wrong there silently attributes one person's words to another for the rest
    /// of the meeting. The tighter threshold is the one FluidAudio already uses
    /// to decide an embedding is trustworthy enough to update a stored centroid.
    /// The direction of each merge is chosen here rather than taken from
    /// `findMergeablePairs`, which picks it from dictionary key order: the
    /// survivor keeps its name, so an arbitrary direction can delete the name the
    /// user has been reading for ten minutes. Keeping whichever speaker has more
    /// audio folds the phantom into the established person — the better embedding
    /// and the name already on screen.
    private func compactSpeakers(_ diarizer: DiarizerManager) {
        let threshold = diarizer.speakerManager.embeddingThreshold
        for pair in diarizer.speakerManager.findMergeablePairs(speakerThreshold: threshold) {
            let candidate = diarizer.speakerManager.getSpeaker(for: pair.speakerToMerge)
            let destination = diarizer.speakerManager.getSpeaker(for: pair.destination)
            // A pair may already be gone: the list is computed against one
            // snapshot and an earlier merge in this loop can delete a member.
            // `mergeSpeaker` no-ops on a missing id, so this stays safe.
            guard let candidate, let destination else { continue }
            if candidate.duration > destination.duration {
                diarizer.speakerManager.mergeSpeaker(destination.id, into: candidate.id)
            } else {
                diarizer.speakerManager.mergeSpeaker(candidate.id, into: destination.id)
            }
        }
    }
}
