import Foundation

/// Which of Apple's on-device models translates the sentence still being spoken, and which
/// one translates finished sentences.
public struct TranslationRoute: Hashable, Sendable {
    public enum Model: String, Sendable {
        /// The system's own pick. macOS before 26.4 offers no choice.
        case system
        case fast, accurate
    }

    public enum Availability: Sendable { case installed, downloadable, unsupported }

    public let source: String
    public let target: String
    /// Nil when the only model for the pair is too slow to follow speech.
    public let live: Model?
    public let final: Model

    /// The model a finished sentence goes to first.
    public var first: Model { live ?? final }
    public var isTwoSpeed: Bool { live == .fast && final == .accurate }

    /// Nil when Apple cannot translate the pair.
    public init?(source: String, target: String, fast: Availability, accurate: Availability) {
        self.source = source
        self.target = target
        switch (fast, accurate) {
        case (.unsupported, .unsupported): return nil
        case (.unsupported, _): (live, final) = (nil, .accurate)
        case (_, .installed): (live, final) = (.fast, .accurate)
        default: (live, final) = (.fast, .fast)
        }
    }

    public init(system source: String, target: String) {
        self.source = source
        self.target = target
        (live, final) = (.system, .system)
    }
}
