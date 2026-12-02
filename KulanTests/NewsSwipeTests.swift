import XCTest
@testable import Kulan

// News stage 3, lane L4 (newsfeed SPEC 8.7, 10): swipe distances at W 375 / 390 / 414, resistance,
// edge assist, the release rule (both sides, fast right-side fling), the start decision, the
// velocity hand-off and the analytic spring. Pure maths, no views.
final class NewsSwipeTests: XCTestCase {

    private let acc: CGFloat = 0.001

    func testEdgeZone() {
        XCTAssertEqual(NewsSwipeMath.edgeZone(width: 390), 65, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.edgeZone(width: 375), 62.5, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.edgeZone(width: 414), 69, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.edgeZone(width: 100), 22, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.edgeZone(width: 1024), 80, accuracy: acc)
    }

    func testSideFromStart() {
        XCTAssertEqual(NewsSwipeMath.side(startX: 10, width: 390), .left)
        XCTAssertEqual(NewsSwipeMath.side(startX: 65, width: 390), .left)
        XCTAssertNil(NewsSwipeMath.side(startX: 66, width: 390))
        XCTAssertNil(NewsSwipeMath.side(startX: 195, width: 390))
        XCTAssertEqual(NewsSwipeMath.side(startX: 325, width: 390), .right)
        XCTAssertEqual(NewsSwipeMath.side(startX: 389, width: 390), .right)
    }

    func testDistances() {
        XCTAssertEqual(NewsSwipeMath.openDistance, 70, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.confirmDistance(width: 390), 204.75, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.armedDistance(width: 390), 292.5, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.confirmDistance(width: 375), 196.875, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.armedDistance(width: 375), 281.25, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.confirmDistance(width: 414), 217.35, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.armedDistance(width: 414), 310.5, accuracy: acc)
        // Narrow: open + 20 wins; never wider than the row.
        XCTAssertEqual(NewsSwipeMath.confirmDistance(width: 150), 90, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.confirmDistance(width: 80), 80, accuracy: acc)
    }

    func testResistance() {
        let c: CGFloat = 204.75
        XCTAssertEqual(NewsSwipeMath.resisted(100, confirm: c), 100, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.resisted(c, confirm: c), c, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.resisted(c + 100, confirm: c), c + pow(100, 0.7), accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.resisted(-32, confirm: c), -pow(32, 0.7), accuracy: acc)
        XCTAssertLessThan(NewsSwipeMath.resisted(c + 100, confirm: c), c + 100)
    }

    func testEdgeAssistNumbers() {
        XCTAssertEqual(NewsSwipeMath.edgeAssistFraction(velocity: 0, width: 390), 0.66, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.edgeAssistFraction(velocity: 1875, width: 390), 0.75, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.edgeAssistFraction(velocity: -9000, width: 390), 0.8, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.edgeAssistFraction(velocity: 0, width: 414), 0.5, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.edgeAssistFraction(velocity: 9000, width: 414), 0.75, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.edgeAssistZone(width: 375), 75, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.edgeAssistZone(width: 390), 50, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.edgeAssistZone(width: 414), 90, accuracy: acc)
    }

    func testArming() {
        let w: CGFloat = 390
        // Past confirm anywhere.
        XCTAssertTrue(NewsSwipeMath.isArmed(distance: 210, fingerX: 200, velocity: 0, side: .left, width: w))
        // Edge assist: 0.66 * 204.75 = 135.1; finger within 50 pt of the far (right) edge.
        XCTAssertTrue(NewsSwipeMath.isArmed(distance: 140, fingerX: 345, velocity: 0, side: .left, width: w))
        XCTAssertFalse(NewsSwipeMath.isArmed(distance: 140, fingerX: 300, velocity: 0, side: .left, width: w))
        XCTAssertFalse(NewsSwipeMath.isArmed(distance: 130, fingerX: 345, velocity: 0, side: .left, width: w))
        // Right side: the far edge is the left one.
        XCTAssertTrue(NewsSwipeMath.isArmed(distance: 140, fingerX: 45, velocity: 0, side: .right, width: w))
        XCTAssertFalse(NewsSwipeMath.isArmed(distance: 140, fingerX: 345, velocity: 0, side: .right, width: w))
    }

    func testDragTargetJumpsByArmedAdvance() {
        let w: CGFloat = 390
        XCTAssertEqual(NewsSwipeMath.dragTarget(distance: 100, armed: false, width: w), 100, accuracy: acc)
        let c = NewsSwipeMath.confirmDistance(width: w)
        XCTAssertEqual(NewsSwipeMath.dragTarget(distance: c, armed: true, width: w), 292.5, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.dragTarget(distance: c + 50, armed: true, width: w),
                       292.5 + pow(50, 0.7), accuracy: acc)
    }

    func testReleaseRule() {
        XCTAssertEqual(NewsSwipeMath.release(distance: 10, velocity: 0, armed: true), .perform)
        XCTAssertEqual(NewsSwipeMath.release(distance: 10, velocity: 60, armed: false), .open)
        XCTAssertEqual(NewsSwipeMath.release(distance: 60, velocity: -60, armed: false), .close)
        XCTAssertEqual(NewsSwipeMath.release(distance: 36, velocity: 0, armed: false), .open)
        XCTAssertEqual(NewsSwipeMath.release(distance: 35, velocity: 0, armed: false), .close)
        XCTAssertEqual(NewsSwipeMath.release(distance: 36, velocity: 50, armed: false), .open)
        XCTAssertEqual(NewsSwipeMath.release(distance: 34, velocity: -50, armed: false), .close)
    }

    /// A fast opening fling on the RIGHT side: raw velocity is negative (finger moving left), times
    /// the side's sign (-1) it is positive, so it opens.
    func testRightSideFlingOpens() {
        let side = NewsSwipeSide.right
        let rawVelocity: CGFloat = -800
        let rawTranslation: CGFloat = -20
        let d = rawTranslation * side.sign
        let v = rawVelocity * side.sign
        XCTAssertEqual(NewsSwipeMath.release(distance: d, velocity: v, armed: false), .open)
        // And a fling back to the right closes it.
        XCTAssertEqual(NewsSwipeMath.release(distance: 50, velocity: 800 * side.sign, armed: false), .close)
    }

    func testStartDecision() {
        XCTAssertNil(NewsSwipeMath.startDecision(dx: 10, dy: 2))
        XCTAssertEqual(NewsSwipeMath.startDecision(dx: 25, dy: 3), true)
        XCTAssertEqual(NewsSwipeMath.startDecision(dx: -25, dy: 3), true)
        XCTAssertEqual(NewsSwipeMath.startDecision(dx: 3, dy: 11), false)
        XCTAssertEqual(NewsSwipeMath.startDecision(dx: 18, dy: 18), false)
    }

    func testVelocityTransfer() {
        XCTAssertEqual(NewsSwipeMath.transferredVelocity(500, remaining: 50), 500, accuracy: acc)
        // Capped at 100 x remaining.
        XCTAssertEqual(NewsSwipeMath.transferredVelocity(9000, remaining: 50), 5000, accuracy: acc)
        // Away from the target: nothing carried.
        XCTAssertEqual(NewsSwipeMath.transferredVelocity(-500, remaining: 50), 0, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.transferredVelocity(-500, remaining: -50), -500, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.transferredVelocity(500, remaining: 0), 0, accuracy: acc)
    }

    func testButtonProgressAndCorner() {
        XCTAssertEqual(NewsSwipeMath.buttonProgress(10), 0, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.buttonProgress(40), 0.5, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.buttonProgress(200), 1, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.surfaceCorner(height: 98, progress: 1), 26, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.surfaceCorner(height: 40, progress: 1), 20, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.surfaceCorner(height: 98, progress: 0.5), 13, accuracy: acc)
    }

    func testCriticalSpringSettlesWithoutOvershoot() {
        var s = NewsSwipeSpring(value: 0, target: 100, response: 0.5, damping: 1.0)
        var maxValue: CGFloat = 0
        for _ in 0..<120 { s.step(1.0 / 60.0); maxValue = max(maxValue, s.value) }
        XCTAssertEqual(s.value, 100, accuracy: 0.05)
        XCTAssertLessThanOrEqual(maxValue, 100.0001)
    }

    func testUnderdampedSpringOvershootsThenSettles() {
        var s = NewsSwipeSpring(value: 0, target: 1, response: 0.5, damping: 0.7)
        var maxValue: CGFloat = 0
        for _ in 0..<180 { s.step(1.0 / 60.0); maxValue = max(maxValue, s.value) }
        XCTAssertGreaterThan(maxValue, 1)
        XCTAssertEqual(s.value, 1, accuracy: 0.01)
    }

    func testSpringStepIsFrameRateIndependent() {
        var a = NewsSwipeSpring(value: 0, target: 70, response: 0.66, damping: 0.95)
        var b = a
        for _ in 0..<30 { a.step(1.0 / 60.0) }
        for _ in 0..<60 { b.step(1.0 / 120.0) }
        XCTAssertEqual(a.value, b.value, accuracy: 0.01)
    }
    // MARK: - Interests block wrap (8.4) and the hidden panel timings (6.4)

    func testInterestsWrapCentresEachLine() {
        // 343 wide (W 375 - 32): 100 + 6 + 100 + 6 + 100 = 312 fits; the fourth chip wraps.
        let laid = NewsInterestsLayout.layout(widths: [100, 100, 100, 80], maxWidth: 343)
        XCTAssertEqual(laid.lines, 2)
        XCTAssertEqual(laid.frames[0].minX, (343 - 312) / 2, accuracy: acc)
        XCTAssertEqual(laid.frames[1].minX, laid.frames[0].maxX + 6, accuracy: acc)
        XCTAssertEqual(laid.frames[3].minY, 36, accuracy: acc)
        XCTAssertEqual(laid.frames[3].minX, (343 - 80) / 2, accuracy: acc)
        XCTAssertEqual(NewsInterestsLayout.height(lines: 2), 10 + 20 + 11 + 30 + 6 + 30 + 12, accuracy: acc)
        XCTAssertEqual(NewsInterestsLayout.height(lines: 1), 83, accuracy: acc)
        // A chip wider than the line is capped to it.
        let wide = NewsInterestsLayout.layout(widths: [500], maxWidth: 343)
        XCTAssertEqual(wide.frames[0].width, 343, accuracy: acc)
        XCTAssertEqual(NewsInterestsLayout.layout(widths: [], maxWidth: 343).lines, 0)
    }

    /// Stage 5 (ANIMATIONS 11.3): the armed button widens from 50 to the revealed gap less 10 a side.
    func testButtonWidens() {
        XCTAssertEqual(NewsSwipeMath.widenedWidth(reveal: 292.5, progress: 0), 50, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.widenedWidth(reveal: 292.5, progress: 1), 272.5, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.widenedWidth(reveal: 292.5, progress: 0.5), 161.25, accuracy: acc)
        // Never under 50, and a spring overshoot past 1 is clamped.
        XCTAssertEqual(NewsSwipeMath.widenedWidth(reveal: 40, progress: 1), 50, accuracy: acc)
        XCTAssertEqual(NewsSwipeMath.widenedWidth(reveal: 292.5, progress: 1.2), 272.5, accuracy: acc)
    }

    /// Stage 5 (ANIMATIONS 17.1-17.3): the island's glyph curves.
    @MainActor func testIslandGlyphCurves() {
        let out = NewsChannelIsland.outgoing(0.5)
        XCTAssertEqual(out.dy, -4, accuracy: acc)
        XCTAssertEqual(out.alpha, 0.3, accuracy: 0.0001)
        XCTAssertEqual(NewsChannelIsland.outgoing(1).alpha, 0, accuracy: 0.0001)
        let inEnd = NewsChannelIsland.incoming(1)
        XCTAssertEqual(inEnd.dy, 0, accuracy: acc)
        XCTAssertEqual(inEnd.alpha, 1, accuracy: 0.0001)
        XCTAssertEqual(NewsChannelIsland.incoming(0).dy, 16, accuracy: acc)
        // backOut 1.7 overshoots: the glyph goes a little above its place before settling.
        XCTAssertLessThan(NewsChannelIsland.incoming(0.8).dy, 0)
        // The wave: the first glyph leads, the last starts at p = 0.55 / 1.55.
        XCTAssertEqual(NewsChannelIsland.local(0.5, index: 0, count: 10), 0.775, accuracy: 0.0001)
        XCTAssertEqual(NewsChannelIsland.local(0.3, index: 9, count: 10), 0, accuracy: 0.0001)
    }

    @MainActor func testHiddenPanelTimings() {
        XCTAssertEqual(NewsHiddenMotion.channelRowFadeStart(index: 0), 0.45, accuracy: 0.0001)
        XCTAssertEqual(NewsHiddenMotion.channelRowFadeStart(index: 3), 0.81, accuracy: 0.0001)
        XCTAssertEqual(NewsHiddenMotion.panelLeaveDelay(otherRows: 0), 1.7, accuracy: 0.0001)
        XCTAssertEqual(NewsHiddenMotion.panelLeaveDelay(otherRows: 6), 1.77, accuracy: 0.0001)
        XCTAssertEqual(NewsHiddenMotion.undoReturnDelay, 0.24, accuracy: 0.0001)
        XCTAssertEqual(NewsHiddenPanelView.panelHeight, 192, accuracy: 0.0001)
    }
}
