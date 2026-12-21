import Combine
import Foundation
import FolmiCore

/// Only reproducible data lives here. Editors, undo stacks, terminals and drafts outlive eviction.
/// A session can paint the new project while a fresh repository actor verifies it.
struct ProjectSession {
    let snapshot: RepositorySnapshot
    let input: ChangeListInput?
    let environment: [String: String]
    let needsRevisions: Bool
    let indicators: (paths: Set<String>, codes: [String: String])?
}

@MainActor
final class RecentProjectSessions {
    private var recent = [(path: String, session: ProjectSession)]()
    private var monitor: AnyCancellable?

    init() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.clear() }
        }
        source.resume()
        monitor = AnyCancellable { source.cancel() }
    }

    func park(_ session: ProjectSession) {
        let key = SnapshotCache.key(session.snapshot.root.path)
        recent.removeAll { $0.path == key }
        guard session.snapshot.files.count <= 50_000 else { return }
        recent.insert((key, session), at: 0)
        while recent.count > 3 || recent.reduce(0, { $0 + $1.session.snapshot.files.count }) > 60_000 {
            recent.removeLast()
        }
    }

    func take(path: String, environment: [String: String]) -> ProjectSession? {
        let key = SnapshotCache.key(path)
        guard let index = recent.firstIndex(where: { $0.path == key }) else { return nil }
        let session = recent.remove(at: index).session
        guard session.environment == environment, FileManager.default.fileExists(atPath: path) else { return nil }
        return session
    }

    func remove(path: String) {
        let key = SnapshotCache.key(path)
        recent.removeAll { $0.path == key || $0.session.snapshot.root.path == path }
    }

    func clear() { recent.removeAll() }
}
