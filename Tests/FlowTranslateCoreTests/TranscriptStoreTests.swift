import Testing
import Foundation
@testable import FlowTranslateCore

@Suite struct TranscriptStoreTests {
    private func makeSegment(_ session: Session, index: Int, text: String) -> TranscriptSegment {
        TranscriptSegment(
            sessionId: session.id,
            index: index,
            startTime: TimeInterval(index),
            endTime: TimeInterval(index) + 1,
            source: .system,
            sourceText: text
        )
    }

    @Test func appendKeepsTheSentence() {
        let store = InMemoryTranscriptStore()
        let session = store.beginSession(settings: .default)
        store.append(makeSegment(session, index: 0, text: "hello"))
        #expect(store.segments.map(\.sourceText) == ["hello"])
    }

    @Test func updateTranslation() {
        let store = InMemoryTranscriptStore()
        let session = store.beginSession(settings: .default)
        let seg = makeSegment(session, index: 0, text: "hello")
        store.append(seg)
        store.updateTranslation(segmentId: seg.id, translated: "你好")
        #expect(store.segments.first?.translatedText == "你好")
    }

    @Test func updateSourceTextReplacesTheRecognizedLine() {
        // The accurate track: a gated repair replaces the stored text, which is
        // what the summary and the exports read.
        let store = InMemoryTranscriptStore()
        let session = store.beginSession(settings: .default)
        let seg = makeSegment(session, index: 0, text: "we run it on cooper netties")
        store.append(seg)
        store.updateSourceText(segmentId: seg.id, corrected: "we run it on Kubernetes")
        #expect(store.segments.first?.sourceText == "we run it on Kubernetes")
    }

    @Test func aLateSpeakerNameReachesItsSentence() {
        let store = InMemoryTranscriptStore()
        let session = store.beginSession(settings: .default)
        let segments = ["hello", "hi"].enumerated().map { makeSegment(session, index: $0, text: $1) }
        segments.forEach(store.append)
        store.updateSpeaker(segmentId: segments[0].id, label: "Claude Mango")
        #expect(store.segments.map(\.speakerLabel) == ["Claude Mango", nil])
    }

    @Test func updatesForUnknownSegmentsAreIgnored() {
        let store = InMemoryTranscriptStore()
        let session = store.beginSession(settings: .default)
        store.append(makeSegment(session, index: 0, text: "hello"))
        store.updateSourceText(segmentId: UUID(), corrected: "should not land")
        store.updateTranslation(segmentId: UUID(), translated: "should not land")
        store.updateSpeaker(segmentId: UUID(), label: "should not land")
        #expect(store.segments.first?.sourceText == "hello")
        #expect(store.segments.first?.translatedText == nil)
        #expect(store.segments.first?.speakerLabel == nil)
    }

    @Test func endSessionSetsEndedAt() {
        let store = InMemoryTranscriptStore()
        _ = store.beginSession(settings: .default)
        store.endSession()
        #expect(store.session?.endedAt != nil)
        #expect(store.session?.isActive == false)
    }
}
