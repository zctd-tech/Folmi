import XCTest
import SwiftUI
import FolmiCore
@testable import Folmi

@MainActor
final class ProjectImportTests: XCTestCase {
    func testRailKeepsScrollAcrossSelectionAndStatusUpdates() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = FolmiModel(store: WorkspaceStore(url: folder.appendingPathComponent("workspace.json")))
        model.projects = (0..<60).map { ProjectPreferences(rootPath: folder.appendingPathComponent("p\($0)").path, name: "项目 \($0)") }
        let rows = model.projects.map { ProjectBoard.Row(path: $0.id, name: $0.name, branch: "main") }
        model.board.setRowsForTesting(rows)
        let host = NSHostingView(rootView: ProjectRail(model: model, expanded: .constant(true)).frame(width: 240, height: 650))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 650), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        func scrollView(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > 1000 { return scroll }
            return view.subviews.lazy.compactMap(scrollView).first
        }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        let scroll = try XCTUnwrap(scrollView(host))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 1250))
        scroll.reflectScrolledClipView(scroll.contentView)
        for index in 21...26 {
            model.repositoryURL = URL(fileURLWithPath: rows[index].path)
            var next = rows
            next[index].changes = 1
            model.board.setRowsForTesting(next)
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertGreaterThan(scroll.contentView.bounds.minY, 800)
        }
    }

    func testScanAndRestore() async throws {
        let demo = try await DemoRepository.create()
        let parent = demo.root.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = parent.appendingPathComponent("batch")
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let tree = folder.appendingPathComponent("linked")
        _ = try await CommandRunner.git(["worktree", "add", "--detach", tree.path, "HEAD"], at: demo.root, environment: demo.environment)
        for name in ["node_modules/skip", "build/tmp", "broken"] {
            try fm.createDirectory(at: folder.appendingPathComponent(name + "/.git"), withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(at: folder.appendingPathComponent("loop"), withDestinationURL: folder)
        for i in 0..<60 {
            _ = try await CommandRunner.git(["init", "-q", "project-\(i)"], at: folder, environment: demo.environment)
        }
        let first = folder.appendingPathComponent("project-0")
        for name in ["one", "two"] {
            _ = try await CommandRunner.git(["remote", "add", name, "git@example.org:\(name)/repo.git"], at: first, environment: demo.environment)
        }
        let request = ProjectImport(roots: [folder, first], recursive: true)
        let cancelled = Task { try await request.scan(existing: []) }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("扫描应取消") } catch is CancellationError {}
        let items = try await request.scan(existing: [tree.path])
        XCTAssertEqual(items.count, 62)
        XCTAssertEqual(items.filter(\.available).count, 60)
        XCTAssertEqual(items.first(where: \.existing)?.main.map(RailEntry.canonical), RailEntry.canonical(demo.root.path))
        XCTAssertEqual(items.filter { $0.failure != nil }.count, 1)
        let project = try XCTUnwrap(items.first { $0.url.lastPathComponent == "project-0" })
        XCTAssertEqual(project.organizations, ["one", "two"])
        let store = WorkspaceStore(url: parent.appendingPathComponent("workspace.json"))
        let model = FolmiModel(store: store)
        model.importProjects([project], groups: [project.id: "one"])
        XCTAssertEqual(model.projects.count, 1)
        model.importProjects(items, groups: [:])
        XCTAssertEqual(model.projects.count, 60)
        XCTAssertTrue(model.moveProject(project.id, to: model.projects[1].id))
        model.updateProject(project.id) { $0.pinned = true; $0.projectGroup = "one" }
        model.rail = ProjectRailSettings(width: 300, expanded: true, folded: ["one"])
        try model.savePreferencesNow()
        let restored = try store.load()
        XCTAssertEqual(restored.projects[1].id, project.id)
        XCTAssertTrue(restored.projects[1].pinned)
        XCTAssertEqual(restored.projects[1].projectGroup, "one")
        XCTAssertEqual(restored.rail, model.rail)
        let row = ProjectBoard.Row(path: project.id, name: "project-0", branch: "feature", organizations: ["two"], changes: 1, conflicts: 1, ahead: 2, behind: 0)
        for query in ["two", "feat", "project-0", "batch/"] {
            let sections = RailSection.sections(projects: restored.projects, rows: [project.id: row], parents: [:], query: query, filter: .conflict)
            XCTAssertEqual(sections.first?.name, "置顶")
            XCTAssertEqual(sections.first?.items.count, 1)
        }
        XCTAssertTrue(RailFilter.push.matches(row))
        XCTAssertFalse(RailFilter.unknown.matches(row))
        XCTAssertTrue(RailFilter.unknown.matches(nil))
    }
}
