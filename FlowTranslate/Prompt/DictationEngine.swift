import Foundation
import FlowTranslateCore

/// Bounds how long the dictation flow waits for something it does not control: an
/// analyzer finalize can fail to return while a panel is open over another app.
enum Deadline {
    /// Run `work`, giving up after `limit`. Whichever finishes first wins and
    /// the other is cancelled.
    ///
    /// `nonisolated`/`@Sendable` so the sleeping task does not queue behind the
    /// MainActor — which would make the deadline unenforceable in exactly the
    /// case it exists for: a MainActor-isolated task that is not yielding.
    static func run(_ limit: Duration, _ work: @escaping @Sendable () async -> Void) async {
        let task = Task { await work() }
        if !(await CancellableTaskWait.wait(for: task, timeout: limit)) { task.cancel() }
    }
}

/// The bundled NVIDIA Nemotron model, borrowed from the app's single
/// `NemotronStreamingService`.
///
/// Borrowing rather than owning is what keeps dictation from loading a second
/// copy of the ~600 MB weights. It is safe because a meeting and a dictation are
/// mutually exclusive, which the callers enforce — and every borrow made here is
/// given back in `release()`, including the load-progress handler and the
/// recognizer's language/scenario/diarization configuration, which
/// `downloadAllModels` does not restore for us.
@MainActor
final class NemotronDictationEngine: DictationEngine {

    var onInterim: ((String) -> Void)?
    var onFinalized: ((String) -> Void)?
    var onDownloadProgress: ((Double) -> Void)?
    var onFailure: (() -> Void)?

    /// Whole sentences, handed over bare. See the protocol.
    let segmentsCarryTheirOwnSpacing = false

    private let asr: NemotronStreamingService
    private let tier: String

    private var savedHandler: (@MainActor @Sendable (TranscriptEvent) -> Void)?
    /// Whether this engine has actually taken over `asr.onEvent`.
    ///
    /// `savedHandler` alone cannot answer that: it is `nil` both before the
    /// takeover and if the previous handler genuinely was nil, and restoring on
    /// the first of those would write `nil` over the handler `CaptureViewModel`
    /// installs exactly once at init. No caption would appear again until a relaunch.
    private var didBorrowHandler = false
    private var savedLoadProgress: ((Double) -> Void)?
    private var didBorrowLoadProgress = false
    private var savedConfiguration: (language: String, scenario: CaptureScenario, diarization: Bool)?

    init(asr: NemotronStreamingService, tier: String) {
        self.asr = asr
        self.tier = tier
    }

    func prepare(language: String) async throws {
        savedConfiguration = (asr.currentLanguage, asr.scenario, asr.diarizationEnabled)
        asr.currentLanguage = language
        // A person dictating, not a video: longer silence before finalizing, and
        // no speaker diarization to pay for when there is only one speaker.
        asr.scenario = .meeting
        asr.diarizationEnabled = false

        savedLoadProgress = asr.onLoadProgress
        didBorrowLoadProgress = true
        asr.onLoadProgress = { [weak self] fraction in
            Task { @MainActor in self?.onDownloadProgress?(fraction) }
        }

        do {
            try await asr.loadModels(tier: tier)
            // A cancel that arrives during the (possibly ~600 MB) variant fetch
            // has to end the session rather than be noticed one step later:
            // `startStream` would otherwise open the microphone for a dictation
            // the user has already stopped.
            try Task.checkCancellation()
            // The panel must not say "聆聽中" before the model can hear: a dictation is often
            // one sentence long. Returns at once when the Prompt tab has prewarmed the model.
            await asr.warmUpWeights()
            try Task.checkCancellation()
            guard asr.isWarm else { throw DictationEngineError.modelUnavailable }
        } catch {
            // Put the configuration back before throwing: it was already
            // overwritten above, and leaving it applied hands the next meeting a
            // dictation-scenario recognizer with diarization off.
            release()
            if error is CancellationError { throw error }
            throw DictationEngineError.modelUnavailable
        }
    }

    func startStream() async throws {
        savedHandler = asr.onEvent
        didBorrowHandler = true
        asr.onEvent = { [weak self] event in
            self?.handle(event)
        }
        do {
            try await asr.startStream()
        } catch {
            throw DictationEngineError.captureFailed
        }
        // Released during that wait: the stream it opened has no owner to close it.
        guard didBorrowHandler else {
            asr.cancelStream(keepModelsResident: true)
            throw CancellationError()
        }
    }

    nonisolated func feed(_ chunk: AudioChunk) { asr.feed(chunk) }

    /// Keeps the weights. A dictation is seconds long and is followed by
    /// another; freeing them here made every ⌃⌥Space pay the load again.
    func closeInput() { asr.stopStream(keepModelsResident: true) }

    func drain() async {
        await asr.drain()
    }

    func release() {
        // Release also runs when dictation was cancelled during cold model
        // setup. Such a cancellation must not leave a graceful-stop barrier
        // blocking the next meeting or deliver its results to the restored owner.
        if savedConfiguration != nil { asr.cancelStream(keepModelsResident: true) }
        if didBorrowLoadProgress {
            asr.onLoadProgress = savedLoadProgress
            savedLoadProgress = nil
            didBorrowLoadProgress = false
        }
        // Only give back a handler this engine actually took.
        if didBorrowHandler {
            asr.onEvent = savedHandler
            savedHandler = nil
            didBorrowHandler = false
        }
        if let saved = savedConfiguration {
            asr.currentLanguage = saved.language
            asr.scenario = saved.scenario
            asr.diarizationEnabled = saved.diarization
            savedConfiguration = nil
        }
    }

    private func handle(_ event: TranscriptEvent) {
        switch event {
        case let .interim(text, source, _, _):
            guard source == .microphone else { return }
            onInterim?(text)
        case let .finalized(segment):
            guard segment.source == .microphone else { return }
            onFinalized?(segment.text)
        case .speaker, .paused:
            break
        }
    }
}
