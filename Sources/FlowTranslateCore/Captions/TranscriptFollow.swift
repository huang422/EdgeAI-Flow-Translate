import Foundation

/// Whether the transcript window follows new captions or stays where the reader
/// scrolled to, and how many old lines it may drop.
public struct TranscriptFollow: Equatable, Sendable {
    /// Lines kept in the window. The stored meeting always keeps everything.
    static let lineLimit = 3_000
    static let trimBlock = 500
    /// Points from the end that still count as being at the end.
    static let endMargin = 24.0

    public private(set) var isFollowing: Bool
    /// Finished sentences that arrived since the reader scrolled away.
    public private(set) var unseenCount = 0
    /// Lines dropped from the window so far.
    public private(set) var trimmedCount = 0

    public init(isFollowing: Bool = true) { self.isFollowing = isFollowing }

    /// Only the reader's own scrolling counts: replacing the live row with the
    /// finished one also moves the offset.
    public mutating func userScrolled(distanceToEnd: Double) {
        isFollowing = distanceToEnd <= Self.endMargin
        if isFollowing { unseenCount = 0 }
    }

    public mutating func jumpToLatest() {
        isFollowing = true
        unseenCount = 0
    }

    /// Record one new line. Returns how many of the oldest lines to drop.
    public mutating func lineAdded(total: Int) -> Int {
        guard isFollowing else {
            // Dropping rows above the reader would move the text being read.
            unseenCount += 1
            return 0
        }
        guard total > Self.lineLimit else { return 0 }
        let dropped = total - Self.lineLimit + Self.trimBlock
        trimmedCount += dropped
        return dropped
    }
}
