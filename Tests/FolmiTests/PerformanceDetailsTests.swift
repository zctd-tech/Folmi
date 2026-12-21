import FolmiCore
import XCTest
@testable import Folmi

final class PerformanceDetailsTests: XCTestCase {
    @MainActor
    func testLateWebKitCallbackCannotCompleteAnotherSelection() throws {
        defer { PerfLog.cancelUI() }
        let a = FileChange(path: "a.md", indexCode: ".", worktreeCode: "M")
        let b = FileChange(path: "b.md", indexCode: ".", worktreeCode: "M")
        PerfLog.beginDetailDiff(a, metric: "detail.markdownFirst")
        let old = try XCTUnwrap(PerfLog.markdownTrace(for: a.path))
        PerfLog.beginDetailDiff(b, metric: "detail.markdownNext")
        XCTAssertNil(PerfLog.markdownTrace(for: a.path))
        PerfLog.didPaint(old)
        XCTAssertTrue(PerfLog.uiSamplePending)
        PerfLog.didPaint(try XCTUnwrap(PerfLog.markdownTrace(for: b.path)))
        XCTAssertFalse(PerfLog.uiSamplePending)
    }

    @MainActor
    func testSourceDrawMustMatchPublishedDiff() {
        defer { PerfLog.cancelUI() }
        let file = FileChange(path: "a.swift", indexCode: ".", worktreeCode: "M")
        let diff = FileDiff(file: file, area: .working, rawPatch: "patch", hunks: [],
                            fingerprint: "abc", isPartialSupported: true, notice: nil)
        PerfLog.beginDetailDiff(file, metric: "detail.sourceNext")
        PerfLog.didDrawSource("abc\0hunk")
        XCTAssertTrue(PerfLog.uiSamplePending)
        PerfLog.detailDiffPublished(diff)
        PerfLog.didDrawSource("abcd\0hunk")
        XCTAssertTrue(PerfLog.uiSamplePending)
        PerfLog.didDrawSource("abc\0hunk")
        XCTAssertFalse(PerfLog.uiSamplePending)
    }
}
