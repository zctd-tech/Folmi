import Foundation

public struct WorktreeOverlap: Sendable, Identifiable {
    public enum Risk: String, Sendable { case shared = "同文件，预计可合并", conflict = "预计冲突", unknown = "无法判断" }
    public let id: String
    public let risk: Risk
    public let left: String
    public let right: String
}

extension GitRepository {
    /// Both synthetic trees and any untracked contents disappear with the private object directory.
    public func overlaps(_ lhs: WorktreeInfo, _ rhs: WorktreeInfo) async throws -> [WorktreeOverlap] {
        let list = try await worktrees()
        guard lhs != rhs, list.contains(lhs), list.contains(rhs) else { throw FolmiError.staleSnapshot }
        let a = GitRepository(url: URL(fileURLWithPath: lhs.path), environment: environment)
        let b = GitRepository(url: URL(fileURLWithPath: rhs.path), environment: environment)
        let first = try await a.state(), second = try await b.state()
        guard first.head == lhs.head, second.head == rhs.head, let head = lhs.head, let other = rhs.head else {
            throw FolmiError.staleSnapshot
        }
        let left = try await a.runner(), right = try await b.runner()
        let manager = FileManager.default
        let temp = manager.temporaryDirectory.appendingPathComponent("folmi-overlap-" + UUID().uuidString)
        try manager.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: temp) }
        let objects = try left.run(["rev-parse", "--path-format=absolute", "--git-path", "objects"]).text.trimmingCharacters(in: .newlines)
        guard !objects.contains(":") else { throw FolmiError.unsupported("仓库路径含冒号，无法安全预演。") }
        func isolated(_ git: GitProcess) -> GitProcess {
            var env = git.environment
            env["GIT_OBJECT_DIRECTORY"] = temp.path
            env["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = objects
            return GitProcess(directory: git.directory, environment: env)
        }
        func tree(_ git: GitProcess, head: String) throws -> String {
            try Self.withPrivateIndex(isolated(git)) { index in
                _ = try index.run(["read-tree", head])
                _ = try index.run(["-c", "core.hooksPath=/dev/null", "add", "-A", "--", "."])
                return try index.run(["write-tree"]).text.trimmingCharacters(in: .newlines)
            }
        }
        func map(_ files: [FileChange]) -> [String: FileChange] {
            var result = [String: FileChange]()
            for file in files {
                result[file.path] = file
                if let old = file.originalPath { result[old] = file }
            }
            return result
        }
        let l = map(first.files), r = map(second.files)
        let shared = Set(l.keys).intersection(r.keys)
        guard !shared.isEmpty else { return [] }
        try Task.checkCancellation()
        let one = try tree(left, head: head)
        let two = try tree(right, head: other)
        let reader = isolated(left)
        let merge = try reader.run(["merge-tree", "--write-tree", "--merge-base=" + head, "--name-only", "--no-messages", "-z", one, two], allowFailure: true)
        let conflicts = Set(merge.text.split(separator: "\0").dropFirst().map(String.init))
        func patch(_ file: FileChange, from: String, to: String) throws -> String {
            let paths = [file.originalPath, file.path].compactMap { $0 }
            return try reader.run(["diff", "--no-ext-diff", "--no-textconv", "--unified=2", from, to, "--"] + paths,
                                  stdoutLimit: 2_000_000).text
        }
        var results = [WorktreeOverlap]()
        for path in shared.sorted() {
            try Task.checkCancellation()
            guard let x = l[path], let y = r[path] else { continue }
            let p = try patch(x, from: head, to: one), q = try patch(y, from: other, to: two)
            let uncertain = head != other || merge.status > 1 || p.isEmpty || q.isEmpty ||
                [x, y].contains { $0.isConflict || $0.isSubmodule || $0.originalPath != nil || $0.indexCode == "D" || $0.worktreeCode == "D" } ||
                p.contains("Binary files ") || q.contains("Binary files ")
            results.append(WorktreeOverlap(id: path, risk: uncertain ? .unknown : conflicts.contains(path) ? .conflict : .shared,
                                           left: p, right: q))
        }
        _ = try await a.require(first.fingerprint)
        _ = try await b.require(second.fingerprint)
        return results
    }
}
