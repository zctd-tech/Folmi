import FolmiCore
import SwiftUI

struct ProjectImport: Identifiable, Sendable {
    let id = UUID()
    let roots: [URL]
    let recursive: Bool
    struct Candidate: Identifiable, Sendable {
        let url: URL
        var existing = false
        var failure: String?
        var main: String?
        var organizations: [String] = []
        var id: String { url.path }
        var available: Bool { !existing && failure == nil }
        var status: String {
            if let failure { return "读取失败 · " + failure }
            return (existing ? "已添加" : "可导入") + (main.map { " · 工作树 → " + $0 } ?? "")
        }
    }

    private static let skipped: Set<String> = [
        ".git", "node_modules", ".build", "build", "vendor", "dist", "__pycache__", ".venv", "venv",
        ".next", ".nuxt", ".cache", "coverage", ".gradle", "deriveddata", "pods", "carthage", "target"
    ]

    func scan(existing: [String]) async throws -> [Candidate] {
        let known = Set(existing.map(RailEntry.canonical))
        var visited = Set<String>(), result: [Candidate] = []
        var pending = roots.map { ($0.standardizedFileURL, true) }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        while let (url, explicit) = pending.popLast() {
            try Task.checkCancellation()
            do {
                let values = try url.resourceValues(forKeys: keys)
                guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
                let root = url.resolvingSymlinksInPath()
                guard visited.insert(root.path).inserted else { continue }
                let marker = root.appendingPathComponent(".git")
                if FileManager.default.fileExists(atPath: marker.path) {
                    let top = try await CommandRunner.git(["rev-parse", "--show-toplevel"], at: root)
                    guard RailEntry.canonical(String(top.dropLast())) == root.path else { throw FolmiError.staleSnapshot }
                    let config = try? await CommandRunner.git(["config", "--local", "--no-includes", "--get-regexp", #"^remote\..*\.url$"#], at: root)
                    let orgs = (config ?? "").split(separator: "\n").compactMap { line -> String? in
                        guard let space = line.firstIndex(of: " ") else { return nil }
                        return GitHubRepository(remote: String(line[line.index(after: space)...]))?.owner
                    }
                    result.append(Candidate(url: root, existing: known.contains(root.path), main: WorktreeInfo.mainRoot(of: root.path),
                                            organizations: Set(orgs).sorted()))
                } else if !recursive {
                    result.append(Candidate(url: root, failure: "没有找到 Git 仓库"))
                }
                if recursive {
                    let children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))
                    for child in children where !Self.skipped.contains(child.lastPathComponent.lowercased()) {
                        if child.hasDirectoryPath { pending.append((child, false)) }
                    }
                }
            } catch {
                if explicit || !result.contains(where: { $0.id == url.path }) {
                    result.append(Candidate(url: url, failure: "请检查目录权限和 Git 配置"))
                }
            }
        }
        try Task.checkCancellation()
        var seen = Set<String>()
        return result.filter { seen.insert($0.id).inserted }.sorted { $0.id < $1.id }
    }
}

extension FolmiModel {
    func chooseScanDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "扫描子目录"
        if panel.runModal() == .OK { previewImport(panel.urls, recursive: true) }
    }

    @discardableResult
    func previewImport(_ urls: [URL], recursive: Bool = false) -> Bool {
        guard !busy, !gitStartupState.blocksGit, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
        projectImport = ProjectImport(roots: urls, recursive: recursive)
        return true
    }

    func importProjects(_ candidates: [ProjectImport.Candidate], groups: [String: String]) {
        var known = Set(projects.map { RailEntry.canonical($0.rootPath) })
        var additions: [ProjectPreferences] = []
        for item in candidates where item.available && known.insert(RailEntry.canonical(item.id)).inserted {
            guard FileManager.default.fileExists(atPath: item.url.appendingPathComponent(".git").path) else { continue }
            var project = ProjectPreferences(rootPath: item.id, name: item.url.lastPathComponent)
            project.projectGroup = groups[item.id] ?? ""
            project.organizations = item.organizations
            additions.append(project)
        }
        projects.append(contentsOf: additions)
        scheduleSave()
    }
}

struct ImportProjectsSheet: View {
    let model: FolmiModel
    let request: ProjectImport
    @Environment(\.dismiss) private var dismiss
    @State private var items: [ProjectImport.Candidate] = []
    @State private var selected = Set<String>()
    @State private var grouping = "不分组"
    @State private var choices: [String: String] = [:]
    @State private var scanning = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("批量导入项目").font(.headline)
                Spacer()
                Picker("分组", selection: $grouping) {
                    ForEach(["不分组", "按上级目录", "按远端组织"], id: \.self) { Text($0) }
                }.fixedSize()
            }
            if scanning { ProgressView("正在查找仓库…").frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if items.isEmpty { ContentUnavailableView("没有找到仓库", systemImage: "folder") }
            else {
                List(items) { item in
                    HStack {
                        Toggle(isOn: Binding(get: { selected.contains(item.id) }, set: { on in
                            if on { selected.insert(item.id) } else { selected.remove(item.id) }
                        })) {
                            VStack(alignment: .leading) {
                                Text(item.id).lineLimit(1).truncationMode(.middle).help(item.id)
                                Text(item.status).font(.caption).foregroundStyle(.secondary)
                            }
                        }.disabled(!item.available)
                        Spacer()
                        if grouping == "按远端组织", item.organizations.count > 1 {
                            Picker("组织", selection: Binding(get: { choices[item.id] ?? "" }, set: { choices[item.id] = $0 })) {
                                Text("请选择组织").tag("")
                                ForEach(item.organizations, id: \.self) { Text($0) }
                            }.labelsHidden().frame(width: 140).disabled(!selected.contains(item.id))
                        } else { Text(group(item)).foregroundStyle(.secondary) }
                    }
                }
            }
            HStack {
                Button(selected.isEmpty ? "全选" : "清空选择") {
                    selected = selected.isEmpty ? Set(items.filter(\.available).map(\.id)) : []
                }
                Text("只登记勾选的目录，不修改仓库。").foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("导入 \(selected.count) 个项目") {
                    let picked = items.filter { selected.contains($0.id) }
                    model.importProjects(picked, groups: Dictionary(uniqueKeysWithValues: picked.map { ($0.id, group($0)) }))
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(selected.isEmpty || items.contains {
                    selected.contains($0.id) && grouping == "按远端组织" && $0.organizations.count > 1 && group($0).isEmpty
                })
            }
        }.padding(20).frame(width: 680, height: 460)
        .task {
            guard let scanned = try? await request.scan(existing: model.projects.map(\.rootPath)), !Task.isCancelled else { return }
            items = scanned
            selected = Set(scanned.filter(\.available).map(\.id))
            scanning = false
        }
    }

    private func group(_ item: ProjectImport.Candidate) -> String {
        switch grouping {
        case "按上级目录": return item.url.deletingLastPathComponent().lastPathComponent
        case "按远端组织": return item.organizations.count == 1 ? item.organizations[0] : choices[item.id] ?? ""
        default: return ""
        }
    }
}
