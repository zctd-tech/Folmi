import XCTest
import FolmiCore
@testable import Folmi

final class TaskScopeTests: XCTestCase {
    func testScopeUsesPathBoundariesAndIncludesOldNameOnlyInRelevantTurn() throws {
        let task = DevelopmentTask(name: "test", branch: "task", base: "1234", started: Date(), allowed: ["src/"], initial: [:])
        let files = [FileChange(path: "src/a", indexCode: ".", worktreeCode: "M"),
                     FileChange(path: "src2/a", indexCode: ".", worktreeCode: "M"),
                     FileChange(path: "src/b", originalPath: "docs/b", indexCode: "R", worktreeCode: ".")]
        let turn = AIBatch(id: "1", session: "s", started: Date(), paths: ["docs/b"])
        XCTAssertEqual(task.outside(files, turn: nil).map(\.path), ["src2/a", "src/b"])
        XCTAssertEqual(task.outside(files, turn: turn).map(\.path), ["src/b"])
        var project = ProjectPreferences(rootPath: "/example", name: "example")
        project.developmentTask = task
        XCTAssertEqual(try JSONDecoder().decode(ProjectPreferences.self, from: JSONEncoder().encode(project)).developmentTask, task)
    }
}
