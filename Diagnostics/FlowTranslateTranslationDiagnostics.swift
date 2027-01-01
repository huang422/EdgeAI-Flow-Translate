import FlowTranslateCore
import Foundation

/// Offline replay of the production Apple translation queue. No language-pack
/// download or microphone permission is needed; only the two models are fake.
@main
struct FlowTranslateTranslationDiagnostics {
  @MainActor static func main() async {
    let replay = Replay()
    await replay.run()
    print("RESULT failures=\(replay.failures)")
    exit(replay.failures == 0 ? 0 : 1)
  }
}

@MainActor private final class Replay {
  typealias Model = TranslationRoute.Model
  var failures = 0
  private var clock: TimeInterval = 0
  private lazy var service = TranslationService(now: { [unowned self] in clock })
  private var names: [UUID: String] = [:]
  private var events: [String] = []
  private var calls: [Model] = []
  private var failing: Set<Model> = []
  private var seconds: [Model: TimeInterval] = [:]
  /// Holds the accurate model's answer back until it is released.
  private var held = false
  private var hosts: [Task<Void, Never>] = []

  private func id(_ name: String) -> UUID {
    let id = UUID()
    names[id] = name
    return id
  }
  private func live(_ name: String, _ text: String) { _ = service.translateLive(id: id(name), text: text) }
  private func sentence(_ name: String, _ text: String) { service.translateSentence(id: id(name), text: text) }

  private func answer(_ model: Model, _ text: String) async throws -> String {
    calls.append(model)
    while model == .accurate, held { try await Task.sleep(for: .milliseconds(1)) }
    clock += seconds[model] ?? 0
    if failing.contains(model) { throw NSError(domain: "synthetic", code: 1) }
    return text.isEmpty ? "" : "\(model)<\(text)>"
  }
  private func host(_ route: TranslationRoute) {
    hosts.forEach { $0.cancel() }
    hosts = Set([route.first, route.final]).map { model in
      Task { await service.serve(model, of: route) { [unowned self] in try await answer(model, $0) } }
    }
  }
  private func settle() async { try? await Task.sleep(for: .milliseconds(20)) }
  private func expect(_ expected: [String], calls expectedCalls: [Model]? = nil, _ message: String) {
    let ok = events == expected && (expectedCalls.map { $0 == calls } ?? true)
    print("\(ok ? "PASS" : "FAIL") \(message)\(ok ? "" : " — got \(events), calls \(calls)")")
    if !ok { failures += 1 }
    events = []
    calls = []
  }

  func run() async {
    service.onResult = { [unowned self] in events.append("\(names[$0]!) \($2) \($1)") }
    service.onFailure = { [unowned self] in events.append("\(names[$0]!) failed") }
    func route(_ source: String, _ fast: TranslationRoute.Availability = .installed,
               _ accurate: TranslationRoute.Availability = .installed) -> TranslationRoute {
      TranslationRoute(source: source, target: "zh-Hant", fast: fast, accurate: accurate)!
    }

    // MARK: Two speeds
    sentence("early", "before the lookup")
    service.setRoute(route("en"))
    live("L", "a b c")
    host(route("en"))
    await settle()
    expect(["early draft fast<before the lookup>", "early final accurate<before the lookup>"], calls: [.fast, .accurate],
           "a sentence waits for its session, live text does not")
    live("L", "a b c")
    await settle()
    expect(["L live fast<a b c>"], calls: [.fast], "live text uses the fast model only")
    sentence("F", "a b c")
    expect(["F draft fast<a b c>"], calls: [], "a sentence equal to the last live text has its draft at once")
    await settle()
    expect(["F final accurate<a b c>"], calls: [.accurate], "the live result never stands in for the accurate one")
    sentence("F2", "a b c")
    await settle()
    expect(["F2 draft fast<a b c>", "F2 final accurate<a b c>"], calls: [], "a repeated sentence is translated once")

    for index in 0..<70 { live("B", "bounded \(index)") }
    await settle()
    events = []
    calls = []
    live("B", "bounded 69")
    live("B", "bounded 0")
    await settle()
    expect(["B live fast<bounded 69>", "B live fast<bounded 0>"], calls: [.fast], "only recent results are remembered")

    // MARK: Failures
    failing = [.fast]
    live("M", "m")
    await settle()
    expect(["M failed"], "a failed live request is reported, so the next one can go out")
    sentence("N", "n")
    await settle()
    expect(["N final accurate<n>"], calls: [.fast, .accurate], "without a draft the accurate model still answers")
    failing = [.accurate]
    held = true
    for name in ["G", "H", "I"] { sentence(name, name) }
    await settle()
    expect(["G draft fast<G>", "H draft fast<H>", "I draft fast<I>"], calls: [.fast, .accurate, .fast, .fast],
           "drafts do not wait for the accurate model")
    held = false
    await settle()
    expect(["G final fast<G>", "H final fast<H>", "I final fast<I>"], calls: [],
           "after one failure the queued requests are not sent")
    sentence("J", "j")
    await settle()
    expect(["J final fast<j>"], calls: [.fast], "the accurate model rests")
    failing = []
    clock += 60
    sentence("K", "k")
    await settle()
    expect(["K draft fast<k>", "K final accurate<k>"], "it is asked again after a minute")
    seconds = [.accurate: 5.5]
    sentence("S", "s")
    await settle()
    sentence("T", "t")
    await settle()
    expect(["S draft fast<s>", "S final accurate<s>", "T final fast<t>"], "a slow answer is used, and then the model rests")

    // MARK: Falling behind
    clock += 600
    seconds = [.accurate: 2]
    held = true
    sentence("P", "p")
    sentence("Q", "q")
    await settle()
    held = false
    await settle()
    expect(["P draft fast<p>", "Q draft fast<q>", "P final accurate<p>", "Q final fast<q>"],
           calls: [.fast, .accurate, .fast], "a sentence that would be too late keeps its draft")
    seconds = [:]
    sentence("Q2", "q two")
    await settle()
    expect(["Q2 draft fast<q two>", "Q2 final accurate<q two>"], "falling behind does not make the model rest")

    // MARK: Changing languages
    held = true
    sentence("O", "o")
    await settle()
    service.setRoute(route("ja"))
    held = false
    await settle()
    expect(["O draft fast<o>"], "an accurate result in the old language is dropped")
    sentence("R", "a b c")
    let obsolete = Task { await service.serve(.fast, of: route("en")) { _ in "wrong" } }
    await obsolete.value
    host(route("ja"))
    await settle()
    expect(["R draft fast<a b c>", "R final accurate<a b c>"], calls: [.fast, .accurate],
           "the new session gets the waiting sentence, and nothing from the old language")

    // MARK: One model
    service.setRoute(route("sv", .unsupported))
    host(route("sv", .unsupported))
    await settle()
    live("V", "v")
    sentence("W", "w")
    await settle()
    expect(["W final accurate<w>"], calls: [.accurate], "a pair without a fast model has no live translation")
    let system = TranslationRoute(system: "en", target: "zh-Hant")
    service.setRoute(system)
    host(system)
    await settle()
    live("X", "x")
    sentence("Y", "y")
    await settle()
    expect(["X live system<x>", "Y final system<y>"], calls: [.system, .system], "older systems use one model for both")
    sentence("E", "")
    await settle()
    expect(["E failed"], "an empty answer is a failure")

    // MARK: Window closed
    if service.lostSessions != 0 {
      failures += 1
      print("FAIL changing languages must not call for another window")
    }
    let gone = hosts
    hosts.forEach { $0.cancel() }
    for host in gone { await host.value }
    if service.lostSessions == 0 {
      failures += 1
      print("FAIL another window must learn that the session is gone")
    }
    let accepted = service.translateLive(id: id("Z"), text: "z")
    expect([], calls: [], "nothing is answered without a session")
    if accepted {
      failures += 1
      print("FAIL live text must not wait for a session that is gone")
    }

    // MARK: Order seen by the caption band
    service.setRoute(route("en"))
    host(route("en"))
    await settle()
    var band = CaptionBandState()
    let line = id("line")
    band.interim(id: line, source: .system, english: "Hello there", chinese: "你", expectsTranslation: true)
    band.commit(id: line, source: .system, english: "Hello there.", expectsTranslation: true)
    service.onResult = { id, text, _ in band.translation(id: id, text: text) }
    service.translateSentence(id: line, text: "Hello there.")
    await settle()
    if band.visibleSlot?.chinese != "accurate<Hello there.>" {
      failures += 1
      print("FAIL the accurate text ends up in the sentence's own caption")
    }
    hosts.forEach { $0.cancel() }
  }
}
