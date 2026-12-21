import FolmiCore
import Foundation

struct GitHubDirectory {
    let executable: URL
    let root: URL

    func repositories() async throws -> [GitHubRepository] {
        let auth = try await GitHubCLI.invoke(executable, at: root, arguments: ["auth", "status", "--hostname", "github.com"])
        guard auth.exitCode == 0 else { throw FolmiFailure(message: "请先在终端运行 gh auth login 登录 GitHub。") }
        let result = try await GitHubCLI.invoke(executable, at: root, arguments: [
            "api", "user/repos?per_page=100&sort=updated", "--hostname", "github.com", "--paginate", "--jq", ".[].full_name"
        ], timeout: 90)
        guard result.exitCode == 0 else { throw FolmiFailure(message: "无法读取仓库，请检查账号权限。\n" + result.combined) }
        return try result.output.split(whereSeparator: \.isNewline).map { value in
            let names = value.split(separator: "/")
            guard names.count == 2, let repo = GitHubRepository(host: "github.com", owner: String(names[0]), name: String(names[1]))
            else { throw FolmiFailure(message: "GitHub CLI 返回了无法识别的仓库名。") }
            return repo
        }
    }

    static func copies(in projects: [ProjectPreferences]) async throws -> (paths: [String: [String]], failures: [String]) {
        var paths = [String: [String]](), failures = [String]()
        for project in projects where !project.isDemo {
            try Task.checkCancellation()
            do {
                let remotes = try await GitRepository(url: URL(fileURLWithPath: project.rootPath)).remotes()
                let keys = Set(remotes.flatMap { [$0.fetchURL, $0.pushURL].compactMap { $0 } }
                    .compactMap { GitHubRepository(remote: $0)?.argument.lowercased() })
                for key in keys { paths[key, default: []].append(project.rootPath) }
            } catch { failures.append(project.name) }
        }
        return (paths, failures)
    }

    func clone(_ repo: GitHubRepository, into parent: URL) async throws -> URL {
        let manager = FileManager.default
        let target = parent.appendingPathComponent(repo.name)
        guard (try? manager.attributesOfItem(atPath: target.path)) == nil else {
            throw FolmiFailure(message: "目标目录已存在，请直接打开或选择其他位置。")
        }
        let temp = parent.appendingPathComponent(".folmi-clone-" + UUID().uuidString)
        try manager.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: temp) }
        let checkout = temp.appendingPathComponent("checkout")
        let cli = GitHubCLI(repository: repo, executable: executable, root: root)
        _ = try await cli.checked(["repo", "clone", repo.argument, checkout.path], timeout: 600)
        try Task.checkCancellation()
        guard manager.fileExists(atPath: checkout.appendingPathComponent(".git").path) else {
            throw FolmiFailure(message: "克隆没有生成完整的仓库。")
        }
        try manager.moveItem(at: checkout, to: target)
        return target
    }
}

struct GitHubReviewSummary: Identifiable, Sendable {
    let repository: GitHubRepository
    let pr: GitHubPullRequest
    let comments: [GitHubComment]
    let problem: String?
    var id: String { repository.argument + "#" + String(pr.number) }
}

extension GitHubCLI {
    func reviewSummaries() async throws -> [GitHubReviewSummary] {
        var limit = 100
        var pulls = [GitHubPullRequest]()
        repeat {
            try Task.checkCancellation()
            let output = try await checked(["pr", "list", "--repo", repository.argument, "--state", "open", "--limit", String(limit),
                "--json", "number,title,url,state,isDraft,reviewDecision,statusCheckRollup,headRefOid"], timeout: 60)
            pulls = try Self.decode([GitHubPullRequest].self, output)
            if pulls.count < limit { break }
            limit *= 2
        } while true
        var summaries = [GitHubReviewSummary]()
        for pr in pulls {
            try Task.checkCancellation()
            guard repository.pullRequestLink(pr.url)?.number == pr.number else { throw FolmiFailure(message: "PR 链接与仓库不一致。") }
            do {
                let comments = try await unresolvedComments(number: pr.number)
                summaries.append(.init(repository: repository, pr: pr, comments: comments, problem: nil))
            } catch {
                summaries.append(.init(repository: repository, pr: pr, comments: [], problem: error.localizedDescription))
            }
        }
        return summaries
    }
}
