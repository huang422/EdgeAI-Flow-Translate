import Foundation

/// Rests the accurate translation model when it fails or gets slow. The Mac translates one
/// request at a time, so its slow requests also hold up the live captions.
public struct AccurateModelGate: Sendable {
    private var closedUntil = -TimeInterval.infinity
    private var pause: TimeInterval = 60
    private var lastAnswer = -TimeInterval.infinity

    public init() {}

    public func isOpen(at now: TimeInterval) -> Bool { now >= closedUntil }

    /// Records one answer. No characters means that the request failed.
    ///
    /// On an M1 Pro an answer takes 0.2 s and 0.036 s per character, and up to twice as long
    /// next to speech recognition. After about 5 s without one, macOS has to load the model
    /// again, which takes over a second more.
    public mutating func record(characters: Int, seconds: TimeInterval, at now: TimeInterval) {
        let loading = now - seconds - lastAnswer > 4 ? 1.5 : 0
        lastAnswer = now
        if characters > 0, seconds <= min(5, 1.5 + loading + 0.06 * Double(characters)) {
            pause = 60
        } else {
            closedUntil = now + pause
            pause = min(pause * 2, 480)
        }
    }
}
