import Foundation

/// One line in the floating caption band: one sentence with its translation.
///
/// `id` is the sentence's id from its first live word through commit, translation
/// and speaker name, so the view layer updates the same element in place (no
/// remove/insert jump).
public struct BandLine: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var english: String
    public var originalRows = OriginalCaptionRows()
    public var chinese: String?
    public var source: AudioSourceType
    public var isFinal: Bool
    fileprivate var rolledUp = false
    public var isOpen: Bool { !isFinal && !rolledUp }
    /// Whether a translation is expected for this line (drives the "⋯" pending
    /// placeholder in the reserved second-line space).
    public var expectsTranslation: Bool
    /// The main speaker's name; nil until the sentence is analyzed or when
    /// diarization is off.
    public var speakerLabel: String?

    public init(
        id: UUID,
        english: String,
        chinese: String? = nil,
        source: AudioSourceType,
        isFinal: Bool,
        expectsTranslation: Bool = false,
        speakerLabel: String? = nil
    ) {
        self.id = id
        self.english = english
        self.chinese = chinese
        self.source = source
        self.isFinal = isFinal
        self.expectsTranslation = expectsTranslation
        self.speakerLabel = speakerLabel
    }

    fileprivate mutating func show(_ text: String, fits: (String) -> Bool) {
        english = text
        originalRows.update(text, fits: fits)
    }
}

/// Pure state machine for the floating caption band (broadcast "roll-up" model):
///
/// - The **slot** holds the current sentence: it appears with the first interim,
///   morphs **in place** on finalize (same identity → no view jump), and rolls up
///   into `committed` history only when the *next* sentence starts.
/// - Recent finalized lines stay in a bounded buffer. The display selects its
///   configured count from that buffer and the slot.
/// - Pinning freezes a snapshot for reading while counting missed sentences —
///   the `+N` badge — by **commit events**, not array-length diffs (which broke
///   once the buffer was full).
///
/// Value type, no clocks, no UI — fully unit-testable.
public struct CaptionBandState: Equatable, Sendable {
    private var history: [BandLine] = []
    public var committed: [BandLine] { Array(history.suffix(max(0, historyLimit))) }
    public private(set) var slot: BandLine?

    public private(set) var isPinned = false
    public private(set) var pendingWhilePinned = 0
    private var pinnedCommitted: [BandLine] = []
    private var pinnedSlot: BandLine?

    /// How many finalized lines of history to keep in addition to the slot.
    public var historyLimit: Int

    public init(historyLimit: Int = 1) {
        self.historyLimit = max(0, historyLimit)
    }

    // MARK: - Display

    /// History lines to draw (frozen snapshot while pinned).
    public var visibleCommitted: [BandLine] {
        Array((isPinned ? pinnedCommitted : history).suffix(max(0, historyLimit)))
    }

    /// Fill the selected count with finalized lines when the live slot is absent
    /// or hidden. A settings change takes effect even between ASR events.
    public func visibleLines(showInterim: Bool) -> [BandLine] {
        var lines = isPinned ? pinnedCommitted : history
        if !showInterim { lines.removeAll { !$0.isFinal } }
        if let slot = visibleSlot, slot.isFinal || showInterim {
            lines.append(slot)
        }
        return Array(lines.suffix(displayLimit))
    }

    private var displayLimit: Int { max(0, min(historyLimit, Int.max - 1)) + 1 }
    /// Current-sentence line to draw (frozen snapshot while pinned).
    public var visibleSlot: BandLine? { isPinned ? pinnedSlot : slot }
    /// Whether anything is on screen.
    public var hasContent: Bool { visibleSlot != nil || !(isPinned ? pinnedCommitted : history).isEmpty }

    // MARK: - Events

    /// Live text of the sentence `id`. A new id starts a new line.
    public mutating func interim(
        id: UUID,
        source: AudioSourceType,
        english: String,
        chinese: String?,
        expectsTranslation: Bool,
        fitsOriginal: (String) -> Bool = { _ in true }
    ) {
        guard !english.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // The other source can speak in the middle of a sentence. The sentence then goes on
        // where it was being read.
        let isKnown = update(id) { line in
            line.show(english, fits: fitsOriginal)
            if let chinese, !chinese.isEmpty { line.chinese = chinese }
        }
        guard !isKnown else { return }
        rollUpSlot()
        var line = BandLine(id: id, english: english, chinese: (chinese?.isEmpty == false) ? chinese : nil,
                            source: source, isFinal: false, expectsTranslation: expectsTranslation)
        line.show(english, fits: fitsOriginal)
        slot = line
    }

    /// A finished sentence, already cleaned. A sentence with live text on screen
    /// becomes final in place, and keeps its live translation until the accurate
    /// one lands, so the second caption never blanks. One that was never shown,
    /// such as the background source's, goes above the live line.
    public mutating func commit(
        id: UUID,
        source: AudioSourceType,
        english: String,
        expectsTranslation: Bool,
        fitsOriginal: (String) -> Bool = { _ in true }
    ) {
        if isPinned { pendingWhilePinned += 1 }
        let isKnown = update(id) { line in
            line.show(english, fits: fitsOriginal)
            line.isFinal = true
            line.expectsTranslation = expectsTranslation
        }
        guard !isKnown else { return }
        // Roll a finalized slot up first so ordering stays chronological.
        if slot?.isFinal == true { rollUpSlot() }
        var line = BandLine(id: id, english: english, source: source, isFinal: true,
                            expectsTranslation: expectsTranslation)
        line.show(english, fits: fitsOriginal)
        history.append(line)
        trimHistory()
    }

    public mutating func translation(id: UUID, text: String) {
        update(id) { $0.chinese = text }
    }

    /// The speaker's name arrives after the sentence, in the column kept free for it.
    public mutating func setSpeaker(id: UUID, label: String) {
        update(id) { $0.speakerLabel = label }
    }

    /// Update the live translation of the current (not yet finalized) slot.
    public mutating func interimTranslation(id: UUID, text: String) {
        guard let s = slot, s.id == id, !s.isFinal, !text.isEmpty else { return }
        slot?.chinese = text
    }

    /// Drop an in-progress line whose sentence produced nothing usable (e.g.
    /// the cleanup reduced it to pure filler) — otherwise the interim
    /// line would linger with a blinking caret and never finalize.
    public mutating func discard(id: UUID) {
        if slot?.id == id, slot?.isFinal == false { slot = nil }
        history.removeAll { $0.id == id && !$0.isFinal }
    }

    // MARK: - Pin / lifecycle

    public mutating func pin() {
        guard !isPinned else { return }
        isPinned = true
        pinnedCommitted = history
        pinnedSlot = slot
        pendingWhilePinned = 0
    }

    public mutating func unpin() {
        guard isPinned else { return }
        isPinned = false
        pinnedCommitted = []
        pinnedSlot = nil
        pendingWhilePinned = 0
    }

    public mutating func togglePin() { isPinned ? unpin() : pin() }

    public mutating func clear() {
        history = []
        slot = nil
        isPinned = false
        pendingWhilePinned = 0
        pinnedCommitted = []
        pinnedSlot = nil
    }

    // MARK: - Private

    /// Returns whether the sentence is still in the band.
    @discardableResult
    private mutating func update(_ id: UUID, _ change: (inout BandLine) -> Void) -> Bool {
        if var line = slot, line.id == id {
            change(&line)
            slot = line
        } else if let index = history.lastIndex(where: { $0.id == id }) {
            change(&history[index])
        } else {
            return false
        }
        return true
    }

    private mutating func rollUpSlot() {
        guard var s = slot else { return }
        if !s.isFinal { s.rolledUp = true }
        history.append(s)
        slot = nil
        trimHistory()
    }

    private mutating func trimHistory() {
        // Keep enough recent content for every supported overlay count even
        // when the user is currently displaying just one line.
        let capacity = max(3, displayLimit)
        if history.count > capacity {
            history.removeFirst(history.count - capacity)
        }
    }
}
