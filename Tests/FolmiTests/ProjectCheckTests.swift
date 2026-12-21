import XCTest
import FolmiCore
@testable import Folmi

final class ProjectCheckTests: XCTestCase {
    func testWorkingCopyDependencyMissingInIndexAndCancelledCommand() async throws {
        let demo = try await DemoRepository.create()
        defer { try? FileManager.default.removeItem(at: demo.root) }
        let repo = GitRepository(url: demo.root, environment: demo.environment)
        let file = demo.root.appendingPathComponent("only-in-workspace.txt")
        try "test".write(to: file, atomically: true, encoding: .utf8)
        let state = try await repo.load()
        let working = try await repo.verification(.working, expectedFingerprint: state.fingerprint)
        let staged = try await repo.verification(.staged, expectedFingerprint: state.fingerprint)
        let check = ProjectCheck(command: "cat only-in-workspace.txt")
        let good = try await repo.withVerificationDirectory(working) { root in
            await check.run(root: root, version: working.version, environment: demo.environment)
        }
        XCTAssertEqual(good.exit, 0)
        var tested = check
        tested.result = good
        XCTAssertFalse(tested.stale(working.version))
        XCTAssertTrue(tested.stale(staged.version))
        tested.command += " 2>&1"
        XCTAssertTrue(tested.stale(working.version))
        let (bad, directory) = try await repo.withVerificationDirectory(staged) { root in
            (await check.run(root: root, version: staged.version, environment: demo.environment), root)
        }
        XCTAssertTrue(bad.failed)
        XCTAssertTrue(bad.summary.contains("only-in-workspace.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let commit = try await repo.verification(.commit, reference: "HEAD", expectedFingerprint: state.fingerprint)
        let merge = try await repo.verification(.merge, reference: "HEAD", expectedFingerprint: state.fingerprint)
        for plan in [commit, merge] {
            let hasReadme = try await repo.withVerificationDirectory(plan) { root in
                FileManager.default.fileExists(atPath: root.appendingPathComponent("README.md").path)
            }
            XCTAssertTrue(hasReadme)
        }
        let job = Task {
            try await repo.withVerificationDirectory(staged) { root in
                (await ProjectCheck(command: "sleep 15").run(root: root, version: staged.version, environment: demo.environment), root)
            }
        }
        try await Task.sleep(for: .milliseconds(800))
        job.cancel()
        let (cancelled, temp) = try await job.value
        XCTAssertTrue(cancelled.cancelled)
        XCTAssertFalse(cancelled.failed)
        XCTAssertLessThan(cancelled.seconds, 10)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))
        let after = try await repo.load()
        XCTAssertEqual(after.fingerprint, state.fingerprint)
        XCTAssertEqual(after.branch, state.branch)
        try "changed".write(to: file, atomically: true, encoding: .utf8)
        do { _ = try await repo.withVerificationDirectory(working) { _ in XCTFail() }; XCTFail() } catch {}
    }
}
