import SwiftUI
import FolmiCore

struct IdentityPreview: View {
    enum Action { case commit, push, pullRequest(GitHubDraft) }
    let model: FolmiModel
    let action: Action
    @State private var actual = "未知"
    @State private var source = ""
    @State private var editing = false
    @State private var expected = ""

    private var key: String {
        switch action {
        case .commit: "提交署名"
        case .push: "推送账号"
        case .pullRequest: "GitHub 账号"
        }
    }

    private var target: String {
        switch action {
        case .commit: return model.snapshot?.branch ?? "未知"
        case .push: return model.deliveryRemote + " → " + (model.deliveryKind == .gerrit ? "refs/for/" : "") + model.deliveryBranch
        case .pullRequest(let draft): return "\(draft.cli.repository.argument) · \(draft.target.branch) → \(draft.base)"
        }
    }

    var body: some View {
        let path = model.repositoryURL?.path ?? ""
        let saved = model.projects.first { $0.id == path }?.expectedIdentities[key] ?? ""
        let mismatch = !saved.isEmpty && saved != actual
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("\(key) · \(actual)").lineLimit(1).truncationMode(.middle).help(actual)
                Spacer(minLength: 2)
                Button { expected = saved; editing = true } label: { Image(systemName: "person.crop.circle.badge.checkmark") }
                    .buttonStyle(.plain).help("设置这个项目的预期\(key)")
                    .popover(isPresented: $editing) {
                        VStack(alignment: .leading) {
                            Text("预期\(key)").font(.headline)
                            TextField("留空取消提醒", text: $expected)
                            Text("仅用于核对，不切换账号。")
                            Button("保存") {
                                model.updateProject(path) { $0.expectedIdentities[key] = expected.trimmingCharacters(in: .whitespaces) }
                                editing = false
                            }.keyboardShortcut(.defaultAction)
                        }.padding().frame(width: 288)
                    }
            }
            Text([source, target].filter { !$0.isEmpty }.joined(separator: " · ")).lineLimit(2).truncationMode(.middle).help(source + "\n" + target)
            if !saved.isEmpty { Text("预期\(key) · \(saved)").foregroundStyle(mismatch ? Color.orange : Color.secondary) }
        }
        .font(.caption).foregroundStyle(.secondary)
        .task(id: [path, key, model.snapshot?.head ?? "", model.amendLast.description, model.deliveryRemote]) {
            actual = "未知"
            source = ""
            guard let root = model.repositoryURL else { return }
            let result: (String, String)
            switch action {
            case .commit:
                result = await Self.author(root: root, environment: model.commandEnvironment, amend: model.amendLast)
            case .push:
                let remote = model.deliveryRemote
                guard !remote.isEmpty, !remote.hasPrefix("-") else { return }
                let endpoint = try? await model.resolveEndpoint(root: root, remote: remote)
                let address = endpoint.map(Self.redacted) ?? "推送地址未知"
                result = ("未知", "推送到 " + address)
            case .pullRequest(let draft):
                result = (await draft.cli.activeLogin() ?? "未知", "GitHub CLI")
            }
            guard !Task.isCancelled else { return }
            (actual, source) = result
        }
    }

    static func redacted(_ endpoint: String) -> String {
        guard var url = URLComponents(string: endpoint), url.host != nil else { return GitRemote.displayURL(endpoint) }
        if url.scheme != "ssh" { url.user = nil }
        url.password = nil
        url.query = nil
        url.fragment = nil
        return url.string ?? "未知"
    }

    static func author(root: URL, environment: [String: String], amend: Bool) async -> (String, String) {
        func read(_ args: [String]) async -> String? {
            try? await CommandRunner.git(args, at: root, environment: environment).trimmingCharacters(in: .newlines)
        }
        if amend { return (await read(["log", "-1", "--format=%an <%ae>"]) ?? "未知", "沿用原提交") }
        guard let ident = await read(["var", "GIT_AUTHOR_IDENT"]), let end = ident.lastIndex(of: ">") else { return ("未知", "") }
        let env = ProcessInfo.processInfo.environment.merging(environment) { _, value in value }
        var sources = [String]()
        for field in ["name", "email"] {
            let variable = "GIT_AUTHOR_" + field.uppercased()
            if env[variable] != nil { sources.append(variable); continue }
            let origin = await read(["config", "--show-origin", "--get", "user." + field])?.split(separator: "\t").first.map(String.init)
            let label = origin ?? "自动推断"
            if !sources.contains(label) { sources.append(label) }
        }
        return (String(ident[...end]), sources.joined(separator: "、"))
    }
}
