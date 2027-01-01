import Foundation

/// A stretch of audio in which one voice was heard.
public struct SpeakerTurn: Sendable, Equatable {
    public let label: String
    public let startTime: TimeInterval
    public let endTime: TimeInterval

    public init(label: String, startTime: TimeInterval, endTime: TimeInterval) {
        self.label = label
        self.startTime = startTime
        self.endTime = endTime
    }

    /// The voice with the most time between `start` and `end`, or nil when nobody was heard there.
    public static func mainSpeaker(in turns: [SpeakerTurn], from start: TimeInterval, to end: TimeInterval) -> String? {
        var totals: [String: TimeInterval] = [:]
        for turn in turns {
            let overlap = min(end, turn.endTime) - max(start, turn.startTime)
            if overlap > 0 { totals[turn.label, default: 0] += overlap }
        }
        return totals.max { $0.value < $1.value }?.key
    }
}
