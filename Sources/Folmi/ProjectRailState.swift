import FolmiCore
import SwiftUI

struct ProjectRailSettings: Codable, Equatable {
    var width: Double = 224
    var expanded: Bool?
    var folded = Set<String>()
    var contentWidth: CGFloat { min(360, max(176, width)) }
}

enum RailFilter: String, CaseIterable {
    case all = "全部", pending = "待处理", conflict = "冲突", push = "待推送", pull = "待拉取", unknown = "未检查"

    func matches(_ row: ProjectBoard.Row?) -> Bool {
        switch self {
        case .all: true
        case .pending: row.map { $0.needsAttention || $0.ownCommits > 0 || $0.inReview > 0 } ?? false
        case .conflict: (row?.conflicts ?? 0) > 0
        case .push: (row?.ahead ?? 0) > 0
        case .pull: (row?.behind ?? 0) > 0
        case .unknown: row?.ahead == nil || row?.behind == nil || row?.error != nil
        }
    }
}

struct RailSection: Identifiable {
    var name: String
    var id: String { name }
    var items: [ProjectPreferences] = []

    static func sections(projects: [ProjectPreferences], rows: [String: ProjectBoard.Row], parents: [String: String],
                         query: String, filter: RailFilter) -> [RailSection] {
        var order = [String]()
        var groups = [String: [ProjectPreferences]]()
        let children = Dictionary(grouping: projects, by: { parents[$0.id] ?? "" })
        let mains = children[""] ?? []
        for project in mains.filter(\.pinned) + mains.filter({ !$0.pinned }) {
            let family = [project] + (children[project.id] ?? [])
            let visible = family.filter { item in
                let row = rows[item.id]
                guard !query.isEmpty else { return filter.matches(row) }
                let labels = [item.name, item.id, project.projectGroup, row?.branch ?? ""] + (row?.organizations ?? item.organizations)
                return filter.matches(row) && labels.contains { $0.localizedCaseInsensitiveContains(query) }
            }
            guard !visible.isEmpty else { continue }
            let key = project.pinned ? "置顶" : project.projectGroup
            if groups[key] == nil { order.append(key) }
            groups[key, default: []] += visible
        }
        return order.map { RailSection(name: $0, items: groups[$0] ?? []) }
    }
}

extension FolmiModel {
    func moveProject(_ path: String, to target: String) -> Bool {
        guard path != target, let source = projects.firstIndex(where: { $0.id == path }),
              let destination = projects.firstIndex(where: { $0.id == target }) else { return false }
        var next = projects
        var moved = next.remove(at: source)
        moved.pinned = projects[destination].pinned
        if !moved.pinned { moved.projectGroup = projects[destination].projectGroup }
        next.insert(moved, at: destination)
        projects = next
        scheduleSave()
        return true
    }
}

struct RailGitStatus: View {
    let model: FolmiModel
    let row: ProjectBoard.Row
    var body: some View {
        HStack(spacing: 7) {
            if row.error != nil { Text("读取失败").foregroundStyle(.red) }
            else {
                link("改", row.changes, .changes)
                if row.conflicts > 0 { link("冲突", row.conflicts, .conflict).foregroundStyle(.red) }
                if let ahead = row.ahead, let behind = row.behind {
                    link("↑", ahead, .ahead)
                    link("↓", behind, .behind)
                } else { Text("未检查").help("没有可比较的上游记录") }
            }
            Spacer(minLength: 0)
        }
        .font(.caption2.monospacedDigit()).lineLimit(1).foregroundStyle(.secondary)
        .disabled(model.busy)
    }

    @ViewBuilder private func link(_ title: String, _ count: Int, _ destination: BoardDestination) -> some View {
        if count > 0 {
            Button("\(title)\(count)") { model.openGitRow(row, at: destination) }
                .buttonStyle(.themedLink).help(row.statusSummary)
        } else { Text("\(title)0") }
    }
}
