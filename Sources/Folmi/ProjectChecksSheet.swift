import SwiftUI
import FolmiCore

struct ProjectChecksSheet: View {
    let model: FolmiModel
    let repository: GitRepository
    let snapshot: RepositorySnapshot
    @Environment(\.dismiss) private var dismiss
    @State private var checks: [ProjectCheck] = []
    @State private var source = VerificationPlan.Source.working
    @State private var reference = "HEAD"
    @State private var plan: VerificationPlan?
    @State private var problem: String?
    @State private var running: UUID?
    @State private var job: Task<Void, Never>?
    @State private var pending: [UUID] = []
    @State private var confirming = false
    @State private var prepared = false

    private var failed: [UUID] { checks.filter { $0.result?.failed == true }.map(\.id) }
    private var canRun: Bool {
        plan != nil && job == nil && !checks.isEmpty && !checks.contains { $0.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("项目自测").font(.headline)
                Spacer()
                Menu("从启动命令添加") {
                    ForEach(model.launchCommands) { item in
                        Button(item.command) { checks.append(ProjectCheck(command: item.command, directory: item.directory)) }
                    }
                }.fixedSize().disabled(job != nil || model.launchCommands.isEmpty)
                Button("添加命令") { checks.append(ProjectCheck(command: "")) }.disabled(job != nil)
                Button("完成") { dismiss() }.disabled(job != nil).keyboardShortcut(.cancelAction)
            }
            Picker("测试范围", selection: $source) {
                ForEach(VerificationPlan.Source.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).disabled(job != nil)
            if source == .commit || source == .merge {
                TextField("提交或分支", text: $reference).disabled(job != nil)
            }
            if let problem { Text(problem).foregroundStyle(.orange) }
            if let plan { Text(plan.version).lineLimit(1).font(.caption.monospaced()).textSelection(.enabled) }
            Text(source == .working ? "在项目原目录运行，会读到未暂存文件。只运行你信任的命令。"
                 : "每条命令用独立临时目录，只复制 Git 版本中的文件，不含 .git 或本地依赖。仅隔离文件，脚本仍可访问本机。")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach($checks) { $check in
                        row($check)
                        Divider()
                    }
                }
            }
            Text("命令和失败摘要保存在本机项目设置中。耗时预算填 0 表示不限。").font(.caption)
            HStack {
                if job != nil { ProgressView().controlSize(.small); Button("取消运行") { job?.cancel() } }
                Spacer()
                Button("重跑失败项") { confirm(failed) }.disabled(!canRun || failed.isEmpty)
                Button("运行全部…") { confirm(checks.map(\.id)) }.disabled(!canRun)
            }
        }
        .padding(18).frame(width: 720, height: 530)
        .interactiveDismissDisabled(job != nil)
        .onAppear {
            if !prepared {
                if model.showCommitComposer { source = .staged }
                checks = model.savedProject(snapshot.root.path)?.checks ?? []
                prepared = true
            }
        }
        .onChange(of: checks) { save() }
        .onDisappear { job?.cancel(); save() }
        .task(id: [source.rawValue, reference, snapshot.fingerprint]) {
            plan = nil; problem = "正在核对代码版本…"
            do {
                try await Task.sleep(for: .milliseconds(160))
                let value = try await repository.verification(source, reference: reference, expectedFingerprint: snapshot.fingerprint)
                guard !Task.isCancelled else { return }
                plan = value; problem = nil
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
        .confirmationDialog("在\(source.rawValue)执行这些命令？", isPresented: $confirming) {
            Button("运行 \(pending.count) 项") { run() }
        } message: {
            Text(checks.filter { pending.contains($0.id) }.map { ($0.directory.isEmpty ? "." : $0.directory) + "  " + $0.command }.joined(separator: "\n"))
        }
    }

    @ViewBuilder private func row(_ binding: Binding<ProjectCheck>) -> some View {
        let check = binding.wrappedValue
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("命令", text: binding.command).font(.body.monospaced())
                TextField("相对目录", text: binding.directory).frame(width: 110)
                Text("预算（秒）")
                TextField("不限", value: binding.budget, format: .number).frame(width: 60)
                if source == .working {
                    Button("终端") {
                        dismiss()
                        _ = model.runInNewTerminalTab(check.command, directory: check.directory, name: "手动自测")
                    }.help("在终端手动运行，不记录自测结果")
                        .disabled(check.command.isEmpty || check.directory.hasPrefix("/") || check.directory.split(separator: "/").contains(".."))
                }
                Button("删除") { checks.removeAll { $0.id == check.id } }
            }.disabled(job != nil)
            if running == check.id { Text("运行中…") }
            else if let result = check.result {
                let stale = check.stale(plan?.version ?? "")
                let state = result.cancelled ? "已取消" : result.failed ? "失败" : "通过"
                HStack {
                    Text((stale ? "已过期 · " : "") + state + (result.exit.map { " · 退出码 \($0)" } ?? ""))
                    Text(String(format: "%.2f 秒", result.seconds))
                    if check.budget > 0 && result.seconds > check.budget { Text("超出预算").foregroundStyle(.orange) }
                    Text(result.date.formatted()).foregroundStyle(.secondary)
                    Spacer()
                    if result.failed {
                        Button("交给 AI…") {
                            dismiss(); model.askAgent(result.command + "\n" + result.summary)
                        }.disabled(job != nil || !model.agentDraft.isEmpty)
                    }
                }.font(.caption)
                DisclosureGroup("上次运行详情") {
                    Text([result.version, result.directory, result.command, result.summary].joined(separator: "\n"))
                        .font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else { Text("未执行").foregroundStyle(.secondary) }
        }
    }

    private func save() {
        if prepared { model.updateProject(snapshot.root.path) { $0.checks = checks } }
    }

    private func confirm(_ ids: [UUID]) { pending = ids; confirming = true }

    private func run() {
        guard let plan, canRun, plan.source == source, plan.reference == reference else { return }
        let env = model.commandEnvironment
        job = Task {
            defer { running = nil; job = nil; save(); model.refresh() }
            for i in checks.indices where pending.contains(checks[i].id) { checks[i].result = nil }
            for i in checks.indices where pending.contains(checks[i].id) {
                guard !Task.isCancelled else { return }
                let check = checks[i]
                running = check.id
                do {
                    checks[i].result = try await repository.withVerificationDirectory(plan) { directory in
                        await check.run(root: directory, version: plan.version, environment: env)
                    }
                } catch {
                    problem = Task.isCancelled ? "已取消，剩余命令未执行。" : error.localizedDescription
                    return
                }
            }
        }
    }
}
