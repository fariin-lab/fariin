import XCTest
import UIKit
@testable import Kulan

// News list geometry (newsfeed SPEC 8.2, 8.4, 8.5; stage 1): compact row heights and header maths,
// age strings, compact text, skeleton shapes, status rows, pull-to-refresh maths, and the layout's
// stacking. Pure logic, plus one collection view laid out off screen.
final class NewsLayoutTests: XCTestCase {

    // MARK: Fixtures

    private func post(text: String = "", summary: String = "Photo", media: Int = 0, verified: Bool = false,
                      ms: Int64 = 1_700_000_000_000) -> NewsPost {
        let m = (0..<media).map { i in
            NewsMedia(ref: "r2:chat/c1/f\(i).jpg", url: nil, exp: nil, thumbRef: nil, thumbUrl: nil, w: 800, h: 600,
                      kind: .photo, durationSec: nil)
        }
        return NewsPost(id: "post-c1-m1", pos: NewsPosition(ms: ms, cid: "c1", mid: "m1"), postSeq: 1,
                        channel: NewsChannelRef(cid: "c1", title: "Channel", photoRef: nil, photoUrl: nil,
                                                verified: verified, colorIndex: nil),
                        type: media > 0 ? .photo : .text, text: text, truncated: false, links: [], summary: summary,
                        media: m, card: nil, forwardedFrom: nil, views: 0, edited: false, rec: nil)
    }

    // MARK: Row heights (8.2)

    // Stage 2: the views line (4 gap + 18) sits under the text, so every compact row is 22 taller.
    func testCompactHeightsByLineCount() {
        XCTAssertEqual(NewsRowMetrics.compactHeight(lines: 1, hasThumb: false), 80)
        XCTAssertEqual(NewsRowMetrics.compactHeight(lines: 2, hasThumb: false), 100)
        XCTAssertEqual(NewsRowMetrics.compactHeight(lines: 3, hasThumb: false), 120)
    }

    func testCompactHeightClampsLines() {
        XCTAssertEqual(NewsRowMetrics.compactHeight(lines: 0, hasThumb: false), 80)
        XCTAssertEqual(NewsRowMetrics.compactHeight(lines: 7, hasThumb: false), 120)
    }

    func testThumbnailRowIsAtLeast98() {
        XCTAssertEqual(NewsRowMetrics.compactHeight(lines: 1, hasThumb: true), 98)
        XCTAssertEqual(NewsRowMetrics.compactHeight(lines: 2, hasThumb: true), 100)
        XCTAssertEqual(NewsRowMetrics.compactHeight(lines: 3, hasThumb: true), 120)
    }

    func testViewsLineSitsUnderTheText() {
        XCTAssertEqual(NewsRowMetrics.viewsFrame(width: 393, hasThumb: false, lines: 1),
                       CGRect(x: 16, y: 55, width: 361, height: 18))
        XCTAssertEqual(NewsRowMetrics.viewsFrame(width: 393, hasThumb: true, lines: 3),
                       CGRect(x: 16, y: 95, width: 263, height: 18))
        // The line ends 7 pt above the row's bottom.
        XCTAssertEqual(NewsRowMetrics.viewsFrame(width: 393, hasThumb: false, lines: 2).maxY + 7,
                       NewsRowMetrics.compactHeight(lines: 2, hasThumb: false))
    }

    func testUnreadDotSitsLeftOfTheAvatarOnTheHeaderLine() {
        let d = NewsRowMetrics.unreadDotFrame()
        XCTAssertEqual(d.size, CGSize(width: 6, height: 6))
        XCTAssertEqual(d.midY, NewsRowMetrics.headerCenterY)
        XCTAssertLessThan(d.maxX, NewsRowMetrics.side)
    }

    func testTextWidthWithAndWithoutThumbnail() {
        XCTAssertEqual(NewsRowMetrics.textWidth(width: 393, hasThumb: false), 361)
        XCTAssertEqual(NewsRowMetrics.textWidth(width: 393, hasThumb: true), 263)
        XCTAssertEqual(NewsRowMetrics.textWidth(width: 375, hasThumb: true), 245)
    }

    func testThumbnailFrame() {
        XCTAssertEqual(NewsRowMetrics.thumbFrame(width: 393), CGRect(x: 295, y: 8, width: 82, height: 82))
    }

    // MARK: Header (8.2 [m17])

    func testNameMaxWidth() {
        XCTAssertEqual(NewsRowMetrics.nameMaxWidth(headerWidth: 361, ageWidth: 20, verified: false), 317)
        XCTAssertEqual(NewsRowMetrics.nameMaxWidth(headerWidth: 361, ageWidth: 20, verified: true), 297)
        XCTAssertEqual(NewsRowMetrics.nameMaxWidth(headerWidth: 10, ageWidth: 20, verified: true), 0)
    }

    func testHeaderPartsSitFourPointsApartOnTheCentreLine() {
        let h = NewsRowMetrics.header(width: 393, hasThumb: false, nameWidth: 80, ageWidth: 18, isVerified: true)
        XCTAssertEqual(h.avatar, CGRect(x: 16, y: 11, width: 16, height: 16))
        XCTAssertEqual(h.name.minX, 36)
        XCTAssertEqual(h.name.width, 80)
        XCTAssertEqual(h.name.midY, 19)
        XCTAssertEqual(h.verified, CGRect(x: 120, y: 11, width: 16, height: 16))
        XCTAssertEqual(h.age.minX, 140)
        XCTAssertEqual(h.age.midY, 19)
    }

    func testHeaderWithoutBadgePutsAgeAfterName() {
        let h = NewsRowMetrics.header(width: 393, hasThumb: true, nameWidth: 50, ageWidth: 18, isVerified: false)
        XCTAssertNil(h.verified)
        XCTAssertEqual(h.age.minX, 36 + 50 + 4)
    }

    func testLongNameTruncatesBeforeTheAge() {
        let h = NewsRowMetrics.header(width: 393, hasThumb: true, nameWidth: 1000, ageWidth: 20, isVerified: false)
        // header 263: 263 - 16 - 4 - 4 - 20 = 219
        XCTAssertEqual(h.name.width, 219)
        XCTAssertEqual(h.age.maxX, 16 + 263)
    }

    // MARK: Age (8.2 [m37])

    func testAgeStrings() {
        let now: Int64 = 1_700_000_000_000
        XCTAssertEqual(NewsAge.string(postMs: now, nowMs: now), "now")
        XCTAssertEqual(NewsAge.string(postMs: now - 999, nowMs: now), "now")
        XCTAssertEqual(NewsAge.string(postMs: now - 30_000, nowMs: now), "30s")
        XCTAssertEqual(NewsAge.string(postMs: now - 6 * 60_000, nowMs: now), "6m")
        XCTAssertEqual(NewsAge.string(postMs: now - 4 * 3_600_000, nowMs: now), "4h")
        XCTAssertEqual(NewsAge.string(postMs: now - 3 * 86_400_000, nowMs: now), "3d")
        XCTAssertEqual(NewsAge.string(postMs: now - 59_999, nowMs: now), "59s")
        XCTAssertEqual(NewsAge.string(postMs: now - 3_600_000, nowMs: now), "1h")
    }

    func testFutureTimestampsReadNow() {
        let now: Int64 = 1_700_000_000_000
        XCTAssertEqual(NewsAge.string(postMs: now + 5_000, nowMs: now), "now")
    }

    func testSkewMovesTheAge() {
        let post: Int64 = 1_700_000_000_000
        let deviceNow = post + 10_000
        // A device 50 s behind the server: the server-corrected age is a minute, not 10 s.
        XCTAssertEqual(NewsAge.string(postMs: post, nowMs: deviceNow), "10s")
        XCTAssertEqual(NewsAge.string(postMs: post, nowMs: deviceNow + 50_000), "1m")
    }

    func testAWeekOldPostShowsADate() {
        let now: Int64 = 1_700_000_000_000
        let s = NewsAge.string(postMs: now - 8 * 86_400_000, nowMs: now)
        XCTAssertFalse(s.isEmpty)
        XCTAssertFalse(s.hasSuffix("d"))
        XCTAssertNotEqual(s, "now")
    }

    func testVideoDurationLabel() {
        XCTAssertEqual(NewsRowMetrics.durationLabel(12), "0:12")
        XCTAssertEqual(NewsRowMetrics.durationLabel(65), "1:05")
        XCTAssertEqual(NewsRowMetrics.durationLabel(3723), "1:02:03")
        XCTAssertEqual(NewsRowMetrics.durationLabel(-3), "0:00")
    }

    // MARK: Compact text (8.2 [m41])

    func testNewlinesBecomeSingleSpaces() {
        XCTAssertEqual(NewsCompactText.flatten("a\n\nb  c \n"), "a b c")
        XCTAssertEqual(NewsCompactText.flatten("\n  lead"), "lead")
    }

    func testEmptyTextShowsTheSummary() {
        XCTAssertEqual(NewsCompactText.display(post(text: "", summary: "Photo")), "Photo")
        XCTAssertEqual(NewsCompactText.display(post(text: " \n ", summary: "Poll: Best?")), "Poll: Best?")
        XCTAssertEqual(NewsCompactText.display(post(text: "Hello\nworld")), "Hello world")
    }

    func testBaseDirectionFollowsTheFirstStrongLetter() {
        XCTAssertTrue(NewsCompactText.isRightToLeft("مرحبا بالعالم"))
        XCTAssertTrue(NewsCompactText.isRightToLeft("123 שלום"))
        XCTAssertFalse(NewsCompactText.isRightToLeft("Hello مرحبا"))
        XCTAssertFalse(NewsCompactText.isRightToLeft("Warar cusub"))
        XCTAssertFalse(NewsCompactText.isRightToLeft(""))
    }

    func testLineCountIsCappedAtThree() {
        XCTAssertEqual(NewsCompactText.lineCount("Hi", width: 361), 1)
        XCTAssertEqual(NewsCompactText.lineCount("", width: 361), 1)
        let long = String(repeating: "Wararka maanta waa kuwan. ", count: 40)
        XCTAssertEqual(NewsCompactText.lineCount(long, width: 263), 3)
    }

    func testTwoLineTextMeasuresTwoLines() {
        // About 1.5 lines of text at the thumbnail width.
        let text = String(repeating: "word ", count: 14)
        let one = NewsCompactText.lineCount("word", width: 263)
        let two = NewsCompactText.lineCount(text, width: 263)
        XCTAssertEqual(one, 1)
        XCTAssertGreaterThanOrEqual(two, 2)
    }

    // MARK: Skeleton (8.4)

    func testSkeletonTextBarWidths() {
        XCTAssertEqual(NewsSkeletonMetrics.textBarWidths(index: 0, width: 300), [300, 279, 168])
        XCTAssertEqual(NewsSkeletonMetrics.textBarWidths(index: 1, width: 300), [300, 279, 216])
        XCTAssertEqual(NewsSkeletonMetrics.textBarWidths(index: 7, width: 300), [300, 279, 168])
    }

    func testSkeletonThumbnailEveryRowButEveryThird() {
        XCTAssertFalse(NewsSkeletonMetrics.hasThumb(index: 0))
        XCTAssertTrue(NewsSkeletonMetrics.hasThumb(index: 1))
        XCTAssertTrue(NewsSkeletonMetrics.hasThumb(index: 2))
        XCTAssertFalse(NewsSkeletonMetrics.hasThumb(index: 3))
    }

    func testSkeletonShapes() {
        let noThumb = NewsSkeletonMetrics.shapes(index: 0, width: 393)
        let thumb = NewsSkeletonMetrics.shapes(index: 1, width: 393)
        XCTAssertEqual(noThumb.count, 6)   // avatar, name, age, 3 text bars
        XCTAssertEqual(thumb.count, 7)
        XCTAssertEqual(noThumb[0].rect, CGRect(x: 16, y: 11, width: 16, height: 16))
        XCTAssertEqual(noThumb[2].rect.size, CGSize(width: 24, height: 9))
        // Text bars 11 tall, centred in the 20 pt lines from y 31.
        XCTAssertEqual(noThumb[3].rect.minY, 35.5)
        XCTAssertEqual(noThumb[3].rect.height, 11)
        XCTAssertEqual(noThumb[5].rect.minY, 75.5)
        XCTAssertEqual(thumb[6].rect, NewsRowMetrics.thumbFrame(width: 393))
        XCTAssertEqual(NewsSkeletonMetrics.rowHeight, 120)
    }

    // MARK: Status rows (8.4)

    func testStatusRowCopyAndButtons() {
        XCTAssertEqual(NewsStatusMetrics.text(.emptyAdded), "Posts from your channels appear here")
        XCTAssertNil(NewsStatusMetrics.button(.emptyAdded))
        XCTAssertEqual(NewsStatusMetrics.text(.error), "Couldn't load posts")
        XCTAssertEqual(NewsStatusMetrics.button(.error), "Retry")
        XCTAssertEqual(NewsStatusMetrics.text(.loadMoreFailed), "Couldn't load more posts")
        XCTAssertEqual(NewsStatusMetrics.button(.loadMoreFailed), "Retry")
    }

    func testStatusRowHeights() {
        let textH = NewsStatusMetrics.textHeight(NewsStatusMetrics.text(.emptyAdded), width: 393)
        XCTAssertGreaterThan(textH, 0)
        XCTAssertEqual(NewsStatusMetrics.height(.emptyAdded, width: 393), 32 + textH + 32)
        let errH = NewsStatusMetrics.textHeight(NewsStatusMetrics.text(.error), width: 393)
        XCTAssertEqual(NewsStatusMetrics.height(.error, width: 393), 32 + errH + 12 + 22 + 32)
    }

    // MARK: Pull to refresh (8.5, ANIMATIONS 5)

    func testPullGap() {
        XCTAssertEqual(NewsPullMath.gap(offsetY: -150, restingTop: 150), 0)
        XCTAssertEqual(NewsPullMath.gap(offsetY: -226, restingTop: 150), 76)
        XCTAssertEqual(NewsPullMath.gap(offsetY: 40, restingTop: 150), 0)
    }

    func testDropGrowsOutQuadOver56() {
        XCTAssertEqual(NewsPullMath.diameter(gap: 0), 10)
        XCTAssertEqual(NewsPullMath.diameter(gap: 28), 35.5, accuracy: 0.001)
        XCTAssertEqual(NewsPullMath.diameter(gap: 56), 44)
        XCTAssertEqual(NewsPullMath.diameter(gap: 200), 44)
    }

    func testDropTravel() {
        XCTAssertEqual(NewsPullMath.top(gap: 0, diameter: 10), -10)
        XCTAssertEqual(NewsPullMath.top(gap: 76, diameter: 44), 8)
        XCTAssertEqual(NewsPullMath.top(gap: 176, diameter: 44), 53, accuracy: 0.001)
    }

    func testDropIconFade() {
        XCTAssertEqual(NewsPullMath.iconAlpha(gap: 0), 0)
        XCTAssertEqual(NewsPullMath.iconAlpha(gap: 76 * 0.12), 0, accuracy: 0.0001)
        XCTAssertEqual(NewsPullMath.iconAlpha(gap: 76 * 0.45), 1, accuracy: 0.0001)
        XCTAssertEqual(NewsPullMath.iconAlpha(gap: 300), 1)
    }

    func testDropIconPlaysWithThePull() {
        // ANIMATIONS 5.3: smooth(ramp(p, 0.3, 1)), p = g / 76.
        XCTAssertEqual(NewsPullMath.iconProgress(gap: 0), 0)
        XCTAssertEqual(NewsPullMath.iconProgress(gap: 76 * 0.3), 0, accuracy: 0.0001)
        XCTAssertEqual(NewsPullMath.iconProgress(gap: 76 * 0.65), 0.5, accuracy: 0.0001)
        XCTAssertEqual(NewsPullMath.iconProgress(gap: 76), 1, accuracy: 0.0001)
        XCTAssertEqual(NewsPullMath.arcLength(progress: 0), 0.08, accuracy: 0.0001)
        XCTAssertEqual(NewsPullMath.arcLength(progress: 1), 0.72, accuracy: 0.0001)
        XCTAssertEqual(NewsPullMath.arcTurn(progress: 2), .pi, accuracy: 0.0001)
    }

    func testRetractIsSmoothstepOverPointThree() {
        XCTAssertEqual(NewsPullMath.retractProgress(0), 0)
        XCTAssertEqual(NewsPullMath.retractProgress(0.15), 0.5, accuracy: 0.0001)
        XCTAssertEqual(NewsPullMath.retractProgress(0.3), 1)
        XCTAssertEqual(NewsPullMath.retractProgress(1), 1)
    }

    func testSmoothstep() {
        XCTAssertEqual(NewsPullMath.smoothstep(0), 0)
        XCTAssertEqual(NewsPullMath.smoothstep(0.5), 0.5, accuracy: 0.0001)
        XCTAssertEqual(NewsPullMath.smoothstep(1), 1)
        XCTAssertEqual(NewsPullMath.smoothstep(2), 1)
    }

    func testDropRestsCentredInTheHold() {
        // 8 pt down, 44 tall, inside the 60 pt hold: 8 above and 8 below.
        XCTAssertEqual(NewsPullMath.restTop * 2 + NewsPullMath.dropDiameter, NewsPullMath.hold)
    }

    // MARK: Pull rules (refresh check 2026-12-03)

    func testHoldAtLiftNeverMoreThanThePull() {
        XCTAssertEqual(NewsPullMath.holdAtLift(gap: 0), 0)
        XCTAssertEqual(NewsPullMath.holdAtLift(gap: 0.4), 0)
        XCTAssertEqual(NewsPullMath.holdAtLift(gap: 30), 30)
        XCTAssertEqual(NewsPullMath.holdAtLift(gap: 60), 60)
        XCTAssertEqual(NewsPullMath.holdAtLift(gap: 140), 60)
    }

    func testPullAllowedOnlyOnAnOpenFeedWithoutSearch() {
        XCTAssertTrue(NewsPullGate.allowed(isFeed: true, shutterRunning: false, postCount: 3, fieldOpen: true,
                                           searchLive: false))
        // B1: the search field focused (no text yet) keeps the pull off.
        XCTAssertFalse(NewsPullGate.allowed(isFeed: true, shutterRunning: false, postCount: 3, fieldOpen: true,
                                            searchLive: true))
        XCTAssertFalse(NewsPullGate.allowed(isFeed: false, shutterRunning: false, postCount: 3, fieldOpen: true,
                                            searchLive: false))
        XCTAssertFalse(NewsPullGate.allowed(isFeed: true, shutterRunning: true, postCount: 3, fieldOpen: true,
                                            searchLive: false))
        XCTAssertFalse(NewsPullGate.allowed(isFeed: true, shutterRunning: false, postCount: 0, fieldOpen: true,
                                            searchLive: false))
        XCTAssertFalse(NewsPullGate.allowed(isFeed: true, shutterRunning: false, postCount: 3, fieldOpen: false,
                                            searchLive: false))
    }

    func testOneRefreshPerTouch() {
        var gate = NewsPullGate()
        XCTAssertFalse(gate.mayStart(fingerDown: true, gap: 75, revealPending: false))
        XCTAssertTrue(gate.mayStart(fingerDown: true, gap: 76, revealPending: false))
        XCTAssertFalse(gate.mayStart(fingerDown: false, gap: 90, revealPending: false))
        XCTAssertFalse(gate.mayStart(fingerDown: true, gap: 90, revealPending: true))
        gate.started()
        XCTAssertFalse(gate.mayStart(fingerDown: true, gap: 90, revealPending: false))
        gate.lifted()
        XCTAssertTrue(gate.mayStart(fingerDown: true, gap: 90, revealPending: false))
    }

    func testTouchBegunWhilePullIsOutNeedsALift() {
        // B9: the first pull's lift came, a new touch began while it was loading; when it ends, the
        // same touch must not start a second refresh.
        var gate = NewsPullGate()
        gate.started()
        gate.lifted()
        gate.dragBegan(pullOut: true)
        XCTAssertFalse(gate.mayStart(fingerDown: true, gap: 120, revealPending: false))
        gate.lifted()
        gate.dragBegan(pullOut: false)
        XCTAssertTrue(gate.mayStart(fingerDown: true, gap: 120, revealPending: false))
    }

    @MainActor func testInsertWaitNumbersAreTheMotionOnes() {
        XCTAssertEqual(NewsInsertWait.rest, NewsMotion.insertWait)
        XCTAssertEqual(NewsInsertWait.fallback, NewsMotion.insertFallback)
        XCTAssertEqual(NewsPullGate.deadline, 12)
        XCTAssertGreaterThan(NewsPullGate.deadline, NewsMotion.minLoading)
    }

    func testInsertWaitRestsThenGoes() {
        let w = NewsInsertWait(now: 10)
        XCTAssertFalse(w.ready(now: 10.2, atRest: true))
        XCTAssertTrue(w.ready(now: 10.38, atRest: true))
        XCTAssertEqual(w.nextCheck(now: 10), 0.38, accuracy: 0.0001)
    }

    func testInsertWaitLiftRestartsTheRest() {
        var w = NewsInsertWait(now: 10)
        // A finger down at 0.38 s: not yet.
        XCTAssertFalse(w.ready(now: 10.38, atRest: false))
        // It lifts at 0.5 s: the rest counts from there (in at 0.88 s, just before the 0.9 s fallback).
        w.cameToRest(now: 10.5)
        XCTAssertFalse(w.ready(now: 10.7, atRest: true))
        XCTAssertEqual(w.nextCheck(now: 10.7), 0.18, accuracy: 0.0001)
        // A lift at 0.2 s: in at 0.58 s.
        var v = NewsInsertWait(now: 10)
        v.cameToRest(now: 10.2)
        XCTAssertFalse(v.ready(now: 10.5, atRest: true))
        XCTAssertTrue(v.ready(now: 10.58, atRest: true))
    }

    func testInsertWaitFallbackIgnoresTheFinger() {
        var w = NewsInsertWait(now: 10)
        w.cameToRest(now: 10.6)
        XCTAssertFalse(w.ready(now: 10.89, atRest: false))
        XCTAssertTrue(w.ready(now: 10.9, atRest: false))
        // Not at rest after the rest time: the next look is the fallback.
        let v = NewsInsertWait(now: 10)
        XCTAssertEqual(v.nextCheck(now: 10.5), 0.4, accuracy: 0.0001)
        XCTAssertEqual(v.nextCheck(now: 11), 0)
    }

    // MARK: Layout stacking (8.5)

    private final class Source: NSObject, UICollectionViewDataSource {
        let count: Int
        init(count: Int) { self.count = count }
        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { count }
        func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            collectionView.dequeueReusableCell(withReuseIdentifier: "c", for: indexPath)
        }
    }

    @MainActor
    func testLayoutStacksExactHeightsUnderTheTopContent() {
        let layout = NewsFeedLayout()
        let heights: [CGFloat] = [58, 98, 78]
        layout.heightForItem = { heights[$0.item] }
        layout.topHeight = 100
        let cv = UICollectionView(frame: CGRect(x: 0, y: 0, width: 393, height: 800), collectionViewLayout: layout)
        cv.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "c")
        let source = Source(count: 3)
        cv.dataSource = source
        cv.layoutIfNeeded()
        XCTAssertEqual(layout.feedTop, 100)
        XCTAssertEqual(layout.frame(at: IndexPath(item: 0, section: 0)), CGRect(x: 0, y: 100, width: 393, height: 58))
        XCTAssertEqual(layout.frame(at: IndexPath(item: 1, section: 0)), CGRect(x: 0, y: 158, width: 393, height: 98))
        XCTAssertEqual(layout.frame(at: IndexPath(item: 2, section: 0)), CGRect(x: 0, y: 256, width: 393, height: 78))
        XCTAssertEqual(layout.collectionViewContentSize.height, 334)
        let hits = layout.layoutAttributesForElements(in: CGRect(x: 0, y: 170, width: 393, height: 10)) ?? []
        XCTAssertEqual(hits.map(\.indexPath.item), [1])
        withExtendedLifetime(source) {}
    }

    @MainActor
    func testFeedStartsRightUnderTheTopContent() {
        // The page's top content carries its own 8 pt gap; the list adds none.
        let layout = NewsFeedLayout()
        XCTAssertEqual(layout.feedTop, 0)
        layout.topHeight = 8
        XCTAssertEqual(layout.feedTop, 8)
    }

    @MainActor
    func testLayoutFrameByItemMatchesTheSearch() {
        let layout = NewsFeedLayout()
        let heights: [CGFloat] = [80, 120, 28, 98]
        layout.heightForItem = { heights[$0.item] }
        layout.topHeight = 40
        let cv = UICollectionView(frame: CGRect(x: 0, y: 0, width: 393, height: 800), collectionViewLayout: layout)
        cv.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "c")
        let source = Source(count: 4)
        cv.dataSource = source
        cv.layoutIfNeeded()
        for i in 0..<4 {
            XCTAssertEqual(layout.frame(atItem: i), layout.frame(at: IndexPath(item: i, section: 0)))
        }
        XCTAssertEqual(layout.frame(atItem: 2), CGRect(x: 0, y: 240, width: 393, height: 28))
        XCTAssertNil(layout.frame(atItem: 4))
        XCTAssertNil(layout.frame(atItem: -1))
        withExtendedLifetime(source) {}
    }

    // MARK: Views line (stage 2, owner pick "Views C")

    func testShortCounts() {
        XCTAssertEqual(NewsCount.short(0), "0")
        XCTAssertEqual(NewsCount.short(-5), "0")
        XCTAssertEqual(NewsCount.short(980), "980")
        XCTAssertEqual(NewsCount.short(1000), "1K")
        XCTAssertEqual(NewsCount.short(1250), "1.2K")
        XCTAssertEqual(NewsCount.short(12_400), "12.4K")
        XCTAssertEqual(NewsCount.short(99_999), "99.9K")
        XCTAssertEqual(NewsCount.short(123_456), "123K")
        XCTAssertEqual(NewsCount.short(1_500_000), "1.5M")
        XCTAssertEqual(NewsCount.short(2_000_000), "2M")
    }

    func testViewsLineDrawsOnlyTextReactions() {
        let fire = NewsReactionPick.forViewsLine(NewsTopReaction(emoji: "\u{1F525}", count: 88, total: 90))
        XCTAssertEqual(fire?.emoji, "\u{1F525}")
        XCTAssertEqual(fire?.count, 88)
        XCTAssertNil(NewsReactionPick.forViewsLine(nil))
        XCTAssertNil(NewsReactionPick.forViewsLine(NewsTopReaction(emoji: "ce_1", count: 9, total: 9)))
        XCTAssertNil(NewsReactionPick.forViewsLine(NewsTopReaction(emoji: "cu_abc", count: 12, total: 12)))
        XCTAssertNil(NewsReactionPick.forViewsLine(NewsTopReaction(emoji: "\u{1F44D}", count: 0, total: 0)))
    }

    func testViewsLineIsSpoken() {
        XCTAssertEqual(NewsViewsLineMetrics.spoken(views: 1, reaction: nil), "1 view")
        XCTAssertEqual(NewsViewsLineMetrics.spoken(views: 12_400, reaction: ("\u{1F525}", 88)), "12.4K views, \u{1F525} 88")
    }

    // MARK: Read mark, divider, pill (6.2, 6.3)

    private func entries(_ ms: [Int64]) -> [NewsPost] {
        ms.enumerated().map { i, t in
            NewsPost(id: "post-c\(i)-m\(i)", pos: NewsPosition(ms: t, cid: "c\(i)", mid: "m\(i)"), postSeq: i,
                     channel: NewsChannelRef(cid: "c\(i)", title: "C\(i)", photoRef: nil, photoUrl: nil, verified: false,
                                             colorIndex: nil),
                     type: .text, text: "t", truncated: false, links: [], summary: "", media: [], card: nil,
                     forwardedFrom: nil, views: 0, edited: false, rec: nil)
        }
    }

    func testUnreadPrefixCountsRowsNewerThanTheMark() {
        let list = entries([5000, 4000, 3000, 2000, 1000])
        XCTAssertEqual(NewsReadMath.unreadPrefix(list, mark: nil), 0)
        XCTAssertEqual(NewsReadMath.unreadPrefix(list, mark: list[2].pos), 2)
        XCTAssertEqual(NewsReadMath.unreadPrefix(list, mark: NewsPosition(ms: 10, cid: "x", mid: "y")), 5)
        XCTAssertEqual(NewsReadMath.unreadPrefix(list, mark: NewsPosition(ms: 9000, cid: "x", mid: "y")), 0)
    }

    func testNewestWhollyVisibleRowCountsWithHalfAPointSlack() {
        let rows: [(index: Int, frame: CGRect)] = [
            (0, CGRect(x: 0, y: 0, width: 393, height: 80)),
            (1, CGRect(x: 0, y: 80, width: 393, height: 100)),
            (2, CGRect(x: 0, y: 180, width: 393, height: 80)),
        ]
        XCTAssertEqual(NewsReadMath.newestFullyVisible(rows, top: 10, bottom: 300), 1)
        XCTAssertEqual(NewsReadMath.newestFullyVisible(rows, top: 0.4, bottom: 300), 0)
        XCTAssertEqual(NewsReadMath.newestFullyVisible(rows, top: 10, bottom: 179.6), 1)
        XCTAssertNil(NewsReadMath.newestFullyVisible(rows, top: 100, bottom: 150))
    }

    func testOpeningPutsTheRowBottomOnTheViewportBottom() {
        XCTAssertEqual(NewsReadMath.openingDelta(viewportHeight: 700, rowHeight: 120), 580)
        XCTAssertEqual(NewsReadMath.openingDelta(viewportHeight: 100, rowHeight: 200), 0)
    }

    func testPillWords() {
        XCTAssertEqual(NewsPillText.label(count: 0, hasNewer: true), "New posts")
        XCTAssertEqual(NewsPillText.label(count: 4, hasNewer: true), "New posts")
        XCTAssertNil(NewsPillText.label(count: 0, hasNewer: false))
        XCTAssertEqual(NewsPillText.label(count: 1, hasNewer: false), "1 new post")
        XCTAssertEqual(NewsPillText.label(count: 3, hasNewer: false), "3 new posts")
        XCTAssertEqual(NewsPillText.spoken(count: 3, hasNewer: false), "3 new posts, scroll to top")
        XCTAssertEqual(NewsPillText.spoken(count: 0, hasNewer: true), "New posts")
    }

    // MARK: Expanded rows (8.3)

    func testGallerySizes() {
        let col: CGFloat = 323
        XCTAssertEqual(NewsGalleryMath.sizes([CGSize(width: 800, height: 600)], column: col),
                       [CGSize(width: 323, height: 242)])
        // One item takes the whole width, its own shape up to 4:5 tall (owner's "Full" picture).
        XCTAssertEqual(NewsGalleryMath.sizes([CGSize(width: 600, height: 800)], column: col),
                       [CGSize(width: 323, height: 404)])
        XCTAssertEqual(NewsGalleryMath.sizes([CGSize(width: 1000, height: 1050)], column: col),
                       [CGSize(width: 323, height: 339)])
        // A very tall single item: capped at 4:5.
        XCTAssertEqual(NewsGalleryMath.sizes([CGSize(width: 100, height: 1000)], column: col),
                       [CGSize(width: 323, height: 404)])
        // Unknown size: square.
        XCTAssertEqual(NewsGalleryMath.sizes([CGSize.zero], column: col), [CGSize(width: 323, height: 323)])
        // Several: equal 3:4 portrait tiles 200 x 267 whatever each one's shape (owner's album picture).
        XCTAssertEqual(NewsGalleryMath.sizes([CGSize(width: 800, height: 600), CGSize(width: 100, height: 1000),
                                              CGSize(width: 4000, height: 1000)], column: col),
                       [CGSize(width: 200, height: 267), CGSize(width: 200, height: 267), CGSize(width: 200, height: 267)])
        // A column narrower than 200: the tile takes the column, still 3:4.
        XCTAssertEqual(NewsGalleryMath.sizes([CGSize(width: 800, height: 600), CGSize.zero], column: 150.5),
                       [CGSize(width: 150, height: 200), CGSize(width: 150, height: 200)])
        XCTAssertEqual(NewsGalleryMath.sizes([], column: col), [])
    }

    func testExpandedTextRow() {
        let l = NewsExpandedMetrics.layout(width: 393, forwarded: false, textLines: 3, summary: false, expanded: false,
                                           pitch: 22, media: [], hasCard: false)
        XCTAssertEqual(l.channelLine, CGRect(x: 68, y: 6, width: 309, height: 18))
        XCTAssertEqual(l.text, CGRect(x: 68, y: 25, width: 309, height: 66))
        XCTAssertFalse(l.isCut)
        XCTAssertNil(l.showMore)
        XCTAssertEqual(l.height, 109)
    }

    func testExpandedCutAtTenLinesWithShowMore() {
        let cut = NewsExpandedMetrics.layout(width: 393, forwarded: false, textLines: 12, summary: false, expanded: false,
                                             pitch: 22, media: [], hasCard: false)
        XCTAssertTrue(cut.isCut)
        XCTAssertEqual(cut.textLines, 10)
        XCTAssertEqual(cut.text?.height, 220)
        XCTAssertEqual(cut.showMore, CGRect(x: 68, y: 247, width: 309, height: 22))
        XCTAssertEqual(cut.height, 287)
        let open = NewsExpandedMetrics.layout(width: 393, forwarded: false, textLines: 12, summary: false, expanded: true,
                                              pitch: 22, media: [], hasCard: false)
        XCTAssertFalse(open.isCut)
        XCTAssertNil(open.showMore)
        XCTAssertEqual(open.height, 307)
        // Exactly ten lines is not cut.
        let ten = NewsExpandedMetrics.layout(width: 393, forwarded: false, textLines: 10, summary: false, expanded: false,
                                             pitch: 22, media: [], hasCard: false)
        XCTAssertFalse(ten.isCut)
    }

    /// 2026-12-03: the reply box above the text, the quote card under it, 6 pt apart; no overlap.
    func testExpandedReplyAndQuote() throws {
        let l = NewsExpandedMetrics.layout(width: 393, forwarded: false, textLines: 1, summary: false, expanded: false,
                                           pitch: 22, media: [], hasCard: false, reply: 44, quote: 100)
        // Owner's reply pick 4: the text first, the reply strip 6 pt under it.
        XCTAssertEqual(l.text, CGRect(x: 68, y: 25, width: 309, height: 22))
        XCTAssertEqual(l.reply, CGRect(x: 68, y: 53, width: 309, height: 44))
        XCTAssertEqual(l.quote, CGRect(x: 68, y: 103, width: 309, height: 100))
        XCTAssertEqual(l.height, 221)
        // A quote with no words of its own: the card where the text would be.
        let bare = NewsExpandedMetrics.layout(width: 393, forwarded: false, textLines: 0, summary: false, expanded: false,
                                              pitch: 22, media: [], hasCard: false, quote: 100)
        XCTAssertEqual(bare.quote?.minY, 25)
        XCTAssertNil(bare.reply)
        // Owner's picks 8 and 11: the poster's own photo big, then the quote box under it.
        let withPhoto = NewsExpandedMetrics.layout(width: 393, forwarded: false, textLines: 1, summary: false,
                                                   expanded: false, pitch: 22, media: [CGSize(width: 400, height: 300)],
                                                   hasCard: false, quote: 100)
        let gallery = try XCTUnwrap(withPhoto.gallery)
        XCTAssertEqual(withPhoto.quote?.minY, gallery.maxY + NewsExpandedMetrics.galleryGap)
        XCTAssertEqual(withPhoto.height, (withPhoto.quote?.maxY ?? 0) + NewsExpandedMetrics.bottomInset)
        // Compact: the box 6 pt under the text, the views line under the box.
        XCTAssertEqual(NewsRowMetrics.compactHeight(lines: 1, hasThumb: false, quote: 40), 126)
        XCTAssertEqual(NewsRowMetrics.quoteFrame(width: 393, hasThumb: false, lines: 1, quote: 40).minY, 57)
        XCTAssertEqual(NewsRowMetrics.viewsFrame(width: 393, hasThumb: false, lines: 1, quote: 40).minY, 101)
    }

    func testExpandedForwardedLineMovesTheText() {
        let l = NewsExpandedMetrics.layout(width: 393, forwarded: true, textLines: 1, summary: false, expanded: false,
                                           pitch: 22, media: [], hasCard: false)
        XCTAssertEqual(l.forward, CGRect(x: 68, y: 28, width: 309, height: 16))
        XCTAssertEqual(l.text?.minY, 45)
        XCTAssertEqual(l.height, 85)
    }

    func testExpandedSummaryCardAndEmptyRows() {
        let summary = NewsExpandedMetrics.layout(width: 393, forwarded: false, textLines: 1, summary: true,
                                                 expanded: false, pitch: 22, media: [], hasCard: false)
        XCTAssertTrue(summary.isSummary)
        XCTAssertEqual(summary.text, CGRect(x: 68, y: 25, width: 309, height: 20))
        // 25 + 20 + 18 = 63 is under the avatar's floor (8 + 44 + 18).
        XCTAssertEqual(summary.height, 70)
        let card = NewsExpandedMetrics.layout(width: 393, forwarded: false, textLines: 0, summary: false,
                                              expanded: false, pitch: 22, media: [], hasCard: true)
        XCTAssertEqual(card.card, CGRect(x: 68, y: 33, width: 309, height: 56))
        XCTAssertEqual(card.height, 107)
        // Nothing to show still fits the 44 pt avatar (8 + 44 + 18).
        let empty = NewsExpandedMetrics.layout(width: 393, forwarded: false, textLines: 0, summary: false,
                                               expanded: false, pitch: 22, media: [], hasCard: false)
        XCTAssertEqual(empty.height, 70)
    }

    /// The article card (owner's design 5, 2026-12-03): 180 with a cover; else its words + 24, at
    /// least 88; poll / file / voice keep 56.
    func testExpandedArticleCardHeights() {
        let m = NewsExpandedMetrics.self
        let tf = UIFont.systemFont(ofSize: 30, weight: .semibold)
        let lf = UIFont.systemFont(ofSize: 20, weight: .regular)
        let withCover = NewsCard.article(title: "Text: Articles", coverRef: "r2:x", mins: 4)
        XCTAssertEqual(m.cardBoxHeight(withCover, width: 309, titleFont: tf, labelFont: lf), 180)
        XCTAssertEqual(m.cardBoxHeight(.poll(question: "Yes?"), width: 309), 56)
        let short = NewsCard.article(title: "Hi", coverRef: nil)
        XCTAssertEqual(m.cardBoxHeight(short, width: 309, titleFont: .systemFont(ofSize: 19, weight: .semibold),
                                       labelFont: .systemFont(ofSize: 13)), 88)
        // A long title stops at two lines; at a big text size the card grows past 88.
        let long = NewsCard.article(title: String(repeating: "A long article title ", count: 12), coverRef: nil)
        let two = ceil(lf.lineHeight) + 2 * ceil(tf.lineHeight) + 24
        XCTAssertGreaterThan(two, 88)
        XCTAssertEqual(m.cardBoxHeight(long, width: 309, titleFont: tf, labelFont: lf), two)
        // An empty cover ref is no cover.
        XCTAssertEqual(m.cardBoxHeight(.article(title: "Hi", coverRef: "", mins: nil), width: 309,
                                       titleFont: tf, labelFont: lf), 88)

        let row = NewsExpandedMetrics.layout(width: 393, forwarded: false, textLines: 0, summary: false,
                                             expanded: false, pitch: 22, media: [], hasCard: true, card: 180)
        XCTAssertEqual(row.card, CGRect(x: 68, y: 33, width: 309, height: 180))
        XCTAssertEqual(row.height, 231)
        let withText = NewsExpandedMetrics.layout(width: 393, forwarded: false, textLines: 1, summary: false,
                                                  expanded: false, pitch: 22, media: [], hasCard: true, card: 88)
        XCTAssertEqual(withText.card, CGRect(x: 68, y: 53, width: 309, height: 88))
        XCTAssertEqual(withText.height, 159)
    }

    /// A sticker post (owner's sticker design 2, 2026-12-03): 160 x 160 where the text would be.
    func testExpandedStickerRow() {
        let l = NewsExpandedMetrics.layout(width: 393, forwarded: false, textLines: 0, summary: false,
                                           expanded: false, pitch: 22, media: [], hasCard: false,
                                           sticker: NewsExpandedMetrics.stickerSide)
        XCTAssertEqual(l.sticker, CGRect(x: 68, y: 25, width: 160, height: 160))
        XCTAssertNil(l.text)
        XCTAssertEqual(l.height, 203)
        // Under a reply strip: 12 pt below it.
        let r = NewsExpandedMetrics.layout(width: 393, forwarded: false, textLines: 0, summary: false,
                                           expanded: false, pitch: 22, media: [], hasCard: false, reply: 44,
                                           sticker: 160)
        XCTAssertEqual(r.sticker, CGRect(x: 68, y: 81, width: 160, height: 160))
        XCTAssertEqual(r.height, 259)
        // A column narrower than 160 keeps it square inside the column.
        let narrow = NewsExpandedMetrics.layout(width: 200, forwarded: false, textLines: 0, summary: false,
                                                expanded: false, pitch: 22, media: [], hasCard: false, sticker: 160)
        XCTAssertEqual(narrow.sticker, CGRect(x: 68, y: 25, width: 116, height: 116))
        XCTAssertNil(NewsExpandedMetrics.layout(width: 393, forwarded: false, textLines: 0, summary: false,
                                                expanded: false, pitch: 22, media: [], hasCard: false).sticker)
    }

    func testNewsStickerFromMessageAndWire() {
        let s = NewsSticker(message: ["stickerPack": "topi", "stickerId": "topi_05", "emoji": "x",
                                     "animated": true, "imageUrl": "https://x/y.png"])
        XCTAssertEqual(s?.pack, "topi")
        XCTAssertEqual(s?.id, "topi_05")
        XCTAssertEqual(s?.animated, true)
        XCTAssertEqual(s?.video, false)
        XCTAssertEqual(s?.url, "https://x/y.png")
        XCTAssertEqual(s?.art.source, .bundled)
        XCTAssertEqual(NewsSticker(message: ["stickerPack": "mine", "stickerId": "a"])?.art.source, .mine)
        XCTAssertNil(NewsSticker(message: ["stickerPack": "topi"]))
        XCTAssertNil(NewsSticker(message: ["stickerPack": "", "stickerId": "a"]))
        let w = NewsSticker(wire: ["p": "pub", "i": "abc", "vid": true, "a": true, "u": "https://s/p.png"])
        XCTAssertEqual(w?.video, true)
        XCTAssertEqual(w?.animated, false)
        XCTAssertEqual(w?.art.sha, "abc")
        XCTAssertEqual(w?.art.isVideo, true)
        XCTAssertNil(NewsSticker(wire: ["p": "pub"]))
    }

    func testArticleCardLabel() {
        XCTAssertEqual(NewsExpandedMetrics.articleLabel(mins: 4), "Article \u{00B7} 4 min read")
        XCTAssertEqual(NewsExpandedMetrics.articleLabel(mins: nil), "Article")
        XCTAssertEqual(NewsExpandedMetrics.articleLabel(mins: 0), "Article")
    }

    func testExpandedGalleryRows() {
        let photo = NewsExpandedMetrics.layout(width: 393, forwarded: false, textLines: 0, summary: false,
                                               expanded: false, pitch: 22, media: [CGSize(width: 800, height: 600)],
                                               hasCard: false)
        // One photo: from the column (68) to 8 pt from the right edge, 317 wide.
        XCTAssertEqual(photo.gallery, CGRect(x: 0, y: 25, width: 393, height: 238))
        XCTAssertEqual(photo.galleryItems, [CGRect(x: 0, y: 0, width: 317, height: 238)])
        XCTAssertEqual(photo.galleryContentWidth, 317)
        XCTAssertEqual(photo.height, 281)
        let album = NewsExpandedMetrics.layout(width: 393, forwarded: false, textLines: 1, summary: false,
                                               expanded: false, pitch: 22,
                                               media: [CGSize(width: 800, height: 600), CGSize(width: 600, height: 800)],
                                               hasCard: false)
        // 12 pt under the text, equal 200 x 267 tiles 8 pt apart.
        XCTAssertEqual(album.gallery, CGRect(x: 0, y: 59, width: 393, height: 267))
        XCTAssertEqual(album.galleryItems, [CGRect(x: 0, y: 0, width: 200, height: 267),
                                            CGRect(x: 208, y: 0, width: 200, height: 267)])
        XCTAssertEqual(album.galleryContentWidth, 408)
        XCTAssertEqual(album.height, 344)
    }

    /// The channel line's age: the compact age after a middle dot (no clock time).
    func testExpandedAgeText() {
        XCTAssertEqual(NewsExpandedMetrics.ageText(postMs: 0, nowMs: 2 * 3_600_000), "\u{00B7} 2h")
        XCTAssertEqual(NewsExpandedMetrics.ageText(postMs: 0, nowMs: 6 * 60_000), "\u{00B7} 6m")
    }

    func testExpandedPitchFollowsTheChatTextSize() {
        XCTAssertEqual(NewsExpandedMetrics.pitch(for: UIFont.systemFont(ofSize: 17)), 22)
        XCTAssertEqual(NewsExpandedMetrics.pitch(for: UIFont.systemFont(ofSize: 25.5)), 33)
    }

    func testExpandedTextHelpers() {
        XCTAssertEqual(NewsExpandedText.trimmedEnd("hi there \n \n"), "hi there")
        XCTAssertEqual(NewsExpandedText.trimmedEnd("  lead"), "  lead")
        let links = [NewsLink(location: 6, length: 5, url: "https://a.b")]
        XCTAssertEqual(NewsExpandedText.link(at: 6, in: links)?.url, "https://a.b")
        XCTAssertEqual(NewsExpandedText.link(at: 10, in: links)?.url, "https://a.b")
        XCTAssertNil(NewsExpandedText.link(at: 11, in: links))
        let font = UIFont.systemFont(ofSize: 17)
        // A link range past the end is dropped, not a crash.
        let a = NewsExpandedText.body("short", links: [NewsLink(location: 2, length: 40, url: "x")], font: font,
                                      pitch: 22, color: .label)
        XCTAssertEqual(a.length, 5)
        XCTAssertEqual(NewsExpandedText.lineCount(NSAttributedString(string: ""), width: 300, pitch: 22), 0)
        XCTAssertEqual(NewsExpandedText.lineCount(a, width: 300, pitch: 22), 1)
    }

    func testExpandedTextKeepsTheRightToLeftDirection() {
        let a = NewsExpandedText.body("\u{0645}\u{0631}\u{062D}\u{0628}\u{0627} world", links: [],
                                      font: UIFont.systemFont(ofSize: 17), pitch: 22, color: .label)
        let p = a.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(p?.baseWritingDirection, .rightToLeft)
        XCTAssertEqual(p?.alignment, .natural)
        let b = NewsExpandedText.body("hello", links: [], font: UIFont.systemFont(ofSize: 17), pitch: 22, color: .label)
        let q = b.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(q?.baseWritingDirection, .leftToRight)
    }

    func testChannelColourIsStablePerChannel() {
        let pal = BubblePalette.senderPalette
        XCTAssertEqual(NewsChannelColor.color(cid: "abc", colorIndex: nil), BubblePalette.senderColor("abc"))
        XCTAssertEqual(NewsChannelColor.color(cid: "abc", colorIndex: 1), pal[1])
        XCTAssertEqual(NewsChannelColor.color(cid: "abc", colorIndex: -1), pal[pal.count - 1])
        XCTAssertEqual(NewsChannelColor.color(cid: "abc", colorIndex: pal.count), pal[0])
    }

    func testExpandedTimeWords() {
        let cal = Calendar.current
        let now = cal.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let earlier = cal.date(byAdding: .hour, value: -2, to: now)!
        let yesterday = cal.date(byAdding: .day, value: -1, to: now)!
        let threeDays = cal.date(byAdding: .day, value: -3, to: now)!
        let old = cal.date(byAdding: .day, value: -10, to: now)!
        func ms(_ d: Date) -> Int64 { Int64(d.timeIntervalSince1970 * 1000) }
        let today = NewsExpandedTime.string(postMs: ms(earlier), nowMs: nowMs)
        XCTAssertFalse(today.isEmpty)
        XCTAssertNotEqual(today, "Yesterday")
        XCTAssertEqual(NewsExpandedTime.string(postMs: ms(yesterday), nowMs: nowMs), "Yesterday")
        let weekday = NewsExpandedTime.string(postMs: ms(threeDays), nowMs: nowMs)
        XCTAssertFalse(weekday.isEmpty)
        XCTAssertNotEqual(weekday, "Yesterday")
        XCTAssertEqual(NewsExpandedTime.string(postMs: ms(old), nowMs: nowMs),
                       NewsAge.compactDate(postMs: ms(old), nowMs: nowMs))
    }

    // MARK: Floating avatar (8.3)

    func testFloatingAvatarSlotStickAndPark() {
        // In its slot while the run's top is on screen.
        XCTAssertEqual(NewsFloatMath.avatarY(runTop: 100, runBottom: 500, visibleTop: 0), 108)
        // Stuck 8 pt under the visible top while the run passes.
        XCTAssertEqual(NewsFloatMath.avatarY(runTop: 100, runBottom: 500, visibleTop: 300), 308)
        // Parked at the run's end (18 pt bottom inset, 44 pt avatar) and leaving with it.
        XCTAssertEqual(NewsFloatMath.avatarY(runTop: 100, runBottom: 500, visibleTop: 480), 438)
        // A run shorter than the avatar never moves.
        XCTAssertEqual(NewsFloatMath.avatarY(runTop: 100, runBottom: 140, visibleTop: 120), 108)
    }

    func testGalleryPushesTheAvatarAtMostTheColumn() {
        XCTAssertEqual(NewsFloatMath.galleryPush(scrollX: 0), 0)
        XCTAssertEqual(NewsFloatMath.galleryPush(scrollX: -5), 0)
        XCTAssertEqual(NewsFloatMath.galleryPush(scrollX: 20), -20)
        XCTAssertEqual(NewsFloatMath.galleryPush(scrollX: 300), -68)
    }

    // MARK: Mode change anchor (8.5)

    func testMorphKeepsTheCentreRow() {
        let rows: [(id: String, frame: CGRect)] = [
            ("a", CGRect(x: 0, y: 0, width: 393, height: 100)),
            ("b", CGRect(x: 0, y: 100, width: 393, height: 200)),
            ("c", CGRect(x: 0, y: 300, width: 393, height: 100)),
        ]
        let hit = NewsMorphMath.centreAnchor(rows, visibleTop: 50, visibleHeight: 300)
        XCTAssertEqual(hit?.id, "b")
        XCTAssertEqual(hit?.mid, 150)
        // The row's centre stays: a row now 100 tall starts 100 under the viewport top.
        XCTAssertEqual(NewsMorphMath.topDelta(mid: 150, newHeight: 100), 100)
        // No row crosses the centre: the nearest one.
        let near = NewsMorphMath.centreAnchor([("a", CGRect(x: 0, y: 0, width: 393, height: 10))],
                                              visibleTop: 100, visibleHeight: 100)
        XCTAssertEqual(near?.id, "a")
        XCTAssertEqual(near?.mid, -95)
        XCTAssertNil(NewsMorphMath.centreAnchor([], visibleTop: 0, visibleHeight: 100))
    }

    // MARK: Pinch (8.5 [M50])

    func testPinchProgress() {
        XCTAssertEqual(NewsPinchMath.progress(ratio: 1), 0, accuracy: 1e-9)
        // Pinch in to 0.8 = -1 (Compact), spread to 1.25 = +1 (Expanded).
        XCTAssertEqual(NewsPinchMath.progress(ratio: 0.8), -1, accuracy: 1e-9)
        XCTAssertEqual(NewsPinchMath.progress(ratio: 1.25), 1, accuracy: 1e-9)
        XCTAssertEqual(NewsPinchMath.progress(ratio: 0), 0)
    }

    func testPinchScaleFollowsTheFingersThenRubberBands() {
        XCTAssertEqual(NewsPinchMath.scale(ratio: 1.1), 1.1, accuracy: 1e-9)
        XCTAssertEqual(NewsPinchMath.scale(ratio: 0.9), 0.9, accuracy: 1e-9)
        XCTAssertEqual(NewsPinchMath.scale(ratio: 0.8), 0.8, accuracy: 1e-6)
        // Past the switch the band adds at most 6.25 %.
        let inward = NewsPinchMath.scale(ratio: 0.5)
        XCTAssertLessThan(inward, 0.8)
        XCTAssertGreaterThan(inward, 0.8 * (1 - 0.0625))
        XCTAssertEqual(inward, 0.8 * (1 - 0.0625 * (1 - exp(-(abs(log(0.5) / -log(0.8)) - 1)))), accuracy: 1e-9)
        XCTAssertEqual(NewsPinchMath.scale(ratio: 0.0001), 0.75, accuracy: 0.001)
        let outward = NewsPinchMath.scale(ratio: 3)
        XCTAssertGreaterThan(outward, 1.25)
        XCTAssertLessThan(outward, 1.25 * 1.0625)
    }

    func testPinchSwitchTargets() {
        XCTAssertEqual(NewsPinchMath.target(progress: 1), .expanded)
        XCTAssertEqual(NewsPinchMath.target(progress: 2.5), .expanded)
        XCTAssertEqual(NewsPinchMath.target(progress: -1), .compact)
        XCTAssertEqual(NewsPinchMath.target(progress: NewsPinchMath.progress(ratio: 0.7)), .compact)
        XCTAssertNil(NewsPinchMath.target(progress: 0.99))
        XCTAssertNil(NewsPinchMath.target(progress: -0.5))
        XCTAssertEqual(NewsPinchMath.rearm, 0.5)
    }

    func testPinchSpringBackEndsAtHalfASecond() {
        XCTAssertEqual(NewsPinchMath.springRemaining(0), 1)
        XCTAssertEqual(NewsPinchMath.springRemaining(0.5), 0)
        XCTAssertEqual(NewsPinchMath.springRemaining(0.8), 0)
        var last: CGFloat = 1
        for i in 1..<50 {
            let r = NewsPinchMath.springRemaining(Double(i) * 0.01)
            XCTAssertLessThanOrEqual(r, last)
            XCTAssertGreaterThanOrEqual(r, 0)
            last = r
        }
        // Critically damped: well settled by the end, no overshoot.
        XCTAssertLessThan(NewsPinchMath.springRemaining(0.49), 0.01)
    }
}
