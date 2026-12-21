import AppKit
import WebKit
import SwiftUI
import FolmiCore
import XCTest
@testable import Folmi

/// Run with FOLMI_TEST_WORKERS=1 for comparable timings. No hardware-specific assertions here.
final class ArchitecturePerformanceTests: XCTestCase {
    @MainActor
    func testWorktreeReuse() async throws {
        let demo = try await DemoRepository.create()
        let parent = demo.root.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let git = GitRepository(url: demo.root, environment: demo.environment)
        let snapshot = try await git.load()
        let linked = parent.appendingPathComponent("parallel")
        let plan = try await git.planTask(base: "HEAD", branch: "test/parallel", directory: linked, copying: [],
                                          expectedFingerprint: snapshot.fingerprint)
        _ = try await git.createTask(plan)
        let path = UUID().uuidString + ".md"
        let code = String(repeating: "let value = 123 + 456 // shared\n", count: 1800)
        let passage = String(repeating: "## Notes\n\n*Important* \\(x\\) **change**\n\n", count: 240)
        var workspaces = [EditorWorkspace]()
        for (i, root) in [demo.root, linked].enumerated() {
            let workspace = EditorWorkspace(root: root)
            try Data((passage + "version \(i)").utf8).write(to: root.appendingPathComponent(path))
            try Data(code.utf8).write(to: root.appendingPathComponent("code.swift"))
            try workspace.open(path: "code.swift")
            try workspace.open(path: path)
            workspaces.append(workspace)
        }
        for round in 0..<6 {
            for (i, workspace) in workspaces.enumerated() {
                let markdown = try XCTUnwrap(workspace.selectedDocument).text
                let source = try XCTUnwrap(workspace.documents.first).text
                let start = ContinuousClock.now
                let entry = await ReaderRenderCache.render(path: path, text: markdown, priority: .userInitiated)
                let rendered = ContinuousClock.now - start
                let beginScan = ContinuousClock.now
                let result = await Task.detached { SyntaxTokenizer.document(source, language: .swift) }.value
                let scanned = ContinuousClock.now - beginScan
                if round > 0 { print("PROFILE worktree \(rendered) tokens \(scanned)") }
                XCTAssertTrue(entry.html.contains("version \(i)"))
                XCTAssertFalse(entry.html.contains("version \(1 - i)"))
                XCTAssertFalse(try XCTUnwrap(result).tokens.isEmpty)
            }
        }
        let decomposed = "e\u{301}\n- [ ] checkbox"
        _ = await ReaderRenderCache.render(path: path, text: decomposed, priority: .userInitiated)
        XCTAssertNil(ReaderRenderCache.find(path: path, text: "é\n- [ ] checkbox"))
        XCTAssertNil(ReaderRenderCache.find(path: "other/" + path, text: decomposed))
        XCTAssertEqual(SyntaxTokenizer.document(code, language: .python)?.tokens,
                       SyntaxTokenizer.tokenize(code, language: .python)?.tokens)
        XCTAssertEqual(SyntaxTokenizer.document("let name = true", language: .swift)?.tokens,
                       SyntaxTokenizer.tokenize("let name = true", language: .swift)?.tokens)
        workspaces[0].updateText(id: path, text: "local draft")
        XCTAssertTrue(workspaces[0].hasUnsavedChanges)
        XCTAssertFalse(workspaces[1].hasUnsavedChanges)
    }

    @MainActor
    func testBoundedBackgroundWork() async throws {
        let queue = BackgroundWork()
        var count = 0, peak = 0, results = [Int]()
        queue.noteInteraction()
        for i in 0..<30 {
            queue.schedule(BackgroundWork.Key.allCases[i % 3]) {
                count += 1
                peak = max(count, peak)
                try? await Task.sleep(for: .milliseconds(20))
                results.append(i)
                count -= 1
            }
        }
        XCTAssertTrue(results.isEmpty)
        for _ in 0..<100 where results.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(results.sorted(), [27, 28, 29])
        XCTAssertLessThanOrEqual(peak, 2)
        queue.schedule(.index, delay: .milliseconds(10)) { XCTFail("Cancelled job ran") }
        queue.cancelAll()
        try await Task.sleep(for: .milliseconds(50))
    }

    @MainActor
    func testReaderPrefetchBurst() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = FolmiModel(store: WorkspaceStore(url: root.appendingPathComponent("workspace.json")), autoRefresh: false)
        model.repositoryURL = root
        let path = UUID().uuidString + ".md"
        try Data("# newest".utf8).write(to: root.appendingPathComponent(path))
        var files = (0..<5000).map { FileChange(path: "dir/\($0).swift", indexCode: "?", worktreeCode: "?") }
        files.append(FileChange(path: path, indexCode: "?", worktreeCode: "?"))
        model.snapshot = RepositorySnapshot(root: root, branch: "work", head: nil, files: files,
                                            commits: [], branches: [], remotes: [], fingerprint: "latest")
        for run in 0..<6 {
            let start = ContinuousClock.now
            for _ in 0..<20 { model.scheduleReaderPrefetch() }
            if run > 0 { print("PROFILE prefetch20 \(ContinuousClock.now - start)") }
        }
        for _ in 0..<150 {
            if ReaderRenderCache.find(path: path, text: "# newest") != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(ReaderRenderCache.find(path: path, text: "# newest"))
    }

    @MainActor
    func testLongSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let text = String(repeating: "let message = \"中文 and English mixed in the same line\"\n", count: 12_000)
        try Data(text.utf8).write(to: root.appendingPathComponent("long.swift"))
        func editor(_ view: NSView) -> EditorTextView? {
            if let e = view as? EditorTextView { return e }
            return view.subviews.lazy.compactMap(editor).first
        }
        for run in 0..<6 {
            let workspace = EditorWorkspace(root: root)
            workspace.restoreSession(tabs: [EditorTabState(path: "long.swift", selectionLocation: 8, scrollOffset: 180)],
                                     selectedPath: "long.swift")
            let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
            let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let start = ContinuousClock.now
            let host = NSHostingView(rootView: FileEditorPane(workspace: workspace, onSave: {}))
            host.frame = frame
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            let view = try XCTUnwrap(editor(host))
            let scroll = try XCTUnwrap(view.enclosingScrollView)
            for _ in 0..<100 where scroll.contentView.bounds.minY < 175 { try await Task.sleep(for: .milliseconds(5)) }
            let opened = ContinuousClock.now - start
            XCTAssertEqual(view.selectedRange().location, 8)
            XCTAssertEqual(scroll.contentView.bounds.minY, 180, accuracy: 3)
            let input = ContinuousClock.now
            view.insertText("X", replacementRange: NSRange(location: 8, length: 0))
            host.layoutSubtreeIfNeeded()
            let typed = ContinuousClock.now - input
            let jump = ContinuousClock.now
            let end = NSRange(location: view.string.utf16.count - 6, length: 1)
            view.setSelectedRange(end)
            view.scrollRangeToVisible(end)
            host.layoutSubtreeIfNeeded()
            let jumped = ContinuousClock.now - jump
            XCTAssertGreaterThan(scroll.contentView.bounds.minY, 100_000)
            XCTAssertEqual(view.selectedRange(), end)
            if run > 0 { print("PROFILE source12k \(opened) input \(typed) jump \(jumped)") }
        }
    }

    @MainActor
    func testLongReaderPage() async throws {
        let page = ReaderWebViewPool.make()
        let web = page.webView
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = web
        window.orderFront(nil)
        defer { window.close() }
        for _ in 0..<200 where !page.loaded { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(page.loaded)
        let build = """
        window.benchHTML = Array.from({length: 300}, (_,i) =>
            '<p data-line="'+i+'">Section '+i+' <span class="math" data-tex="x^2+y^2=z^2"><code>x^2+y^2=z^2</code></span></p>' +
            '<pre class="code"><code>let item = '+i+'</code></pre>').join('');
        wb.render(benchHTML,null,true,'bench.md',1);0
        """
        _ = try await web.evaluateJavaScript(build)
        for _ in 0..<200 {
            if try await web.evaluateJavaScript("!!document.querySelector('.katex')") as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        for run in 2...6 {
            let script = """
            (()=>{const t=performance.now();wb.render(benchHTML,null,true,'bench.md',\(run));
            const height=document.body.offsetHeight;
            return [performance.now()-t,document.querySelectorAll('.math[data-done]').length,height]})()
            """
            let result = try await web.evaluateJavaScript(script) as? [NSNumber]
            let values = try XCTUnwrap(result)
            print("PROFILE reader300 \(values[0]) ms, math \(values[1])")
            XCTAssertGreaterThan(values[1].intValue, 0)
            XCTAssertLessThan(values[1].intValue, 100)
            XCTAssertGreaterThan(values[2].intValue, 600)
        }
        _ = try await web.evaluateJavaScript("wb.scrollToLine(299,false);0")
        var complete = false
        for _ in 0..<100 {
            complete = try await web.evaluateJavaScript("!!document.querySelector('[data-line=\"299\"] .katex')") as? Bool == true
            if complete { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(complete)
    }

    @MainActor
    func testRestoreManyTabs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tabs = (1...40).map { EditorTabState(path: "note-\($0).md", selectionLocation: 16, scrollOffset: 150) }
        let data = Data(String(repeating: "## Section\n\nReview this change.\n\n", count: 3000).utf8)
        for tab in tabs { try data.write(to: root.appendingPathComponent(tab.path)) }
        for run in 0..<6 {
            let workspace = EditorWorkspace(root: root)
            let start = ContinuousClock.now
            workspace.restoreSession(tabs: tabs, selectedPath: tabs.last?.path)
            let elapsed = ContinuousClock.now - start
            if run != 0 { print("PROFILE restore40 \(elapsed)") }
            XCTAssertEqual(workspace.selectedDocument?.text.utf8.count, data.count)
            XCTAssertEqual(workspace.sessionState(), tabs)
            workspace.selectedDocumentID = tabs[0].path
            XCTAssertEqual(workspace.selectedDocument?.text.utf8.count, data.count)
        }
    }
}
