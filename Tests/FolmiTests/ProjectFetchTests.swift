import XCTest
import FolmiCore
@testable import Folmi

@MainActor
final class ProjectFetchTests: XCTestCase {
    func testAuthorAndSeparatePushAddress() async throws {
        let demo = try await DemoRepository.create()
        defer { try? FileManager.default.removeItem(at: demo.root.deletingLastPathComponent()) }
        var env = demo.environment
        env["GIT_AUTHOR_NAME"] = "Other"
        let author = await IdentityPreview.author(root: demo.root, environment: env, amend: false)
        XCTAssertEqual(author.0, "Other <demo@example.invalid>")
        XCTAssertTrue(author.1.contains("GIT_AUTHOR_NAME"))
        let amend = await IdentityPreview.author(root: demo.root, environment: env, amend: true)
        XCTAssertEqual(amend.0, "Demo User <demo@example.invalid>")
        let model = FolmiModel(store: WorkspaceStore(url: demo.root.deletingLastPathComponent().appendingPathComponent("workspace.json")))
        model.commandEnvironment = env
        _ = try await CommandRunner.git(["remote", "set-url", "--push", "demo", "git@work:team/project.git"], at: demo.root, environment: env)
        let push = try await model.resolveEndpoint(root: demo.root, remote: "demo")
        XCTAssertEqual(push, "git@work:team/project.git")
        XCTAssertEqual(IdentityPreview.redacted("https://secret@host/team/project.git?token=test"), "https://host/team/project.git")
    }

    func testSharedFetchAndIndependentFailure() async throws {
        let demo = try await DemoRepository.create(remoteUpdates: true)
        let parent = demo.root.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let tree = parent.appendingPathComponent("tree")
        _ = try await CommandRunner.git(["worktree", "add", "-b", "other", tree.path, "HEAD"], at: demo.root, environment: demo.environment)
        let model = FolmiModel(store: WorkspaceStore(url: parent.appendingPathComponent("workspace.json")))
        let failed = parent.appendingPathComponent("missing")
        model.projects = [demo.root, tree, failed].map {
            ProjectPreferences(rootPath: $0.path, name: $0.lastPathComponent, isDemo: true, environment: demo.environment)
        }
        let old = Date(timeIntervalSince1970: 100)
        model.projects[2].lastFetchSuccess = old
        model.startBatchFetch(model.projects)
        await model.batchFetchTask?.value
        XCTAssertEqual(model.batchFetchResults.count, 2)
        XCTAssertEqual(model.batchFetchResults[FolmiModel.fetchKey(demo.root).path], "已取回")
        XCTAssertEqual(model.batchFetchResults[FolmiModel.fetchKey(failed).path], "取回失败")
        XCTAssertEqual(model.projects[2].lastFetchSuccess, old)
        XCTAssertNotNil(model.projects[0].lastFetchSuccess)
        XCTAssertEqual(model.projects[0].lastFetchSuccess, model.projects[1].lastFetchSuccess)
        for _ in 0..<500 where model.board.refreshing { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.board.rows.first { $0.name == "repository" }?.behind, 1)
        XCTAssertNil(model.board.rows.first { $0.name == "tree" }?.behind)
        model.startBatchFetch(model.projects)
        model.batchFetchTask?.cancel()
        await model.batchFetchTask?.value
        XCTAssertTrue(model.batchFetchResults.values.allSatisfy { $0 == "已取消" })
        for _ in 0..<500 where model.board.refreshing { try await Task.sleep(for: .milliseconds(20)) }
    }
}
