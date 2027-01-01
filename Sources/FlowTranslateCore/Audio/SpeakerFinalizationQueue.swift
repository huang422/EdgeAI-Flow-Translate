import Foundation

/// A single ordered worker for synchronous diarization. The text is already on
/// its way, so under pressure the oldest waiting sentence only loses its name.
public final class SpeakerFinalizationQueue: @unchecked Sendable {
    private let lock = NSLock()
    private let worker = DispatchQueue(label: "dev.flowtranslate.speakers", qos: .utility)
    private let capacity: Int
    private var jobs: [@Sendable () -> Void] = []
    private var closed = false
    private var running = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// - Parameter capacity: how many sentences may wait behind the one being analyzed.
    public init(capacity: Int = 8) { self.capacity = max(1, capacity) }

    public func submit(_ job: @escaping @Sendable () -> Void) {
        lock.withLock {
            guard !closed else { return }
            jobs.append(job)
            if jobs.count > capacity { jobs.removeFirst() }
            guard !running else { return }
            running = true
            worker.async { self.process() }
        }
    }

    /// In-flight native inference can finish safely before this worker drops
    /// its last reference to the models.
    public func cancel() {
        lock.withLock {
            closed = true
            jobs.removeAll()
        }
    }

    public func drain() async {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if running { waiters.append(continuation) }
                else { continuation.resume() }
            }
        }
    }

    private func process() {
        while true {
            let job = lock.withLock { () -> (@Sendable () -> Void)? in
                if !jobs.isEmpty { return jobs.removeFirst() }
                running = false
                for waiter in waiters { waiter.resume() }
                waiters.removeAll()
                return nil
            }
            guard let job else { return }
            job()
        }
    }
}
