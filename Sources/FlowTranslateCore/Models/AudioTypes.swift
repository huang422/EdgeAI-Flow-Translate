import Foundation

/// Unified audio chunk emitted by the capture layer (contracts/audio-capture.md).
/// Already converted to 16 kHz mono Float32.
public struct AudioChunk: Sendable, Equatable {
    public let samples: [Float]
    public let source: AudioSourceType
    public let timestamp: TimeInterval

    public init(samples: [Float], source: AudioSourceType, timestamp: TimeInterval) {
        self.samples = samples
        self.source = source
        self.timestamp = timestamp
    }
}

/// One recognized piece of a word, with its capture time.
public struct TimedTextToken: Sendable, Equatable {
    public let text: String
    public let startTime: TimeInterval

    public init(text: String, startTime: TimeInterval) {
        self.text = text
        self.startTime = startTime
    }
}

/// One finished sentence from the ASR stream (contracts/asr.md).
public struct ASRSegment: Sendable, Equatable, Identifiable {
    /// The id its live text already had.
    public let id: UUID
    public let text: String
    public let source: AudioSourceType
    /// Times of the first and last word.
    public let startTime: TimeInterval
    public let endTime: TimeInterval

    public init(id: UUID, text: String, source: AudioSourceType, startTime: TimeInterval, endTime: TimeInterval) {
        self.id = id
        self.text = text
        self.source = source
        self.startTime = startTime
        self.endTime = endTime
    }
}

/// ASR streaming event. `interim` drives the live display; `finalized` feeds
/// translation and the transcript store.
public enum TranscriptEvent: Sendable, Equatable {
    /// The open sentence so far, under the id it keeps when it is finalized.
    case interim(text: String, source: AudioSourceType, at: TimeInterval, id: UUID)
    case finalized(ASRSegment)
    /// The main voice of a finalized sentence. It follows later, or not at all.
    case speaker(id: UUID, label: String, source: AudioSourceType)
    /// The source fell silent, and everything it said is finalized.
    case paused(AudioSourceType)
}
