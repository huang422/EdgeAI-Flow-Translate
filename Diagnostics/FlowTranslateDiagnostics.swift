import AVFoundation
import CoreML
import FlowTranslateCore
import Foundation
import FluidAudio

/// Exercises the production ASR service with a local audio file. No microphone,
/// screen recording, permission resets, UI fixtures, or model downloads.
@main struct FlowTranslateDiagnostics {
    static func log(_ message: String) {
        let line = String(format: "%.3f %@\n", ProcessInfo.processInfo.systemUptime, message)
        FileHandle.standardOutput.write(Data(line.utf8))
    }

    @MainActor static func main() async {
        do { try await run() }
        catch { log("FAIL: \(error)"); exit(1) }
    }

    @MainActor private static func run() async throws {
        guard CommandLine.arguments.count >= 2 else {
            throw NSError(domain: "Diagnostics: provide a local audio file", code: 1)
        }
        func option(_ name: String, default fallback: String) -> String {
            guard let index = CommandLine.arguments.firstIndex(of: name),
                  index + 1 < CommandLine.arguments.count else { return fallback }
            return CommandLine.arguments[index + 1]
        }
        let language = option("--language", default: "en-US")
        let tier = option("--tier", default: "560ms")
        guard NemotronStreamingService.variantPresent(language: language, tier: tier),
              NemotronStreamingService.vadModelPresent else {
            throw NSError(domain: "Diagnostics: cached ASR and VAD required; no download attempted", code: 2)
        }
        if CommandLine.arguments[1] == "--cancel-regression" {
            try await testColdCancellation()
            return
        }
        if CommandLine.arguments[1] == "--variant-regression" {
            try await testVariantIdentity()
            try await testRapidPresetChanges()
            return
        }
        if CommandLine.arguments[1] == "--router-regression" {
            try await testCaptureOwnership()
            return
        }
        if CommandLine.arguments[1] == "--switch-regression" {
            guard NemotronStreamingService.diarizationModelPresent, ["560ms", "1120ms", "2240ms"].allSatisfy({
                NemotronStreamingService.variantPresent(language: "en-US", tier: $0)
            }) else {
                throw NSError(domain: "Switch regression requires cached Latin variants and speaker models", code: 26)
            }
            let audio = try load(option("--audio", default: ""))
            let reference = try words(String(contentsOfFile: option("--reference", default: ""), encoding: .utf8))
            try await testSwitchAtPause(audio, reference: reference)
            try await testObsoleteCompile()
            try await testNeuralEngineVerdict()
            return
        }
        if CommandLine.arguments[1] == "--sentence-regression" {
            let audio = try load(option("--audio", default: ""))
            let reference = try words(String(contentsOfFile: option("--reference", default: ""), encoding: .utf8))
            try await testSentences(audio, reference: reference, tier: tier)
            try await testGap(audio, tier: tier)
            try await testBacklog(audio, tier: tier)
            let foreign = option("--other-language", default: "")
            if !foreign.isEmpty { try await testStall(load(foreign), then: audio, tier: tier) }
            return
        }
        if CommandLine.arguments[1] == "--startup" {
            try await measureStartup(load(option("--audio", default: "")), language: language, tier: tier)
            return
        }
        if CommandLine.arguments[1] == "--retry-regression" {
            let attempts = VariantLoads()
            let service = NemotronStreamingService(sharedLoader: { directory, units in
                await attempts.record(directory.path)
                guard await attempts.directories.count > 2 else {
                    throw NSError(domain: "Expected synthetic load failure", code: 1)
                }
                return try await preload(directory, units)
            })
            service.currentLanguage = "en-US"
            try await service.loadModels(tier: "560ms")
            try await service.startStream()
            try await waitForFailedLoad(service)
            let silence = AudioChunk(samples: Array(repeating: 0, count: 640),
                                     source: .system, timestamp: 0)
            for _ in 0..<8 {
                service.feed(silence)
                try await Task.sleep(for: .milliseconds(10))
            }
            guard await attempts.directories.count == 1 else {
                throw NSError(domain: "Audio retriggered a failed weight load", code: 19)
            }
            service.cancelStream(keepModelsResident: true)
            try await service.startStream()
            try await waitForFailedLoad(service)
            let count = await attempts.directories.count
            service.cancelStream(keepModelsResident: true)
            guard count == 2 else { throw NSError(domain: "A failed shared load poisoned retry: \(count) attempts", code: 18) }
            try await service.startStream()
            await service.warmUpWeights()
            guard service.isWarm, service.modelLoadFailure == nil else {
                throw NSError(domain: "A good load after two failures did not recover", code: 25)
            }
            service.releaseModels()
            log("PASS: failed load is visible, audio does not retry it, a new Start retries once and can recover")
            return
        }
        let audio = try load(CommandLine.arguments[1])
        let coldStop = CommandLine.arguments.contains("--cold-stop")
        let asr = coldStop ? NemotronStreamingService(sharedLoader: { directory, units in
            let shared = try await preload(directory, units)
            // Keep this deterministic even on machines with fast cached loads.
            try await Task.sleep(for: .milliseconds(750))
            return shared
        }) : NemotronStreamingService()
        asr.currentLanguage = language
        let diarization = CommandLine.arguments.contains("--diarization")
        guard !diarization || NemotronStreamingService.diarizationModelPresent else {
            throw NSError(domain: "Diagnostics: cached diarization required; no download attempted", code: 20)
        }
        asr.diarizationEnabled = diarization
        asr.onDiarizationUnavailable = { log("DIARIZATION ERROR: \($0)") }
        asr.onModelStage = { log("model stage: \($0)") }
        asr.onModelSwitch = { log("\($0) moved to the Neural Engine at audio \($1) s") }
        asr.onVadUnavailable = { log("VAD ERROR: \($0)") }
        var finals = 0
        asr.onEvent = { event in
            guard case .finalized(let segment) = event else { return }
            finals += 1
            log("FINAL \(segment.source): \(segment.text)")
        }
        for cycle in 1...2 {
            let began = ContinuousClock.now
            log("cycle \(cycle): prepare")
            if cycle == 1, CommandLine.arguments.contains("--source-prewarm") {
                asr.prewarmCachedVariant(language: language, tier: tier)
            }
            try await asr.loadModels(tier: tier)
            log("cycle \(cycle): disk preparation \(ContinuousClock.now - began), diarization=\(diarization)")
            try await asr.startStream()
            if !coldStop || cycle == 2 {
                await asr.warmUpWeights()
                guard asr.isWarm else { throw NSError(domain: "ASR failed to warm", code: 5) }
            }
            let ready = ContinuousClock.now - began
            log("cycle \(cycle): preparation \(ready); feeding synthetic speech; coldStop=\(coldStop)")
            if cycle == 2, ready > .seconds(2) {
                throw NSError(domain: "Resident weights were reloaded between meetings", code: 7)
            }
            for offset in stride(from: 0, to: audio.count, by: 640) {
                let samples = Array(audio[offset..<min(offset + 640, audio.count)])
                for source in [AudioSourceType.system, .microphone] {
                    asr.feed(AudioChunk(samples: samples, source: source, timestamp: Double(offset) / 16_000))
                }
                if !coldStop || cycle == 2 { try await Task.sleep(for: .milliseconds(40)) }
            }
            let before = finals
            log("cycle \(cycle): stop/drain")
            let stopped = ContinuousClock.now
            asr.stopStream(keepModelsResident: true)
            await asr.drain()
            let drainTime = ContinuousClock.now - stopped
            log("cycle \(cycle): drained after \(drainTime); finals=\(finals), trailing=\(finals - before)")
            if coldStop && cycle == 1 {
                guard drainTime > .milliseconds(600), finals >= 2 else {
                    throw NSError(domain: "Cold stop lost delayed final events", code: 10)
                }
            }
        }
        guard finals >= 4 else { throw NSError(domain: "No final output for both sources/cycles", code: 6) }
        log("PASS: two real ASR sessions, both sources, stop/drain/restart")
        if language == "en-US" {
            asr.prewarmCachedVariant(language: "es-ES", tier: tier)
            asr.currentLanguage = "es-ES"
            try await asr.loadModels(tier: tier)
            guard asr.isWarm else {
                throw NSError(domain: "Same physical ASR variant was reloaded across languages", code: 22)
            }
            log("PASS: English and Spanish share the same resident Latin weights at this tier")
        }
        asr.releaseModels()
    }

    private static func load(_ path: String) throws -> [Float] {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw NSError(domain: "Diagnostics: invalid audio", code: 3)
        }
        try file.read(into: buffer)
        guard let speech = AudioConverter().convertToMono16k(buffer), !speech.isEmpty else {
            throw NSError(domain: "Diagnostics: conversion failed", code: 4)
        }
        return speech + Array(repeating: Float.zero, count: 16_000)
    }

    private static func preload(
        _ directory: URL, _ units: MLComputeUnits
    ) async throws -> SharedNemotronMultilingualModels {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        return try await StreamingNemotronMultilingualAsrManager.preloadShared(
            from: directory, configuration: configuration)
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "’", with: "'")
            .components(separatedBy: CharacterSet.alphanumerics.union(["'"]).inverted).filter { !$0.isEmpty }
    }

    /// Inserted, deleted and replaced words.
    private static func difference(_ a: [String], _ b: [String]) -> Int {
        var row = Array(0...b.count)
        for i in 1...max(1, a.count) where i <= a.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...max(1, b.count) where j <= b.count {
                let next = min(row[j] + 1, row[j - 1] + 1, diagonal + (a[i - 1] == b[j - 1] ? 0 : 1))
                diagonal = row[j]
                row[j] = next
            }
        }
        return row[b.count]
    }

    private static func hasLoaded(_ property: String, in service: NemotronStreamingService) -> Bool {
        Mirror(reflecting: service).descendant(property, "some") != nil
    }

    /// Captions run on the CPU while the Neural Engine load is held back at several
    /// points of the clip. Each source may move only between sentences, and the
    /// transcript must not get worse than the one of a run that never moves.
    /// A breath too short to end the utterance has to be enough to move.
    @MainActor static func testSwitchAtPause(_ audio: [Float], reference: [String]) async throws {
        var audio = audio, cpuErrors = 0, breath = 0.0
        for release in [Double.infinity, 5, 31, 52] {
            let requested = LoadGate(), held = LoadGate()
            let probe = SwitchProbe()
            let asr = NemotronStreamingService(sharedLoader: { directory, units in
                guard units != .cpuOnly else { return try await preload(directory, units) }
                probe.checkOrder { hasLoaded("vad", in: $0) && hasLoaded("diarizerModels", in: $0) }
                let weights = try await preload(directory, units)
                await requested.release()
                await held.wait()
                return weights
            }, defaults: ScratchDefaults())
            probe.service = asr
            var finals: [ASRSegment] = [], named: Set<UUID> = [], switches: [(AudioSourceType, TimeInterval)] = []
            var firstPause = Double.infinity
            var lag = 0.0
            asr.onEvent = { event in
                switch event {
                case .interim(_, _, let time, _): lag = max(lag, probe.fed - time)
                case .finalized(let segment): finals.append(segment)
                case .speaker(let id, _, _): named.insert(id)
                case .paused: firstPause = min(firstPause, probe.fed)
                }
            }
            let lock = NSLock()
            asr.onModelSwitch = { source, time in lock.withLock { switches.append((source, time)) } }
            asr.diarizationEnabled = true
            try await asr.loadModels(tier: "560ms")
            try await asr.startStream()
            await asr.warmUpWeights()
            guard asr.isWarm, asr.modelStage == .optimizing else {
                throw NSError(domain: "Captions waited for the Neural Engine", code: 27)
            }
            await requested.wait()
            guard probe.isOrderRight else {
                throw NSError(domain: "The long load started before the voice detector and speaker model", code: 28)
            }
            var released = false
            for offset in stride(from: 0, to: audio.count, by: 640) {
                if !released, Double(offset) / 16_000 >= release {
                    released = true
                    await held.release()
                }
                let samples = Array(audio[offset..<min(offset + 640, audio.count)])
                probe.fed = Double(offset) / 16_000
                for source in [AudioSourceType.system, .microphone] {
                    asr.feed(AudioChunk(samples: samples, source: source, timestamp: probe.fed))
                }
                guard asr.isWarm else { throw NSError(domain: "Listening was lost during the switch", code: 29) }
                try await Task.sleep(for: .milliseconds(8))
            }
            asr.stopStream(keepModelsResident: true)
            await asr.drain()
            await held.release()
            guard lag < 8 else {
                throw NSError(domain: "Captions fell \(lag) s behind this 4x replay: this Mac is too busy for the test", code: 40)
            }
            for source in [AudioSourceType.system, .microphone] {
                let mine = finals.filter { $0.source == source }
                let errors = difference(reference, words(mine.map(\.text).joined(separator: " ")))
                let named = mine.count { named.contains($0.id) }
                guard named > 0 else { throw NSError(domain: "No speaker names while the long load ran", code: 30) }
                if release == .infinity {
                    cpuErrors = max(cpuErrors, errors)
                    log("\(source) CPU only: \(errors) word errors of \(reference.count), \(named)/\(mine.count) named")
                    continue
                }
                guard let time = switches.first(where: { $0.0 == source })?.1,
                      switches.filter({ $0.0 == source }).count == 1 else {
                    throw NSError(domain: "Expected one switch per source: \(switches)", code: 31)
                }
                log("\(source) released at \(release) s, moved at \(time) s: \(errors) word errors, \(named)/\(mine.count) named")
                if let cut = mine.first(where: { $0.startTime < time && time < $0.endTime }) {
                    throw NSError(domain: "The switch fell inside a sentence: \(cut)", code: 32)
                }
                guard errors <= cpuErrors + 3 else {
                    throw NSError(domain: "Words were lost at the switch", code: 33)
                }
            }
            asr.releaseModels()
            if release == .infinity {
                guard let next = finals.first(where: { $0.startTime > 20 }),
                      let last = finals.last(where: { $0.endTime <= next.startTime }) else {
                    throw NSError(domain: "Switch regression needs a longer clip", code: 48)
                }
                breath = (last.endTime + next.startTime) / 2
                let silence = [Float](repeating: 0, count: Int((1.1 - next.startTime + last.endTime) * 16_000))
                audio.insert(contentsOf: silence, at: Int(breath * 16_000))
            } else if release < breath {
                guard let moved = switches.first?.1, abs(moved - breath) < 2, firstPause > breath + 10 else {
                    throw NSError(domain: "A breath at \(breath) s did not move the source: \(switches), pause \(firstPause)", code: 49)
                }
            }
        }
        log("PASS: captions start on the CPU, move once between sentences, and keep every word")
    }

    /// How often the last `record` was told that audio had to go.
    @MainActor private static var lostAudio = 0

    /// Everything one run sends, in order, with 4x real-time audio that skips `gap` seconds.
    /// With `loadGate`, the model arrives only after all the audio. After `burst` seconds the
    /// rest of the audio comes at once.
    @MainActor private static func record(
        _ chunks: [AudioChunk], tier: String, gap: TimeInterval = 0, loadGate: LoadGate? = nil,
        burst: TimeInterval = .infinity
    ) async throws -> [TranscriptEvent] {
        let asr = NemotronStreamingService(sharedLoader: { directory, _ in
            await loadGate?.wait()
            return try await preload(directory, .cpuOnly)
        }, defaults: ScratchDefaults())
        let probe = SwitchProbe()
        var events: [TranscriptEvent] = [], lag = 0.0
        asr.scenario = .meeting
        asr.diarizationEnabled = NemotronStreamingService.diarizationModelPresent
        asr.onEvent = { event in
            events.append(event)
            if case .interim(_, _, let time, _) = event { lag = max(lag, probe.fed - time) }
        }
        try await asr.loadModels(tier: tier)
        try await asr.startStream()
        if loadGate == nil { await asr.warmUpWeights() }
        lostAudio = 0
        asr.onAudioLost = { lostAudio += 1 }
        for chunk in chunks {
            probe.fed = chunk.timestamp
            asr.feed(chunk)
            if loadGate == nil, chunk.source == .system, chunk.timestamp < burst {
                try await Task.sleep(for: .milliseconds(8))
            }
        }
        await loadGate?.release()
        asr.stopStream(keepModelsResident: true)
        await asr.drain()
        asr.releaseModels()
        guard lag < gap + 8 else { throw NSError(domain: "Captions fell \(lag) s behind this 4x replay", code: 41) }
        return events
    }

    private static func chunks(_ audio: [Float], from start: TimeInterval = 0,
                               sources: [AudioSourceType] = [.system], size: Int = 640) -> [AudioChunk] {
        stride(from: 0, to: audio.count, by: size).flatMap { offset in
            sources.map { AudioChunk(samples: Array(audio[offset..<min(offset + size, audio.count)]), source: $0,
                                     timestamp: start + Double(offset) / 16_000) }
        }
    }

    private static func sentences(_ events: [TranscriptEvent], from source: AudioSourceType = .system) -> [ASRSegment] {
        events.compactMap { event in
            guard case .finalized(let segment) = event, segment.source == source else { return nil }
            return segment
        }
    }

    /// The names of one run. Each belongs to a sentence that is already out, and is sent once.
    private static func names(_ events: [TranscriptEvent]) throws -> [UUID: String] {
        var finished: [UUID: AudioSourceType] = [:], names: [UUID: String] = [:]
        for event in events {
            switch event {
            case .finalized(let segment): finished[segment.id] = segment.source
            case .speaker(let id, let label, let source):
                guard finished[id] == source, names.updateValue(label, forKey: id) == nil else {
                    throw NSError(domain: "A name before its sentence, for the wrong source, or a second one", code: 48)
                }
            default: break
            }
        }
        return names
    }

    /// Two sources at once: no word is lost, no caption is as long as a paragraph, live text
    /// only grows, and a sentence keeps the id and the words of its live text.
    @MainActor static func testSentences(_ audio: [Float], reference: [String], tier: String) async throws {
        let events = try await record(chunks(audio, sources: [.system, .microphone]), tier: tier)
        var live: [AudioSourceType: (id: UUID, text: String)] = [:]
        for event in events {
            switch event {
            case .interim(let text, let source, _, let id):
                guard live[source]?.id != id || text.hasPrefix(live[source]?.text ?? "") else {
                    throw NSError(domain: "Live text was rewritten: \(live[source]?.text ?? "") -> \(text)", code: 42)
                }
                live[source] = (id, text)
            case .finalized(let segment):
                if let shown = live.removeValue(forKey: segment.source) {
                    guard shown.id == segment.id,
                          shown.text.hasPrefix(segment.text) || segment.text.hasPrefix(shown.text) else {
                        throw NSError(domain: "A sentence differs from its live text: \(shown.text) -> \(segment.text)", code: 43)
                    }
                }
            case .paused(let source):
                guard live[source] == nil else { throw NSError(domain: "A pause left text open", code: 44) }
            case .speaker: break
            }
        }
        let names = try names(events)
        log("named \(names.count) of \(sentences(events).count + sentences(events, from: .microphone).count) sentences: \(Set(names.values))")
        for source in [AudioSourceType.system, .microphone] {
            let mine = sentences(events, from: source)
            let errors = difference(reference, words(mine.map(\.text).joined(separator: " ")))
            let longest = mine.map { $0.endTime - $0.startTime }.max() ?? 0
            log("\(source): \(errors) word errors of \(reference.count), \(mine.count) captions, longest \(longest) s")
            guard errors <= reference.count / 20, mine.count >= audio.count / 160_000, longest < 20,
                  zip(mine, mine.dropFirst()).allSatisfy({ $0.endTime <= $1.startTime + 0.08 }) else {
                throw NSError(domain: "Lost words, or captions that never break", code: 45)
            }
        }
        log("PASS: two sources, every word in short captions, and nothing shown was rewritten")
    }

    /// Audio dropped in the middle: what came before is committed, and later times stay right.
    @MainActor static func testGap(_ audio: [Float], tier: String) async throws {
        let first = Array(audio.prefix(20 * 16_000)), second = Array(audio.dropFirst(40 * 16_000).prefix(20 * 16_000))
        let events = try await record(chunks(first) + chunks(second, from: 40), tier: tier, gap: 20)
        let all = sentences(events)
        guard let pause = events.firstIndex(of: .paused(.system)), all.contains(where: { $0.startTime >= 40 }),
              all.allSatisfy({ $0.endTime <= 21 || $0.startTime >= 39.9 }),
              sentences(Array(events[..<pause])).map(\.id) == all.filter({ $0.endTime <= 21 }).map(\.id) else {
            throw NSError(domain: "A sentence ran across lost audio: \(all)", code: 46)
        }
        let names = try names(events)
        log("names: \(all.map { "\(Int($0.startTime)) s \(names[$0.id] ?? "-")" })")
        guard !NemotronStreamingService.diarizationModelPresent || Set(all.map { names[$0.id] }).count == 1 else {
            throw NSError(domain: "One voice got several names, or none, around a gap", code: 49)
        }
        log("PASS: a gap closes the sentence, the clock starts again behind it and the voice keeps its name")
    }

    /// 29 s spoken before the model is there are all recognized, however small the pieces are.
    /// A recognizer that falls further behind closes its sentence and goes on with the newest 30 s.
    @MainActor static func testBacklog(_ audio: [Float], tier: String) async throws {
        let opening = Array(audio.prefix(29 * 16_000))
        let onTime = words(sentences(try await record(chunks(opening), tier: tier)).map(\.text).joined(separator: " "))
        let late = try await record(chunks(opening, size: 320), tier: tier, gap: 30, loadGate: LoadGate())
        let lateWords = words(sentences(late).map(\.text).joined(separator: " "))
        guard onTime.count > 40, difference(onTime, lateWords) <= 1, lostAudio == 0 else {
            throw NSError(domain: "Words from before the model was ready are missing: \(onTime) -> \(lateWords)", code: 50)
        }
        let events = try await record(chunks(Array(audio.prefix(70 * 16_000)), size: 320), tier: tier, gap: 70, burst: 6)
        let kept = sentences(events)
        log("70 s, all but 6 s at once: \(kept.map { "\(Int($0.startTime))-\(Int($0.endTime)) s" })")
        guard let after = kept.first(where: { $0.startTime > 30 }), let pause = events.firstIndex(of: .paused(.system)),
              (36...45).contains(after.startTime), kept.last!.endTime > 60, lostAudio > 0,
              sentences(Array(events[..<pause])).map(\.id) == kept.filter({ $0.endTime < 30 }).map(\.id) else {
            throw NSError(domain: "The newest 30 s were not kept, or joined to older words: \(kept)", code: 51)
        }
        log("PASS: nothing of the last 30 s is lost, and a longer delay leaves one clean gap")
    }

    /// Speech in a language the recognizer is not set to must neither hold captions up nor
    /// spoil the speech after it.
    @MainActor static func testStall(_ foreign: [Float], then audio: [Float], tier: String) async throws {
        let start = Double(foreign.count) / 16_000
        let events = try await record(chunks(foreign) + chunks(Array(audio.prefix(20 * 16_000)), from: start), tier: tier)
        let after = sentences(events).filter { $0.startTime >= start - 1 }
        log("after \(start) s in another language: \(after.map(\.text))")
        guard after.map(\.text).joined().split(separator: " ").count > 30 else {
            throw NSError(domain: "The recognizer did not recover", code: 47)
        }
        log("PASS: speech in another language does not hold captions up")
    }

    /// A finished compile must not bring back weights that were given up meanwhile.
    @MainActor static func testObsoleteCompile() async throws {
        let requested = LoadGate(), held = LoadGate()
        let loads = VariantLoads()
        let asr = NemotronStreamingService(sharedLoader: { directory, units in
            await loads.record(directory.lastPathComponent + (units == .cpuOnly ? " cpu" : " ane"))
            let weights = try await preload(directory, .cpuOnly)
            if units != .cpuOnly {
                await requested.release()
                await held.wait()
            }
            return weights
        }, defaults: ScratchDefaults())
        asr.prewarmCachedVariant(language: "en-US", tier: "560ms")
        await requested.wait()
        // Cancel keeps the weights, so the next start must not load again.
        try await asr.loadModels(tier: "560ms")
        try await asr.startStream()
        asr.cancelStream(keepModelsResident: true)
        try await asr.startStream()
        await asr.warmUpWeights()
        asr.cancelStream(keepModelsResident: true)
        guard asr.isWarm, await loads.directories == ["560ms cpu", "560ms ane"] else {
            throw NSError(domain: "Cancel dropped the weights: \(await loads.directories)", code: 34)
        }
        // A summary or a closed window, followed by another tier.
        asr.releaseModels()
        asr.prewarmCachedVariant(language: "en-US", tier: "1120ms")
        try await Task.sleep(for: .milliseconds(100))
        guard !asr.isWarm, asr.modelStage == .waiting, await loads.directories.count == 2 else {
            throw NSError(domain: "A second load ran beside the compile", code: 35)
        }
        await held.release()
        await asr.warmUpWeights()
        guard asr.isWarm, asr.modelStage == .ready,
              await loads.directories == ["560ms cpu", "560ms ane", "1120ms cpu"] else {
            throw NSError(domain: "Wrong loads after a tier change: \(await loads.directories)", code: 36)
        }
        try await Task.sleep(for: .milliseconds(100))
        guard asr.modelStage == .ready, !hasLoaded("upgradedWeights", in: asr) else {
            throw NSError(domain: "An obsolete compile was adopted", code: 37)
        }
        asr.releaseModels()
        log("PASS: cancel, release and a tier change survive a running compile; 1120 ms never asks for the Neural Engine")
    }

    /// No Neural Engine memory plus a slower step means a CPU fallback. The verdict
    /// is remembered, so the next start of this macOS build does not compile again.
    @MainActor static func testNeuralEngineVerdict() async throws {
        let loads = VariantLoads(), defaults = ScratchDefaults()
        for _ in 1...2 {
            let asr = NemotronStreamingService(sharedLoader: { directory, units in
                await loads.record(units == .cpuOnly ? "cpu" : "ane")
                guard units != .cpuOnly else { return try await preload(directory, .cpuOnly) }
                // A larger chunk stands in for a fallback that is slower than the CPU model.
                return try await preload(
                    directory.deletingLastPathComponent().appendingPathComponent("2240ms"), .cpuOnly)
            }, defaults: defaults)
            asr.prewarmCachedVariant(language: "en-US", tier: "560ms")
            await asr.warmUpWeights()
            let deadline = ContinuousClock.now + .seconds(10)
            while asr.modelStage != .ready, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            guard asr.isWarm, asr.modelStage == .ready, !hasLoaded("upgradedWeights", in: asr) else {
                throw NSError(domain: "A CPU fallback replaced the CPU model", code: 38)
            }
            asr.releaseModels()
        }
        guard await loads.directories == ["cpu", "ane", "cpu"] else {
            throw NSError(domain: "Fallback verdict not remembered: \(await loads.directories)", code: 39)
        }
        log("PASS: a silent CPU fallback is rejected and not compiled again")
    }

    /// Press Start at once and time each step, with the clip played in real time.
    @MainActor private static func measureStartup(_ audio: [Float], language: String, tier: String) async throws {
        let asr = NemotronStreamingService()
        let began = ContinuousClock.now
        func mark(_ message: String) { log("+\(ContinuousClock.now - began) \(message)") }
        asr.onModelStage = { mark("stage \($0)") }
        asr.onModelSwitch = { mark("\($0) moved to the Neural Engine at audio \($1) s") }
        asr.onVadUnavailable = { mark("VAD ERROR \($0)") }
        asr.onDiarizationUnavailable = { mark("SPEAKER ERROR \($0)") }
        var sawCaption = false
        asr.onEvent = { event in
            if !sawCaption, case .interim = event { sawCaption = true; mark("first caption") }
            switch event {
            case .interim, .paused: break
            case .finalized(let segment):
                mark("FINAL \(segment.startTime)-\(segment.endTime) \(segment.id.uuidString.prefix(4)): \(segment.text)")
            case .speaker(let id, let label, _): mark("NAME \(id.uuidString.prefix(4)) \(label)")
            }
        }
        asr.currentLanguage = language
        asr.diarizationEnabled = CommandLine.arguments.contains("--diarization")
        try await asr.loadModels(tier: tier)
        try await asr.startStream()
        mark("audio starts")
        let started = ContinuousClock.now
        var speakersReady = false
        for offset in stride(from: 0, to: audio.count, by: 640) {
            asr.feed(AudioChunk(samples: Array(audio[offset..<min(offset + 640, audio.count)]),
                                source: .system, timestamp: Double(offset) / 16_000))
            if !speakersReady, hasLoaded("diarizerModels", in: asr) { speakersReady = true; mark("speaker model ready") }
            try await Task.sleep(until: started + .seconds(Double(offset + 640) / 16_000), clock: .continuous)
        }
        asr.stopStream(keepModelsResident: true)
        await asr.drain()
        mark("drained, Neural Engine memory \(NeuralEngineProbe.memory() >> 20) MB")
    }

    private static func waitForFailedLoad(_ service: NemotronStreamingService) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while service.modelLoadFailure == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard service.modelLoadFailure != nil, !service.isWarm else {
            throw NSError(domain: "Synthetic failure left the ASR load unresolved", code: 21)
        }
    }

    @MainActor static func testVariantIdentity() async throws {
        guard NemotronStreamingService.variantPresent(language: "auto", tier: "1120ms") else {
            throw NSError(domain: "Variant regression requires cached multilingual1120; no download attempted", code: 11)
        }
        let loads = VariantLoads()
        let asr = NemotronStreamingService(sharedLoader: { directory, _ in
            await loads.record(directory.path)
            throw CancellationError()
        })
        asr.prewarmCachedVariant(language: "en-US", tier: "560ms")
        try await waitForFailedLoad(asr)
        asr.prewarmCachedVariant(language: "auto", tier: "1120ms")
        try await waitForFailedLoad(asr)
        let directories = await loads.directories
        guard directories.count == 2,
              directories[0].hasSuffix("latin/560ms"),
              directories[1].hasSuffix("multilingual/1120ms") else {
            throw NSError(domain: "Prewarm reused obsolete variant: \(directories)", code: 12)
        }
        asr.cancelStream()
        log("PASS: changing variant replaces the shared weight loader and preserves matching cache identity")
    }

    @MainActor static func testRapidPresetChanges() async throws {
        for tier in ["1120ms", "2240ms"] {
            guard NemotronStreamingService.variantPresent(language: "auto", tier: tier) else {
                throw NSError(domain: "Rapid preset regression requires cached multilingual variants", code: 23)
            }
        }
        let gate = LoadGate()
        let entered = LoadGate()
        let loads = VariantLoads()
        let service = NemotronStreamingService(sharedLoader: { directory, _ in
            await loads.record(directory.path)
            if directory.path.hasSuffix("latin/560ms") {
                await entered.release()
                await gate.wait()
            }
            throw CancellationError()
        })
        service.prewarmCachedVariant(language: "en-US", tier: "560ms")
        await entered.wait()
        service.prewarmCachedVariant(language: "auto", tier: "1120ms")
        service.prewarmCachedVariant(language: "auto", tier: "2240ms")
        try await Task.sleep(for: .milliseconds(40))
        let beforeRelease = await loads.directories
        await gate.release()
        try await waitForFailedLoad(service)
        let directories = await loads.directories
        service.cancelStream()
        guard beforeRelease.count == 1, directories.count == 2,
              directories[1].hasSuffix("multilingual/2240ms") else {
            throw NSError(domain: "Obsolete or concurrent native load: \(directories)", code: 24)
        }
        log("PASS: cached launch preload serializes native work and skips the intermediate preset")
    }

    @MainActor static func testCaptureOwnership() async throws {
        for source in [AudioSourceType.microphone, .system] {
            let old = GatedCapture(source: source)
            let duplicate = GatedCapture(source: source)
            let new = GatedCapture(source: source)
            let reopened = GatedCapture(source: source)
            let factory = CaptureQueue([old, duplicate, new, reopened])
            let router = AudioRouter(capturerFactory: { _ in try factory.take() })
            let first = Task { try await router.enable(source) }
            await old.entered.wait()
            do {
                try await router.enable(source)
                throw NSError(domain: "Pending capture falsely reported enabled", code: 13)
            } catch is CancellationError { /* expected: pending is not active */ }
            router.disable(source)
            let replacement = Task { try await router.enable(source) }
            await new.entered.wait()
            await new.ready.release()
            try await replacement.value
            await old.ready.release()
            do {
                try await first.value
                throw NSError(domain: "Obsolete capture start succeeded", code: 14)
            } catch is CancellationError { /* expected */ }
            guard router.activeSources.contains(source), new.isCapturing, !old.isCapturing else {
                throw NSError(domain: "Old capture disabled its replacement", code: 15)
            }
            var stopped: [AudioSourceType] = []
            router.onSourceStopped = { source, _ in stopped.append(source) }
            old.onStopped?(false)
            guard stopped.isEmpty, router.activeSources.contains(source) else {
                throw NSError(domain: "Obsolete capture closed its replacement", code: 18)
            }
            new.onStopped?(false)
            guard stopped == [source], router.activeSources.isEmpty, !new.isCapturing else {
                throw NSError(domain: "Stopped capture was not closed and reported once", code: 19)
            }
            let reopening = Task { try await router.enable(source) }
            await reopened.entered.wait()
            await reopened.ready.release()
            try await reopening.value
            router.disable(source)
            guard router.activeSources.isEmpty, !reopened.isCapturing else {
                throw NSError(domain: "Capture remained active after disable", code: 16)
            }
        }
        log("PASS: real router rejects duplicate pending starts; old completion cannot stop replacement sources")
        log("PASS: a capture that ends by itself is closed and reported; an obsolete one is ignored")
    }

    @MainActor static func testColdCancellation() async throws {
        let gate = LoadGate()
        let asr = NemotronStreamingService(sharedLoader: { _, _ in
            await gate.wait()
            throw CancellationError()
        })
        asr.currentLanguage = "en-US"
        try await asr.loadModels(tier: "560ms")
        try await asr.startStream()
        asr.feed(AudioChunk(samples: Array(repeating: 0, count: 640), source: .microphone, timestamp: 0))
        let waiting = Task { await asr.warmUpWeights() }
        try await Task.sleep(for: .milliseconds(30))
        // Stop waits for the model, and giving up ends that wait although the load goes on.
        asr.stopStream(keepModelsResident: true)
        let stopping = Task { await asr.drain() }
        guard await !CancellableTaskWait.wait(for: stopping, timeout: .milliseconds(100)) else {
            throw NSError(domain: "A cold Stop did not wait for the model", code: 52)
        }
        let began = ContinuousClock.now
        waiting.cancel()
        await waiting.value
        asr.cancelStream(keepModelsResident: true)
        guard await CancellableTaskWait.wait(for: stopping, timeout: .milliseconds(500)) else {
            throw NSError(domain: "Giving up a cold Stop still waited for the model", code: 53)
        }
        try await asr.loadModels(tier: "560ms")
        try await asr.startStream()
        guard ContinuousClock.now - began < .seconds(1) else {
            throw NSError(domain: "Cancelled cold setup blocked next session", code: 8)
        }
        await gate.release()
        try await Task.sleep(for: .milliseconds(50))
        guard !asr.isWarm else { throw NSError(domain: "Abandoned setup published readiness", code: 9) }
        asr.cancelStream()
        log("PASS: a cold Stop waits, giving up ends it at once, and a restart does not join the obsolete load")
    }
}

private final class GatedCapture: AudioCapturing, @unchecked Sendable {
    let source: AudioSourceType
    let entered = LoadGate()
    let ready = LoadGate()
    private let lock = NSLock()
    private var capturing = false
    var isCapturing: Bool { lock.withLock { capturing } }
    var onChunk: ((AudioChunk) -> Void)?
    var onStopped: ((_ byUser: Bool) -> Void)?
    init(source: AudioSourceType) { self.source = source }
    func start() async {
        await entered.release()
        await ready.wait()
        lock.withLock { capturing = true }
    }
    func stop() { lock.withLock { capturing = false } }
}

private final class CaptureQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var captures: [GatedCapture]
    init(_ captures: [GatedCapture]) { self.captures = captures }
    func take() throws -> GatedCapture {
        try lock.withLock {
            guard !captures.isEmpty else { throw NSError(domain: "Unexpected capture creation", code: 17) }
            return captures.removeFirst()
        }
    }
}

private final class SwitchProbe: @unchecked Sendable {
    weak var service: NemotronStreamingService?
    /// Seconds of audio handed over so far.
    var fed = 0.0
    private(set) var isOrderRight = false
    func checkOrder(_ condition: (NemotronStreamingService) -> Bool) {
        isOrderRight = service.map(condition) ?? false
    }
}

/// Keeps what these runs learn about the models away from real starts, and off the disk.
private final class ScratchDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    override func dictionary(forKey key: String) -> [String: Any]? { lock.withLock { values[key] as? [String: Any] } }
    override func set(_ value: Any?, forKey key: String) { lock.withLock { values[key] = value } }
}

private actor VariantLoads {
    private(set) var directories: [String] = []
    func record(_ directory: String) { directories.append(directory) }
}

private actor LoadGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
