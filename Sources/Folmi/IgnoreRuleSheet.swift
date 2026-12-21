import SwiftUI
import FolmiCore

struct IgnorePreview: Identifiable {
    let id = UUID()
    let path: String
    let folder: Bool
    let fingerprint: String
    let tracked: Bool
    let source: String?
    let exclude: WorktreeFile?
    let blocker: String?
    var pattern: String { GitRepository.ignorePattern(for: path, folder: folder) }
}

struct IgnoreRuleSheet: View {
    let model: FolmiModel
    let preview: IgnorePreview
    @State private var confirmStop = false

    var body: some View {
        let stale = model.snapshot?.fingerprint != preview.fingerprint
        let teamBlocked = model.renameBlocker(".gitignore") != nil
        VStack(alignment: .leading, spacing: 12) {
            Text("忽略规则").font(.headline)
            Text(preview.source ?? "目前没有匹配的忽略规则。").textSelection(.enabled)
            Text("将添加的规则").foregroundStyle(.secondary)
            Text(preview.pattern).font(.body.monospaced()).textSelection(.enabled)
            Text("仅本机忽略会写入 Git 的 info/exclude，同一仓库的工作树共用。团队忽略会修改 .gitignore，提交并推送后才能共享。⌥⌘Z 可撤销。")
            if preview.tracked {
                Text("Git 已跟踪这个路径下的内容。添加规则后，已跟踪的文件仍会显示改动。").foregroundStyle(.orange)
            }
            if stale { Text("项目内容已变化，请重新查看规则。").foregroundStyle(.orange) }
            if teamBlocked { Text("请先保存 .gitignore 的编辑草稿，再修改团队规则。") }
            if preview.exclude == nil { Text("无法安全读取本机忽略文件。") }
            if let blocker = preview.blocker { Text(blocker).foregroundStyle(.secondary) }
            HStack {
                Button("取消") { model.ignorePreview = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                if preview.tracked && !preview.folder {
                    Button("停止跟踪…") { confirmStop = true }.disabled(stale || teamBlocked || preview.blocker != nil)
                }
                Button("仅本机忽略") { model.addLocalRule(preview) }.disabled(stale || preview.exclude == nil)
                Button("团队忽略") {
                    model.ignorePreview = nil
                    model.addIgnoreRule(preview.path, folder: preview.folder, tracked: preview.tracked, fingerprint: preview.fingerprint)
                }.disabled(stale || teamBlocked)
            }
        }.padding(20).frame(width: 510).fixedSize(horizontal: false, vertical: true)
        .alert("停止跟踪并添加团队规则？", isPresented: $confirmStop) {
            Button("停止跟踪", role: .destructive) {
                model.ignorePreview = nil
                model.stopTracking(preview.path, fingerprint: preview.fingerprint)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("保留本机的「\(preview.path)」，在暂存区记录删除，并修改 .gitignore。提交后其他人拉取时也会删除这个文件。⌥⌘Z 可撤销。")
        }
    }
}
