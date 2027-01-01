import Foundation
import Testing
@testable import FlowTranslateCore

/// What has to hold however a dictation ends: one engine, one microphone, and the
/// captions pipeline gets its audio handler back.
@Suite("Dictation session")
@MainActor
struct DictationSessionTests {

    private let router = FakeRouter()
    private let engines = EngineBox()
    private let session: DictationSession
    private let captions = Counter()
    private let captionsStopped = Counter()

    init() {
        session = DictationSession(
            router: router, ensureMicrophone: { true }, makeEngine: { [engines] in engines.make() })
        router.onChunk = { [captions] _ in captions.add() }
        router.onSourceStopped = { [captionsStopped] _, _ in captionsStopped.add() }
    }

    /// The captions handlers are back and the microphone is off.
    private func expectEverythingReturned(sourceLocation: SourceLocation = #_sourceLocation) {
        let before = (captions.value, captionsStopped.value)
        router.deliver()
        router.stop(.microphone)
        #expect((captions.value, captionsStopped.value) == (before.0 + 1, before.1 + 1),
                sourceLocation: sourceLocation)
        #expect(router.activeSources.isEmpty, sourceLocation: sourceLocation)
        #expect(session.state == .idle, sourceLocation: sourceLocation)
        let stillHeld = engines.all.filter { !$0.isReleased }.count
        #expect(stillHeld == 0, sourceLocation: sourceLocation)
    }

    private func start() -> Task<Error?, Never> {
        Task {
            do { try await session.start(language: "en-US"); return nil } catch { return error }
        }
    }

    @Test("a normal dictation listens, delivers its tail and returns what it borrowed")
    func ordinaryDictation() async {
        var heard: [String] = []
        session.onFinalized = { heard.append($0) }
        #expect(await start().value == nil)
        #expect(session.state == .listening)
        #expect(!session.isReceivingAudio)
        await Task.detached { [router] in router.deliver() }.value
        #expect(session.isReceivingAudio)
        #expect(captions.value == 0)

        engines.all[0].onDrain = { $0.onFinalized?(" last words") }
        #expect(await session.settle())
        #expect(heard == [" last words"])
        #expect(engines.all[0].fed.value == 1)
        expectEverythingReturned()
    }

    /// Dictate, Stop while loading, Dictate again: the first start wakes up last.
    @Test("a stale start neither takes over nor tears down the newer one", arguments: [true, false])
    func staleStartIsHarmless(staleWakesFirst: Bool) async {
        engines.holdsPrepare = true
        let first = start()
        await engines.waitForPrepares(1)
        session.stop()
        expectEverythingReturned()

        let second = start()
        await engines.waitForPrepares(2)
        for index in staleWakesFirst ? [0, 1] : [1, 0] {
            engines.all[index].resumePrepare()
            _ = await (index == 0 ? first : second).value
        }
        #expect(await first.value is CancellationError)
        #expect(await second.value == nil)
        #expect(session.state == .listening)
        #expect(engines.all.map(\.isReleased) == [true, false])
        #expect(engines.all.map(\.streamsStarted) == [0, 1])
        #expect(router.activeSources == [.microphone])

        session.stop()
        expectEverythingReturned()
    }

    @Test("a cancelled start is reported as cancelled and leaves nothing behind")
    func cancelledTask() async {
        engines.holdsPrepare = true
        let starting = start()
        await engines.waitForPrepares(1)
        starting.cancel()
        engines.all[0].resumePrepare()
        #expect(await starting.value is CancellationError)
        expectEverythingReturned()
    }

    /// The session stays silent here, so its owner has to reset its own state.
    @Test("a start cancelled before it ran opens nothing and reports no state")
    func cancelledBeforeItRan() async {
        var states: [DictationSession.State] = []
        session.onStateChange = { states.append($0) }
        let starting = start()
        starting.cancel()
        session.stop()
        #expect(await starting.value is CancellationError)
        #expect(engines.all.isEmpty)
        #expect(states.isEmpty)
        expectEverythingReturned()
    }

    @Test("stopping while the microphone opens closes it again")
    func stopWhileMicrophoneOpens() async {
        router.holdsEnable = true
        let starting = start()
        while !router.isEnabling { await Task.yield() }
        session.stop()
        router.resumeEnable()
        #expect(await starting.value is CancellationError)
        expectEverythingReturned()
    }

    @Test("a second start is refused while the permission question is still open")
    func onlyOneStartDuringPermission() async {
        let gate = Gate()
        let session = DictationSession(
            router: router, ensureMicrophone: { await gate.wait(); return true },
            makeEngine: { [engines] in engines.make() })
        let first = Task { try? await session.start(language: "en-US") }
        while session.state != .warming { await Task.yield() }
        await #expect(throws: CancellationError.self) { try await session.start(language: "en-US") }
        gate.open()
        await first.value
        #expect(engines.all.count == 1)
        #expect(session.state == .listening)
    }

    @Test("a denied microphone and a failed engine both report why")
    func failuresKeepTheirReason() async {
        let denied = DictationSession(
            router: router, ensureMicrophone: { false }, makeEngine: { [engines] in engines.make() })
        await #expect(throws: DictationSession.StartError.self) { try await denied.start(language: "en-US") }
        #expect(engines.all[0].isReleased)

        engines.prepareError = DictationEngineError.modelUnavailable
        #expect(await start().value is DictationEngineError)
        // An engine that gives up with a cancellation nobody asked for is a failure.
        engines.prepareError = CancellationError()
        #expect(await start().value is DictationEngineError)
        expectEverythingReturned()
    }

    @Test("a session stopped while it drains says so, and stays quiet afterwards")
    func stopDuringDrain() async {
        var heard: [String] = []
        session.onFinalized = { heard.append($0) }
        #expect(await start().value == nil)
        let gate = Gate()
        engines.all[0].drainGate = gate
        engines.all[0].onDrain = { $0.onFinalized?("too late") }
        let settling = Task { await session.settle() }
        while !gate.isWaiting { await Task.yield() }
        session.stop()
        expectEverythingReturned()
        gate.open()
        #expect(await settling.value == false)
        #expect(heard.isEmpty)
    }

    @Test("a recognizer that stops by itself closes the microphone and keeps the session")
    func recognizerFailure() async {
        var causes: [DictationSession.Interruption] = []
        session.onFailure = { causes.append($0) }
        #expect(await start().value == nil)
        engines.all[0].onFailure?()
        #expect(causes == [.recognizer])
        #expect(router.activeSources.isEmpty)
        #expect(session.state == .listening)
        #expect(await session.settle())
        expectEverythingReturned()
    }

    /// The capture reports it from its own thread, after the router closed the device.
    @Test("a microphone that macOS stops ends listening and keeps the words", arguments: [true, false])
    func microphoneStops(captionsOwnIt: Bool) async {
        if captionsOwnIt { router.activeSources = [.microphone] }
        var causes: [DictationSession.Interruption] = []
        session.onFailure = { causes.append($0) }
        var heard: [String] = []
        session.onFinalized = { heard.append($0) }
        #expect(await start().value == nil)

        await Task.detached { [router] in router.stop(.system) }.value
        #expect(captionsStopped.value == 1)
        await Task.detached { [router] in router.stop(.microphone) }.value
        for _ in 0..<10_000 where causes.isEmpty { await Task.yield() }
        #expect(causes == [.microphone])
        #expect(captionsStopped.value == (captionsOwnIt ? 2 : 1))

        engines.all[0].onDrain = { $0.onFinalized?("the words so far") }
        #expect(await session.settle())
        #expect(heard == ["the words so far"])
        expectEverythingReturned()
    }

    @Test("a microphone that cannot open says why")
    func microphoneErrorIsKept() async {
        router.enableError = MicrophoneMissing()
        #expect(await start().value is MicrophoneMissing)
        expectEverythingReturned()
    }

    @Test("a recognizer that fails before the microphone opens fails the start")
    func recognizerFailureDuringStart() async {
        router.holdsEnable = true
        let starting = start()
        while !router.isEnabling { await Task.yield() }
        engines.all[0].onFailure?()
        router.resumeEnable()
        #expect(await starting.value is DictationEngineError)
        expectEverythingReturned()
    }
}

/// The two keys, in every phase.
@Suite("Dictation phase keys")
struct DictationPhaseTests {
    private let holdingSpeech: [DictationPhase] = [
        .interrupted, .finishing, .preparingModel(download: nil), .tidying(fraction: 0), .compiling(tokens: 0),
    ]

    @Test("a second press never throws away captured speech")
    func pressKeepsSpeech() {
        for phase in holdingSpeech + [.listening, .inserting, .cancelling] {
            #expect(phase.press != .cancel, "\(phase)")
            #expect(phase.press != .start, "\(phase)")
        }
        #expect(DictationPhase.listening.press == .finish)
        #expect(DictationPhase.interrupted.press == .finish)
        for phase: DictationPhase in [.warming, .downloading(fraction: 0.4)] {
            #expect(phase.press == .cancel)
        }
        #expect(DictationPhase.idle.press == .start)
        #expect(DictationPhase.failed("note").press == .start)
    }

    @Test("escape keeps the words of a finished dictation and leaves inserted text alone")
    func escape() {
        for phase in holdingSpeech { #expect(phase.escape == .keepWords, "\(phase)") }
        for phase: DictationPhase in [.idle, .inserting, .cancelling] {
            #expect(phase.escape == .ignore)
        }
        #expect(DictationPhase.failed("note").escape == .closeNote)
        for phase: DictationPhase in [.downloading(fraction: 0), .warming, .listening] {
            #expect(phase.escape == .discard)
        }
    }
}

// MARK: - Fakes

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

@MainActor
private final class Gate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false
    var isWaiting: Bool { continuation != nil }
    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

private struct MicrophoneMissing: Error {}

private final class FakeRouter: AudioRouting, @unchecked Sendable {
    var activeSources: Set<AudioSourceType> = []
    var onChunk: ((AudioChunk) -> Void)?
    var onSourceStopped: ((_ source: AudioSourceType, _ byUser: Bool) -> Void)?
    @MainActor var enableError: Error?
    @MainActor var holdsEnable = false
    @MainActor private let gate = Gate()
    @MainActor var isEnabling: Bool { gate.isWaiting }

    @MainActor func resumeEnable() { gate.open() }

    @MainActor func enable(_ source: AudioSourceType) async throws {
        if holdsEnable { await gate.wait() }
        if let enableError { throw enableError }
        activeSources.insert(source)
    }

    func disable(_ source: AudioSourceType) { activeSources.remove(source) }

    func deliver() { onChunk?(AudioChunk(samples: [0], source: .microphone, timestamp: 0)) }

    func stop(_ source: AudioSourceType) {
        disable(source)
        onSourceStopped?(source, false)
    }
}

@MainActor
private final class EngineBox {
    private(set) var all: [FakeEngine] = []
    var holdsPrepare = false
    var prepareError: Error?

    func make() -> FakeEngine {
        let engine = FakeEngine(holdsPrepare: holdsPrepare, prepareError: prepareError)
        all.append(engine)
        return engine
    }

    func waitForPrepares(_ count: Int) async {
        while all.count < count || !all[count - 1].isPreparing { await Task.yield() }
    }
}

@MainActor
private final class FakeEngine: DictationEngine {
    var onInterim: ((String) -> Void)?
    var onFinalized: ((String) -> Void)?
    var onDownloadProgress: ((Double) -> Void)?
    var onFailure: (() -> Void)?
    let segmentsCarryTheirOwnSpacing = true

    nonisolated let fed = Counter()
    private(set) var isReleased = false
    private(set) var streamsStarted = 0
    var onDrain: ((FakeEngine) -> Void)?
    var drainGate: Gate?

    private let prepareGate = Gate()
    private let holdsPrepare: Bool
    private let prepareError: Error?
    var isPreparing: Bool { prepareGate.isWaiting }

    init(holdsPrepare: Bool, prepareError: Error?) {
        self.holdsPrepare = holdsPrepare
        self.prepareError = prepareError
    }

    func resumePrepare() { prepareGate.open() }

    func prepare(language: String) async throws {
        if let prepareError { throw prepareError }
        if holdsPrepare { await prepareGate.wait() }
    }

    func startStream() async throws { streamsStarted += 1 }
    nonisolated func feed(_ chunk: AudioChunk) { fed.add() }
    func closeInput() {}

    func drain() async {
        await drainGate?.wait()
        onDrain?(self)
    }

    func release() { isReleased = true }
}
