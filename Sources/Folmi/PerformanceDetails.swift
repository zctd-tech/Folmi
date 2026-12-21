import AppKit
import FolmiCore
import Foundation

// Only the separate --perf-details process forces layout. Keep the historical budget workload intact.
extension PerfLog {
    static func measureDisplay(_ name: String, since start: ContinuousClock.Instant) {
        guard let window = NSApp.windows.first(where: { $0.canBecomeMain && $0.isVisible }),
              let content = window.contentView else { note("error", "Missing window: \(name)"); return }
        let layout = ContinuousClock.now
        content.layoutSubtreeIfNeeded()
        interval("detail.layout", since: layout, detail: name)
        let display = ContinuousClock.now
        content.displayIfNeeded()
        interval("detail.display", since: display, detail: name)
        interval("detail.toDisplay", since: start, detail: name)
    }

    private static var pendingSidebar: Int?
    static func sawSidebarRow() {
        guard let trace = uiTrace(for: "detail.sidebar"), pendingSidebar != trace.id else { return }
        pendingSidebar = trace.id
        uiPhase(trace, "firstRow", since: trace.start)
        afterFrame {
            guard uiTrace(for: trace.name)?.id == trace.id else { return }
            measureDisplay(trace.name, since: trace.start)
            didPaint(trace)
        }
    }

    private static var requestedPath: String?
    private static var sourceKey: String?
    static func beginDetailDiff(_ file: FileChange, metric: String) {
        requestedPath = file.path
        sourceKey = nil
        resetBodies()
        beginUI(metric)
    }

    static func markdownTrace(for path: String) -> UITrace? {
        guard path == requestedPath else { return nil }
        return uiTrace(for: "detail.markdownFirst", "detail.markdownNext")
    }

    static func detailDiffPublished(_ diff: FileDiff) {
        guard requestedPath == diff.file.path,
              let trace = uiTrace(for: "detail.sourceFirst", "detail.sourceNext", "detail.markdownFirst", "detail.markdownNext") else { return }
        uiPhase(trace, "data", since: trace.start)
        sourceKey = diff.fingerprint + "\0"
    }

    static func didDrawSource(_ key: String) {
        guard let sourceKey, key.hasPrefix(sourceKey),
              let trace = uiTrace(for: "detail.sourceFirst", "detail.sourceNext") else { return }
        didPaint(trace)
    }
}

extension FolmiModel {
    func runDetailPerf() async {
        defer { PerfLog.cancelUI() }
        guard let root = repositoryURL, let huge = projects.first(where: { $0.name == "perf-huge" }),
              let large = projects.first(where: { $0.name == "perf-large" }),
              await waitForPerf("detail fixture", until: { !busy && filesInArea.filter { $0.path.hasSuffix(".swift") }.count >= 3 })
        else { PerfLog.note("error", "Missing detail fixtures"); return }
        let markdown = filesInArea.filter { EditorWorkspace.isMarkdownPath($0.path) }
        let sources = filesInArea.filter { $0.path.hasSuffix(".swift") }
        guard markdown.count >= 3, let last = markdown.last else { PerfLog.note("error", "Need three Markdown diffs"); return }
        editPath(last.path)
        editorWorkspace?.markdownReading = true
        showSideTab(.files)
        await waitForPerfFrame()
        try? await Task.sleep(for: .milliseconds(600))
        PerfLog.resetBodies()
        PerfLog.beginUI("detail.sidebar")
        showSideTab(.changes)
        guard await waitForPerf("sidebar rows", until: { !PerfLog.uiSamplePending }) else { return }
        await waitForPerfFrame()
        for (kind, files) in [("markdown", markdown), ("source", sources)] {
            for (i, file) in files.prefix(3).enumerated() {
                let metric = "detail." + kind + (i == 0 ? "First" : "Next")
                PerfLog.beginDetailDiff(file, metric: metric)
                selectFiles([file.id])
                guard await waitForPerf(metric, until: { !PerfLog.uiSamplePending }) else { return }
                await waitForPerfFrame()
            }
        }

        for project in [large, huge] {
            for pass in 0..<3 {
                let metric = project.name == "perf-huge" ? "switch.hugeProject" : "switch.largeProject"
                PerfLog.beginLargeProjectSwitch(root: URL(fileURLWithPath: project.rootPath), metric: metric)
                switchProject(project.rootPath)
                guard await waitForPerfProject(project.rootPath, measured: true) else { return }
                if pass == 2 && project.rootPath == huge.rootPath { break }
                switchProject(root.path)
                guard await waitForPerfProject(root.path) else { return }
                await waitForPerfFrame()
            }
        }
        await measureHugeRefresh()
    }

    private func measureHugeRefresh() async {
        let path = "folder-00/child-00/file-000.txt"
        func revision() -> String? { snapshot?.files.first(where: { $0.path == path })?.revision }
        guard let root = repositoryURL, root.lastPathComponent == "huge-repository",
              root.deletingLastPathComponent().lastPathComponent.hasPrefix("folmi-perf."),
              snapshot?.files.count == 20_000, await waitForPerf("live revisions", until: { revision() != nil })
        else { PerfLog.note("error", "Expected isolated 20000-file fixture"); return }
        let url = root.appendingPathComponent(path)
        for _ in 0..<3 {
            guard let before = revision() else { PerfLog.note("error", "Missing file revision"); return }
            PerfLog.beginUI("detail.hugeRefresh", trackStall: true)
            PerfLog.expectUIRefresh(path: path, revision: before)
            do {
                // No explicit refresh. Include the normal filesystem watcher and its debounce.
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data("refresh\n".utf8))
            } catch { PerfLog.note("error", "Huge refresh: \(error)"); return }
            guard await waitForPerf("detail.hugeRefresh", until: { !PerfLog.uiSamplePending }) else { return }
        }
    }
}
