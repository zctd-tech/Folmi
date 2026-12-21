import SwiftUI
import XCTest
@testable import Folmi
import FolmiCore

@MainActor
final class StartupEnvironmentTests: XCTestCase {
    private func withModel(checkEnvironmentOnStartup: Bool = false, _ action: (FolmiModel) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("folmi-startup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let model = FolmiModel(store: store, checkEnvironmentOnStartup: checkEnvironmentOnStartup)
        try await action(model)
    }

    func testAppModelBlocksRepositoryActionsBeforeTheFirstProbe() async throws {
        try await withModel(checkEnvironmentOnStartup: true) { model in
            XCTAssertEqual(model.gitStartupState, .checking)
            model.open(URL(fileURLWithPath: "/missing-folmi-before-probe"))
            model.loadDemo()
            XCTAssertNil(model.errorMessage)
            XCTAssertNil(model.repositoryURL)
            XCTAssertFalse(model.busy)
            XCTAssertTrue(model.projects.isEmpty)
        }
    }

    func testEarlyWebKitWarmupNeedsARestoredMarkdownReader() async throws {
        try await withModel { model in
            var project = ProjectPreferences(rootPath: "/example", name: "example")
            project.lastContent = FolmiContent.editor.rawValue
            project.selectedEditorPath = "docs/start.md"
            model.preferences.projects = [project]
            model.preferences.markdownReading = true
            XCTAssertFalse(model.startsInReader)
            model.preferences.selectedProjectPath = project.rootPath
            XCTAssertTrue(model.startsInReader)
            model.preferences.markdownReading = false
            XCTAssertFalse(model.startsInReader)
            model.preferences.markdownReading = true
            model.preferences.projects[0].lastContent = FolmiContent.diff.rawValue
            XCTAssertFalse(model.startsInReader)
            model.preferences.projects[0].lastContent = FolmiContent.editor.rawValue
            model.preferences.projects[0].selectedEditorPath = "foo.swift"
            XCTAssertFalse(model.startsInReader)
        }
    }

    func testEarlyProbeIsUsedOnceAndCanBeRetriedOnFailure() async throws {
        try await withModel(checkEnvironmentOnStartup: true) { model in
            XCTAssertNotNil(model.initialLoadingMessage)
            let early = Task<GitEnvironment, Never> { .unavailable(details: "unavailable") }
            await model.checkGitEnvironment(launchProbe: early) { XCTFail("ran a second probe"); return .ready(version: "duplicate") }
            XCTAssertNil(model.initialLoadingMessage)
            XCTAssertTrue(model.gitStartupState.blocksGit)
            XCTAssertFalse(model.startupResumed)
            await model.checkGitEnvironment { .ready(version: "git version test") }
            XCTAssertTrue(model.startupResumed)
            XCTAssertFalse(model.gitStartupState.blocksGit)
        }
    }

    func testLiveStatusReplacesOldLargeIndexAfterAnExternalEdit() async throws {
        let demo = try await DemoRepository.create()
        defer { try? FileManager.default.removeItem(at: demo.root.deletingLastPathComponent()) }
        let repository = GitRepository(url: demo.root, environment: demo.environment)
        let original = try await repository.load()
        let files = (0...SnapshotCache.fullLimit).map { FileChange(path: "old/\($0)", indexCode: "?", worktreeCode: "?") }
        let previous = RepositorySnapshot(root: original.root, branch: original.branch, head: original.head,
                                          files: files, commits: [], branches: [], remotes: [], fingerprint: "old")
        try await withModel { model in
            let dir = model.store.url.deletingLastPathComponent()
            SnapshotCache.scheduleSave(previous, appDirectory: dir)
            SnapshotCache.finishWrites()
            XCTAssertEqual(SnapshotCache.load(root: original.root.path, appDirectory: dir)?.files.count, files.count)
            try Data("fresh".utf8).write(to: original.root.appendingPathComponent("added.txt"))
            model.open(original.root, environment: demo.environment, demo: true)
            for _ in 0..<200 where model.busy || model.snapshot?.fingerprint == "old" {
                try await Task.sleep(for: .milliseconds(30))
            }
            XCTAssertTrue(model.snapshot?.files.contains { $0.path == "added.txt" && $0.revision != nil } == true)
            XCTAssertFalse(model.snapshot?.files.contains { $0.path.hasPrefix("old/") } == true)
        }
    }

    func testRestoredPatchFollowsSavedSelectionAndInvalidatesOnDiskChange() async throws {
        let demo = try await DemoRepository.create()
        defer { try? FileManager.default.removeItem(at: demo.root) }
        let root = try await GitRepository(url: demo.root, environment: demo.environment).load().root
        let file = root.appendingPathComponent("README.md")
        try "first\n".write(to: file, atomically: true, encoding: .utf8)
        try await withModel { model in
            var project = ProjectPreferences(rootPath: root.path, name: "恢复", isDemo: true, environment: demo.environment)
            project.selectedChangePath = file.lastPathComponent
            model.preferences.projects = [project]
            model.projects = [project]
            model.preferences.selectedProjectPath = root.path
            await model.checkGitEnvironment { .ready(version: "test") }
            for _ in 0..<200 where model.busy { try await Task.sleep(for: .milliseconds(50)) }
            let patch = try XCTUnwrap(model.fileDiff)
            XCTAssertEqual(patch.file.path, file.lastPathComponent)
            XCTAssertEqual(patch.snapshotFingerprint, model.snapshot?.fingerprint)
            XCTAssertTrue(patch.rawPatch.contains("+first"))
            try "different text\n".write(to: file, atomically: true, encoding: .utf8)
            try await model.reload()
            XCTAssertTrue(model.fileDiff?.rawPatch.contains("+different text") == true)
            XCTAssertNotEqual(model.fileDiff?.snapshotFingerprint, patch.snapshotFingerprint)
        }
    }

    func testMissingToolsPreventOpeningAndCreatingRepositoriesAndRetryRecovers() async throws {
        try await withModel { model in
            await model.checkGitEnvironment { .needsCommandLineTools(details: "not installed") }
            XCTAssertTrue(model.gitStartupState.blocksGit)
            XCTAssertFalse(model.startupResumed)
            model.open(URL(fileURLWithPath: "/path/that/must/not/be/read"))
            model.loadDemo()
            XCTAssertNil(model.errorMessage)
            XCTAssertNil(model.repositoryURL)
            XCTAssertTrue(model.projects.isEmpty)
            XCTAssertFalse(model.busy)
            await model.checkGitEnvironment { .ready(version: "git version test") }
            XCTAssertFalse(model.gitStartupState.blocksGit)
            XCTAssertTrue(model.startupResumed)
            XCTAssertEqual(model.gitStartupState, .checked(.ready(version: "git version test")))
        }
    }

    func testBrokenGitIsNotTreatedAsACompletedStartup() async throws {
        try await withModel { model in
            await model.checkGitEnvironment { .unavailable(details: "Xcode license required") }
            XCTAssertTrue(model.gitStartupState.blocksGit)
            XCTAssertFalse(model.startupResumed)
            XCTAssertEqual(model.gitStartupState, .checked(.unavailable(details: "Xcode license required")))
        }
    }

    func testSavedProjectRestoresOnlyAfterToolsBecomeAvailable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("folmi-startup-restore-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = root.appendingPathComponent("moved-project").path
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(WorkspacePreferences(projects: [.init(rootPath: missing, name: "保留项目")], selectedProjectPath: missing))
        let model = FolmiModel(store: store)
        await model.checkGitEnvironment { .needsCommandLineTools(details: "not installed") }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try store.load().selectedProjectPath, missing)
        await model.checkGitEnvironment { .ready(version: "git version test") }
        XCTAssertEqual(model.missingProjectPath, missing, "the saved project is retried only after Git is usable")
        XCTAssertEqual(model.projects.first?.name, "保留项目")
        model.errorMessage = nil
        model.missingProjectPath = nil
        await model.checkGitEnvironment { .ready(version: "git version test") }
        XCTAssertNil(model.errorMessage, "a subsequent check must not reopen the startup project")
    }

    func testColdStartLinkIsQueuedUntilTheGitCheckCompletes() async throws {
        try await withModel { model in
            model.gitStartupState = .checking
            let link = try XCTUnwrap(URL(string: "folmi://open?repo=/missing-folmi-startup-repository&path=README.md&line=1"))
            model.handleFolmiLink(link)
            XCTAssertEqual(model.pendingFolmiLink, link)
            XCTAssertNil(model.errorMessage)
            await model.checkGitEnvironment { .ready(version: "git version test") }
            XCTAssertNil(model.pendingFolmiLink)
            XCTAssertTrue(model.errorMessage?.contains("missing-folmi-startup-repository") == true)
        }
    }

    func testLinkQueuedDuringLaterRecheckIsStillDispatched() async throws {
        try await withModel { model in
            await model.checkGitEnvironment { .ready(version: "git version test") }
            XCTAssertTrue(model.startupResumed)
            model.gitStartupState = .checking
            let link = try XCTUnwrap(URL(string: "folmi://open?repo=/missing-folmi-later-repository"))
            model.handleFolmiLink(link)
            XCTAssertEqual(model.pendingFolmiLink, link)
            await model.checkGitEnvironment { .ready(version: "git version test") }
            XCTAssertNil(model.pendingFolmiLink)
            XCTAssertTrue(model.errorMessage?.contains("missing-folmi-later-repository") == true)
        }
    }

    func testTerminalLinkWaitsForOpenAndRevealsAChangedFileAtTheRequestedPosition() async throws {
        let demo = try await DemoRepository.create()
        defer { try? FileManager.default.removeItem(at: demo.root) }
        try await withModel { model in
            let path = "cli-example.swift"
            let source = "first\nsecond\nthird\n"
            try source.write(to: demo.root.appendingPathComponent(path), atomically: true, encoding: .utf8)
            let link = try TerminalCommand.link(for: path + ":2:3", from: demo.root)
            model.open(demo.root, environment: demo.environment, demo: true)
            XCTAssertTrue(model.busy)
            model.handleFolmiLink(link)
            for _ in 0..<100 where model.editorWorkspace?.selectedDocument?.path != path {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertEqual(model.content, .editor)
            XCTAssertEqual(model.editorWorkspace?.selectedDocument?.path, path)
            XCTAssertEqual(model.editorWorkspace?.tabStates[path]?.selectionLocation, 8)
            XCTAssertEqual(model.projects.count, 1)
        }
    }

    func testTerminalCommandInstallationIsIdempotentAndDoesNotOverwrite() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let command = root.appendingPathComponent("Bundled Command")
        try "command".write(to: command, atomically: true, encoding: .utf8)
        let destination = root.appendingPathComponent("bin/folmi")

        try BundledTerminalCommand.installLink(to: command, at: destination)
        try BundledTerminalCommand.installLink(to: command, at: destination)
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: destination.path), command.path)
        try files.removeItem(at: destination)
        try "existing".write(to: destination, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try BundledTerminalCommand.installLink(to: command, at: destination))
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "existing")
    }

    func testStartupScreensRenderForMissingToolsAndBrokenGit() async throws {
        try await withModel { model in
            let states: [(String, GitStartupState)] = [
                ("missing-tools", .checked(.needsCommandLineTools(details: "xcode-select: unable to get active developer directory"))),
                ("broken-git", .checked(.unavailable(details: "You have not agreed to the Xcode license agreements"))),
                ("checking", .checking)
            ]
            for (name, state) in states {
                model.gitStartupState = state
                let renderer = ImageRenderer(content: StartupEnvironmentView(model: model)
                    .frame(width: 1000, height: 650).environment(\.folmiTheme, model.theme).preferredColorScheme(.dark))
                renderer.scale = 1
                let image = try XCTUnwrap(renderer.nsImage)
                XCTAssertEqual(image.size, NSSize(width: 1000, height: 650))
                if name == "checking" {
                    // Only a title and a spinner: they sit in the middle, not at the left of the results column.
                    let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
                    let background = bitmap.colorAt(x: 2, y: 2)
                    let inked = (0..<bitmap.pixelsWide).filter { x in
                        stride(from: 0, to: bitmap.pixelsHigh, by: 2).contains { bitmap.colorAt(x: x, y: $0) != background }
                    }
                    let middle = (Double(try XCTUnwrap(inked.first)) + Double(try XCTUnwrap(inked.last))) / 2
                    XCTAssertEqual(middle, 500, accuracy: 12)
                }
                if let directory = ProcessInfo.processInfo.environment["FOLMI_QA_OUTPUT"] {
                    let url = URL(fileURLWithPath: directory)
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url.appendingPathComponent("startup-\(name).png"))
                }
            }
        }
    }
}
