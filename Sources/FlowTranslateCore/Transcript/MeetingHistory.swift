import Foundation

/// One meeting as it is stored on disk.
public struct MeetingRecord: Codable, Sendable, Equatable {
    public var session: Session
    public var segments: [TranscriptSegment]
    public var summaryEnglish: Summary?
    public var summaryChinese: Summary?

    public init(session: Session, segments: [TranscriptSegment] = [],
                summaryEnglish: Summary? = nil, summaryChinese: Summary? = nil) {
        self.session = session
        self.segments = segments
        self.summaryEnglish = summaryEnglish
        self.summaryChinese = summaryChinese
    }
}

/// What the meeting list shows about one stored meeting.
public struct MeetingListItem: Identifiable, Sendable, Equatable {
    public let url: URL
    public let session: Session
    public let duration: TimeInterval
    public let sentenceCount: Int
    public let firstSentence: String
    public let hasSummary: Bool
    public let bytes: Int
    public var id: URL { url }
}

/// The folder of stored meetings: one JSON file each, named by start time.
public struct MeetingHistory: Sendable {
    /// Above this total the list suggests cleaning up. Nothing is ever deleted automatically.
    public static let sizeNoticeBytes = 200_000_000

    public let directory: URL

    public init(dataDirectory: URL) throws {
        directory = dataDirectory.appendingPathComponent("meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        adoptOlderFiles(from: dataDirectory)
    }

    /// Renames only, so a mistake here can never damage a transcript. Files that
    /// cannot be read, or whose new name is taken, stay where they are.
    private func adoptOlderFiles(from dataDirectory: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dataDirectory.path)) ?? []
        for name in names where name == "current-session.json"
            || (name.hasPrefix("recovered-") && name.hasSuffix(".json")) {
            let url = dataDirectory.appendingPathComponent(name)
            guard let record = try? load(url), !record.segments.isEmpty else { continue }
            try? FileManager.default.moveItem(at: url, to: fileURL(for: record.session))
        }
    }

    public func fileURL(for session: Session) -> URL {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        return directory.appendingPathComponent(
            "\(stamp.string(from: session.startedAt))-\(session.id.uuidString.prefix(8)).json")
    }

    public func load(_ url: URL) throws -> MeetingRecord {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(MeetingRecord.self, from: Data(contentsOf: url))
    }

    static func write(_ record: MeetingRecord, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(record).write(to: url, options: .atomic)
    }

    /// Every readable meeting, newest first. Decodes each file, so call it off the main thread.
    public func items() -> [MeetingListItem] { files().compactMap(item) }

    /// The newest readable meeting, without decoding the older ones.
    public func latest() -> MeetingListItem? { files().lazy.compactMap(item).first }

    private func files() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.sorted(by: >)
            .map { directory.appendingPathComponent($0) }
    }

    private func item(_ url: URL) -> MeetingListItem? {
        guard let record = try? load(url) else { return nil }
        let session = record.session
        // An interrupted meeting has no end time, so its last sentence stands in.
        let duration = session.endedAt.map { $0.timeIntervalSince(session.startedAt) }
            ?? record.segments.map(\.endTime).max() ?? 0
        return MeetingListItem(
            url: url, session: session, duration: duration,
            sentenceCount: record.segments.count,
            firstSentence: record.segments.first?.sourceText ?? "",
            hasSummary: record.summaryEnglish != nil || record.summaryChinese != nil,
            bytes: (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
}
