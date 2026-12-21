import CryptoKit
import Foundation
import FolmiCore

/// The last Git status of each project, saved on the way out, so the next launch draws the window from it at once
/// and the real status replaces it a moment later. Changes are never made from it: every Git write re-checks the
/// fingerprint against the repository first.
/// The folder of the settings file the app (or a test) is using; every other file of ours lives beside it.
enum AppFiles {
    nonisolated(unsafe) static var directory = RuntimeOptions.workspaceURL.deletingLastPathComponent()
}

enum SnapshotCache {
    private static let writes = DispatchQueue(label: "Folmi.snapshots", qos: .utility)

    struct Read {
        let root: String
        let task: Task<RepositorySnapshot?, Never>

        init(root: String, appDirectory: URL) {
            self.root = root
            task = Task.detached(priority: .userInitiated) { SnapshotCache.load(root: root, appDirectory: appDirectory) }
        }
    }

    private static func directory(in appDirectory: URL) -> URL {
        appDirectory.appendingPathComponent("snapshots", isDirectory: true)
    }
    /// One spelling per folder: Git reports /private/var/…, while a standardized URL of an existing path drops /private.
    static func key(_ root: String) -> String { URL(fileURLWithPath: root).resolvingSymlinksInPath().path }
    private static func url(_ root: String, in directory: URL) -> URL {
        let name = SHA256.hash(data: Data(key(root).utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".json")
    }
    static let fullLimit = 5_000
    private static let byteLimit = 8 * 1024 * 1024

    /// Preserve every row, including order, renames and submodules. Per-file Git records and
    /// stat strings dominate the JSON cost. The live pass supplies these after presentation.
    private struct DirectoryIndex: Codable {
        let header: RepositorySnapshot
        let paths: [String]
        let original: [Int: String]
        let codes: Data

        init?(_ snapshot: RepositorySnapshot) {
            guard snapshot.files.count <= 100_000 else { return nil }
            header = Self.copy(snapshot, files: [])
            paths = snapshot.files.map(\.path)
            var bytes = Data(capacity: paths.count * 3)
            var moved = [Int: String]()
            for (i, file) in snapshot.files.enumerated() {
                guard file.indexCode.utf8.count == 1, file.worktreeCode.utf8.count == 1,
                      let x = file.indexCode.utf8.first, let y = file.worktreeCode.utf8.first else { return nil }
                bytes.append(x)
                bytes.append(y)
                bytes.append(file.isSubmodule ? 1 : 0)
                if let source = file.originalPath { moved[i] = source }
            }
            codes = bytes
            original = moved
        }

        func restore() -> RepositorySnapshot? {
            guard paths.count > fullLimit, paths.count <= 100_000, header.files.isEmpty,
                  codes.count == paths.count * 3, original.keys.allSatisfy(paths.indices.contains) else { return nil }
            var files = [FileChange]()
            files.reserveCapacity(paths.count)
            for (i, path) in paths.enumerated() {
                let offset = 3 * i
                guard !path.isEmpty, codes[offset] < 128, codes[offset + 1] < 128, codes[offset + 2] <= 1 else { return nil }
                files.append(FileChange(path: path, originalPath: original[i],
                                        indexCode: String(UnicodeScalar(codes[offset])),
                                        worktreeCode: String(UnicodeScalar(codes[offset + 1])),
                                        isSubmodule: codes[offset + 2] == 1))
            }
            return Self.copy(header, files: files)
        }

        private static func copy(_ s: RepositorySnapshot, files: [FileChange]) -> RepositorySnapshot {
            RepositorySnapshot(root: s.root, branch: s.branch, head: s.head, files: files, commits: s.commits,
                               branches: s.branches, remotes: s.remotes, fingerprint: s.fingerprint,
                               upstream: s.upstream, ahead: s.ahead, behind: s.behind, unpushed: s.unpushed,
                               operation: s.operation, stashCount: s.stashCount, remoteBranches: s.remoteBranches)
        }
    }

    static func load(root: String, appDirectory: URL) -> RepositorySnapshot? {
        let file = url(root, in: directory(in: appDirectory))
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.count < byteLimit else { return nil }
        let snapshot: RepositorySnapshot?
        if data.starts(with: indexMagic) {
            let bytes = data.dropFirst(indexMagic.count + 32)
            guard SHA256.hash(data: bytes).elementsEqual(data.dropFirst(indexMagic.count).prefix(32)) else { return nil }
            snapshot = (try? JSONDecoder().decode(DirectoryIndex.self, from: bytes))?.restore()
        } else {
            snapshot = try? JSONDecoder().decode(RepositorySnapshot.self, from: data)
        }
        guard let snapshot, key(snapshot.root.path) == key(root), FileManager.default.fileExists(atPath: root) else { return nil }
        return snapshot
    }

    private static let indexMagic = Data("FolmiIndex1\n".utf8)

    static func scheduleSave(_ snapshot: RepositorySnapshot, appDirectory: URL) {
        writes.async {
            // The per-file revisions make this cache larger than the settings. Keep its writes out
            // of the preferences queue so switching projects never waits behind snapshot encoding.
            Perf.measure("Encode and save snapshot cache") {
                let directory = directory(in: appDirectory)
                let destination = url(snapshot.root.path, in: directory)
                let data: Data
                if snapshot.files.count > fullLimit {
                    guard let index = DirectoryIndex(snapshot), let bytes = try? JSONEncoder().encode(index),
                          bytes.count + indexMagic.count + 32 < byteLimit else {
                        // A former small snapshot must not reappear on every visit.
                        try? FileManager.default.removeItem(at: destination)
                        return
                    }
                    data = indexMagic + Data(SHA256.hash(data: bytes)) + bytes
                } else {
                    guard let bytes = try? JSONEncoder().encode(snapshot) else { return }
                    data = bytes
                }
                AppLog.attempt("启动缓存写入失败") {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try data.write(to: destination, options: .atomic)
                }
            }
        }
    }

    static func finishWrites() { writes.sync {} }
}

struct CommitToast: Equatable {
    let id: String
    let subject: String
    let date = Date()
}
