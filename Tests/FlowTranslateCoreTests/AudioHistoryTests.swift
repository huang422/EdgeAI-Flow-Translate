import Foundation
import Testing
@testable import FlowTranslateCore

@Suite struct AudioHistoryTests {
    /// 40 ms chunks whose samples hold their own capture time.
    private func chunk(at time: TimeInterval) -> AudioChunk {
        AudioChunk(samples: (0..<640).map { Float(time) + Float($0) / 16_000 }, source: .system, timestamp: time)
    }

    private func history(from start: TimeInterval, seconds: Int) -> AudioHistory {
        var history = AudioHistory()
        for index in 0..<(seconds * 25) { history.append(chunk(at: start + Double(index) * 0.04)) }
        return history
    }

    /// The diarizer reads ten seconds at a time. One sample more starts a second window.
    @Test(arguments: [35.123_456, 42.345_678, 47.77, 60.0])
    func aSpeakerWindowIsNeverLongerThanTenSeconds(_ end: TimeInterval) {
        let clip = history(from: 0, seconds: 60).clip(endingAt: end, seconds: 10)
        #expect(clip.samples.count == 160_000)
    }

    @Test func aClipHoldsTheAudioOfItsTime() throws {
        // Long enough to have dropped its oldest audio several times.
        let history = history(from: 100, seconds: 90)
        #expect(abs(history.endTime - 190) < 0.001)
        let clip = history.clip(endingAt: 180, seconds: 10)
        #expect(abs(clip.startTime - 170) < 0.001)
        #expect(try abs(#require(clip.samples.first) - 170) < 0.01)
        #expect(try abs(#require(clip.samples.last) - 180) < 0.01)
        #expect(history.clip(endingAt: 120, seconds: 10).samples.isEmpty)
        #expect(history.clip(endingAt: 180, seconds: -1).samples.isEmpty)
    }

    @Test func onlyAGapBreaksTheAudio() {
        var history = history(from: 0, seconds: 5)
        #expect(history.isContinued(by: chunk(at: 5.3)))         // a late callback
        #expect(history.isContinued(by: chunk(at: 4.7)))
        #expect(!history.isContinued(by: chunk(at: 6.5)))
        // Many small gaps shift the times as much as one large gap.
        for index in 0..<10 where history.isContinued(by: chunk(at: 5 + Double(index) * 0.2)) {
            history.append(chunk(at: 5 + Double(index) * 0.2))
        }
        #expect(!history.isContinued(by: chunk(at: 7)))
        history.resume(at: 7)
        #expect(history.isContinued(by: chunk(at: 7)))
    }

    /// The microphone delivers nothing while the other side is playing. The voice from before
    /// still fills the window, and the sentence after the gap keeps its own times.
    @Test func aWindowAfterAGapReachesBackOverIt() throws {
        var history = history(from: 0, seconds: 20)
        history.resume(at: 60)
        for index in 0..<50 { history.append(chunk(at: 60 + Double(index) * 0.04)) }
        #expect(abs(history.endTime - 62) < 0.001)
        let clip = history.clip(endingAt: 62, seconds: 10)
        #expect(clip.samples.count == 160_000)
        #expect(try abs(#require(clip.samples.first) - 12) < 0.01)
        #expect(abs(clip.samples[128_000] - 60) < 0.01)
        #expect(try abs(#require(clip.samples.last) - 62) < 0.01)
        #expect(abs(clip.startTime - 52) < 0.001)
    }
}
