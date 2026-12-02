import XCTest
import UIKit
@testable import Kulan

// News stage 5 motion numbers (newsfeed ANIMATIONS 5.6-5.8, 7.1-7.7, 9.5): the fresh block's envelope,
// card and lens curve, the cascade delays, and the loading drop's centre / bob / wobble.
final class NewsFreshMathTests: XCTestCase {

    func testEnvelope() {
        XCTAssertEqual(NewsFreshMath.envelope(0), 0)
        XCTAssertEqual(NewsFreshMath.envelope(0.139), 0)
        XCTAssertEqual(NewsFreshMath.envelope(0.14 + 0.175), 0.5, accuracy: 0.0001)
        XCTAssertEqual(NewsFreshMath.envelope(0.49), 1, accuracy: 0.0001)
        XCTAssertEqual(NewsFreshMath.envelope(2), 1)
        XCTAssertEqual(NewsFreshMath.envelope(3.54), 1, accuracy: 0.0001)
        XCTAssertEqual(NewsFreshMath.envelope((3.54 + 5.6) / 2), 0.5, accuracy: 0.0001)
        XCTAssertEqual(NewsFreshMath.envelope(5.6), 0)
        XCTAssertEqual(NewsFreshMath.envelope(7), 0)
        let samples = NewsFreshMath.envelopeSamples()
        XCTAssertEqual(samples.count, 169)   // 5.6 s at 30 fps, both ends
        XCTAssertEqual(samples.first, 0)
        XCTAssertEqual(samples.last ?? 1, 0, accuracy: 0.0001)
    }

    func testCard() {
        let c = NewsFreshMath.card(rows: CGRect(x: 0, y: 100, width: 390, height: 200))
        XCTAssertEqual(c, CGRect(x: 8, y: 103, width: 374, height: 194))
        let (a, b) = NewsFreshMath.driftEnds(size: CGSize(width: 374, height: 100))
        XCTAssertEqual(a.x, 8)
        XCTAssertEqual(a.y, 62, accuracy: 0.001)
        XCTAssertEqual(b.x, 172.04, accuracy: 0.001)
        XCTAssertEqual(b.y, 2)
        let (a2, b2) = NewsFreshMath.driftEnds(size: CGSize(width: 600, height: 400))
        XCTAssertEqual(a2.y, 120)
        XCTAssertEqual(b2.x, 190)
    }

    func testLens() {
        XCTAssertEqual(NewsFreshMath.lensProgress(0), 0)
        XCTAssertGreaterThan(NewsFreshMath.lensProgress(0.7), 0.99)
        // Critically damped: never overshoots.
        var last = 0.0
        for i in 0...70 {
            let p = NewsFreshMath.lensProgress(Double(i) / 100)
            XCTAssertGreaterThanOrEqual(p, last)
            XCTAssertLessThanOrEqual(p, 1)
            last = p
        }
        XCTAssertEqual(NewsFreshMath.lensDelay(index: 0), 0.14, accuracy: 0.0001)
        XCTAssertEqual(NewsFreshMath.lensDelay(index: 3), 0.32, accuracy: 0.0001)
    }

    @MainActor func testCascadeDelays() {
        XCTAssertEqual(NewsMotion.cascadeDelay(position: 0), 0.09, accuracy: 0.0001)
        XCTAssertEqual(NewsMotion.cascadeDelay(position: 6), 0.36, accuracy: 0.0001)
        XCTAssertEqual(NewsMotion.cascadeDelay(position: 20), 0.36, accuracy: 0.0001)
    }

    func testLoadingDrop() {
        XCTAssertEqual(NewsPullMath.inOutCubic(0), 0)
        XCTAssertEqual(NewsPullMath.inOutCubic(0.5), 0.5, accuracy: 0.0001)
        XCTAssertEqual(NewsPullMath.inOutCubic(1), 1)
        XCTAssertEqual(NewsPullMath.centreProgress(0.3), 1)
        XCTAssertEqual(NewsPullMath.centreProgress(0.15), 0.5, accuracy: 0.0001)
        // Bob and wobble are off at the start and full after their ramps.
        XCTAssertEqual(NewsPullMath.bob(0.1), 0)
        XCTAssertEqual(NewsPullMath.bob(1.6 * 1.25), 1.5, accuracy: 0.0001)
        XCTAssertEqual(NewsPullMath.wobble(0.2), 0)
        XCTAssertEqual(NewsPullMath.wobble(1.5 * 1.25), 4 * .pi / 180, accuracy: 0.0001)
    }
}
