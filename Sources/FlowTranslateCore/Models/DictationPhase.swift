/// Where one ⌃⌥Space dictation stands, and what each key does there.
public enum DictationPhase: Equatable, Sendable {
    case idle
    /// Fetching the recognizer's files, on the first use only.
    case downloading(fraction: Double)
    case warming
    case listening
    /// The recognizer stopped by itself. The microphone is closed and the words
    /// heard so far wait for the next press.
    case interrupted
    /// Microphone closed, waiting for the sentence still being decoded.
    case finishing
    /// Loading the language model the chosen mode needs. `download` is the fraction
    /// of its files on disk, during the first download only.
    case preparingModel(download: Double?)
    case tidying(fraction: Double)
    case compiling(tokens: Int)
    case inserting
    /// Cancelled, waiting for a generation to stop.
    case cancelling
    case failed(String)

    public enum Press: Equatable, Sendable { case start, finish, cancel, ignore }

    /// What ⌃⌥Space does. Once speech is captured, a press never discards it.
    public var press: Press {
        switch self {
        case .idle, .failed: return .start
        case .listening, .interrupted: return .finish
        case .downloading, .warming: return .cancel
        case .finishing, .preparingModel, .tidying, .compiling, .inserting, .cancelling: return .ignore
        }
    }

    public enum Escape: Equatable, Sendable { case ignore, closeNote, discard, keepWords }

    /// What ⎋ and ✕ do. Speaking can be thrown away; a finished dictation that is
    /// only waiting keeps its words, and an inserted one has nothing to undo.
    public var escape: Escape {
        switch self {
        case .idle, .inserting, .cancelling: return .ignore
        case .failed: return .closeNote
        case .downloading, .warming, .listening: return .discard
        case .interrupted, .finishing, .preparingModel, .tidying, .compiling: return .keepWords
        }
    }

    /// Whether the shared language model may be in use. Unloading it under a live
    /// generation crashes, so a cancel has to wait for these to end.
    public var holdsLanguageModel: Bool {
        switch self {
        case .preparingModel, .tidying, .compiling: return true
        default: return false
        }
    }
}
