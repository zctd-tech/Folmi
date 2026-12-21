import FolmiCore
import SwiftUI

extension DevelopmentTask {
    func outside(_ files: [FileChange], turn: AIBatch?) -> [FileChange] {
        guard !allowed.isEmpty else { return [] }
        let touched = turn.map { Set($0.paths) }
        let roots = allowed.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        return files.filter { file in
            if let old = initial[file.path], !old.isEmpty, old == file.revision { return false }
            let paths = [file.path, file.originalPath].compactMap { $0 }
            if let touched, touched.isDisjoint(with: paths) { return false }
            return paths.contains { path in !roots.contains { path == $0 || path.hasPrefix($0 + "/") } }
        }
    }
}

struct TaskScopeNotice: View {
    let model: FolmiModel
    let turn: AIBatch?
    var body: some View {
        if let state = model.snapshot,
           let task = model.projects.first(where: { $0.rootPath == state.root.path })?.developmentTask,
           task.branch == state.branch, !task.allowed.isEmpty {
            let files = task.outside(state.files, turn: turn)
            if !files.isEmpty {
                Menu {
                    Text("允许修改 " + task.allowed.joined(separator: "、"))
                    Text("按当前差异和路径记录比对，无法确认修改人。")
                    if turn?.usedShell == true { Text("终端改动可能没有记录，请同时检查全部改动。") }
                    ForEach(files) { file in
                        let detail = task.initial[file.path] != nil ? "（开始前已有，之后又变化）" : ""
                        Button(file.path + detail) {
                            model.showWorktrees = false
                            model.selectFiles([file.id], in: file.hasWorking ? .working : .staged)
                        }.disabled(model.busy)
                    }
                } label: {
                    Label("\(turn == nil ? "任务" : "本轮涉及的文件中")有 \(files.count) 处超出范围", systemImage: "exclamationmark.triangle")
                }.foregroundStyle(.orange).fixedSize()
            } else {
                Text("记录到的路径均在任务范围内").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
