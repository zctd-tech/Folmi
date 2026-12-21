import Foundation

/// Speculative reads only. Foreground reads and Git writes never queue behind these jobs.
@MainActor
final class BackgroundWork {
    enum Key: CaseIterable { case neighbours, reader, index }
    private struct Job {
        let id: UUID
        let work: @MainActor () async -> Void
    }
    private var pending: [Key: Job] = [:]
    private var running: [Key: Task<Void, Never>] = [:]
    private var timers: [Key: Task<Void, Never>] = [:]
    private var quietUntil = ContinuousClock.now

    func noteInteraction() { quietUntil = .now + .milliseconds(120) }

    func cancel(_ key: Key) {
        timers.removeValue(forKey: key)?.cancel()
        pending[key] = nil
        // Keep the slot until the worker actually returns, even if a Git read cannot stop immediately.
        running[key]?.cancel()
    }

    func cancelAll() { Key.allCases.forEach { cancel($0) } }

    func schedule(_ key: Key, delay: Duration = .zero, work: @escaping @MainActor () async -> Void) {
        cancel(key)
        let id = UUID()
        pending[key] = Job(id: id, work: work)
        if delay > .zero { wake(key, id: id, after: delay) }
        else { drain() }
    }

    private func wake(_ key: Key, id: UUID, after delay: Duration) {
        timers[key] = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.pending[key]?.id == id else { return }
            self.timers[key] = nil
            self.drain()
        }
    }

    private func drain() {
        for key in Key.allCases where running.count < 2 {
            guard running[key] == nil, timers[key] == nil, let job = pending[key] else { continue }
            let wait = quietUntil - .now
            if wait > .zero {
                wake(key, id: job.id, after: wait)
                continue
            }
            pending[key] = nil
            running[key] = Task(priority: .utility) { [weak self] in
                if !Task.isCancelled { await job.work() }
                self?.running[key] = nil
                self?.drain()
            }
        }
    }

    nonisolated static func read<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        let task = Task.detached(priority: .utility, operation: work)
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
}
