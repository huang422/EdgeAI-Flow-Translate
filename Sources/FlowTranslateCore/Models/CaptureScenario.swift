import Foundation

/// What the *system audio* actually is, chosen by the user in Settings. Produced
/// content (videos, courses) is edited speech: pauses are short and sit at
/// sentence boundaries. Live human speech (meetings) contains long mid-sentence
/// "thinking" pauses, so it takes a longer silence to call an utterance finished.
public enum CaptureScenario: String, Codable, Sendable, CaseIterable, Identifiable {
    /// System audio is produced/edited content (YouTube, courses, films).
    case video
    /// System audio is live human speech (online meeting, webinar Q&A).
    case meeting

    public var id: String { rawValue }
}

/// Per-source utterance-segmentation timing, derived from the scenario.
///
/// Values are grounded in what streaming-caption products ship:
/// Azure Speech segments at ~500 ms of silence, AssemblyAI defaults to 700 ms and
/// recommends longer for multi-speaker conversation, Deepgram recommends ≥1000 ms
/// for utterance ends, and FluidAudio's own default is 750 ms. Linguistics
/// literature (Goldman-Eisler 1968; Heldner & Edlund 2010) shows read/produced
/// speech pauses are 0.15–0.5 s at syntactic boundaries only, while spontaneous
/// speech hesitates 0.5–1.5 s mid-sentence — hence the two profiles.
public struct SegmentationTuning: Sendable, Equatable {
    /// Trailing silence that ends an utterance (Silero VAD `minSilenceDuration`).
    public let minSilence: TimeInterval
    /// Minimum voiced time before an utterance may finalize (drops blips/coughs).
    public let minSpeech: TimeInterval

    public init(minSilence: TimeInterval, minSpeech: TimeInterval) {
        self.minSilence = minSilence
        self.minSpeech = minSpeech
    }

    /// Allow natural clause pauses in produced audio without holding live text.
    public static let video = SegmentationTuning(minSilence: 0.70, minSpeech: 0.30)
    /// Live speech: tolerate mid-sentence thinking pauses; drop short backchannels
    /// ("mm-hm") via the longer minSpeech.
    public static let meeting = SegmentationTuning(minSilence: 0.80, minSpeech: 0.40)

    public static func forScenario(_ scenario: CaptureScenario) -> SegmentationTuning {
        switch scenario {
        case .video: return .video
        case .meeting: return .meeting
        }
    }

    /// Tuning for one audio source. The scenario describes the *system* audio;
    /// the microphone is always a live human speaking, so it always uses the
    /// meeting profile regardless of scenario.
    public static func forSource(_ source: AudioSourceType, scenario: CaptureScenario) -> SegmentationTuning {
        source == .microphone ? .meeting : forScenario(scenario)
    }
}

/// How readily the diarizer treats two segments as different people.
///
/// One value cannot serve every room, which is why this is a setting rather than
/// a constant. The dial is a cosine distance between voice embeddings: below it
/// a segment joins the nearest known speaker, above it a new speaker is created.
///
/// - Two people on one microphone sit far apart in embedding space, and the risk
///   is *over*-segmentation — the same voice picked up at two distances, or
///   across a cough, drifting past the threshold and becoming a second person.
///   A loose threshold is right.
/// - Five people on a conference call are compressed by the codec and recorded
///   through one channel, so their embeddings crowd together and the risk is
///   *under*-segmentation — everyone collapsing into two or three speakers. A
///   tight threshold is right.
///
/// Those are opposite corrections, so no single default serves both.
public enum DiarizationSensitivity: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Fewest speakers. Merges readily — pick it when a two-person conversation
    /// is being reported as four.
    case merge
    /// The default.
    case balanced
    /// Most speakers. Separates readily — pick it when five people are collapsing
    /// into two.
    case split

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .merge: return "偏合併 Fewer speakers"
        case .balanced: return "標準 Balanced"
        case .split: return "偏分離 More speakers"
        }
    }

    public var explanation: String {
        switch self {
        case .merge:
            return "同一人出現好幾個名字時選這個，適合兩人對談。\nWhen one person gets several names, as in a talk between two."
        case .balanced:
            return "適合多數會議。\nRight for most meetings."
        case .split:
            return "好幾個人共用一個名字時選這個，適合五人以上。\nWhen several people share one name, as in a call with five or more."
        }
    }

    /// The cosine-distance threshold handed to the clustering config.
    ///
    /// FluidAudio derives the speaker-assignment threshold as `× 1.2` and the
    /// embedding-update threshold as `× 0.8`, so `balanced` lands on 0.66 / 0.44
    /// — the values `SpeakerManager` documents as its own defaults.
    public var clusteringThreshold: Float {
        switch self {
        case .merge: return 0.68
        case .balanced: return 0.55
        case .split: return 0.46
        }
    }
}
