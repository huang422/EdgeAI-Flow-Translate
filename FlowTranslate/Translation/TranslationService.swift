import Foundation
import FlowTranslateCore
import OSLog

/// Queues text for macOS's on-device Translation framework, whose sessions live in
/// `TranslationHostView`, and reports the results by id.
///
/// With two models, a finished sentence goes to the fast one first. Only that draft asks for
/// the accurate version, so a draft can never replace it.
@MainActor
final class TranslationService: ObservableObject {
    enum Stage {
        /// The sentence is still being spoken.
        case live
        /// A finished sentence that the accurate model will translate again.
        case draft
        case final
    }

    private enum Work { case live, sentence, refinement(draft: String?) }

    private struct Request {
        let id: UUID
        let text: String
        let work: Work
        let asked: TimeInterval
    }

    private struct CacheKey: Hashable {
        let model: TranslationRoute.Model
        let text: String
    }

    /// Nil until the models for the language pair are known, and while this service is not used.
    @Published private(set) var route: TranslationRoute?
    /// Grows when a window closes that answered the requests, so that another window takes over.
    @Published private(set) var lostSessions = 0

    var onResult: ((UUID, String, Stage) -> Void)?
    /// The text with this id will not be translated.
    var onFailure: ((UUID) -> Void)?
    /// Called when the on-device language pack can't be prepared (e.g. user
    /// declined the download), so the UI can tell the user translation is off.
    var onUnavailable: (() -> Void)?

    /// An accurate translation takes about a second. Started later than this, it would come
    /// when the draft is already being read, and hold up the live captions for it.
    private static let patience: TimeInterval = 1.5

    private static let log = Logger(subsystem: "dev.flowtranslate.app", category: "translation")
    private let now: () -> TimeInterval
    private var lanes: [TranslationRoute.Model: AsyncStream<Request>.Continuation] = [:]
    /// Finished sentences that arrived before a session was ready for them.
    private var waiting: [Request] = []
    private var gate = AccurateModelGate()
    private var completed: [CacheKey: String] = [:]
    private var completedOrder: [CacheKey] = []
    private let limit = 64

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    func setRoute(_ next: TranslationRoute?) {
        if next == nil { waiting = [] }
        guard next != route else { return }
        lanes.values.forEach { $0.finish() }
        lanes = [:]
        completed = [:]
        completedOrder = []
        route = next
    }

    /// Returns false when no model can translate live text right now.
    func translateLive(id: UUID, text: String) -> Bool {
        guard let model = route?.live else { return false }
        return send(Request(id: id, text: text, work: .live, asked: now()), to: model)
    }

    func translateSentence(id: UUID, text: String) {
        let request = Request(id: id, text: text, work: .sentence, asked: now())
        if let model = route?.first {
            if let known = completed[CacheKey(model: model, text: text)] { return deliver(known, for: request) }
            if send(request, to: model) { return }
        }
        waiting.append(request)
        if waiting.count > limit { waiting.removeFirst() }
    }

    /// Returns false when no session serves this model.
    private func send(_ request: Request, to model: TranslationRoute.Model) -> Bool {
        if case .enqueued = lanes[model]?.yield(request) { true } else { false }
    }

    /// Answers the requests for one model, one at a time, until the route changes or the task
    /// is cancelled.
    func serve(_ model: TranslationRoute.Model, of route: TranslationRoute,
               translate: (String) async throws -> String) async {
        // An obsolete session may finish preparing after its replacement.
        guard route == self.route else { return }
        let (requests, lane) = AsyncStream.makeStream(of: Request.self)
        lanes.updateValue(lane, forKey: model)?.finish()
        defer { if Task.isCancelled, route == self.route, model == route.first { lostSessions += 1 } }
        if model == route.first {
            waiting.forEach { lane.yield($0) }
            waiting = []
        }
        for await request in requests {
            let key = CacheKey(model: model, text: request.text)
            if let known = completed[key] {
                deliver(known, for: request)
                continue
            }
            // Checked again here: an earlier request may have failed while this one was queued.
            if case .refinement(let draft) = request.work, !isWorthRefining(request, draft: draft) {
                settle(request, draft: draft)
                continue
            }
            let sent = now()
            let text = (try? await translate(request.text))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard route == self.route else { return }
            guard !Task.isCancelled else { return fail(request) }
            if case .refinement = request.work {
                gate.record(characters: text.count, seconds: now() - sent, at: now())
                if !gate.isOpen(at: now()) { Self.log.notice("The accurate translation model failed or was too slow, so it rests.") }
            }
            if text.isEmpty {
                fail(request)
            } else {
                remember(text, for: key)
                deliver(text, for: request)
            }
        }
    }

    private func deliver(_ text: String, for request: Request) {
        switch request.work {
        case .live: onResult?(request.id, text, .live)
        case .sentence where route?.isTwoSpeed == true: refine(request, draft: text)
        case .sentence, .refinement: onResult?(request.id, text, .final)
        }
    }

    private func fail(_ request: Request) {
        switch request.work {
        case .live: onFailure?(request.id)
        case .sentence where route?.isTwoSpeed == true: refine(request, draft: nil)
        case .sentence: onFailure?(request.id)
        case .refinement(let draft): settle(request, draft: draft)
        }
    }

    private func refine(_ request: Request, draft: String?) {
        let refinement = Request(id: request.id, text: request.text, work: .refinement(draft: draft), asked: request.asked)
        guard isWorthRefining(request, draft: draft), send(refinement, to: .accurate) else {
            return settle(request, draft: draft)
        }
        if let draft { onResult?(request.id, draft, .draft) }
    }

    private func isWorthRefining(_ request: Request, draft: String?) -> Bool {
        gate.isOpen(at: now()) && (draft == nil || now() - request.asked < Self.patience)
    }

    /// Without an accurate version, the draft is the translation.
    private func settle(_ request: Request, draft: String?) {
        if let draft { onResult?(request.id, draft, .final) } else { onFailure?(request.id) }
    }

    /// The last live text is often the finished sentence.
    private func remember(_ text: String, for key: CacheKey) {
        if completed.updateValue(text, forKey: key) == nil { completedOrder.append(key) }
        if completedOrder.count > limit { completed[completedOrder.removeFirst()] = nil }
    }
}
