import XCTest
import UIKit
@testable import Kulan

// The full row's quote card (owner 2026-12-03): "B" for a text-only quoted post, "C" for one with
// a picture. The row's height and the cell both read `NewsQuoteParts.cardPlan`, so these heights
// are the ones the list lays out.
final class NewsQuoteCardTests: XCTestCase {

    private func quote(text: String, image: String? = nil, verified: Bool = false) -> NewsQuote {
        NewsQuote(cid: "c1", mid: "m1", title: "Science Bites", username: nil, photo: nil, text: text,
                  image: image, verified: verified)!
    }

    private let long = String(repeating: "Clouds over the hills: how rain forms when warm air rises and cools. ", count: 4)

    // MARK: The pure height

    func testTextOnlyHeights() {
        // 12 + header 20 + (4 + lines x 20) + 12
        XCTAssertEqual(NewsQuoteCardPlan.height(lines: 0, picture: false), 44)
        XCTAssertEqual(NewsQuoteCardPlan.height(lines: 1, picture: false), 68)
        XCTAssertEqual(NewsQuoteCardPlan.height(lines: 2, picture: false), 88)
        XCTAssertEqual(NewsQuoteCardPlan.height(lines: 3, picture: false), 108)
        XCTAssertEqual(NewsQuoteCardPlan.height(lines: 9, picture: false), 108, "three lines at most")
    }

    func testPictureHeights() {
        // max(72, words) + 20: the picture holds the card up to two lines, three lines push it.
        XCTAssertEqual(NewsQuoteCardPlan.height(lines: 0, picture: true), 92)
        XCTAssertEqual(NewsQuoteCardPlan.height(lines: 1, picture: true), 92)
        XCTAssertEqual(NewsQuoteCardPlan.height(lines: 2, picture: true), 92)
        XCTAssertEqual(NewsQuoteCardPlan.height(lines: 3, picture: true), 104)
        XCTAssertEqual(NewsQuoteCardPlan.height(lines: 9, picture: true), 104)
    }

    // MARK: The measured plan

    func testCardBShortText() {
        let p = NewsQuoteParts.cardPlan(quote(text: "Rain."), width: 320)
        XCTAssertNil(p.picture)
        XCTAssertEqual(p.size, CGSize(width: 320, height: 68))
        XCTAssertEqual(p.cornerRadius, 16)
        XCTAssertEqual(p.avatar, CGRect(x: 12, y: 12, width: 20, height: 20))
        XCTAssertEqual(p.name.minX, 38)
        XCTAssertEqual(p.name.maxX, 308)
        XCTAssertEqual(p.body, CGRect(x: 12, y: 36, width: 296, height: 20))
    }

    func testCardBLongTextStopsAtThreeLines() {
        let p = NewsQuoteParts.cardPlan(quote(text: long), width: 320)
        XCTAssertEqual(p.size.height, 108)
        XCTAssertEqual(p.body?.height, 60)
    }

    func testCardBNoWordsIsHeaderOnly() {
        let p = NewsQuoteParts.cardPlan(quote(text: "  \n "), width: 320)
        XCTAssertNil(p.body)
        XCTAssertNil(p.bodyAttr)
        XCTAssertEqual(p.size.height, 44)
    }

    func testCardCPictureAtLeft() {
        let p = NewsQuoteParts.cardPlan(quote(text: "Rain.", image: "https://example.com/a.jpg"), width: 320)
        XCTAssertEqual(p.picture, CGRect(x: 10, y: 10, width: 72, height: 72))
        XCTAssertEqual(p.size, CGSize(width: 320, height: 92))
        XCTAssertEqual(p.cornerRadius, 14)
        XCTAssertEqual(p.avatar, CGRect(x: 92, y: 10, width: 20, height: 20))
        XCTAssertEqual(p.body, CGRect(x: 92, y: 34, width: 218, height: 20))
        XCTAssertEqual(p.name.maxX, 310)
    }

    func testCardCLongTextGrowsPastThePicture() {
        let p = NewsQuoteParts.cardPlan(quote(text: long, image: "https://example.com/a.jpg"), width: 320)
        XCTAssertEqual(p.size.height, 104)
        XCTAssertEqual(p.body?.height, 60)
    }

    func testHeightMatchesTheLines() {
        for w in [240, 320, 390] as [CGFloat] {
            for img in [nil, "https://example.com/a.jpg"] {
                for t in ["", "Rain.", long] {
                    let p = NewsQuoteParts.cardPlan(quote(text: t, image: img), width: w)
                    let lines = Int(((p.body?.height ?? 0) / NewsQuoteCardPlan.pitch).rounded())
                    XCTAssertEqual(p.size.height, NewsQuoteCardPlan.height(lines: lines, picture: img != nil))
                    XCTAssertEqual(p.size.width, w)
                }
            }
        }
    }

    func testVerifiedNameCarriesTheSeal() {
        let p = NewsQuoteParts.cardPlan(quote(text: "Rain.", verified: true), width: 320)
        var seal = false
        p.nameAttr.enumerateAttribute(.attachment, in: NSRange(location: 0, length: p.nameAttr.length)) { v, _, _ in
            if v != nil { seal = true }
        }
        XCTAssertTrue(seal)
    }

    func testCompactStripIsUnchanged() {
        // Compact rows keep the chat's reply box; the full card does not touch it.
        let s = NewsQuoteParts.quoteStrip(quote(text: "Rain."), width: 320)
        XCTAssertEqual(s.size.width, 320)
        XCTAssertGreaterThan(s.size.height, 0)
    }

    /// Compact rows (owner pick 3): the Full card, one line of words, never the picture.
    func testCompactCardIsOneLineNoPicture() {
        let long = String(repeating: "Lentil soup with lemon tonight. ", count: 6)
        let p = NewsQuoteParts.cardPlan(quote(text: long), width: 320, maxLines: 1, allowPicture: false)
        XCTAssertNil(p.picture)
        XCTAssertEqual(p.body?.height, 20)
        XCTAssertEqual(p.size.height, NewsQuoteCardPlan.height(lines: 1, picture: false))
    }
}
