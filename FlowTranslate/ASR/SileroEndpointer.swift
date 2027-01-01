import Foundation
import FluidAudio
import FlowTranslateCore
import OSLog

/// Thin wrapper around FluidAudio's CoreML Silero VAD. Buffers audio into the
/// model's 4096-sample (256 ms) frames and forwards each frame through Silero's
/// own streaming state machine (double-threshold hysteresis + min-silence), which
/// emits `speechStart` / `speechEnd`. No aggregation here — the caller consumes the
/// events directly. Runs on the ANE; `nil` on load failure (caller fails loud).
actor SileroEndpointer {
    private static let log = Logger(subsystem: "dev.flowtranslate.app", category: "VoiceDetection")
    private let vad: VadManager
    private let segConfig: VadSegmentationConfig
    private var stream: VadStreamState
    private var buffer: [Float] = []
    private static let frame = VadManager.chunkSize   // 4096 samples (256 ms @16k)

    private var lastProbability: Float = 0
    private var hasFailed = false

    private static let enterThreshold: Float = 0.5
    private static let hysteresis: Float = 0.15

    /// Loads the VAD model (downloads on first run). `nil` on failure → fail loud.
    static func loadModel() async -> VadManager? {
        try? await VadManager(
            config: VadConfig(defaultThreshold: enterThreshold, computeUnits: .cpuAndNeuralEngine))
    }

    /// Trailing silence comes from the scenario tuning (video 0.70 s / meeting 0.80 s).
    init(vad: VadManager, tuning: SegmentationTuning) async {
        self.vad = vad
        segConfig = Self.segmentationConfig(for: tuning)
        stream = await vad.makeStreamState()
    }

    private static func segmentationConfig(for tuning: SegmentationTuning) -> VadSegmentationConfig {
        VadSegmentationConfig(
            minSilenceDuration: tuning.minSilence,
            negativeThresholdOffset: hysteresis)
    }

    /// The newest frame is above the level at which Silero calls speech started.
    var isSpeech: Bool { lastProbability >= Self.enterThreshold }

    /// The newest frame is above the level at which Silero calls speech ended.
    var isSpeechLikely: Bool { lastProbability >= Self.enterThreshold - Self.hysteresis }

    /// Drop buffered audio + LSTM state after a gap in the audio.
    func reset() async {
        buffer.removeAll(keepingCapacity: true)
        lastProbability = 0
        stream = await vad.makeStreamState()
    }

    /// Run the frames contained in `samples` through Silero, returning any
    /// start/end events. Leftover (<4096) is kept so frame boundaries stay continuous.
    func events(for samples: [Float]) async -> [VadStreamEvent] {
        buffer.append(contentsOf: samples)
        var out: [VadStreamEvent] = []
        while buffer.count >= Self.frame {
            let chunk = Array(buffer.prefix(Self.frame))
            buffer.removeFirst(Self.frame)
            do {
                let r = try await vad.processStreamingChunk(chunk, state: stream, config: segConfig)
                stream = r.state
                lastProbability = r.probability
                if let e = r.event { out.append(e) }
            } catch {
                // Once, because a broken model fails on every frame.
                if !hasFailed { Self.log.error("VAD step failed: \(String(reflecting: error), privacy: .public)") }
                hasFailed = true
            }
        }
        return out
    }
}
