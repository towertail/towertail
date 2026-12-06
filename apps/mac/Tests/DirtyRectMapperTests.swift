import XCTest
@testable import Towertail

final class DirtyRectMapperTests: XCTestCase {
    private func win(_ id: UInt32, _ order: Int, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> WindowInfo {
        WindowInfo(
            id: id, ownerPID: Int32(id), ownerName: "app\(id)", title: nil,
            bounds: CGRect(x: x, y: y, width: w, height: h), layer: 0, order: order
        )
    }

    /// A display of 1600 x 1000 points. The stream is a quarter of it.
    private func capture(
        _ frames: [[CGRect]], frameCount: Int? = nil, duration: TimeInterval = 2,
        origin: CGPoint = .zero
    ) -> CaptureResult {
        CaptureResult(
            frames: frames.enumerated().map { DirtyFrame(at: Double($0.offset) * 0.01, rects: $0.element) },
            frameCount: frameCount ?? frames.count, duration: duration,
            display: CGRect(origin: origin, size: CGSize(width: 1600, height: 1000)),
            pixelSize: CGSize(width: 400, height: 250), backingScale: 2
        )
    }

    func testRectGoesToTopMostWindow() {
        let back = win(1, 1, 0, 0, 400, 400)
        let front = win(2, 0, 0, 0, 200, 200)
        let t = DirtyRectMapper(windows: [back, front]).tally(capture([[CGRect(x: 0, y: 0, width: 25, height: 25)]]))
        XCTAssertEqual(t.byWindow[2]?.changedPoints ?? 0, 10_000, accuracy: 0.001)
        XCTAssertNil(t.byWindow[1])
        XCTAssertEqual(t.desktopPoints, 0)
    }

    func testRectSplitsAcrossTwoWindows() {
        let left = win(1, 0, 0, 0, 160, 160)
        let right = win(2, 1, 160, 0, 160, 160)
        // Pixels 20...60 in x are points 80...240. The cut at 160 is on the 16 point grid.
        let t = DirtyRectMapper(windows: [left, right]).tally(capture([[CGRect(x: 20, y: 0, width: 40, height: 10)]]))
        XCTAssertEqual(t.byWindow[1]?.changedPoints ?? 0, 3_200, accuracy: 0.001)
        XCTAssertEqual(t.byWindow[2]?.changedPoints ?? 0, 3_200, accuracy: 0.001)
    }

    func testRectOutsideWindowsIsDesktop() {
        let t = DirtyRectMapper(windows: [win(1, 0, 0, 0, 100, 100)])
            .tally(capture([[CGRect(x: 100, y: 100, width: 10, height: 10)]]))
        XCTAssertTrue(t.byWindow.isEmpty)
        XCTAssertEqual(t.desktopPoints, 1_600, accuracy: 0.001)
        XCTAssertEqual(t.changedFrames, 1)
    }

    func testScalesCapturePixelsToPoints() {
        let t = DirtyRectMapper(windows: [win(1, 0, 0, 0, 1_600, 1_000)])
            .tally(capture([[CGRect(x: 0, y: 0, width: 10, height: 10)]]))
        XCTAssertEqual(t.byWindow[1]?.changedPoints ?? 0, 1_600, accuracy: 0.001)
    }

    func testDisplayOriginOffset() {
        let atOrigin = win(1, 0, 0, 0, 40, 40)
        let shifted = win(2, 1, 100, 50, 40, 40)
        let t = DirtyRectMapper(windows: [atOrigin, shifted])
            .tally(capture([[CGRect(x: 0, y: 0, width: 10, height: 10)]], origin: CGPoint(x: 100, y: 50)))
        XCTAssertNil(t.byWindow[1])
        XCTAssertEqual(t.byWindow[2]?.changedPoints ?? 0, 1_600, accuracy: 0.001)
    }

    func testFpsAndChangedPct() {
        let w = win(1, 0, 0, 0, 160, 160)
        let half = CGRect(x: 0, y: 0, width: 20, height: 40)
        let frames: [[CGRect]] = (0..<60).map { $0 < 30 ? [half] : [] }
        let t = DirtyRectMapper(windows: [w]).tally(capture(frames))
        let a = t.byWindow[1]!
        XCTAssertEqual(a.framesChanged, 30)
        XCTAssertEqual(a.fps(duration: t.duration), 15, accuracy: 0.001)
        XCTAssertEqual(a.changedPct(frames: a.framesChanged), 50, accuracy: 0.001)
        XCTAssertEqual(a.pointsPerSec(duration: t.duration), 30 * 12_800 / 2, accuracy: 0.001)
        XCTAssertEqual(t.frameCount, 60)
        XCTAssertEqual(t.changedFrames, 30)
        XCTAssertEqual(t.framesPerSec, 15, accuracy: 0.001)
        // 384 000 points, 4 pixels each, over 2 s.
        XCTAssertEqual(t.changedMpxPerSec, 0.768, accuracy: 0.0001)
    }

    func testOverlappingRectsDoNotExceedWindow() {
        let w = win(1, 0, 0, 0, 160, 160)
        let all = CGRect(x: 0, y: 0, width: 40, height: 40)
        let t = DirtyRectMapper(windows: [w]).tally(capture([[all, all]]))
        XCTAssertEqual(t.byWindow[1]?.changedPoints ?? 0, 25_600, accuracy: 0.001)
    }

    func testEmptyRectIsNotAChange() {
        let t = DirtyRectMapper(windows: []).tally(capture([[CGRect.zero]], frameCount: 5))
        XCTAssertEqual(t.changedFrames, 0)
    }

    func testIdleFramesAddNoChange() {
        let t = DirtyRectMapper(windows: []).tally(capture([], frameCount: 120))
        XCTAssertEqual(t.frameCount, 120)
        XCTAssertEqual(t.changedFrames, 0)
        XCTAssertEqual(t.totalPoints, 0)
    }
}
