import XCTest
import FolmiCore
@testable import Folmi

final class StartupCacheKeyTests: XCTestCase {
    /// Git reports a temp repository as /private/var/…; a standardized URL of the same existing folder drops /private.
    @MainActor
    func testSessionsStayBoundToProjectAndEnvironmentAndCanBeReleased() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let recent = RecentProjectSessions()
        for i in 0...3 {
            let folder = root.appendingPathComponent("\(i)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let state = RepositorySnapshot(root: folder, branch: "main", head: nil, files: [], commits: [],
                                           branches: [], remotes: [], fingerprint: "\(i)")
            recent.park(ProjectSession(snapshot: state, input: nil, environment: ["TEST": "1"],
                                       needsRevisions: false, indicators: nil))
        }
        func take(_ i: Int) -> String? {
            recent.take(path: root.appendingPathComponent("\(i)").path, environment: ["TEST": "1"])?.snapshot.fingerprint
        }
        XCTAssertNil(take(0))
        XCTAssertEqual(take(1), "1")
        XCTAssertNil(recent.take(path: root.appendingPathComponent("2").path, environment: [:]))
        recent.clear()
        XCTAssertNil(take(3))
    }

    func testCompactSnapshotKeepsPathsAndRejectsDamagedCache() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var files = (0..<20_000).map { FileChange(path: "Folder/\($0).swift", indexCode: "?", worktreeCode: "?") }
        files[10] = FileChange(path: "换行\n名", originalPath: "旧 名", indexCode: "R", worktreeCode: "M")
        files[11] = FileChange(path: "embedded", indexCode: ".", worktreeCode: "M", isSubmodule: true)
        let state = RepositorySnapshot(root: root, branch: "work", head: "head", files: files, commits: [],
                                       branches: ["main"], remotes: ["origin"], fingerprint: "original", upstream: "origin/work",
                                       ahead: 2, behind: 1, unpushed: 4, stashCount: 3)
        SnapshotCache.scheduleSave(state, appDirectory: root)
        SnapshotCache.finishWrites()
        let loaded = try XCTUnwrap(SnapshotCache.load(root: root.path, appDirectory: root))
        XCTAssertEqual(loaded.files, files)
        XCTAssertEqual(loaded.fingerprint, state.fingerprint)
        XCTAssertEqual(loaded.unpushed, 4)
        XCTAssertEqual(loaded.stashCount, 3)
        let dir = root.appendingPathComponent("snapshots")
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first)
        var bytes = try Data(contentsOf: file)
        bytes[bytes.count / 2] ^= 1
        try bytes.write(to: file)
        XCTAssertNil(SnapshotCache.load(root: root.path, appDirectory: root))
        try bytes.prefix(18).write(to: file)
        XCTAssertNil(SnapshotCache.load(root: root.path, appDirectory: root))
    }

    /// Both spellings must find the same cached snapshot, or demo projects never start from the cache.
    func testPrivateAndStandardizedSpellingsShareAKey() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let resolved = folder.resolvingSymlinksInPath().path
        let withPrivate = resolved.hasPrefix("/private/") ? resolved : "/private" + resolved
        let standardized = URL(fileURLWithPath: withPrivate).standardizedFileURL.path
        XCTAssertEqual(SnapshotCache.key(withPrivate), SnapshotCache.key(standardized))
    }
}
