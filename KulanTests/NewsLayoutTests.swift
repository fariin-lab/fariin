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

    func testCompactHeightsByLineCount() {
        XCTAssertEqual(NewsRowMetrics.compactHeight(lines: 1, hasThumb: false), 58)
        XCTAssertEqual(NewsRowMetrics.compactHeight(lines: 2, hasThumb: false), 78)
        XCTAssertEqual(NewsRowMetrics.compactHeight(lines: 3, hasThumb: false), 98)
    }

    func testCompactHeightClampsLines() {
        XCTAssertEqual(NewsRowMetrics.compactHeight(lines: 0, hasThumb: false), 58)
        XCTAssertEqual(NewsRowMetrics.compactHeight(lines: 7, hasThumb: false), 98)
    }

    func testThumbnailRowIsAtLeast98() {
        XCTAssertEqual(NewsRowMetrics.compactHeight(lines: 1, hasThumb: true), 98)
        XCTAssertEqual(NewsRowMetrics.compactHeight(lines: 2, hasThumb: true), 98)
        XCTAssertEqual(NewsRowMetrics.compactHeight(lines: 3, hasThumb: true), 98)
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
        XCTAssertEqual(NewsSkeletonMetrics.rowHeight, 98)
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
}
