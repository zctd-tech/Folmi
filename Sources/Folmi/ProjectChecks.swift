import Foundation
import FolmiCore

struct ProjectCheck: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var command: String
    var directory: String
    var budget: Double
    var result: Result?

    struct Result: Codable, Equatable, Sendable {
        var command: String
        var directory: String
        var version: String
        var date: Date
        var seconds: Double
        var exit: Int32?
        var summary: String
        var cancelled: Bool

        var failed: Bool { !cancelled && exit != 0 }
    }

    init(command: String, directory: String = "", budget: Double = 0) {
        id = UUID(); self.command = command; self.directory = directory; self.budget = budget
    }

    func stale(_ version: String) -> Bool {
        guard let result else { return false }
        return result.command != command || result.directory != directory || version != result.version
    }

    func run(root: URL, version: String, environment: [String: String]) async -> Result {
        let start = Date()
        var output = Result(command: command, directory: directory, version: version, date: start,
                            seconds: 0, exit: nil, summary: "", cancelled: false)
        let location = root.appendingPathComponent(directory).resolvingSymlinksInPath()
        let base = root.resolvingSymlinksInPath().path
        do {
            try Task.checkCancellation()
            guard location.path == base || location.path.hasPrefix(base + "/"), !directory.hasPrefix("/"),
                  !directory.split(separator: "/").contains(".."), !command.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw FolmiFailure(message: "请检查命令和项目内的相对目录。")
            }
            var env = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
            for key in env.keys where key.hasPrefix("GIT_") && !key.hasPrefix("GIT_CONFIG_") { env.removeValue(forKey: key) }
            env["PWD"] = location.path
            env["GIT_CEILING_DIRECTORIES"] = root.deletingLastPathComponent().path
            let value = try ProcessExecutor.run(executable: URL(fileURLWithPath: "/bin/zsh"), arguments: ["-lc", command],
                directory: location, environment: env, timeout: 3600, stdoutLimit: 64 * 1024, stderrLimit: 8 * 1024 * 1024,
                keepStdoutTail: true, cancellableGroup: true)
            output.exit = value.status
            if value.status != 0 {
                output.summary = String(String(decoding: value.stdout + value.stderr, as: UTF8.self).suffix(2500))
            }
        } catch { output.summary = error.localizedDescription }
        output.seconds = Date().timeIntervalSince(start)
        output.cancelled = Task.isCancelled
        return output
    }
}
