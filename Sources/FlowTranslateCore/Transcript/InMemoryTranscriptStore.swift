import Foundation

/// In-memory transcript store (contracts/transcript-store.md).
/// The platform App layer can add SQLite/file persistence on top (see FileTranscriptStore).
public final class InMemoryTranscriptStore: TranscriptStoring {
    private(set) public var session: Session?
    private var _segments: [TranscriptSegment] = []
    private var indexById: [UUID: Int] = [:]

    public init() {}

    public var segments: [TranscriptSegment] { _segments }

    @discardableResult
    public func beginSession(settings: CaptionSettings) -> Session {
        let s = Session(
            firstLanguage: settings.firstLanguage,
            secondLanguage: settings.secondCaptionEnabled ? settings.secondLanguage.rawValue : "",
            asrTier: settings.asrTier
        )
        session = s
        _segments.removeAll()
        indexById.removeAll()
        return s
    }

    public func append(_ segment: TranscriptSegment) {
        indexById[segment.id] = _segments.count
        _segments.append(segment)
    }

    public func updateTranslation(segmentId: UUID, translated: String) {
        guard let i = indexById[segmentId] else { return }
        _segments[i].translatedText = translated
    }

    public func updateSourceText(segmentId: UUID, corrected: String) {
        guard let i = indexById[segmentId] else { return }
        _segments[i].sourceText = corrected
    }

    public func updateSpeaker(segmentId: UUID, label: String) {
        guard let i = indexById[segmentId] else { return }
        _segments[i].speakerLabel = label
    }

    public func endSession() {
        session?.endedAt = Date()
    }
}
