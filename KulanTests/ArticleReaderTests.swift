import XCTest
import UIKit
@testable import Kulan

// Channel articles, the reader's own logic (SPEC.md 4.2, 11.1): the lead paragraph's bold part,
// link runs tagged as text items, the hero's focal crop and height, the post state decoder.
// Pure logic: no network, no Firestore, no views on screen.
final class ArticleReaderTests: XCTestCase {

    private func p(_ text: String, spans: [ArticleSpan] = []) -> ArticleBlock {
        ArticleBlock(id: "Lead0001", kind: .paragraph, text: text, spans: spans)
    }

    // MARK: Lead paragraph

    func testLeadIsTheFirstSentence() {
        let s = "The river rose. Then it fell again over the week."
        XCTAssertEqual(ArticleReaderLayout.leadLength(s), ("The river rose." as NSString).length)
    }

    func testLeadStopsAfterSixWordsOfALongSentence() {
        let s = "One two three four five six seven eight nine."
        XCTAssertEqual(ArticleReaderLayout.leadLength(s), ("One two three four five six" as NSString).length)
    }

    func testLeadOfExactlySixWordsKeepsTheWholeSentence() {
        let s = "One two three four five six. Seven."
        XCTAssertEqual(ArticleReaderLayout.leadLength(s), ("One two three four five six." as NSString).length)
    }

    func testLeadNeverEndsOnASpaceOrSoftBreak() {
        let s = "Short line\u{2028}next part of it"
        let n = ArticleReaderLayout.leadLength(s)
        let lead = (s as NSString).substring(to: n)
        XCTAssertFalse(lead.hasSuffix(" "))
        XCTAssertFalse(lead.hasSuffix("\u{2028}"))
    }

    func testLeadOfEmptyTextIsZero() {
        XCTAssertEqual(ArticleReaderLayout.leadLength(""), 0)
    }

    func testOnlyANonEmptyParagraphLeads() {
        XCTAssertTrue(ArticleReaderLayout.isLead(p("Words.")))
        XCTAssertFalse(ArticleReaderLayout.isLead(p("   ")))
        XCTAssertFalse(ArticleReaderLayout.isLead(ArticleBlock(id: "Head0001", kind: .heading, text: "Title")))
    }

    func testLeadTextBoldsTheLeadAndGreysTheRest() {
        let theme = ArticleTheme(page: .paper, accent: nil)
        let t = ArticleReaderLayout.leadText(p("First part. Second part."), theme: theme)
        let first = t.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor
        let last = t.attribute(.foregroundColor, at: t.length - 1, effectiveRange: nil) as? UIColor
        XCTAssertEqual(first, theme.palette.text)
        XCTAssertEqual(last, theme.palette.secondary)
        let f0 = t.attribute(.font, at: 0, effectiveRange: nil) as? UIFont
        let f1 = t.attribute(.font, at: t.length - 1, effectiveRange: nil) as? UIFont
        XCTAssertNotNil(f0)
        XCTAssertNotNil(f1)
        // 17 -> 20 at the default step.
        XCTAssertEqual(f1?.pointSize ?? 0, 20, accuracy: 0.5)
        let p0 = t.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(p0?.minimumLineHeight ?? 0, 28, accuracy: 0.5)
    }

    func testLeadKeepsLinkColour() {
        let theme = ArticleTheme(page: .paper, accent: nil)
        let text = "Read the data now. More words here."
        let link = ArticleSpan(start: 9, len: 4, kind: .link, url: "https://example.org/d")
        let t = ArticleReaderLayout.leadText(p(text, spans: [link]), theme: theme)
        let c = t.attribute(.foregroundColor, at: 10, effectiveRange: nil) as? UIColor
        XCTAssertEqual(c, theme.link)
    }

    // MARK: Links as text items

    func testLinkRunsAreTagged() {
        let theme = ArticleTheme(page: .paper, accent: nil)
        let b = ArticleBlock(id: "Para0001", kind: .paragraph, text: "See the site for more.",
                             spans: [ArticleSpan(start: 8, len: 4, kind: .link, url: "https://example.org/")])
        let raw = ArticleText.attributed(b, styling: ArticleStyler(theme: theme, mode: .reader))
        let tagged = ArticleReaderLayout.tagLinks(raw)
        var r = NSRange()
        let tag = tagged.attribute(.textItemTag, at: 9, effectiveRange: &r) as? String
        XCTAssertEqual(tag, "https://example.org/")
        XCTAssertEqual(r, NSRange(location: 8, length: 4))
        XCTAssertNil(tagged.attribute(.textItemTag, at: 0, effectiveRange: nil))
    }

    func testTextWithoutLinksIsReturnedAsIs() {
        let a = NSAttributedString(string: "Plain")
        XCTAssertTrue(ArticleReaderLayout.tagLinks(a) === a)
    }

    // MARK: Layout

    func testBuildReplacesOnlyTheFirstParagraph() {
        let theme = ArticleTheme(page: .paper, accent: nil)
        var doc = ArticleDoc()
        doc.title = "T"
        doc.blocks = [p("Lead sentence here. And more."),
                      ArticleBlock(id: "Para0002", kind: .paragraph, text: "Second paragraph.")]
        let laid = ArticleReaderLayout.build(doc, prefix: nil, column: 353, page: 393, theme: theme, scale: 3)
        XCTAssertEqual(laid.count, 2)
        let lead = laid[0].layout.text?.attribute(.font, at: 0, effectiveRange: nil) as? UIFont
        let body = laid[1].layout.text?.attribute(.font, at: 0, effectiveRange: nil) as? UIFont
        XCTAssertGreaterThan(lead?.pointSize ?? 0, body?.pointSize ?? 0)
        XCTAssertGreaterThan(laid[0].layout.height, 0)
    }

    func testBuildPrefixLaysOutOnlyTheFirstBlocks() {
        let theme = ArticleTheme(page: .paper, accent: nil)
        var doc = ArticleDoc()
        doc.blocks = (0..<30).map { ArticleBlock(id: "Blk\(String(format: "%05d", $0))", kind: .paragraph, text: "Text \($0).") }
        let first = ArticleReaderLayout.build(doc, prefix: 10, column: 353, page: 393, theme: theme, scale: 3)
        XCTAssertEqual(first.count, 10)
    }

    func testWordsCountCaptions() {
        let img = ArticleImage(k: "r2:chat/C1/A1-a1.enc", w: 100, h: 100, cap: "Two words")
        let blocks = [ArticleBlock(id: "Para0001", kind: .paragraph, text: "one two three"),
                      ArticleBlock(id: "Imag0001", kind: .image(img)),
                      ArticleBlock(id: "Divi0001", kind: .divider)]
        XCTAssertEqual(ArticleReaderLayout.words(blocks), [3, 2, 0])
    }

    // MARK: Hero

    func testFocalRectCropsAroundTheFocus() {
        // A wide picture in a tall box: the crop is a thin vertical slice around x = 0.8.
        let r = ArticleHeroModel.focalRect(image: CGSize(width: 2000, height: 1000), view: CGSize(width: 400, height: 600),
                                           focus: CGPoint(x: 0.8, y: 0.5))
        XCTAssertEqual(r.height, 1, accuracy: 0.0001)
        XCTAssertLessThan(r.width, 1)
        XCTAssertEqual(r.midX, 0.8, accuracy: 0.0001)
        // Clamped at the edge.
        let edge = ArticleHeroModel.focalRect(image: CGSize(width: 2000, height: 1000), view: CGSize(width: 400, height: 600),
                                              focus: CGPoint(x: 1, y: 0.5))
        XCTAssertEqual(edge.maxX, 1, accuracy: 0.0001)
    }

    func testHeroIsAtLeastTheCoverHeight() {
        let m = ArticleHeroModel(eyebrow: "Channel", title: "A title", subtitle: "A line", rtl: false,
                                 coverRef: "r2:chat/C1/A1-c1.enc", coverBlurhash: nil, coverSize: CGSize(width: 4, height: 3),
                                 focus: CGPoint(x: 0.5, y: 0.5), heroColor: .black)
        let met = m.metrics(width: 393, screen: 852, safeTop: 59, scale: 1)
        XCTAssertEqual(met.cover, ArticleHeroModel.coverHeight(screen: 852))
        XCTAssertGreaterThanOrEqual(met.height, met.cover)
        XCTAssertEqual(ArticleHeroModel.coverHeight(screen: 600), 420)
    }

    func testHeroWithoutCoverIsAtLeast280() {
        let m = ArticleHeroModel(eyebrow: "Channel", title: "T", subtitle: nil, rtl: false, coverRef: nil,
                                 coverBlurhash: nil, coverSize: .zero, focus: .zero, heroColor: .systemBlue)
        XCTAssertGreaterThanOrEqual(m.metrics(width: 393, screen: 852, safeTop: 59, scale: 1).height, 280)
    }

    func testHeroTextColourFollowsTheHeroColour() {
        let light = ArticleHeroModel(eyebrow: "", title: "", subtitle: nil, rtl: false, coverRef: nil, coverBlurhash: nil,
                                     coverSize: .zero, focus: .zero, heroColor: .white)
        let dark = ArticleHeroModel(eyebrow: "", title: "", subtitle: nil, rtl: false, coverRef: nil, coverBlurhash: nil,
                                    coverSize: .zero, focus: .zero, heroColor: .black)
        XCTAssertEqual(light.titleColor, .black)
        XCTAssertEqual(dark.titleColor, .white)
    }

    // MARK: Post state

    func testPostStateReadsALiveCard() {
        let s = ArticlePostState(data: [
            "authorId": "u1", "article": ["v": 1, "rev": 3, "title": "Hello", "mins": 4],
            "reactionCounts": ["\u{1F44D}": 2, "x": -1], "replyCount": 5, "postSeq": 12, "edited": true,
            "imageUrl": "r2:chat/C1/A1-c1.enc",
        ])
        XCTAssertFalse(s.deleted)
        XCTAssertEqual(s.card?.rev, 3)
        XCTAssertEqual(s.card?.title, "Hello")
        XCTAssertEqual(s.reactionCounts, ["\u{1F44D}": 2])
        XCTAssertEqual(s.replyCount, 5)
        XCTAssertEqual(s.postSeq, 12)
        XCTAssertTrue(s.edited)
        XCTAssertEqual(s.imageUrl, "r2:chat/C1/A1-c1.enc")
    }

    func testPostStateNeverReadsACardOnATombstone() {
        let s = ArticlePostState(data: ["deleted": true, "deletedBy": "fariin", "article": ["title": "Old"]])
        XCTAssertTrue(s.deleted)
        XCTAssertTrue(s.removedByFariin)
        XCTAssertNil(s.card)
        let own = ArticlePostState(data: ["deleted": true, "deletedBy": "u1"])
        XCTAssertFalse(own.removedByFariin)
    }

    // MARK: Quoted part (SPEC 11.7)

    func testQuoteIsFoundInItsBlockWithItsRange() {
        let texts = ["The river rose 2 m in a week.", "An old farmer said: We planted twice. The first seeds never saw water."]
        let hit = ArticleQuoteFinder.find("\u{201C}We planted twice. The first seeds never saw water.\u{201D}", in: texts)
        XCTAssertEqual(hit?.index, 1)
        let ns = texts[1] as NSString
        XCTAssertEqual(hit.map { ns.substring(with: $0.range) }, "We planted twice. The first seeds never saw water.")
    }

    func testQuoteWithTheSendersOwnWordsStillLands() {
        let texts = ["Intro.", "We planted twice. The first seeds never saw water."]
        let hit = ArticleQuoteFinder.find("We planted twice. The first seeds never saw water.\nMust read for every farmer", in: texts)
        XCTAssertEqual(hit?.index, 1)
    }

    func testShortWordsAloneNeverLand() {
        XCTAssertNil(ArticleQuoteFinder.find("ok", in: ["ok then, the rains came late"]))
        XCTAssertTrue(ArticleQuoteFinder.candidates("  \u{201C}yes\u{201D} ").isEmpty)
    }

    func testQuoteNotInTheBodyIsNil() {
        XCTAssertNil(ArticleQuoteFinder.find("Nothing like this is in the article", in: ["The river rose.", "It fell."]))
    }

    func testSoftBreakInTheBlockMatchesANewlineInTheQuote() {
        let texts = ["In the rains,\u{2028}four times a day we measure."]
        let hit = ArticleQuoteFinder.find("In the rains,\nfour times a day", in: texts)
        XCTAssertEqual(hit?.index, 0)
        XCTAssertEqual(hit?.range.location, 0)
    }
}
