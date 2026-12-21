import XCTest
import FolmiCore
@testable import Folmi

final class CommitCheckBoundaryTests: XCTestCase {
    @MainActor
    func testLateBlockingFinding() async throws {
        let demo = try await DemoRepository.create()
        defer { try? FileManager.default.removeItem(at: demo.root.deletingLastPathComponent()) }
        let text = String(repeating: "console.log(1)\n", count: 12) + "<<<<<<< HEAD\n"
        try text.write(to: demo.root.appendingPathComponent("x.js"), atomically: true, encoding: .utf8)
        _ = try await CommandRunner.git(["add", "x.js"], at: demo.root, environment: demo.environment)
        let repo = GitRepository(url: demo.root, environment: demo.environment)
        let state = try await repo.load()
        let check = try await FolmiModel.checkStaged(repo, root: demo.root, paths: ["x.js"], fingerprint: state.fingerprint)
        XCTAssertTrue(check.blocking)
        XCTAssertTrue(check.findings.contains { $0.kind == .conflict })
    }

    @MainActor
    func testTruncatedPatchCannotBeConfirmed() async throws {
        let demo = try await DemoRepository.create()
        defer { try? FileManager.default.removeItem(at: demo.root.deletingLastPathComponent()) }
        try String(repeating: "a", count: 2_010_000).write(to: demo.root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "late\n".write(to: demo.root.appendingPathComponent("z.txt"), atomically: true, encoding: .utf8)
        _ = try await CommandRunner.git(["add", "a.txt", "z.txt"], at: demo.root, environment: demo.environment)
        let repo = GitRepository(url: demo.root, environment: demo.environment)
        let state = try await repo.load()
        let model = FolmiModel(store: WorkspaceStore(url: demo.root.deletingLastPathComponent().appendingPathComponent("workspace.json")))
        model.repository = repo
        model.repositoryURL = demo.root
        model.snapshot = state
        model.commitCheck = try await FolmiModel.checkStaged(repo, root: demo.root, paths: ["a.txt", "z.txt"], fingerprint: state.fingerprint)
        XCTAssertEqual(model.commitCheck?.stagedHunksComplete, false)
        XCTAssertNil(model.unreviewedStaged["z.txt"])
        model.confirmCommitCheck()
        XCTAssertNil(model.commitCheckOverride)
        model.draftMessage = "不会提交"
        model.commit()
        XCTAssertTrue(model.errorMessage?.contains("检查未完成") == true)
        model.continueCommitCheck()
        for _ in 0..<500 where model.commitCheckWaiting { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(model.unreviewedStaged["z.txt"])
        model.confirmCommitCheck()
        XCTAssertNotNil(model.commitCheckOverride)
        _ = try await CommandRunner.git(["reset", "--", "z.txt"], at: demo.root, environment: demo.environment)
        do {
            _ = try await FolmiModel.checkStaged(repo, root: demo.root, paths: ["a.txt", "z.txt"], fingerprint: state.fingerprint, full: true)
            XCTFail("旧快照不能继续检查")
        } catch FolmiError.staleSnapshot {}
        model.snapshot = try await repo.load()
        XCTAssertNil(model.commitCheckOverride)
        XCTAssertNil(model.commitCheck)
    }
}
