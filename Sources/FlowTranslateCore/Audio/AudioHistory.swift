import Foundation

/// The newest seconds of one source's audio, addressed by capture time.
public struct AudioHistory: Sendable {
    public struct Clip: Sendable {
        public let samples: [Float]
        public let startTime: TimeInterval
    }

    private static let sampleRate = 16_000.0
    private static let maxSeconds = 30.0
    /// Capture times jitter with the callbacks, so only a larger jump means lost audio.
    private static let tolerance: TimeInterval = 1

    private var samples: [Float] = []
    private var startTime: TimeInterval = 0

    public init() {}

    public var endTime: TimeInterval { startTime + Double(samples.count) / Self.sampleRate }

    /// False after a gap, such as dropped chunks or a muted microphone. The times of everything
    /// after it would be wrong.
    public func isContinued(by chunk: AudioChunk) -> Bool {
        samples.isEmpty || abs(chunk.timestamp - endTime) <= Self.tolerance
    }

    public mutating func append(_ chunk: AudioChunk) {
        if samples.isEmpty { startTime = chunk.timestamp }
        samples += chunk.samples
        // Trimmed in larger steps, because every trim moves the whole buffer.
        let limit = Int(Self.maxSeconds * Self.sampleRate)
        if samples.count > limit * 5 / 4 {
            let excess = samples.count - limit
            samples.removeFirst(excess)
            startTime += Double(excess) / Self.sampleRate
        }
    }

    /// At most `seconds` of audio, ending at `end`.
    public func clip(endingAt end: TimeInterval, seconds: TimeInterval) -> Clip {
        let upper = min(samples.count, max(0, Int(((end - startTime) * Self.sampleRate).rounded())))
        let lower = max(0, upper - Int(max(0, seconds) * Self.sampleRate))
        return Clip(samples: Array(samples[lower..<upper]), startTime: startTime + Double(lower) / Self.sampleRate)
    }

    /// Closes up a gap that ended at `time`. The audio before it keeps wrong times, but it still
    /// tells the diarizer whose voice comes after.
    public mutating func resume(at time: TimeInterval) {
        startTime = time - Double(samples.count) / Self.sampleRate
    }
}
