import SwiftUI
import FolmiCore

struct DevelopmentTask: Codable, Equatable {
    let name: String
    let branch: String
    let base: String
    let started: Date
    var allowed: [String]
    var initial: [String: String]
}

enum TaskTarget: String, CaseIterable {
    case terminal = "终端", codex = "Codex", claude = "Claude Code"
}

extension FolmiModel {
    var taskSessionBlocker: String? {
        if agentSessions.contains(where: \.isBusy) { return "请先结束正在运行的 AI 会话。" }
        if !agentDraft.isEmpty || !agentContext.isEmpty { return "请先处理 AI 草稿和已选上下文，避免带入新任务。" }
        return nil
    }

    func startDevelopmentTask(_ plan: TaskCheckout, name: String, allowed: [String], target: TaskTarget) {
        guard let repository, !busy, taskSessionBlocker == nil, let branch = plan.info.branch, let head = plan.info.head else { return }
        let demo = isDemo, environment = commandEnvironment
        var created = false
        mutateUndoable("新建任务「\(name)」", succeeded: {
            created = true
            self.showWorktrees = false
        }, after: {
            guard created else { return }
            Task { @MainActor in
                self.open(URL(fileURLWithPath: plan.info.path), environment: environment, demo: demo) {
                    guard let root = self.repositoryURL, let state = self.snapshot,
                          RailEntry.canonical(root.path) == RailEntry.canonical(plan.info.path) else { return }
                    let task = DevelopmentTask(name: name, branch: branch, base: head, started: Date(), allowed: allowed,
                        initial: Dictionary(uniqueKeysWithValues: state.files.map { ($0.path, $0.revision ?? "") }))
                    self.updateProject(root.path) { $0.name = name; $0.developmentTask = task }
                    self.aiTabSelected = false
                    self.focusPane(.terminal)
                    if target != .terminal, self.taskSessionBlocker == nil {
                        self.openAgentTab()
                        let session = self.makeAgentSession(target == .codex ? .codex : .claude, root: root)
                        self.wire(session)
                        self.show(session, replacingSpare: true)
                        self.agentDraft = name + (allowed.isEmpty ? "" : "\n允许修改范围\n" + allowed.joined(separator: "\n"))
                    }
                }
            }
        }) {
            (try await repository.createTask(plan), "已从 \(head.prefix(10)) 创建 \(branch)，可在原项目撤销。")
        }
    }
}

struct TaskCheckoutSheet: View {
    let model: FolmiModel
    let repository: GitRepository
    let snapshot: RepositorySnapshot
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var branch = ""
    @State private var base = "HEAD"
    @State private var allowed = ""
    @State private var copies: [String] = []
    @State private var target = TaskTarget.terminal
    @State private var problem: String?
    @State private var plan: TaskCheckout?
    @State private var checkedInputs = [String]()
    @State private var selectionError: String?

    private var scope: [String] { allowed.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
    private var folder: URL {
        snapshot.root.deletingLastPathComponent().appendingPathComponent(snapshot.root.lastPathComponent + "-" + branch.replacingOccurrences(of: "/", with: "-"))
    }
    private var inputs: [String] { [base, branch, allowed] + copies }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("新建独立任务").font(.headline)
            TextField("任务名称", text: $name)
            HStack {
                TextField("起点分支或提交", text: $base)
                Menu("分支") {
                    ForEach(snapshot.branches, id: \.self) { ref in Button(ref) { base = "refs/heads/" + ref } }
                }.fixedSize()
                TextField("新分支，例如 task/search", text: $branch)
            }
            Text(folder.path).font(.caption.monospaced()).textSelection(.enabled)
            Picker("打开", selection: $target) {
                ForEach(TaskTarget.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            Text("允许修改的文件或目录，每行一项，留空不限范围").font(.caption)
            TextEditor(text: $allowed).font(.body.monospaced()).frame(height: 68)
            HStack {
                Button("选择要复制的本机配置…", action: chooseFiles)
                if !copies.isEmpty || selectionError != nil { Button("清空") { copies = []; selectionError = nil } }
            }
            if let selectionError { Text(selectionError).foregroundStyle(.red) }
            if !copies.isEmpty { ScrollView { Text(copies.joined(separator: "\n")) }.frame(maxHeight: 70) }
            Text("只检出起点提交和上面选中的本机文件。原目录不变，AI 消息由你发送。").font(.caption)
            if let problem = model.taskSessionBlocker ?? problem { Text(problem).foregroundStyle(.secondary) }
            HStack {
                if let head = plan?.info.head { Text("起点 \(head.prefix(12))").font(.caption.monospaced()) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("创建并打开") {
                    guard let plan, checkedInputs == inputs else { return }
                    dismiss()
                    model.startDevelopmentTask(plan, name: name, allowed: scope, target: target)
                }.disabled(plan == nil || checkedInputs != inputs || model.taskSessionBlocker != nil || model.busy || name.trimmingCharacters(in: .whitespaces).isEmpty || selectionError != nil)
            }
        }.padding(20).frame(width: 550)
        .task(id: inputs) {
            plan = nil
            guard !branch.isEmpty, !base.isEmpty else { problem = "请填写起点和新分支。"; return }
            guard scope.allSatisfy({ !$0.hasPrefix("/") && !$0.split(separator: "/").contains("..") }) else {
                problem = "请使用项目内的相对路径。"; return
            }
            problem = "正在检查起点和目标目录…"
            do {
                try await Task.sleep(for: .milliseconds(180))
                let checked = try await repository.planTask(base: base, branch: branch, directory: folder,
                    copying: copies, expectedFingerprint: snapshot.fingerprint)
                guard !Task.isCancelled else { return }
                checkedInputs = inputs; plan = checked; problem = nil
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.directoryURL = snapshot.root; panel.allowsMultipleSelection = true; panel.showsHiddenFiles = true
        panel.resolvesAliases = false
        guard panel.runModal() == .OK else { return }
        let prefix = snapshot.root.resolvingSymlinksInPath().path + "/"
        let paths = panel.urls.map { $0.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent($0.lastPathComponent).path }
        guard paths.allSatisfy({ $0.hasPrefix(prefix) }) else { selectionError = "只可选当前项目内的文件。"; return }
        selectionError = nil
        copies = paths.map { String($0.dropFirst(prefix.count)) }
    }
}
