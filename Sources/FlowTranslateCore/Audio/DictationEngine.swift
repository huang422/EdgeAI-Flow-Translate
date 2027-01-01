import Foundation

/// One recognizer, as dictation needs it.
///
/// `DictationSession` owns what is the same for every recognizer: the microphone
/// permission, the borrowed audio sink and the start/stop state. An engine only
/// turns audio into text.
@MainActor
public protocol DictationEngine: AnyObject, Sendable {
    /// The sentence in progress, revised as it is heard.
    var onInterim: ((String) -> Void)? { get set }
    /// One finished segment, appended to whatever came before.
    var onFinalized: ((String) -> Void)? { get set }
    /// 0…1 while model assets are being fetched, if this engine fetches any.
    var onDownloadProgress: ((Double) -> Void)? { get set }
    /// Recognition ended by itself. Never called for an ordinary stop or cancel.
    var onFailure: (() -> Void)? { get set }

    /// Whether finalized segments already carry the spacing that belongs between
    /// them. Adding a space to segments that do puts one inside Chinese sentences.
    var segmentsCarryTheirOwnSpacing: Bool { get }

    /// Get whatever this engine needs for `language`, without opening the microphone.
    func prepare(language: String) async throws

    /// Begin accepting audio through `feed`.
    func startStream() async throws

    /// One chunk of 16 kHz mono audio, on the capture thread.
    nonisolated func feed(_ chunk: AudioChunk)

    /// Stop taking audio. A trailing finalize may still arrive afterwards.
    func closeInput()

    /// Wait until every result this engine is going to produce has been delivered.
    func drain() async

    /// Give back anything shared and tear down anything private. Safe to repeat.
    func release()
}

public enum DictationEngineError: LocalizedError {
    case modelUnavailable
    case localeUnsupported(String)
    case downloadFailed
    case captureFailed

    public var errorDescription: String? {
        switch self {
        case .modelUnavailable:
            return "語音模型載入失敗 ASR model failed to load"
        case let .localeUnsupported(code):
            return "此引擎不支援「\(code)」 Language not supported by this engine"
        case .downloadFailed:
            return "語音檔下載失敗，請檢查網路 Download failed. Check the network."
        case .captureFailed:
            return "無法開始錄音 Could not start recording"
        }
    }
}
