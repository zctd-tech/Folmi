import SwiftUI
import FolmiCore

extension FolmiModel {
    static func fetchKey(_ root: URL) -> URL {
        let main = WorktreeInfo.mainRoot(of: root.path).map { URL(fileURLWithPath: $0) } ?? root
        return main.resolvingSymlinksInPath()
    }

    func recordFetchSuccess(_ key: URL, at time: Date, paths: Set<String>? = nil) {
        let matching = paths ?? Set(projects.compactMap { Self.fetchKey(URL(fileURLWithPath: $0.id)) == key ? $0.id : nil })
        for index in projects.indices where matching.contains(projects[index].id) {
            projects[index].lastFetchSuccess = time
        }
        scheduleSave()
    }

    func startBatchFetch(_ selected: [ProjectPreferences]) {
        guard batchFetchTask == nil, !gitStartupState.blocksGit else { return }
        let grouped = Dictionary(grouping: projects) { Self.fetchKey(URL(fileURLWithPath: $0.id)) }
        var seen = Set<URL>()
        let keys = selected.map { Self.fetchKey(URL(fileURLWithPath: $0.id)) }.filter { seen.insert($0).inserted }
        guard !keys.isEmpty else { return }
        for key in keys { batchFetchResults[key.path] = "等待取回" }
        batchFetchTask = Task(priority: .utility) {
            defer {
                batchFetchTask = nil
                board.refresh(projects: projects)
            }
            for start in stride(from: 0, to: keys.count, by: 3) {
                if Task.isCancelled {
                    for key in keys.dropFirst(start) { batchFetchResults[key.path] = "已取消" }
                    break
                }
                let batch = keys.dropFirst(start).prefix(3)
                let jobs = batch.map { key -> (URL, Task<Bool, Never>) in
                    batchFetchResults[key.path] = "正在取回"
                    if let existing = fetchJobs[key] { return (key, existing) }
                    let project = grouped[key]?.first
                    let root = project.map { URL(fileURLWithPath: $0.id) } ?? key
                    let environment = project?.environment ?? [:]
                    let job = Task { () -> Bool in
                        defer { fetchJobs[key] = nil }
                        do {
                            let fetched = try await Task.detached(priority: .utility) {
                                try GitRepository.fetch(root: root, environment: environment)
                            }.value
                            guard fetched else { batchFetchResults[key.path] = "未设置远端"; return false }
                            let now = Date()
                            recordFetchSuccess(key, at: now, paths: Set(grouped[key, default: []].map(\.id)))
                            if let current = repositoryURL, Self.fetchKey(current) == key,
                               await refreshFetchedStatus(), repositoryURL == current {
                                lastFetch = now
                                fetchProblem = nil
                                remoteFetchChanges = []
                            }
                            return true
                        } catch {
                            if let current = repositoryURL, Self.fetchKey(current) == key {
                                fetchProblem = "批量取回失败，请检查网络与远端权限。"
                                refreshInBackground()
                            }
                            return false
                        }
                    }
                    fetchJobs[key] = job
                    return (key, job)
                }
                for (key, job) in jobs {
                    let success = await job.value
                    if batchFetchResults[key.path] == "正在取回" {
                        batchFetchResults[key.path] = success ? "已取回" : "取回失败"
                    }
                }
            }
        }
    }
}

struct ProjectFetchMenu: View {
    let model: FolmiModel

    var body: some View {
        if let job = model.batchFetchTask {
            Button("取消排队") { job.cancel() }.help("正在取回的仓库会完成，取消还没开始的项目。")
        } else {
            Menu("取回远端") {
                Button("全部项目") { model.startBatchFetch(model.projects) }
                Button("置顶项目") { model.startBatchFetch(model.projects.filter(\.pinned)) }
                    .disabled(!model.projects.contains(where: \.pinned))
                Divider()
                ForEach(Set(model.projects.map(\.projectGroup)).sorted(), id: \.self) { group in
                    Button(group.isEmpty ? "未分组" : group) { model.startBatchFetch(model.projects.filter { $0.projectGroup == group }) }
                }
            }.fixedSize().disabled(model.gitStartupState.blocksGit || model.projects.isEmpty)
        }
    }
}

struct ProjectFetchResult: View {
    let model: FolmiModel
    let path: String

    var body: some View {
        let key = FolmiModel.fetchKey(URL(fileURLWithPath: path))
        let result = model.batchFetchResults[key.path]
        let last = model.projects.first { $0.id == path }?.lastFetchSuccess
        HStack {
            Text(result ?? "")
            Spacer()
            Text(last.map { "上次成功取回 " + $0.formatted(date: .abbreviated, time: .standard) } ?? "远端未检查")
        }.font(.caption2).foregroundStyle(.secondary)
    }
}
