import Foundation
import Testing
@testable import FlowTranslateCore

@Suite struct SpeakerFinalizationQueueTests {
    @Test func namesArriveInOrderAndOverloadDropsOnlyTheOldestWaitingOnes() async {
        let queue = SpeakerFinalizationQueue(capacity: 2)
        let release = DispatchSemaphore(value: 0)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let named = Names()
        queue.submit {
            signal.yield()
            release.wait()
            named.append(1)
        }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        for sentence in 2...4 { queue.submit { named.append(sentence) } }
        #expect(named.all.isEmpty)
        release.signal()
        await queue.drain()
        #expect(named.all == [1, 3, 4])
        queue.cancel()
        queue.submit { named.append(5) }
        await queue.drain()
        #expect(named.all == [1, 3, 4])
    }

    @Test func theSpeakerWithTheMostTimeInTheSentenceNamesIt() {
        let turns = [SpeakerTurn(label: "A", startTime: 0, endTime: 6),
                     SpeakerTurn(label: "B", startTime: 6, endTime: 7.5),
                     SpeakerTurn(label: "A", startTime: 7.5, endTime: 8),
                     SpeakerTurn(label: "B", startTime: 8, endTime: 9)]
        #expect(SpeakerTurn.mainSpeaker(in: turns, from: 5, to: 9) == "B")
        #expect(SpeakerTurn.mainSpeaker(in: turns, from: 0, to: 9) == "A")
        #expect(SpeakerTurn.mainSpeaker(in: turns, from: 9, to: 12) == nil)
        #expect(SpeakerTurn.mainSpeaker(in: [], from: 0, to: 1) == nil)
    }
}

private final class Names: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int] = []

    var all: [Int] { lock.withLock { values } }
    func append(_ value: Int) { lock.withLock { values.append(value) } }
}
