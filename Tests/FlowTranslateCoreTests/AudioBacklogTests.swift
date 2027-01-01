import Foundation
import Testing
@testable import FlowTranslateCore

@Suite struct AudioBacklogTests {
    /// Chunks of these sizes in turn, with their capture times.
    private func chunks(_ sizes: [Int], seconds: Double) -> [AudioChunk] {
        var fed = 0
        var all: [AudioChunk] = []
        while Double(fed) < seconds * 16_000 {
            let size = sizes[all.count % sizes.count]
            all.append(AudioChunk(samples: Array(repeating: 0, count: size), source: .system,
                                  timestamp: Double(fed) / 16_000))
            fed += size
        }
        return all
    }

    private static let sizes = [[320], [1_360], [320, 1_360, 7]]

    /// The model may take this long to load, however small the pieces are.
    @Test(arguments: sizes) func thirtySecondsAreKeptWhole(_ sizes: [Int]) {
        let audio = chunks(sizes, seconds: 30)
        var backlog = AudioBacklog()
        #expect(audio.allSatisfy { backlog.append($0) == 0 })
        #expect(backlog.removeAll() == audio)
        #expect(backlog.popFirst() == nil)
    }

    @Test(arguments: sizes) func onlyTheOldestAudioGoesAndItIsReported(_ sizes: [Int]) throws {
        let audio = chunks(sizes, seconds: 100)
        var backlog = AudioBacklog()
        let losses = audio.map { backlog.append($0) }.filter { $0 > 0 }
        // Each loss has to be longer than the jump `AudioHistory` takes for jitter, on top of it.
        #expect(losses.allSatisfy { $0 > 2 })
        var kept: [AudioChunk] = []
        while let chunk = backlog.popFirst() { kept.append(chunk) }
        #expect(kept == Array(audio.suffix(kept.count)))
        let seconds = Double(kept.reduce(0) { $0 + $1.samples.count }) / 16_000
        #expect(seconds >= 30 && seconds < 33.1)
        #expect(try abs(#require(kept.first).timestamp - losses.reduce(0, +)) < 0.001)
    }

    /// Audio that was already read does not count against the limit.
    @Test func aRecognizerThatKeepsUpLosesNothing() {
        var backlog = AudioBacklog()
        for chunk in chunks([320], seconds: 120) {
            #expect(backlog.append(chunk) == 0)
            #expect(backlog.popFirst() == chunk)
        }
    }

    @Test func aHugeChunkIsKept() {
        let huge = AudioChunk(samples: Array(repeating: 0, count: 40 * 16_000), source: .system, timestamp: 0)
        var backlog = AudioBacklog()
        #expect(backlog.append(huge) == 0)
        #expect(backlog.popFirst() == huge)
    }
}
