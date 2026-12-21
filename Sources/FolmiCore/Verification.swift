import Foundation

public struct VerificationPlan: Sendable, Equatable {
    public enum Source: String, Sendable, CaseIterable {
        case working = "工作区", staged = "暂存区", commit = "指定提交", merge = "预期合并"
    }
    public let source: Source
    public let reference: String
    public let version: String
    public let fingerprint: String
    let tree: String?
}

extension GitRepository {
    public func verification(_ source: VerificationPlan.Source, reference: String = "",
                             expectedFingerprint: String) throws -> VerificationPlan {
        let state = try require(expectedFingerprint)
        let git = try runner()
        let tree: String?
        let key: String
        switch source {
        case .working:
            tree = nil; key = state.fingerprint
        case .staged:
            guard !state.files.contains(where: \.isConflict) else { throw FolmiError.unsupported("请先解决暂存区冲突。") }
            let staged = try Self.withPrivateIndex(git, copying: gitPaths(git).index) {
                try $0.run(["write-tree"]).text.trimmingCharacters(in: .newlines)
            }
            tree = staged; key = staged
        case .commit, .merge:
            guard !reference.isEmpty, !reference.contains("\0"), !reference.contains("\n") else { throw FolmiError.unsupported("请填写提交或分支。") }
            let commit = try git.run(["rev-parse", "--verify", "--end-of-options", reference + "^{commit}"]).text.trimmingCharacters(in: .newlines)
            if source == .commit {
                tree = commit; key = commit
            } else {
                guard let head = state.head else { throw FolmiError.unsupported("还没有提交，无法预演合并。") }
                let merge = try git.run(["merge-tree", "--write-tree", "--no-messages", head, commit], allowFailure: true)
                guard merge.status == 0, let object = merge.text.split(separator: "\n").first else {
                    throw FolmiError.unsupported("有冲突或无法预演合并，请先检查两个分支。")
                }
                tree = String(object); key = head + "+" + commit + "=" + String(object)
            }
        }
        return VerificationPlan(source: source, reference: reference, version: source.rawValue + " " + key,
                                fingerprint: state.fingerprint, tree: tree)
    }

    /// No linked checkout, branch or shared index. Tests only get a private copy of the selected tree.
    public func withVerificationDirectory<T: Sendable>(_ plan: VerificationPlan,
        perform: @Sendable (URL) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard try verification(plan.source, reference: plan.reference, expectedFingerprint: plan.fingerprint) == plan
        else { throw FolmiError.staleSnapshot }
        let git = try runner()
        guard let tree = plan.tree else { return try await perform(git.directory) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("folmi-check-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.withPrivateIndex(git) { index in
            _ = try index.run(["read-tree", tree])
            _ = try index.run(["checkout-index", "--all", "--prefix=" + root.path + "/"])
        }
        try Task.checkCancellation()
        return try await perform(root)
    }
}
