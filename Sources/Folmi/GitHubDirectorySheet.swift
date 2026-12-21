import FolmiCore
import SwiftUI

struct GitHubDirectorySheet: View {
    let model: FolmiModel
    @Environment(\.dismiss) private var dismiss
    @State private var directory: GitHubDirectory?
    @State private var repos = [GitHubRepository]()
    @State private var projects = [String: [String]]()
    @State private var query = ""
    @State private var selected = Set<String>()
    @State private var loading = false
    @State private var issues = [String]()
    @State private var results = [GitHubReviewSummary]()
    @State private var active = ""
    @State private var reviewing = false
    @State private var job: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("GitHub").font(.headline)
                Picker("", selection: $reviewing) {
                    Text("个人与组织仓库").tag(false)
                    Text("评审与检查").tag(true)
                }.pickerStyle(.segmented).fixedSize()
                Spacer()
                if loading {
                    ProgressView().controlSize(.small)
                    Text(active).lineLimit(1)
                    Button("取消") { job?.cancel() }
                } else {
                    Button("刷新仓库") { load() }
                    Button("查询所选 \(selected.count) 个仓库的 PR") { reviews() }.disabled(selected.isEmpty)
                }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if !issues.isEmpty {
                ScrollView {
                    Text(issues.joined(separator: "\n")).foregroundStyle(.orange).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 65)
            }
            if reviewing {
                List(results) { item in review(item) }
                if results.isEmpty && !loading { Text("没有可显示的 PR。").foregroundStyle(.secondary) }
            } else {
                TextField("按组织、用户名或仓库名搜索", text: $query)
                List(repos.filter { query.isEmpty || $0.argument.localizedCaseInsensitiveContains(query) }, id: \.argument) { repo in
                    HStack {
                        Toggle(repo.owner + "/" + repo.name, isOn: Binding(get: { selected.contains(repo.argument) }, set: { on in
                            if on { selected.insert(repo.argument) } else { selected.remove(repo.argument) }
                        })).disabled(loading)
                        Spacer()
                        actions(repo)
                    }.padding(.vertical, 3)
                }
                Text("只查询你勾选的仓库。优先打开已登记的本地副本，克隆会新建同名目录。").font(.caption)
            }
        }.padding(18).frame(width: 800, height: 540)
        .onAppear { load() }
        .onDisappear { job?.cancel() }
    }

    @ViewBuilder private func actions(_ repo: GitHubRepository) -> some View {
        let matches = projects[repo.argument.lowercased()] ?? []
        if !matches.isEmpty {
            Menu("打开本地副本（\(matches.count)）") {
                ForEach(matches, id: \.self) { path in Button(path) { open(URL(fileURLWithPath: path)) } }
            }.fixedSize().disabled(model.busy || loading)
        }
        Button("打开已有目录…") { choose(repo, clone: false) }.disabled(model.busy || loading)
        Button("克隆到…") { choose(repo, clone: true) }.disabled(model.busy || loading)
    }

    private func review(_ item: GitHubReviewSummary) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Link(item.id + " " + item.pr.title, destination: item.pr.url).lineLimit(2)
                Spacer()
                actions(item.repository)
            }
            Text(item.pr.statusTitle + " · " + (item.pr.statusCheckRollup == nil ? "检查未知" : "\(item.pr.failedChecks.count) 项检查失败"))
            ForEach(Array(item.pr.failedChecks.enumerated()), id: \.offset) { _, check in
                if let url = check.url { Link(check.title, destination: url) } else { Text(check.title) }
            }
            if let problem = item.problem { Text("评论读取失败，" + problem).foregroundStyle(.orange) }
            else {
                DisclosureGroup("未解决的评审意见（\(item.comments.count)）") {
                    ForEach(item.comments) { comment in
                        Text("\(comment.location) · \(comment.author)\n\(comment.body)")
                            .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    }
                }
            }
        }.padding(.vertical, 5)
    }

    private func start(_ label: String, operation: @escaping @MainActor () async throws -> Void) {
        guard !loading else { return }
        loading = true; active = label
        job = Task {
            defer { loading = false; job = nil }
            do { try await operation() }
            catch { if !Task.isCancelled { issues.append(error.localizedDescription) } }
            if Task.isCancelled { issues.append("查询已取消，已读取的内容仍可查看。") }
        }
    }

    private func load() {
        start("正在读取仓库…") {
            issues = []; repos = []; projects = [:]; results = []; reviewing = false; selected = []
            guard let executable = await model.locateGitHubCLI() else { throw FolmiFailure(message: "请先安装 GitHub CLI 并登录。") }
            let client = GitHubDirectory(executable: executable, root: FileManager.default.temporaryDirectory)
            directory = client
            let fetched = try await client.repositories()
            let local = try await GitHubDirectory.copies(in: model.projects)
            repos = fetched; projects = local.paths
            if repos.isEmpty { issues.append("当前账号没有可访问的仓库。") }
            if !local.failures.isEmpty { issues.append("无法核对本地副本 " + local.failures.joined(separator: "、")) }
        }
    }

    private func reviews() {
        guard let directory else { return }
        start("正在读取 PR…") {
            reviewing = true; results = []; issues = []
            for repo in repos where selected.contains(repo.argument) {
                try Task.checkCancellation()
                active = repo.name
                let cli = GitHubCLI(repository: repo, executable: directory.executable, root: directory.root)
                do {
                    let rows = try await cli.reviewSummaries()
                    results += rows
                    if rows.isEmpty { issues.append(repo.argument + " 没有打开的 PR。") }
                } catch { if !Task.isCancelled { issues.append(repo.argument + " · " + error.localizedDescription) } }
            }
        }
    }

    private func choose(_ repo: GitHubRepository, clone: Bool) {
        guard let directory else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.prompt = clone ? "在这里新建 \(repo.name)" : "打开已有副本"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        start(clone ? "正在克隆…" : "正在核对远端…") {
            if clone {
                let target = try await directory.clone(repo, into: url)
                open(target)
            } else {
                let local = try await GitHubDirectory.copies(in: [.init(rootPath: url.path, name: repo.name)])
                guard local.paths[repo.argument.lowercased()] != nil else { throw FolmiFailure(message: "目录没有匹配的远端，请检查账号和仓库名。") }
                open(url)
            }
        }
    }

    private func open(_ url: URL) {
        guard !model.busy else { return }
        dismiss(); model.showOverview = false
        if let copy = model.projects.first(where: { RailEntry.canonical($0.rootPath) == RailEntry.canonical(url.path) }) {
            model.switchProject(copy.rootPath)
        } else { model.open(url) }
    }
}
