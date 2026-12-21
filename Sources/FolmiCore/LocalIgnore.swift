import Foundation

extension GitRepository {
    public func ignoreSource(_ path: String) async throws -> String? {
        try await read { git in
            _ = try Self.contained(path, root: git.directory)
            let output = try git.run(["check-ignore", "--no-index", "--verbose", "-z", "--stdin"],
                                     input: Data((path + "\0").utf8), allowFailure: true, literalPathspecs: false)
            if output.status == 1 { return nil }
            let fields = output.text.components(separatedBy: "\0")
            guard output.status == 0, fields.count >= 4 else { throw FolmiError.unsupported("无法读取忽略规则。") }
            let kind = fields[2].hasPrefix("!") ? "重新纳入" : "忽略"
            return "\(kind) · \(fields[0]) 第 \(fields[1]) 行 · \(fields[2])"
        }
    }

    private func excludeRoot() throws -> URL {
        let git = try runner()
        let path = try git.run(["rev-parse", "--path-format=absolute", "--git-common-dir"]).text
        guard path.hasPrefix("/"), path.hasSuffix("\n") else { throw FolmiError.staleSnapshot }
        return URL(fileURLWithPath: String(path.dropLast()), isDirectory: true)
    }

    public func localExclude() throws -> WorktreeFile {
        let file = try Self.readWorktreeFile("info/exclude", root: excludeRoot())
        guard file.linkDestination == nil else { throw FolmiError.unsupported("本机忽略文件是符号链接，不能修改。") }
        return file
    }

    public func addLocalIgnore(_ pattern: String, expected: WorktreeFile, expectedFingerprint: String) throws -> UndoStep {
        _ = try require(expectedFingerprint)
        let current = try localExclude()
        guard current == expected else { throw FolmiError.staleSnapshot }
        guard !pattern.isEmpty, !pattern.contains(where: \.isNewline),
              var text = String(data: current.data ?? Data(), encoding: .utf8) else {
            throw FolmiError.unsupported("请检查文件名是否含换行、本机忽略文件是否为 UTF-8 文本。")
        }
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        text += pattern + "\n"
        let next = WorktreeFile(path: current.path, data: Data(text.utf8), permissions: current.permissions ?? 0o644)
        try Self.writeWorktreeFile(next, root: excludeRoot())
        return .localExclude(restore: current, expected: next)
    }

    func restoreLocalExclude(_ restore: WorktreeFile, expected: WorktreeFile) throws -> UndoStep {
        guard restore.path == "info/exclude", restore.linkDestination == nil,
              try localExclude() == expected else { throw FolmiError.staleSnapshot }
        try Self.writeWorktreeFile(restore, root: excludeRoot())
        return .localExclude(restore: expected, expected: restore)
    }
}
