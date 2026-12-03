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

    // Owner 2026-12-03: "B for everything". A quoted picture is a grey "Photo" line, never card C.
    func testQuotedPictureIsBoxBWithPhotoLine() {
        let p = NewsQuoteParts.cardPlan(quote(text: "Rain.", image: "https://example.com/a.jpg"), width: 320)
        XCTAssertNil(p.picture)
        XCTAssertEqual(p.cornerRadius, 16)
        XCTAssertEqual(p.avatar, CGRect(x: 12, y: 12, width: 20, height: 20))
        XCTAssertEqual(p.body, CGRect(x: 12, y: 36, width: 296, height: 20))
        XCTAssertEqual(p.photoNote, CGRect(x: 12, y: 56, width: 296, height: 20))
        XCTAssertEqual(p.size, CGSize(width: 320, height: 88))
    }

    func testQuotedPictureLongTextTakesTwoLinesThenPhoto() {
        let p = NewsQuoteParts.cardPlan(quote(text: long, image: "https://example.com/a.jpg"), width: 320)
        XCTAssertEqual(p.body?.height, 40)
        XCTAssertEqual(p.photoNote?.minY, 76)
        XCTAssertEqual(p.size.height, 108)
    }

    func testQuotedPictureNoWordsIsHeaderAndPhoto() {
        let p = NewsQuoteParts.cardPlan(quote(text: " ", image: "https://example.com/a.jpg"), width: 320)
        XCTAssertNil(p.body)
        XCTAssertEqual(p.photoNote, CGRect(x: 12, y: 36, width: 296, height: 20))
        XCTAssertEqual(p.size.height, 68)
    }

    // A picture with no words: the card's stand-in word "Photo" is not drawn twice, and VoiceOver
    // reads the grey line after the words.
    func testQuotedPictureNoTextShowsPhotoOnce() {
        let bare = quote(text: "", image: "https://example.com/a.jpg")
        let p = NewsQuoteParts.cardPlan(bare, width: 320)
        XCTAssertNil(p.body)
        XCTAssertEqual(p.photoNote, CGRect(x: 12, y: 36, width: 296, height: 20))
        XCTAssertEqual(p.size.height, 68)
        XCTAssertEqual(NewsQuoteParts.spoken(bare), "Quoted from Science Bites: Photo")
        XCTAssertEqual(NewsQuoteParts.spoken(quote(text: "Rain.", image: "https://example.com/a.jpg")),
                       "Quoted from Science Bites: Rain., Photo")
        XCTAssertEqual(NewsQuoteParts.spoken(quote(text: "Rain.")), "Quoted from Science Bites: Rain.")
    }

    func testHeightMatchesTheLines() {
        for w in [240, 320, 390] as [CGFloat] {
            for img in [nil, "https://example.com/a.jpg"] {
                for t in ["", "Rain.", long] {
                    let p = NewsQuoteParts.cardPlan(quote(text: t, image: img), width: w)
                    let lines = Int(((p.body?.height ?? 0) / NewsQuoteCardPlan.pitch).rounded())
                        + (p.photoNote == nil ? 0 : 1)
                    XCTAssertEqual(p.photoNote != nil, img != nil)
                    XCTAssertEqual(p.size.height, NewsQuoteCardPlan.height(lines: lines, picture: false))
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
}
