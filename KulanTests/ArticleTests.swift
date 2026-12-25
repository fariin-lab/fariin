import XCTest
import UIKit
@testable import Kulan

// Channel articles, the core (SPEC.md 8.6): total decode and read caps, canonical encode, the
// validator mirror, whole-block NFC with span remap, link rules, attributed round trip, card and
// fallback text, numbering, reason words, layout caps. Pure logic: no network, no Firestore.
final class ArticleTests: XCTestCase {

    private let ctx = ArticleCodec.Context(cid: "C1", aid: "A1")

    private func p(_ id: String, _ x: String, _ spans: [ArticleSpan] = []) -> ArticleBlock {
        ArticleBlock(id: id, kind: .paragraph, text: x, spans: spans)
    }

    private func img(_ id: String, _ n: Int, cid: String = "C1", aid: String = "A1") -> ArticleBlock {
        ArticleBlock(id: id, kind: .image(ArticleImage(k: "r2:chat/\(cid)/\(aid)-a\(n).enc", w: 800, h: 600)))
    }

    private func doc(title: String = "Title", _ blocks: [ArticleBlock]) -> ArticleDoc {
        var d = ArticleDoc()
        d.title = title
        d.blocks = blocks
        return d
    }

    // MARK: Decode

    func testExampleBodyDecodes() throws {
        let json = """
        {"v":1,"rev":2,"title":"How the Shabelle floods are measured","sum":"Three stations, one river.","sumAuto":false,
         "cover":{"k":"r2:chat/C1/A1-c1.enc","w":2400,"h":1500,"bh":"LKO2?U%2Tw=w]~RBVZRi};RPxuwH","fx":0.5,"fy":0.4,"tint":"#5B6E7A"},
         "blocks":[
          {"t":"p","id":"k2Jd8sQa","x":"The river rose 2 m in a week.","s":[[4,5,"b"],[19,9,"l","https://example.org/data"]]},
          {"t":"h1","id":"Hq81mZpr","x":"The stations"},
          {"t":"ol","id":"aa11bb22","x":"Beledweyne"},{"t":"ol","id":"aa11bb23","x":"Jowhar","lvl":0},
          {"t":"img","id":"Pp0xx9Lm","k":"r2:chat/C1/A1-a3.enc","w":2048,"h":1365,"bh":"L6PZfSi_.AyE_3t7t7R**0o#DgR4","cap":"Jowhar gauge","cr":"Photo: Ayaan"},
          {"t":"quote","id":"Qq19Lm2a","x":"We measure twice a day.\\nIn the rains, four times.","by":"Station keeper"},
          {"t":"hr","id":"Zz0Zz0Zz"},
          {"t":"code","id":"Cc77Cc77","x":"06:00  4.10 m\\n18:00  4.35 m"}]}
        """
        let d = try XCTUnwrap(ArticleCodec.decodeDoc(json: Data(json.utf8), context: ctx))
        XCTAssertEqual(d.rev, 2)
        XCTAssertEqual(d.blocks.count, 8)
        XCTAssertFalse(d.cutOff)
        XCTAssertEqual(d.cover?.tint, "#5B6E7A")
        XCTAssertEqual(d.blocks[0].spans.count, 2)
        XCTAssertEqual(d.blocks[0].spans[1].url, "https://example.org/data")
        XCTAssertEqual(d.blocks[4].image?.cap, "Jowhar gauge")
        if case .quote(let by) = d.blocks[5].kind { XCTAssertEqual(by, "Station keeper") } else { XCTFail("quote") }
        XCTAssertFalse(d.blocks.contains { $0.isUnknown })
    }

    func testUnknownAndBadBlocksNeverCrash() {
        let raw: [Any] = [
            ["t": "table", "id": "abcdefgh", "rows": 3] as [String: Any],          // unknown type
            ["t": "p", "id": "abcdefgi"],                         // missing x
            ["t": "p", "id": "no", "x": "short id"],              // bad id
            ["t": "img", "id": "abcdefgj", "k": "https://example.com/a.jpg", "w": 10, "h": 10] as [String: Any],   // https picture
            ["t": "img", "id": "abcdefgk", "k": "r2:chat/C9/A1-a1.enc", "w": 10, "h": 10] as [String: Any],  // other channel
            "not a block",
            ["t": "p", "id": "abcdefgl", "x": "fine"],
        ]
        let (blocks, cut) = ArticleCodec.decodeBlocks(raw, context: ctx)
        XCTAssertFalse(cut)
        XCTAssertEqual(blocks.count, 7)
        XCTAssertEqual(blocks.filter(\.isUnknown).count, 6)
        XCTAssertEqual(blocks.last?.text, "fine")
        // An unknown block goes back exactly as it came.
        let back = ArticleCodec.encodeBlock(blocks[0])
        XCTAssertEqual(back["t"] as? String, "table")
        XCTAssertEqual(back["rows"] as? Int, 3)
    }

    func testReadCapStopsAtOneThousandBlocks() {
        let raw: [Any] = (0..<1_001).map { ["t": "p", "id": String(format: "b%07d", $0), "x": "a"] }
        let (blocks, cut) = ArticleCodec.decodeBlocks(raw, context: ctx)
        XCTAssertTrue(cut)
        XCTAssertEqual(blocks.count, 1_000)
        // The phone's own draft is never cut.
        let (local, localCut) = ArticleCodec.decodeBlocks(raw, context: .local)
        XCTAssertFalse(localCut)
        XCTAssertEqual(local.count, 1_001)
    }

    func testNewerBodyVersionShowsHeaderOnly() {
        let raw: [String: Any] = ["v": 2, "title": "T", "blocks": [["t": "p", "id": "abcdefgh", "x": "x"]]]
        let d = ArticleCodec.decodeDoc(raw, context: ctx)
        XCTAssertTrue(d.needsNewerApp)
        XCTAssertTrue(d.blocks.isEmpty)
        XCTAssertEqual(d.title, "T")
    }

    func testBadSpansAreDroppedAlone() {
        let text = "a\u{1F600}b"   // a, surrogate pair, b: UTF-16 length 4
        let spans: [Any] = [
            [0, 1, "b"] as [Any],                     // ok
            [1, 1, "i"] as [Any],                     // ends inside the pair
            [0, 9, "u"] as [Any],                     // out of range
            [0, 4, "zz"] as [Any],                    // unknown kind
            [0, 1, "l", "javascript:x"] as [Any],     // bad link
            [1, 2, "st"] as [Any],                    // ok: the whole pair
        ]
        let out = ArticleCodec.decodeSpans(spans, text: text)
        XCTAssertEqual(out, [ArticleSpan(start: 0, len: 1, kind: .bold), ArticleSpan(start: 1, len: 2, kind: .strike)])
    }

    func testSpansStoredAsJSONStringDecode() {
        let out = ArticleCodec.decodeSpans("[[0,3,\"b\"],[4,2,\"l\",\"https://fariin.com\"]]", text: "abc de")
        XCTAssertEqual(out.count, 2)
        XCTAssertEqual(out[1].url, "https://fariin.com")
    }

    // MARK: Canonical encode

    func testCanonicalSpansSortAndMerge() {
        let s = [ArticleSpan(start: 5, len: 2, kind: .bold), ArticleSpan(start: 0, len: 3, kind: .bold),
                 ArticleSpan(start: 3, len: 2, kind: .bold), ArticleSpan(start: 0, len: 2, kind: .italic)]
        let c = ArticleCodec.canonicalSpans(s, dropOverlappingLinks: false)
        XCTAssertEqual(c, [ArticleSpan(start: 0, len: 7, kind: .bold), ArticleSpan(start: 0, len: 2, kind: .italic)])
    }

    func testStartNumberOnlyOnFirstItemOfRun() {
        let blocks = [
            ArticleBlock(id: "aaaaaaa1", kind: .numbered(level: 0, start: 3), text: "x"),
            ArticleBlock(id: "aaaaaaa2", kind: .numbered(level: 0, start: 7), text: "y"),
        ]
        let c = ArticleCodec.canonicalBlocks(blocks, dropEmptyText: false)
        XCTAssertEqual(c[0].kind, .numbered(level: 0, start: 3))
        XCTAssertEqual(c[1].kind, .numbered(level: 0, start: nil))
    }

    func testEmptyTextBlocksDroppedOnlyForPublish() {
        let d = doc([p("aaaaaaa1", "  "), p("aaaaaaa2", "Hello")])
        XCTAssertEqual((ArticleCodec.wireDoc(d, forPublish: true)["blocks"] as? [Any])?.count, 1)
        XCTAssertEqual((ArticleCodec.wireDoc(d, forPublish: false)["blocks"] as? [Any])?.count, 2)
    }

    func testLocalPicturesNeverSent() {
        var d = doc([p("aaaaaaa1", "Hi"), ArticleBlock(id: "aaaaaaa2", kind: .image(ArticleImage(k: "local:xyz", w: 10, h: 10)))])
        d.cover = ArticleCover(k: "local:abc", w: 10, h: 10)
        let wire = ArticleCodec.wireDoc(d, forPublish: false)
        XCTAssertEqual((wire["blocks"] as? [Any])?.count, 1)
        XCTAssertTrue(wire["cover"] is NSNull)
        // ...but the phone's own file keeps them.
        let local = ArticleCodec.decodeDoc(json: ArticleCodec.localJSON(d)!, context: .local)
        XCTAssertEqual(local?.blocks.count, 2)
        XCTAssertEqual(local?.cover?.k, "local:abc")
    }

    func testNumberingLabels() {
        let b = [
            ArticleBlock(id: "aaaaaaa1", kind: .numbered(level: 0, start: nil), text: "a"),
            ArticleBlock(id: "aaaaaaa2", kind: .numbered(level: 0, start: nil), text: "b"),
            ArticleBlock(id: "aaaaaaa3", kind: .bullet(level: 1), text: "c"),
            ArticleBlock(id: "aaaaaaa4", kind: .numbered(level: 0, start: nil), text: "d"),
            p("aaaaaaa5", "break"),
            ArticleBlock(id: "aaaaaaa6", kind: .numbered(level: 0, start: 5), text: "e"),
            ArticleBlock(id: "aaaaaaa7", kind: .numbered(level: 1, start: nil), text: "f"),
            ArticleBlock(id: "aaaaaaa8", kind: .numbered(level: 1, start: nil), text: "g"),
        ]
        let l = ArticleNumbering.labels(b)
        XCTAssertEqual(l["aaaaaaa1"], "1.")
        XCTAssertEqual(l["aaaaaaa2"], "2.")
        XCTAssertNil(l["aaaaaaa3"])
        XCTAssertEqual(l["aaaaaaa4"], "3.")
        XCTAssertEqual(l["aaaaaaa6"], "5.")
        XCTAssertEqual(l["aaaaaaa7"], "a.")
        XCTAssertEqual(l["aaaaaaa8"], "b.")
        XCTAssertEqual(ArticleNumbering.roman(14), "xiv")
        XCTAssertEqual(ArticleNumbering.alpha(27), "aa")
    }

    // MARK: NFC

    func testWholeBlockNFCRemapsSpans() {
        let text = "Cafe\u{301} x"   // 7 UTF-16 units, NFC is 6
        let spans = [ArticleSpan(start: 0, len: 5, kind: .bold),    // ends after the accent
                     ArticleSpan(start: 4, len: 3, kind: .italic)]  // starts inside "e + accent"
        let (t, s) = ArticleNFC.normalize(text, spans: spans)
        XCTAssertTrue(ArticleNFC.isNFC(t))
        XCTAssertEqual(t.utf16.count, 6)
        XCTAssertEqual(s, [ArticleSpan(start: 0, len: 4, kind: .bold), ArticleSpan(start: 3, len: 3, kind: .italic)])
    }

    func testArabicSpanEdgeBeforeCombiningMark() {
        let text = "\u{0627}\u{0654}\u{0628}"   // alef + hamza above + beh -> NFC composes the first two
        let (t, s) = ArticleNFC.normalize(text, spans: [ArticleSpan(start: 1, len: 2, kind: .bold),
                                                        ArticleSpan(start: 0, len: 1, kind: .italic)])
        XCTAssertEqual(Array(t.unicodeScalars).map(\.value), [0x0623, 0x0628])
        // Neither span cuts the composed letter from its mark.
        XCTAssertEqual(s, [ArticleSpan(start: 0, len: 2, kind: .bold), ArticleSpan(start: 0, len: 1, kind: .italic)])
    }

    // MARK: Links

    func testLinkRules() {
        XCTAssertNil(ArticleLinks.clean("javascript:alert(1)"))
        XCTAssertNil(ArticleLinks.clean("JaVaScRiPt:alert(1)"))
        XCTAssertNil(ArticleLinks.clean(" javascript:alert(1)"))
        XCTAssertNil(ArticleLinks.clean("data:text/html,hi"))
        XCTAssertNil(ArticleLinks.clean("kulan://u/someone"))
        XCTAssertFalse(ArticleLinks.isValid(" javascript:x"))
        XCTAssertFalse(ArticleLinks.isValid("https://fariin.com@evil.com/"))
        XCTAssertFalse(ArticleLinks.isValid("https://fariin.com:8080/"))
        XCTAssertFalse(ArticleLinks.isValid("https://localhost/"))
        XCTAssertFalse(ArticleLinks.isValid("https://fariin.com/\u{202E}gnp.exe"))
        XCTAssertFalse(ArticleLinks.isValid("HTTPS://fariin.com"))   // the wire form is lower case
        XCTAssertTrue(ArticleLinks.isValid("https://fariin.com:443/help"))
        XCTAssertEqual(ArticleLinks.clean("fariin.com/help"), "https://fariin.com/help")
        XCTAssertEqual(ArticleLinks.clean("HTTPS://Fariin.com/A"), "https://fariin.com/A")
        XCTAssertEqual(ArticleLinks.clean("b\u{00FC}cher.de"), "https://xn--bcher-kva.de")
        XCTAssertEqual(ArticleLinks.clean("https://b\u{00FC}cher.de:443/p?q=1"), "https://xn--bcher-kva.de:443/p?q=1")
        XCTAssertFalse(ArticleLinks.isValid("https://xn--bcher-kva.de@evil.com"))
        XCTAssertFalse(ArticleLinks.isValid("https://xn--bcher-kva.de:8080"))
        XCTAssertEqual(ArticleLinks.clean("hodan@example.com"), "mailto:hodan@example.com")
        XCTAssertTrue(ArticleLinks.isValid("tel:+25261"))
        XCTAssertFalse(ArticleLinks.isValid("tel:+252 61"))
        XCTAssertEqual(Punycode.encodeLabel("b\u{00FC}cher"), "xn--bcher-kva")
        XCTAssertEqual(Punycode.encodeLabel("fariin"), "fariin")
    }

    // MARK: Validator

    func testValidatorFindsWhatTheServerRefuses() {
        func issue(_ d: ArticleDoc, _ m: ArticleValidator.Mode = .draft) -> ArticleReason? {
            ArticleValidator.firstIssue(d, mode: m, cid: "C1", aid: "A1")?.reason
        }
        XCTAssertNil(issue(doc([p("aaaaaaa1", "Hello"), img("aaaaaaa2", 1)]), .publish))
        XCTAssertNil(issue(doc(title: "\u{1F469}\u{200D}\u{1F4BB} Code", [p("aaaaaaa1", "Hello")]), .publish))
        XCTAssertEqual(issue(doc([ArticleBlock(id: "aaaaaaa1", kind: .heading, text: "a\nb")])), .badText)
        XCTAssertEqual(issue(doc([p("aaaaaaa1", "a\tb")])), .badText)
        XCTAssertEqual(issue(doc([p("aaaaaaa1", "a" + String(repeating: "\u{200E}", count: 11) + "b")])), .badText)
        XCTAssertEqual(issue(doc([p("aaaaaaa1", "a\u{202E}b")])), .badText)
        XCTAssertEqual(issue(doc([p("aaaaaaa1", "e\u{301}")])), .badText)   // not NFC
        XCTAssertEqual(issue(doc(title: "\u{200D}Hi", [p("aaaaaaa1", "x")])), .badText)
        XCTAssertEqual(issue(doc([img("aaaaaaa1", 1, cid: "C2")])), .badFile)
        XCTAssertEqual(issue(doc([img("aaaaaaa1", 1, aid: "A2")])), .badFile)
        XCTAssertEqual(issue(doc([img("aaaaaaa1", 1), img("aaaaaaa2", 1)])), .badFile)
        XCTAssertEqual(issue(doc([p("aaaaaaa1", "x"), p("aaaaaaa1", "y")])), .badBlock)
        XCTAssertEqual(issue(doc([p("bad", "x")])), .badBlock)
        XCTAssertEqual(issue(doc([p("aaaaaaa1", "  ")]), .publish), .empty)
        XCTAssertEqual(issue(doc(title: "", [p("aaaaaaa1", "Hello")]), .publish), .title)
        XCTAssertNil(issue(doc(title: "", [p("aaaaaaa1", "")]), .draft))
        // A keyboard suggestion leaves a space after the title: Publish sends it trimmed.
        XCTAssertNil(issue(doc(title: " Title ", [p("aaaaaaa1", "Hello")]), .publish))
        XCTAssertEqual(ArticleCodec.wireDoc(doc(title: " Title ", [p("aaaaaaa1", "Hello")]), forPublish: true)["title"] as? String, "Title")
        XCTAssertEqual(ArticleCodec.wireDoc(doc(title: "Title ", [p("aaaaaaa1", "Hello")]), forPublish: false)["title"] as? String, "Title ")
        let pics = (1...31).map { img(String(format: "img%05d", $0), $0) }
        XCTAssertEqual(issue(doc(pics)), .tooManyImgs)
        let overlapLinks = p("aaaaaaa1", "abcdefgh", [ArticleSpan(start: 0, len: 4, kind: .link, url: "https://a.com"),
                                                     ArticleSpan(start: 2, len: 4, kind: .link, url: "https://b.com")])
        XCTAssertEqual(issue(doc([overlapLinks])), .badSpan)
        let codeOverLink = p("aaaaaaa1", "abcdefgh", [ArticleSpan(start: 0, len: 4, kind: .code),
                                                     ArticleSpan(start: 2, len: 4, kind: .link, url: "https://a.com")])
        XCTAssertEqual(issue(doc([codeOverLink])), .badSpan)
        let badLink = p("aaaaaaa1", "abcd", [ArticleSpan(start: 0, len: 4, kind: .link, url: "javascript:x")])
        XCTAssertEqual(issue(doc([badLink])), .badLink)
        let spanInHeading = ArticleBlock(id: "aaaaaaa1", kind: .heading, text: "abcd", spans: [ArticleSpan(start: 0, len: 2, kind: .bold)])
        // Spans on a heading are dropped by canonicalisation (the type takes none), never sent.
        XCTAssertNil(issue(doc([spanInHeading])))
    }

    func testTooLongReportsHowMuch() {
        let long = String(repeating: "a", count: 5_000)
        let blocks = (0..<11).map { p(String(format: "long%04d", $0), long) }
        let i = ArticleValidator.firstIssue(doc(title: "T", blocks), mode: .draft, cid: "C1", aid: "A1")
        XCTAssertEqual(i?.reason, .tooLong)
        XCTAssertEqual(i?.over, 1)   // title 1 + ten blocks of 5,000 = 50,001
    }

    // MARK: Attributed text round trip

    func testAttributedRoundTrip() {
        let blocks: [ArticleBlock] = [
            p("aaaaaaa1", "Bold and a link\nsecond line", [ArticleSpan(start: 0, len: 4, kind: .bold),
                                                          ArticleSpan(start: 0, len: 4, kind: .italic),
                                                          ArticleSpan(start: 11, len: 4, kind: .link, url: "https://fariin.com")]),
            ArticleBlock(id: "aaaaaaa2", kind: .heading, text: "Heading"),
            ArticleBlock(id: "aaaaaaa3", kind: .subheading, text: "Sub"),
            ArticleBlock(id: "aaaaaaa4", kind: .quote(by: "Ayaan"), text: "Quoted\nverse", spans: [ArticleSpan(start: 0, len: 6, kind: .underline)]),
            ArticleBlock(id: "aaaaaaa5", kind: .bullet(level: 1), text: "Item \u{1F600}", spans: [ArticleSpan(start: 5, len: 2, kind: .strike)]),
            ArticleBlock(id: "aaaaaaa6", kind: .numbered(level: 0, start: 3), text: "Three", spans: [ArticleSpan(start: 0, len: 5, kind: .code)]),
            ArticleBlock(id: "aaaaaaa7", kind: .pull, text: "Pull"),
            ArticleBlock(id: "aaaaaaa8", kind: .code, text: "a\n\tb"),
            p("aaaaaaa9", ""),
            p("aaaaaab1", "\u{0628}\u{0633}\u{0645} RTL"),
        ]
        let attributed = ArticleText.attributed(blocks: blocks, styling: ArticlePlainStyling())
        XCTAssertFalse(attributed.string.contains("Bold and a link\n"))   // soft break became U+2028
        let back = ArticleText.blocks(from: attributed)
        XCTAssertEqual(back, blocks)
    }

    func testSplitParagraphGetsNewIdForSecondHalf() {
        let a = ArticleText.attributed(blocks: [p("aaaaaaa1", "OneTwo")], styling: ArticlePlainStyling())
        a.insert(NSAttributedString(string: "\n", attributes: a.attributes(at: 2, effectiveRange: nil)), at: 3)
        let back = ArticleText.blocks(from: a)
        XCTAssertEqual(back.count, 2)
        XCTAssertEqual(back[0].id, "aaaaaaa1")
        XCTAssertNotEqual(back[1].id, "aaaaaaa1")
        XCTAssertEqual(back[1].text, "Two")
    }

    // MARK: Card and fallback

    func testCardDecodes() {
        let c = ArticleCard(map: ["v": 1, "rev": 2, "title": "T", "sum": "S", "mins": 6, "words": 1312, "imgs": 7,
                                  "dir": "rtl", "cv": ["fx": 0.5, "fy": 0.4, "tint": "#5B6E7A"] as [String: Any],
                                  "ed": 1_700_000_000_000.0])
        XCTAssertEqual(c?.rev, 2)
        XCTAssertEqual(c?.dir, .rtl)
        XCTAssertEqual(c?.hasCover, true)
        XCTAssertEqual(c?.coverTint, "#5B6E7A")
        XCTAssertEqual(c?.editedAt, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertNil(ArticleCard(map: ["v": 1]))   // no title: not a card
        XCTAssertEqual(ArticleCard(map: ["title": "T", "mins": "six"])?.mins, 1)   // wrong type, safe value
    }

    func testFallbackTextAndFmt() {
        let title = "\u{1F469}\u{200D}\u{1F4BB} Code"   // UTF-16 length 10
        let (text, fmt) = ArticleCodec.fallbackText(title: title, sum: "Sum", cid: "C1", aid: "A1")
        XCTAssertEqual(text, title + "\n\nSum\n\nUpdate Fariin to read the full article:\nhttps://fariin.com/c/C1/A1")
        let linkStart = (title + "\n\nSum\n\nUpdate Fariin to read the full article:\n").utf16.count
        XCTAssertTrue(fmt.hasPrefix("[[0,10,\"b\"],[\(linkStart),"))
        let noSum = ArticleCodec.fallbackText(title: "T", sum: "", cid: "C1", aid: "A1").text
        XCTAssertEqual(noSum, "T\n\nUpdate Fariin to read the full article:\nhttps://fariin.com/c/C1/A1")
    }

    func testFileNames() {
        XCTAssertEqual(ArticleFiles.bodyPictureNumber("r2:chat/C1/A1-a3.enc", cid: "C1", aid: "A1"), 3)
        XCTAssertNil(ArticleFiles.bodyPictureNumber("r2:chat/C1/A1-a0.enc", cid: "C1", aid: "A1"))
        XCTAssertNil(ArticleFiles.bodyPictureNumber("r2:chat/C1/A1-a400.enc", cid: "C1", aid: "A1"))
        XCTAssertNil(ArticleFiles.bodyPictureNumber("r2:chat/C1/A1-c3.enc", cid: "C1", aid: "A1"))
        let storage = "https://firebasestorage.googleapis.com/v0/b/x.appspot.com/o/chat%2FC1%2FA1-c2.enc?alt=media&token=t"
        XCTAssertEqual(ArticleFiles.coverNumber(storage, cid: "C1", aid: "A1"), 2)
        XCTAssertEqual(ArticleFiles.fileName(storage), "A1-c2.enc")
    }

    // MARK: Words

    func testEveryReasonHasPlainWords() {
        for r in ArticleReason.allCases {
            let t = r.text(name: "Hodan", host: "evil.com")
            XCTAssertFalse(t.isEmpty, r.rawValue)
            XCTAssertFalse(t.contains("\u{2014}"), r.rawValue)
        }
        XCTAssertEqual(ArticleReason.takenOver.text(name: "Hodan"),
                       "Hodan took over editing this article. Your text is kept on this phone.")
    }

    func testWordCountAndReadTime() {
        XCTAssertEqual(ArticleUnicode.wordCount("one two  -- three 4"), 4)
        var d = doc([p("aaaaaaa1", String(repeating: "word ", count: 400))])
        d.blocks.append(img("aaaaaaa2", 1))
        let st = ArticleCodec.localStats(d)
        XCTAssertEqual(st.words, 400)
        XCTAssertEqual(st.mins, 2)
    }

    // MARK: Look and layout

    func testAccentAlwaysReadsOnThePage() {
        for page in ArticlePageTheme.allCases {
            for accent in [UIColor.yellow, UIColor(red: 0.1, green: 0.1, blue: 0.4, alpha: 1), UIColor.cyan] {
                let t = ArticleTheme(page: page, accent: accent)
                XCTAssertGreaterThanOrEqual(ArticleColor.contrast(t.accent, t.palette.page), 4.5, "\(page)")
            }
        }
    }

    func testPictureHeightCappedAndNeverUpscaled() {
        let theme = ArticleTheme(page: .paper, accent: nil)
        let tall = ArticleBlock(id: "aaaaaaa1", kind: .image(ArticleImage(k: "r2:chat/C1/A1-a1.enc", w: 1000, h: 4000)))
        let l = ArticleLayout.layout(tall, column: 300, page: 340, theme: theme, listLabel: nil, displayScale: 2)
        XCTAssertEqual(l.mediaFrame.height, 375)
        let small = ArticleBlock(id: "aaaaaaa2", kind: .image(ArticleImage(k: "r2:chat/C1/A1-a2.enc", w: 200, h: 100)))
        let s = ArticleLayout.layout(small, column: 300, page: 340, theme: theme, listLabel: nil, displayScale: 2)
        XCTAssertEqual(s.mediaFrame.width, 100)
        XCTAssertEqual(s.mediaFrame.minX, 100)   // centred
        let para = ArticleLayout.layout(p("aaaaaaa3", "Hello there"), column: 300, page: 340, theme: theme,
                                        listLabel: nil, displayScale: 2)
        XCTAssertGreaterThan(para.height, 0)
    }
}
