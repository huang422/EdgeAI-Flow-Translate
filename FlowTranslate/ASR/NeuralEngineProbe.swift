import Darwin
import FluidAudio
import Foundation

/// Tells a model that runs on the Neural Engine from one Core ML moved to the CPU.
enum NeuralEngineProbe {
    /// The 560 ms program is charged about 550 MB. A fallback is charged nothing.
    static let minimumGrowth: Int64 = 100 << 20

    /// Neural Engine memory charged to this process.
    static func memory() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return 0 }
        return info.ledger_tag_neural_footprint + info.ledger_tag_neural_nofootprint
    }

    /// Runs one silent chunk. The first run also reads the weights in from disk.
    @discardableResult
    static func step(_ weights: SharedNemotronMultilingualModels) async throws -> Duration {
        let manager = StreamingNemotronMultilingualAsrManager()
        try await manager.loadFromShared(weights)
        let silence = [Float](repeating: 0, count: weights.config.chunkSamples)
        let began = ContinuousClock.now
        _ = try await manager.process(samples: silence)
        return ContinuousClock.now - began
    }

    /// A fallback can be as fast as the CPU model by chance. The Neural Engine is over three
    /// times as fast, so a small lead proves nothing.
    static func isFaster(_ candidate: SharedNemotronMultilingualModels,
                         than current: SharedNemotronMultilingualModels) async -> Bool {
        guard let new = await best(candidate), let old = await best(current) else { return false }
        return new * 3 < old * 2
    }

    private static func best(_ weights: SharedNemotronMultilingualModels) async -> Duration? {
        var fastest: Duration?
        for _ in 0..<3 {
            guard let time = try? await step(weights) else { continue }
            fastest = min(fastest ?? time, time)
        }
        return fastest
    }
}

/// What this macOS build has shown about each downloaded variant. Core ML compiles
/// everything again after an update, so an update also starts this over.
struct VariantRecord {
    let defaults: UserDefaults
    private static let key = "FlowTranslate.CoreMLVariants"
    private static let build = ProcessInfo.processInfo.operatingSystemVersionString

    /// Nil until the variant has loaded once on this build.
    func neuralEngineRejected(_ variant: URL) -> Bool? { stored[Self.name(variant)] }

    func save(_ variant: URL, neuralEngineRejected: Bool) {
        var record = stored.filter { $0.key.hasPrefix(Self.build) }
        record[Self.name(variant)] = neuralEngineRejected
        defaults.set(record, forKey: Self.key)
    }

    private var stored: [String: Bool] {
        defaults.dictionary(forKey: Self.key) as? [String: Bool] ?? [:]
    }

    private static func name(_ variant: URL) -> String {
        build + "|" + variant.pathComponents.suffix(2).joined(separator: "/")
    }
}
