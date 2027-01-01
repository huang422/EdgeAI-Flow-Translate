import AVFoundation
import FlowTranslateCore

/// Microphone capture (AVAudioEngine), emitting 16 kHz mono Float32 AudioChunks (T029).
public final class MicCapture: AudioCapturing, @unchecked Sendable {
    public let source: AudioSourceType = .microphone
    public private(set) var isCapturing: Bool = false
    public var onChunk: ((AudioChunk) -> Void)?
    public var onStopped: ((_ byUser: Bool) -> Void)?

    // No voice processing here, and that is a decision rather than an omission.
    //
    // `setVoiceProcessingEnabled(true)` turns the engine into a VPIO graph, which
    // pulls its render cycle from the output device, and this engine has no output
    // chain — only a tap on the input node. The engine starts, reports no error, and
    // never delivers a buffer. It would need the input connected through to a silent
    // mixer, so that the I/O cycle has something to pull.

    /// Recreated on demand, not created once.
    ///
    /// An `AVAudioEngine` binds to the input device it saw at build time. When
    /// that device changes — AirPods connect, a dock is unplugged, or the user
    /// has just granted microphone access — the existing engine's input node can
    /// keep reporting a format with **no channels**, and there is no way to make
    /// it re-look. A fresh engine asks the system again.
    private var engine = AVAudioEngine()
    private let converter = AudioConverter()

    /// Guards `engine` and `stopRequested`.
    ///
    /// `start()` suspends in the retry below, and `AudioRouter` is `@unchecked
    /// Sendable` with no isolation of its own — so `stop()` can run on another thread
    /// while `start()` is parked mid-way through, reading `engine` as the other
    /// reassigns it.
    private let lock = NSLock()
    /// Set by `stop()` so a `start()` suspended across the retry can notice it.
    ///
    /// Otherwise `start()` resumes and installs the tap anyway, leaving the
    /// microphone and its recording indicator live with no session left to turn them
    /// off. The window is exactly the case the retry exists for: the first ⌃⌥Space
    /// after granting microphone access.
    private var stopRequested = false
    /// Whether a tap is currently installed on the engine's input bus.
    ///
    /// Set the moment `installTap` returns, which is earlier than `isCapturing`
    /// — and that gap is exactly where a concurrent `stop()` lands. It is what
    /// `stop()` decides on, so "there is something to tear down" and "the session
    /// is fully up" stop being the same question.
    private var tapInstalled = false
    private var configurationObserver: NSObjectProtocol?

    public init() {}

    public func start() async throws {
        guard !isCapturing else { return }
        lock.withLock { stopRequested = false }

        // Validated before the tap goes on, because `installTap` does not fail —
        // it raises an **Objective-C exception**, which Swift cannot catch, so an
        // invalid format is an immediate `abort()`. The sample rate alone proves
        // nothing: a node with no usable input reports 44100 Hz and **zero
        // channels**.
        var input = lock.withLock { engine.inputNode }
        if !Self.isUsable(input) {
            // One retry on a rebuilt engine: right after the permission dialog is
            // accepted, this one still holds the pre-grant device state.
            input = lock.withLock {
                engine = AVAudioEngine()
                return engine.inputNode
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        // Re-checked after the only suspension point in this method: a `stop()`
        // that arrived while we slept found `isCapturing` still false and did
        // nothing, so carrying on here would open a microphone nobody can close.
        guard !lock.withLock({ stopRequested }) else {
            throw AudioCaptureError.noInputAvailable
        }
        guard Self.isUsable(input) else {
            throw AudioCaptureError.noInputAvailable
        }
        watchConfiguration(of: input)
        try openTap(on: input)
        isCapturing = true
        // Re-checked once more: `engine.start()` is not instant, and a `stop()`
        // that ran entirely before this line would otherwise leave the microphone
        // open behind it. Exactly one of the two tears the session down.
        // A device change during the start stops the engine before anyone listens for it.
        if lock.withLock({ stopRequested || !engine.isRunning }) {
            stop()
            throw AudioCaptureError.noInputAvailable
        }
    }

    /// The engine stops itself when the input device or its format changes, and
    /// reports it only through this notification.
    private func watchConfiguration(of input: AVAudioInputNode) {
        let engine = lock.withLock { self.engine }
        let format = input.outputFormat(forBus: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            // Tearing the engine down inside its own callback can deadlock.
            DispatchQueue.main.async {
                guard let self, self.isCapturing,
                      !engine.isRunning || input.outputFormat(forBus: 0) != format else { return }
                self.onStopped?(false)
            }
        }
        lock.withLock { configurationObserver = observer }
    }

    /// Install the tap and start the engine — or leave nothing behind.
    ///
    /// One unit of work, because the two steps are only correct together: a
    /// failed engine start must not leave a tap on the bus for the next attempt
    /// to collide with.
    private func openTap(on input: AVAudioInputNode) throws {
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            guard let samples = self.converter.convertToMono16k(buffer), !samples.isEmpty
            else { return }
            // No gain here. Every consumer reaches this capture through
            // `AudioRouter`, which boosts each chunk with the source's own
            // processor — doing it in both places would apply it twice.
            let chunk = AudioChunk(
                samples: samples,
                source: .microphone,
                timestamp: ProcessInfo.processInfo.systemUptime - Double(samples.count) / 16_000
            )
            self.onChunk?(chunk)
        }
        lock.withLock { tapInstalled = true }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            // Don't leave the tap installed on a failed start — a later retry
            // would try to install a second tap on the same bus.
            input.removeTap(onBus: 0)
            lock.withLock { tapInstalled = false }
            throw error
        }
    }

    public func stop() {
        // Recorded even when there is nothing to stop yet, so a `start()` parked
        // in its retry sleep aborts instead of opening a microphone the caller
        // has already given up on.
        //
        // The teardown is gated on the **tap**, not on `isCapturing`, which
        // `start()` sets only after the multi-millisecond `engine.start()`. It still
        // skips the work when nothing was ever installed, which keeps
        // `disable(.microphone)` on an idle capture from instantiating an input node
        // for no reason.
        let engine = lock.withLock { () -> AVAudioEngine? in
            stopRequested = true
            configurationObserver.map(NotificationCenter.default.removeObserver)
            configurationObserver = nil
            guard tapInstalled else { return nil }
            tapInstalled = false
            return self.engine
        }
        guard let engine else {
            isCapturing = false
            return
        }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isCapturing = false
    }

    /// Whether a tap can be installed on this node without raising.
    ///
    /// Both formats, both fields. `outputFormat` is what the tap is installed
    /// with; `inputFormat` is the hardware behind it, and the engine checks the
    /// tap against that too — a mismatch or an empty hardware format raises just
    /// as surely as an empty tap format.
    private static func isUsable(_ input: AVAudioInputNode) -> Bool {
        let output = input.outputFormat(forBus: 0)
        let hardware = input.inputFormat(forBus: 0)
        return output.sampleRate > 0 && output.channelCount > 0
            && hardware.sampleRate > 0 && hardware.channelCount > 0
    }
}

public enum AudioCaptureError: LocalizedError {
    case noInputAvailable
    case microphoneFailed
    case systemAudioUnavailable

    public var errorDescription: String? {
        switch self {
        case .noInputAvailable:
            return "找不到麥克風，請檢查輸入裝置 No microphone. Check the input."
        case .microphoneFailed:
            return "麥克風無法開啟，請重新連接 Could not open it. Please reconnect."
        case .systemAudioUnavailable:
            return "無法擷取，請檢查「螢幕錄製」權限後再試 Capture failed. Check Screen Recording and try again."
        }
    }
}
