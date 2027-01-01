import Foundation

/// A generated name for a diarized speaker.
public struct SpeakerName: Sendable, Equatable, Hashable {
    /// The model half — `Claude`, `Qwen`.
    public let model: String
    /// The fruit half — `Mango`, `Peach`.
    public let fruit: String

    public init(model: String, fruit: String) {
        self.model = model
        self.fruit = fruit
    }

    /// `Claude Mango`. Used in the transcript, the summary and the export.
    public var full: String { "\(model) \(fruit)" }

    /// A name broken at the join: `Claude` above `Mango`.
    ///
    /// Which is how both speaker columns render it. A name in one line has to
    /// reserve its whole width on **every** row of the caption band — including
    /// the rows with no speaker — and the band only has 600 pt of caption to
    /// spend. Two stacked halves need the width of the wider *half*, about 55 pt
    /// instead of 95, and nothing is abbreviated away.
    ///
    /// Splits at the **last** space, so `Speaker 11` wraps to `Speaker` above
    /// `11` and a name that somehow contains two spaces still yields two lines.
    public static func wrapping(_ label: String) -> String {
        guard let space = label.lastIndex(of: " ") else { return label }
        return label.replacingCharacters(in: space...space, with: "\n")
    }
}

/// Gives each diarized speaker a memorable name instead of `Speaker 1`.
///
/// A number tells you nothing and reads as an error when the count is wrong; a
/// name is easier to hold in your head across a meeting, and easier to correct
/// afterwards in the transcript.
///
/// **The first ten speakers draw both halves without replacement**: a reader who
/// skims confuses two names that differ in one word only.
///
/// Ten covers any real meeting. Past ten the pools are exhausted and numbering
/// resumes — `Speaker 11`, `Speaker 12`. By the eleventh distinct voice the
/// diarizer's answer is doubtful anyway, so a plain number is the honest label.
public struct SpeakerNamer: Sendable {

    public static let models = [
        "GPT", "Claude", "Gemini", "Qwen", "Llama",
        "Grok", "Nemotron", "DeepSeek", "Kimi", "GLM",
    ]

    public static let fruits = [
        "Apple", "Banana", "Mango", "Peach", "Grape",
        "Lime", "Kiwi", "Orange", "Berry", "Lemon",
    ]

    /// Assignments made so far, keyed by the diarizer's own speaker identity.
    private var assigned: [String: SpeakerName] = [:]
    private var usedModels: Set<String> = []
    private var usedFruits: Set<String> = []
    /// Injected so a test can assert on an exact sequence. Production draws from
    /// the system generator, so two meetings do not get the same cast.
    private let randomSource: (@Sendable (Int) -> Int)

    public init(randomSource: (@Sendable (Int) -> Int)? = nil) {
        self.randomSource = randomSource ?? { count in Int.random(in: 0..<max(1, count)) }
    }

    /// The name for a diarizer speaker id, minting one on first sight.
    ///
    /// Keyed by the raw identity rather than by order of appearance, so a speaker
    /// who says nothing for ten minutes comes back with the name they had.
    public mutating func name(for speakerID: String) -> SpeakerName {
        let key = speakerID.trimmingCharacters(in: .whitespaces)
        if let existing = assigned[key] { return existing }
        let name = mint()
        assigned[key] = name
        return name
    }

    private mutating func mint() -> SpeakerName {
        // Both halves fresh, while the pools last.
        if let model = pick(Self.models.filter { !usedModels.contains($0) }),
           let fruit = pick(Self.fruits.filter { !usedFruits.contains($0) }) {
            usedModels.insert(model)
            usedFruits.insert(fruit)
            return SpeakerName(model: model, fruit: fruit)
        }
        // Pools exhausted. Numbered from the running total, so the eleventh
        // speaker is `Speaker 11` and no number is ever handed out twice.
        return SpeakerName(model: "Speaker", fruit: "\(assigned.count + 1)")
    }

    private func pick(_ available: [String]) -> String? {
        guard !available.isEmpty else { return nil }
        return available[bounded(randomSource(available.count), available.count)]
    }

    /// Clamp an injected index, so a test generator returning something silly
    /// cannot trap.
    private func bounded(_ index: Int, _ count: Int) -> Int {
        min(max(0, index), count - 1)
    }

    /// Forget every assignment. Called when a meeting starts, so each meeting
    /// gets its own cast rather than inheriting the last one's.
    public mutating func reset() {
        assigned = [:]
        usedModels = []
        usedFruits = []
    }

    /// Every half a wrapped name can put on one line, so the UI can measure its speaker
    /// column. Character count is not width: `DeepSeek` renders wider than `Nemotron`.
    public static var allNameHalves: [String] { models + fruits + ["Speaker", "88"] }
}
