import Foundation
import os

/// One microphone-only dictation, shared by the Prompt tab and the global hotkey.
///
/// It captures through the app's one `AudioRouter`, so a dictated voice gets the
/// same gain and limiter a meeting's does. Borrowing is safe because the callers
/// keep a meeting and a dictation mutually exclusive.
///
/// `engine` is the claim on everything borrowed. A call that resumes from an
/// `await` and no longer finds its own engine there has been stopped, and may
/// touch nothing but that engine.
@MainActor
public final class DictationSession {

    public enum State: Equatable, Sendable {
        case idle
        /// Weights are loading; the microphone is still closed.
        case warming
        case listening
    }

    public enum StartError: LocalizedError {
        case microphoneDenied

        public var errorDescription: String? {
            switch self {
            case .microphoneDenied: return "需要麥克風權限 Microphone permission required"
            }
        }
    }

    /// What ended a dictation that nobody asked to end.
    public enum Interruption: Sendable {
        case recognizer, microphone

        public var message: String {
            switch self {
            case .recognizer: return "辨識中斷 Recognizer stopped"
            case .microphone: return "麥克風中斷 Microphone stopped"
            }
        }
    }

    public private(set) var state: State = .idle

    /// Fires for each finalized segment, exactly as the engine produced it.
    public var onFinalized: ((String) -> Void)?
    /// Fires as the current sentence evolves.
    public var onInterim: ((String) -> Void)?
    public var onStateChange: ((State) -> Void)?
    /// Fraction of the recognizer's assets downloaded, while that is happening.
    public var onDownloadProgress: ((Double) -> Void)?
    /// Listening ended by itself. The microphone is already closed, and
    /// `settle()` still delivers what was heard.
    public var onFailure: ((Interruption) -> Void)?

    /// The latest engine's answer, kept after its release for the last join.
    public private(set) var segmentsCarryOwnSpacing = false

    /// Whether audio is actually arriving: a capture can start without an error
    /// and still deliver nothing.
    public var isReceivingAudio: Bool { receivedAudio.withLock { $0 } }

    /// How long a listening session may deliver nothing before that is reported.
    public static let silentStartGrace: Duration = .seconds(3)

    /// A factory, so switching the engine in Settings applies to the next dictation.
    private let makeEngine: @MainActor () -> DictationEngine
    private let ensureMicrophone: @MainActor () async -> Bool
    private let router: AudioRouting
    private var engine: DictationEngine?
    private var routerLease: MicrophoneRoutingLease?
    private var interruption: Interruption?
    /// Locked: written on the capture thread, read on the MainActor.
    private let receivedAudio = OSAllocatedUnfairLock(initialState: false)

    private static let log = Logger(subsystem: "dev.flowtranslate.app", category: "prompt")

    public init(
        router: AudioRouting,
        ensureMicrophone: @escaping @MainActor () async -> Bool,
        makeEngine: @escaping @MainActor () -> DictationEngine
    ) {
        self.router = router
        self.ensureMicrophone = ensureMicrophone
        self.makeEngine = makeEngine
    }

    /// Throws `CancellationError` only when the caller ended this start itself,
    /// so that error never needs a message.
    public func start(language: String) async throws {
        guard state == .idle, !Task.isCancelled else { throw CancellationError() }
        // Claimed before the first `await`, or two starts could both get past it.
        let engine = makeEngine()
        self.engine = engine
        segmentsCarryOwnSpacing = engine.segmentsCarryTheirOwnSpacing
        interruption = nil
        connect(engine)
        set(.warming)

        do {
            guard await ensureMicrophone() else { throw StartError.microphoneDenied }
            try checkClaim(engine)
            try await engine.prepare(language: language)
            try checkClaim(engine)

            receivedAudio.withLock { $0 = false }
            let lease = MicrophoneRoutingLease(router: router) { @Sendable [receivedAudio] chunk in
                receivedAudio.withLock { $0 = true }
                engine.feed(chunk)
            } onStopped: { [weak self] in
                Task { @MainActor in self?.end(engine, by: .microphone) }
            }
            routerLease = lease
            try await engine.startStream()
            try checkClaim(engine)
            try await lease.enableMicrophone()
            try checkClaim(engine)
            guard interruption == nil else { throw DictationEngineError.captureFailed }
            set(.listening)
        } catch {
            let endedByCaller = self.engine !== engine || Task.isCancelled
            if self.engine === engine { stop() } else { engine.release() }
            if endedByCaller { throw CancellationError() }
            Self.log.error("dictation start failed: \(error.localizedDescription, privacy: .public)")
            throw error is CancellationError ? DictationEngineError.captureFailed : error
        }
    }

    /// End the session now. Anything still being decoded is lost.
    public func stop() {
        guard let engine else { return }
        self.engine = nil
        routerLease?.closeInput()
        routerLease = nil
        // A released engine may still have a callback on its way here.
        engine.onInterim = nil
        engine.onFinalized = nil
        engine.onDownloadProgress = nil
        engine.onFailure = nil
        engine.release()
        set(.idle)
    }

    /// Close the microphone but stay wired up, so the trailing finalize arrives.
    ///
    /// Separate from `settle()` because the recording light going out is how the
    /// user knows the key registered, and that must not wait for the drain.
    public func closeInput() {
        routerLease?.closeInput()
        engine?.closeInput()
    }

    /// Let the engine deliver its last results, then end the session.
    ///
    /// - Returns: false when the session was stopped during the wait, so whoever
    ///   stopped it has already decided what happens to the text.
    public func settle() async -> Bool {
        guard let engine else { return false }
        closeInput()
        await engine.drain()
        guard self.engine === engine else { return false }
        stop()
        return true
    }

    private func checkClaim(_ engine: DictationEngine) throws {
        guard self.engine === engine, !Task.isCancelled else { throw CancellationError() }
    }

    private func connect(_ engine: DictationEngine) {
        engine.onInterim = { [weak self] text in self?.onInterim?(text) }
        engine.onFinalized = { [weak self] text in
            // Not trimmed: a leading space is how an engine marks a word boundary.
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            self?.onFinalized?(text)
        }
        engine.onDownloadProgress = { [weak self] fraction in self?.onDownloadProgress?(fraction) }
        engine.onFailure = { [weak self, weak engine] in
            guard let engine else { return }
            self?.end(engine, by: .recognizer)
        }
    }

    /// Keeps the session, so that `settle()` can still collect the words.
    private func end(_ engine: DictationEngine, by cause: Interruption) {
        guard self.engine === engine, interruption == nil else { return }
        interruption = cause
        guard state == .listening else { return }
        closeInput()
        onFailure?(cause)
    }

    private func set(_ next: State) {
        guard state != next else { return }
        state = next
        onStateChange?(next)
    }
}
