import Foundation

/// File-backed transcript store (FR-008): every meeting has its own JSON file in
/// `MeetingHistory`, so an unexpected quit loses at most the last checkpoint.
///
/// Mutations are checkpointed atomically at most 2.5 seconds after the first
/// pending change; continued activity cannot postpone the checkpoint. A file
/// without an end time belongs to a meeting that was interrupted.
///
/// This is a dependency-free alternative to SQLite that is fully unit-testable in
/// the pure-Swift core; the platform layer may still swap in GRDB/SQLite later.
public final class FileTranscriptStore: TranscriptStoring {
    public let history: MeetingHistory
    /// The open meeting's file. It exists on disk once the meeting has a sentence.
    public private(set) var fileURL: URL?
    private var record: MeetingRecord?
    private var indexById: [UUID: Int] = [:]

    /// Serial queue so disk writes never block the caller (the main thread).
    private let ioQueue = DispatchQueue(label: "dev.flowtranslate.transcript.io", qos: .utility)
    /// One scheduled checkpoint, shared by all changes until it fires.
    private var pendingWrite: DispatchWorkItem?
    private let checkpointInterval: TimeInterval = 2.5

    /// - Parameter directory: the app's data folder (created if missing).
    public init(directory: URL) throws {
        history = try MeetingHistory(dataDirectory: directory)
    }

    public var session: Session? { record?.session }
    public var segments: [TranscriptSegment] { record?.segments ?? [] }

    @discardableResult
    public func beginSession(settings: CaptionSettings) -> Session {
        // A late translation of the previous meeting belongs in its own file.
        flush()
        let s = Session(
            firstLanguage: settings.firstLanguage,
            secondLanguage: settings.secondCaptionEnabled ? settings.secondLanguage.rawValue : "",
            asrTier: settings.asrTier
        )
        record = MeetingRecord(session: s)
        fileURL = history.fileURL(for: s)
        indexById = [:]
        return s
    }

    /// Switch to a stored meeting. Only safe while nothing is being recorded.
    public func open(_ url: URL) throws -> MeetingRecord {
        flush()
        let opened = try history.load(url)
        record = opened
        fileURL = url
        indexById = Dictionary(opened.segments.enumerated().map { ($1.id, $0) },
                               uniquingKeysWith: { first, _ in first })
        return opened
    }

    /// Let go of the open meeting, so that a later write cannot recreate a deleted file.
    public func close() {
        flush()
        record = nil
        fileURL = nil
        indexById = [:]
    }

    public func append(_ segment: TranscriptSegment) {
        guard let count = record?.segments.count else { return }
        indexById[segment.id] = count
        record?.segments.append(segment)
        scheduleWrite()
    }

    public func updateTranslation(segmentId: UUID, translated: String) {
        guard let i = indexById[segmentId] else { return }
        record?.segments[i].translatedText = translated
        scheduleWrite()
    }

    public func updateSourceText(segmentId: UUID, corrected: String) {
        guard let i = indexById[segmentId] else { return }
        record?.segments[i].sourceText = corrected
        scheduleWrite()
    }

    public func updateSpeaker(segmentId: UUID, label: String) {
        guard let i = indexById[segmentId] else { return }
        record?.segments[i].speakerLabel = label
        scheduleWrite()
    }

    public func endSession() {
        record?.session.endedAt = Date()
        scheduleWrite()
        flush()   // guarantee the end-of-meeting state is durable on disk
    }

    public func saveSummary(english: Summary, chinese: Summary) {
        record?.summaryEnglish = english
        record?.summaryChinese = chinese
        scheduleWrite()
        flush()
    }

    /// Coalesce frequent updates into at most one write per `checkpointInterval`,
    /// instead of re-encoding the whole transcript on every sentence. Assumes
    /// mutations happen on the main thread (they do, from the capture pipeline).
    private func scheduleWrite() {
        guard pendingWrite == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.pendingWrite = nil
            self?.persist()
        }
        pendingWrite = work
        DispatchQueue.main.asyncAfter(deadline: .now() + checkpointInterval, execute: work)
    }

    /// Write any pending change and block until it's on disk (durability point).
    /// Without a pending change the file is left exactly as it is.
    public func flush() {
        if let pendingWrite {
            pendingWrite.cancel()
            self.pendingWrite = nil
            persist()
        }
        ioQueue.sync {}
    }

    private func persist() {
        // A meeting without a single sentence is not worth keeping.
        guard let record, let fileURL, !record.segments.isEmpty else { return }
        // Snapshot on the caller thread (cheap), then encode + write off-thread
        // so the live caption loop is never blocked by disk I/O.
        ioQueue.async { try? MeetingHistory.write(record, to: fileURL) }
    }
}
