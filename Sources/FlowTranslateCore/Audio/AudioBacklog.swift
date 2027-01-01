import Foundation

/// Audio that waits for the recognizer, oldest first.
///
/// Counted in seconds, because the size of a chunk is up to the capture device. When the
/// recognizer falls further behind than the limit, the oldest audio goes, or captions would stay
/// late for the rest of the meeting.
public struct AudioBacklog: Sendable {
    private static let sampleRate = 16_000
    /// Longer than a start that has to wait for another model, about 25 s.
    private static let limit = 30 * sampleRate
    /// Dropped in one piece, so that the recognizer sees one gap and starts afresh behind it. Many
    /// small holes would only garble the words.
    private static let step = 3 * sampleRate

    private var chunks: [AudioChunk] = []
    private var samples = 0

    public init() {}

    public var isEmpty: Bool { chunks.isEmpty }

    /// Returns the seconds of old audio that had to go.
    public mutating func append(_ chunk: AudioChunk) -> TimeInterval {
        chunks.append(chunk)
        samples += chunk.samples.count
        guard samples > Self.limit + Self.step else { return 0 }
        let before = samples
        var dropped = 0
        while samples - chunks[dropped].samples.count >= Self.limit {
            samples -= chunks[dropped].samples.count
            dropped += 1
        }
        chunks.removeFirst(dropped)
        return Double(before - samples) / Double(Self.sampleRate)
    }

    public mutating func popFirst() -> AudioChunk? {
        guard !chunks.isEmpty else { return nil }
        let chunk = chunks.removeFirst()
        samples -= chunk.samples.count
        return chunk
    }

    public mutating func removeAll() -> [AudioChunk] {
        defer { self = AudioBacklog() }
        return chunks
    }
}
