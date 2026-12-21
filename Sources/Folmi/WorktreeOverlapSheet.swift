import FolmiCore
import SwiftUI

struct WorktreeOverlapSheet: View {
    let model: FolmiModel
    let repository: GitRepository
    let trees: [WorktreeInfo]
    @Environment(\.dismiss) private var dismiss
    @State private var left: String
    @State private var right: String
    @State private var rows: [WorktreeOverlap] = []
    @State private var selected: String?
    @State private var status = ""
    @State private var generation = 0

    init(model: FolmiModel, repository: GitRepository, trees: [WorktreeInfo]) {
        self.model = model; self.repository = repository; self.trees = trees
        _left = State(initialValue: trees.first?.path ?? "")
        _right = State(initialValue: trees.dropFirst().first?.path ?? "")
    }

    private func picker(_ title: String, _ path: Binding<String>) -> some View {
        Picker(title, selection: path) {
            ForEach(trees) { tree in Text(tree.title + " · " + URL(fileURLWithPath: tree.path).lastPathComponent).tag(tree.path) }
        }
    }

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                picker("左侧", $left)
                picker("右侧", $right)
                Button("刷新") { generation += 1 }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("比较两边当前磁盘内容相对各自提交的变化。不同起点、删除、改名或仅暂存区保留的内容需人工核对。")
                .font(.caption).foregroundStyle(.secondary)
            if !status.isEmpty { Text(status) }
            List(rows, selection: $selected) { row in
                HStack {
                    Text(row.risk.rawValue).foregroundStyle(row.risk == .conflict ? .red : .secondary)
                    Text(row.id)
                }.tag(row.id)
            }.frame(height: 130)
            if let row = rows.first(where: { $0.id == selected }) {
                HSplitView {
                    patch(row.left)
                    patch(row.right)
                }
                Button("把所选文件的两边差异放入 AI 草稿…") {
                    model.showWorktrees = false
                    model.askAgent("请检查两边的未提交差异 \(row.id)\n\(left)\n\(row.left)\n\(right)\n\(row.right)")
                }.disabled(model.busy || !model.agentDraft.isEmpty)
                    .help("仅填写草稿。已有草稿时请先处理。")
            }
        }.padding(18).frame(width: 880, height: 560)
        .task(id: [left, right, String(generation)]) {
            rows = []; selected = nil
            guard left != right, let a = trees.first(where: { $0.path == left }), let b = trees.first(where: { $0.path == right })
            else { status = "请选择两个不同的工作树。"; return }
            status = "正在本机预演…"
            do {
                let result = try await repository.overlaps(a, b)
                guard !Task.isCancelled else { return }
                rows = result; selected = result.first?.id
                status = result.isEmpty ? "未发现共同修改的路径。" : "共同修改 \(result.count) 个路径"
            } catch { if !Task.isCancelled { status = "无法判断，" + error.localizedDescription } }
        }
    }

    private func patch(_ value: String) -> some View {
        ScrollView([.horizontal, .vertical]) {
            Text(value.isEmpty ? "磁盘内容与提交一致，请核对暂存区。" : value).font(.caption.monospaced()).textSelection(.enabled)
        }.frame(minWidth: 280, maxWidth: .infinity, maxHeight: .infinity)
    }
}
