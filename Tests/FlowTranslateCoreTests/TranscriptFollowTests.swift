import Testing
@testable import FlowTranslateCore

@Suite struct TranscriptFollowTests {
    @Test func scrollingUpStopsFollowingAndCountsNewSentences() {
        var follow = TranscriptFollow()
        follow.userScrolled(distanceToEnd: 400)
        #expect(!follow.isFollowing)
        for total in 1...3 { #expect(follow.lineAdded(total: total) == 0) }
        #expect(follow.unseenCount == 3)
        follow.jumpToLatest()
        #expect(follow.isFollowing && follow.unseenCount == 0)
    }

    @Test func scrollingBackToTheEndFollowsAgain() {
        var follow = TranscriptFollow()
        follow.userScrolled(distanceToEnd: 400)
        _ = follow.lineAdded(total: 1)
        follow.userScrolled(distanceToEnd: 25)
        #expect(!follow.isFollowing)
        follow.userScrolled(distanceToEnd: 24)
        #expect(follow.isFollowing && follow.unseenCount == 0)
    }

    /// 3,500 sentences: the window stays bounded and says how many it dropped.
    @Test func trimsInBlocksWhileFollowing() {
        var follow = TranscriptFollow()
        var lines: [Int] = []
        var trims = 0
        for index in 0..<3_500 {
            lines.append(index)
            let dropped = follow.lineAdded(total: lines.count)
            if dropped > 0 { trims += 1 }
            lines.removeFirst(dropped)
            #expect(lines.count <= TranscriptFollow.lineLimit)
        }
        #expect(trims == 1)
        #expect(lines.last == 3_499)
        #expect(lines.first == follow.trimmedCount)
    }

    @Test func neverTrimsAboveAReader() {
        var follow = TranscriptFollow()
        follow.userScrolled(distanceToEnd: 1_000)
        #expect(follow.lineAdded(total: 5_000) == 0)
        follow.jumpToLatest()
        // The rows kept for the reader go with the next sentence.
        #expect(follow.lineAdded(total: 5_001) == 2_501)
        #expect(follow.trimmedCount == 2_501)
    }
}
