import Testing
import Foundation
@testable import FlowTranslateCore

@Suite struct FileTranscriptStoreTests {
    private let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("flowtranslate-tests-\(UUID().uuidString)")

    private func segment(_ session: Session, _ index: Int, _ text: String) -> TranscriptSegment {
        TranscriptSegment(
            sessionId: session.id, index: index,
            startTime: TimeInterval(index), endTime: TimeInterval(index) + 1,
            source: .system, sourceText: text
        )
    }

    /// The only stored meeting, read the way the next launch reads it.
    private func onlyStoredMeeting() throws -> MeetingRecord {
        let history = try MeetingHistory(dataDirectory: dir)
        let items = history.items()
        #expect(items.count == 1)
        return try history.load(try #require(items.first).url)
    }

    @Test func persistsAndReloads() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try FileTranscriptStore(directory: dir)
        let session = store.beginSession(settings: .default)
        store.append(segment(session, 0, "hello"))
        store.append(segment(session, 1, "world"))
        store.flush()
        #expect(try onlyStoredMeeting().segments.map(\.sourceText) == ["hello", "world"])
    }

    @Test func updateTranslationPersists() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try FileTranscriptStore(directory: dir)
        let session = store.beginSession(settings: .default)
        let seg = segment(session, 0, "hello")
        store.append(seg)
        store.updateTranslation(segmentId: seg.id, translated: "你好")
        store.flush()
        #expect(try onlyStoredMeeting().segments.first?.translatedText == "你好")
    }

    @Test func updateSourceTextPersists() throws {
        // A repair that only lived in memory would be lost by a crash — the
        // corrected transcript has to be the durable one.
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try FileTranscriptStore(directory: dir)
        let session = store.beginSession(settings: .default)
        let seg = segment(session, 0, "we run it on cooper netties")
        store.append(seg)
        store.updateSourceText(segmentId: seg.id, corrected: "we run it on Kubernetes")
        store.flush()
        #expect(try onlyStoredMeeting().segments.first?.sourceText == "we run it on Kubernetes")
    }

    @Test func updateSpeakerPersists() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try FileTranscriptStore(directory: dir)
        let session = store.beginSession(settings: .default)
        let seg = segment(session, 0, "hello")
        store.append(seg)
        store.flush()
        store.updateSpeaker(segmentId: seg.id, label: "Claude Mango")
        store.flush()
        #expect(try onlyStoredMeeting().segments.first?.speakerLabel == "Claude Mango")
    }

    @Test func aCrashedMeetingIsKeptAsInterruptedWithItsLastSentenceAsLength() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try FileTranscriptStore(directory: dir)
        let session = store.beginSession(settings: .default)
        store.append(segment(session, 0, "interrupted"))
        store.append(segment(session, 1, "precious words"))
        store.flush()
        // The process dies without endSession(), then the user starts again.
        let relaunched = try FileTranscriptStore(directory: dir)
        let crashed = try #require(relaunched.history.latest())
        #expect(crashed.session.isActive)
        #expect(crashed.duration == 2)
        let next = relaunched.beginSession(settings: .default)
        #expect(relaunched.segments.isEmpty)
        relaunched.append(segment(next, 0, "new meeting"))
        relaunched.endSession()

        #expect(relaunched.history.items().count == 2)
        #expect(try relaunched.history.load(crashed.url).segments.map(\.sourceText)
            == ["interrupted", "precious words"])
    }

    @Test func startingAgainKeepsTheEndedMeeting() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try FileTranscriptStore(directory: dir)
        let session = store.beginSession(settings: .default)
        for index in 0..<158 { store.append(segment(session, index, "sentence \(index)")) }
        store.endSession()
        let file = try #require(store.fileURL)
        let bytes = try Data(contentsOf: file)

        _ = store.beginSession(settings: .default)
        store.flush()
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try store.open(file).segments.count == 158)
        #expect(store.session?.isActive == false)
    }

    /// Apple's translation of the last sentence can land after Stop, and is then
    /// only scheduled for the next checkpoint.
    @Test(arguments: [true, false])
    func aLateTranslationReachesTheOldFileBeforeSwitching(byStarting: Bool) throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try FileTranscriptStore(directory: dir)
        let other = store.beginSession(settings: .default)
        store.append(segment(other, 0, "older meeting"))
        store.endSession()
        let olderFile = try #require(store.fileURL)

        let session = store.beginSession(settings: .default)
        let last = segment(session, 0, "goodbye")
        store.append(last)
        store.endSession()
        let file = try #require(store.fileURL)
        store.updateTranslation(segmentId: last.id, translated: "再見")

        if byStarting { store.beginSession(settings: .default) } else { _ = try store.open(olderFile) }
        #expect(try store.history.load(file).segments.first?.translatedText == "再見")
    }

    @Test func aMeetingWithoutSentencesLeavesNoFile() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try FileTranscriptStore(directory: dir)
        store.beginSession(settings: .default)
        store.endSession()
        store.flush()
        #expect(store.history.items().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.history.directory.path).isEmpty)
    }

    @Test func summariesAreStoredWithTheMeetingAndExported() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try FileTranscriptStore(directory: dir)
        let session = store.beginSession(settings: .default)
        store.append(segment(session, 0, "we ship on Friday"))
        store.endSession()
        store.saveSummary(
            english: Summary(sessionId: session.id, overview: "Ship on Friday"),
            chinese: Summary(sessionId: session.id, overview: "週五上線"))

        #expect(store.history.latest()?.hasSummary == true)
        let record = try onlyStoredMeeting()
        for format in [ExportFormat.markdown, .plainText, .json] {
            let text = String(decoding: try TranscriptExporter().exportBilingual(
                session: record.session, segments: record.segments,
                chinese: record.summaryChinese, english: record.summaryEnglish, format: format), as: UTF8.self)
            #expect(text.contains("Ship on Friday") && text.contains("週五上線"))
        }
    }

    @Test func aDeletedMeetingIsNotWrittenBack() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try FileTranscriptStore(directory: dir)
        let session = store.beginSession(settings: .default)
        let seg = segment(session, 0, "delete me")
        store.append(seg)
        store.endSession()
        let file = try #require(store.fileURL)

        store.close()
        try FileManager.default.removeItem(at: file)
        store.updateTranslation(segmentId: seg.id, translated: "刪掉我")
        store.append(segment(session, 1, "too late"))
        store.flush()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(store.segments.isEmpty)
    }

    @Test func openingAnUnreadableFileKeepsTheCurrentMeeting() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try FileTranscriptStore(directory: dir)
        let session = store.beginSession(settings: .default)
        store.append(segment(session, 0, "still here"))
        store.endSession()
        let broken = store.history.directory.appendingPathComponent("broken.json")
        try Data("{".utf8).write(to: broken)
        #expect(throws: (any Error).self) { try store.open(broken) }
        #expect(store.segments.map(\.sourceText) == ["still here"])
        #expect(store.history.items().count == 1)
    }

    // MARK: - Files written by older versions

    /// What older versions wrote: the session and its segments, nothing else.
    private struct OldSnapshot: Codable {
        var session: Session
        var segments: [TranscriptSegment]
    }

    private func writeOldFile(_ name: String, startedAt: Double, ended: Bool, texts: [String]) throws -> Data {
        let session = Session(startedAt: Date(timeIntervalSince1970: startedAt),
                              endedAt: ended ? Date(timeIntervalSince1970: startedAt + 60) : nil)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // Pretty printed, so re-encoding instead of renaming would change the bytes.
        encoder.outputFormatting = [.prettyPrinted]
        let data = try encoder.encode(OldSnapshot(
            session: session, segments: texts.enumerated().map { segment(session, $0, $1) }))
        try data.write(to: dir.appendingPathComponent(name))
        return data
    }

    @Test(arguments: [true, false])
    func olderFilesAreRenamedOnceAndNeverRewritten(ended: Bool) throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let old = [
            try writeOldFile("current-session.json", startedAt: 3_000, ended: ended, texts: ["current"]),
            try writeOldFile("recovered-20260101-100000.json", startedAt: 2_000, ended: false, texts: ["one"]),
            try writeOldFile("recovered-20260101-100000-ABCD1234.json", startedAt: 1_000, ended: false, texts: ["two"]),
        ]
        let corrupt = Data("{ not json".utf8)
        try corrupt.write(to: dir.appendingPathComponent("recovered-20260102-100000.json"))
        try corrupt.write(to: dir.appendingPathComponent("unrelated.json"))

        for _ in 1...2 {
            let store = try FileTranscriptStore(directory: dir)
            let items = store.history.items()
            #expect(items.map(\.firstSentence) == ["current", "one", "two"])
            #expect(try items.map { try Data(contentsOf: $0.url) } == old)
            #expect(items.first?.session.isActive == !ended)
            #expect(Set(try fm.contentsOfDirectory(atPath: dir.path))
                == ["meetings", "recovered-20260102-100000.json", "unrelated.json"])
            // Opening an old meeting and starting a new one leaves its file as it is.
            _ = try store.open(try #require(items.first).url)
            store.beginSession(settings: .default)
        }
        #expect(try Data(contentsOf: dir.appendingPathComponent("recovered-20260102-100000.json")) == corrupt)
    }

    @Test func anOlderFileIsLeftAloneWhenItsNameIsTaken() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try FileTranscriptStore(directory: dir)
        let session = store.beginSession(settings: .default)
        store.append(segment(session, 0, "stored"))
        store.endSession()
        let file = try #require(store.fileURL)
        let stored = try Data(contentsOf: file)
        let old = dir.appendingPathComponent("current-session.json")
        try FileManager.default.copyItem(at: file, to: old)

        _ = try FileTranscriptStore(directory: dir)
        #expect(try Data(contentsOf: old) == stored)
        #expect(try Data(contentsOf: file) == stored)
    }
}
