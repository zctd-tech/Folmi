import CryptoKit
import Foundation

extension PatchExport.Part {
    /// Earlier commits can shift hunk line numbers without changing the remaining patch.
    public var contentKey: String {
        let bytes = header == nil ? content : content.drop(while: { $0 != 10 })
        return Data(SHA256.hash(data: bytes)).base64EncodedString()
    }
}

extension GitRepository {
    public func stageGroup(_ files: [FileChange], parts: [String: Set<String>], expectedFingerprint: String) async throws {
        let patch = try await exportPatch(files, area: .working, expectedFingerprint: expectedFingerprint)
        let grouped = Dictionary(grouping: patch.parts, by: \.path)
        for (path, keys) in parts {
            guard let available = grouped[path], !keys.isEmpty,
                  available.filter({ keys.contains($0.contentKey) }).count == keys.count,
                  keys.isSubset(of: Set(available.map(\.contentKey))) else { throw FolmiError.staleSnapshot }
        }
        let selected = patch.parts.filter { parts[$0.path]?.contains($0.contentKey) ?? true }
        let data = patch.data(keeping: Set(selected.map(\.id)))
        let state = try require(expectedFingerprint)
        guard !state.files.contains(where: { $0.hasStaged || $0.isConflict }), !data.isEmpty else { throw FolmiError.staleSnapshot }
        // One index transaction for the entire group. A rejected hunk must not leave other files staged.
        _ = try runner().run(["apply", "--cached", "--whitespace=nowarn", "--binary", "-"], input: data)
    }
}
