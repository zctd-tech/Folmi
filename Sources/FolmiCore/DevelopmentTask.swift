import Foundation

public struct TaskCheckout: Sendable, Equatable {
    public let info: WorktreeInfo
    public let base: String
    let files: [WorktreeFile]
    let fingerprint: String
}

extension GitRepository {
    /// Resolve a branch or commit once for preview, then recheck even non-current refs on creation.
    public func planTask(base: String, branch: String, directory: URL, copying paths: [String],
                         expectedFingerprint: String) throws -> TaskCheckout {
        let git = try runner()
        try validBranchName(branch, git: git)
        guard try refObject("refs/heads/" + branch, git: git) == nil else { throw FolmiError.unsupported("这个分支已经存在。") }
        guard !base.isEmpty, !base.contains("\0"), !base.contains("\n"),
              !branch.contains("\0"), !branch.contains("\n") else { throw FolmiError.unsupported("请填写有效的起点和分支。") }
        let commit = try git.run(["rev-parse", "--verify", "--quiet", "--end-of-options", base + "^{commit}"], allowFailure: true)
        guard commit.status == 0 else { throw FolmiError.unsupported("找不到起点分支或提交。") }
        let head = commit.text.trimmingCharacters(in: .newlines)
        let parent = directory.deletingLastPathComponent().resolvingSymlinksInPath()
        let folder = parent.appendingPathComponent(directory.lastPathComponent)
        guard !folder.path.contains("\n"), !folder.path.contains("\0"),
              !folder.path.hasPrefix(git.directory.resolvingSymlinksInPath().path + "/"),
              FileManager.default.isWritableFile(atPath: parent.path),
              (try? FileManager.default.attributesOfItem(atPath: folder.path)) == nil else {
            throw FolmiError.unsupported("请在仓库外选一个可写位置，使用尚不存在的新目录。")
        }
        let copies = try Set(paths).sorted().map { path -> WorktreeFile in
            guard !path.contains("\0"), !path.split(separator: "/").contains(where: { $0.lowercased() == ".git" }) else {
                throw FolmiError.unsupported("不能复制 Git 内部文件。")
            }
            let file = try Self.readWorktreeFile(path, root: git.directory)
            guard file.data != nil, try git.run(["ls-files", "-z", "--", path]).stdout.isEmpty,
                  try git.run(["ls-tree", "-z", head, "--", path]).stdout.isEmpty else {
                throw FolmiError.unsupported("「\(path)」已跟踪、是链接或目标已存在，只能复制本机普通文件。")
            }
            return file
        }
        let info = WorktreeInfo(path: folder.path, branch: branch, head: head, isMain: false)
        return TaskCheckout(info: info, base: base, files: copies, fingerprint: expectedFingerprint)
    }

    public func createTask(_ plan: TaskCheckout) throws -> UndoStep {
        let info = plan.info
        guard let branch = info.branch, let head = info.head, try planTask(base: plan.base, branch: branch,
            directory: URL(fileURLWithPath: info.path), copying: plan.files.map(\.path), expectedFingerprint: plan.fingerprint) == plan
        else { throw FolmiError.staleSnapshot }
        _ = try require(plan.fingerprint)
        let git = try runner()
        _ = try git.run(["-c", "core.hooksPath=/dev/null", "worktree", "add", "-b", branch, "--", info.path, head])
        guard let checkout = WorktreeInfo.parse(try git.run(["worktree", "list", "--porcelain"]).text).first(where: {
            $0.branch == branch && $0.head == head && URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == URL(fileURLWithPath: info.path).resolvingSymlinksInPath().path
        }) else { throw FolmiError.staleSnapshot }
        do { try Self.installTaskFiles(plan.files, at: info.path) }
        catch {
            // Never force-remove a checkout that acquired other contents during the copy.
            do {
                _ = try undoCheckout(checkout, restore: false)
                _ = try git.run(["update-ref", "-d", "refs/heads/" + branch, head])
            } catch {
                throw FolmiError.unsupported("复制没有完成，已保留工作树和分支，请检查 \(info.path)。")
            }
            throw error
        }
        return .group([.ref(ref: "refs/heads/" + branch, restore: nil, current: head),
                       .linkedCheckout(checkout, restore: false), .taskCopies(checkout, plan.files, restore: false)])
    }

    static func installTaskFiles(_ files: [WorktreeFile], at path: String) throws {
        let root = URL(fileURLWithPath: path)
        var done = [WorktreeFile]()
        do {
            for file in files {
                let url = try worktreeFileURL(file.path, root: root)
                try makeFolders(for: file.path, root: root)
                guard let data = file.data else { throw FolmiError.staleSnapshot }
                try data.write(to: url, options: .withoutOverwriting)
                done.append(file)
                if let mode = file.permissions { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path) }
            }
        } catch {
            for file in done where (try? readWorktreeFile(file.path, root: root)) == file {
                try FileManager.default.removeItem(at: worktreeFileURL(file.path, root: root))
            }
            throw error
        }
    }

    func undoTaskCopies(_ info: WorktreeInfo, _ files: [WorktreeFile], restore: Bool) throws -> UndoStep {
        let git = try runner()
        guard WorktreeInfo.parse(try git.run(["worktree", "list", "--porcelain"]).text).contains(info) else { throw FolmiError.staleSnapshot }
        if restore { try Self.installTaskFiles(files, at: info.path) }
        else {
            let root = URL(fileURLWithPath: info.path)
            var removed = [WorktreeFile]()
            do {
                for file in files {
                    guard try Self.readWorktreeFile(file.path, root: root) == file else { throw FolmiError.staleSnapshot }
                    try FileManager.default.removeItem(at: Self.worktreeFileURL(file.path, root: root))
                    removed.append(file)
                }
            } catch {
                try Self.installTaskFiles(removed, at: info.path)
                throw error
            }
        }
        return .taskCopies(info, files, restore: !restore)
    }
}
