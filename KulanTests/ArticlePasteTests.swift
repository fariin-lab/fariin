import XCTest
import UIKit
@testable import Kulan

// Rich paste into the article editor (owner 2026-12-02: a copied web article pasted as plain
// paragraphs, table cells glued). HTML samples shaped like what browsers, office apps and docs
// sites put on the pasteboard. Pure logic: no pasteboard, no WebKit.
final class ArticlePasteTests: XCTestCase {

    private func convert(_ html: String) -> [ArticleBlock] {
        ArticlePasteHTML.convert(html).blocks
    }

    private func kinds(_ blocks: [ArticleBlock]) -> [ArticleBlock.Kind] { blocks.map(\.kind) }
    private func texts(_ blocks: [ArticleBlock]) -> [String] { blocks.map(\.text) }

    // MARK: Headings, paragraphs, marks, links

    func testHeadingsParagraphsAndMarks() {
        let html = """
        <html><head><title>Page</title><style>h1 { color: red }</style></head><body>
        <h1>Getting started</h1>
        <p>Hello <b>bold</b> and <em>it</em> <a href="https://example.com/x">link</a>.</p>
        <h2>Install</h2>
        <p>Run <code>npm i logore</code> then <u>check</u> the <s>old</s> notes.</p>
        </body></html>
        """
        let b = convert(html)
        XCTAssertEqual(kinds(b), [.heading, .paragraph, .subheading, .paragraph])
        XCTAssertEqual(texts(b), ["Getting started", "Hello bold and it link.", "Install",
                                  "Run npm i logore then check the old notes."])
        XCTAssertEqual(b[1].spans, [
            ArticleSpan(start: 6, len: 4, kind: .bold),
            ArticleSpan(start: 15, len: 2, kind: .italic),
            ArticleSpan(start: 18, len: 4, kind: .link, url: "https://example.com/x"),
        ])
        XCTAssertEqual(b[3].spans, [
            ArticleSpan(start: 4, len: 12, kind: .code),
            ArticleSpan(start: 22, len: 5, kind: .underline),
            ArticleSpan(start: 32, len: 3, kind: .strike),
        ])
    }

    func testHighestHeadingLevelBecomesTheHeading() {
        let b = convert("<h2>Section</h2><p>a</p><h3>Part</h3><h4>Deeper</h4>")
        XCTAssertEqual(kinds(b), [.heading, .paragraph, .subheading, .subheading])
    }

    func testOnlyWebAndMailLinksSurvive() {
        let b = convert("""
        <p><a href="javascript:alert(1)">x</a> <a href="/docs">y</a> <a href=" mailto:a@b.com ">z</a> \
        <a href="file:///etc/passwd">w</a></p>
        """)
        XCTAssertEqual(texts(b), ["x y z w"])
        XCTAssertEqual(b[0].spans, [ArticleSpan(start: 4, len: 1, kind: .link, url: "mailto:a@b.com")])
    }

    func testLinkAcrossBoldStaysOneLink() {
        let b = convert("<p><a href='https://fariin.com/help'>see <b>the</b> help</a></p>")
        XCTAssertEqual(texts(b), ["see the help"])
        XCTAssertEqual(b[0].spans, [
            ArticleSpan(start: 0, len: 12, kind: .link, url: "https://fariin.com/help"),
            ArticleSpan(start: 4, len: 3, kind: .bold),
        ].sorted { ($0.start, $0.kind.order) < ($1.start, $1.kind.order) })
    }

    // MARK: Lists

    func testNestedListsAndNumberedStart() {
        let html = """
        <ul>
          <li>One</li>
          <li><p>Two</p>
            <ul><li>Two A<ul><li>Deep<ul><li>Deeper still</li></ul></li></ul></li></ul>
          </li>
          <li>Three</li>
        </ul>
        <ol start="3"><li>C</li><li>D</li></ol>
        """
        let b = convert(html)
        XCTAssertEqual(texts(b), ["One", "Two", "Two A", "Deep", "Deeper still", "Three", "C", "D"])
        XCTAssertEqual(kinds(b), [
            .bullet(level: 0), .bullet(level: 0), .bullet(level: 1), .bullet(level: 2),
            .bullet(level: ArticleContract.maxListLevel),   // capped
            .bullet(level: 0), .numbered(level: 0, start: 3), .numbered(level: 0, start: nil),
        ])
    }

    func testListItemWithTwoParagraphsStaysOneItem() {
        let b = convert("<ol><li><p>First line</p><p>same item</p></li><li>Next</li></ol>")
        XCTAssertEqual(texts(b), ["First line same item", "Next"])
        XCTAssertEqual(kinds(b), [.numbered(level: 0, start: nil), .numbered(level: 0, start: nil)])
    }

    // MARK: Tables

    func testTableRowsBecomeParagraphsWithSeparatedCells() {
        let html = """
        <h3>Packages &amp; Ecosystem</h3>
        <table>
          <thead><tr><th>Logo</th><th>Package</th><th>Version</th><th>Downloads</th><th>Links</th></tr></thead>
          <tbody>
            <tr>
              <td><img src="https://example.com/logo.png" alt=""></td>
              <td><a href="https://www.npmjs.com/package/logoreicon">logoreicon</a></td>
              <td>npm</td>
              <td>npm downloads</td>
              <td><a href="https://example.com/guide">Guide</a> · <a href="https://example.com/src">Source</a></td>
            </tr>
          </tbody>
        </table>
        """
        let out = ArticlePasteHTML.convert(html)
        XCTAssertTrue(out.droppedPictures)
        let b = out.blocks
        XCTAssertEqual(texts(b), [
            "Packages & Ecosystem",
            "Logo \u{00B7} Package \u{00B7} Version \u{00B7} Downloads \u{00B7} Links",
            "logoreicon \u{00B7} npm \u{00B7} npm downloads \u{00B7} Guide \u{00B7} Source",
        ])
        XCTAssertEqual(kinds(b), [.heading, .paragraph, .paragraph])
        // Header cells are bold, the separators are not.
        XCTAssertEqual(b[1].spans.filter { $0.kind == .bold }.count, 5)
        XCTAssertEqual(b[1].spans.first, ArticleSpan(start: 0, len: 4, kind: .bold))
        XCTAssertEqual(b[2].spans.filter { $0.kind == .link }.map(\.url), [
            "https://www.npmjs.com/package/logoreicon", "https://example.com/guide", "https://example.com/src",
        ])
    }

    func testPlainTextTableCellsAreNotGlued() {
        let b = ArticlePaste.blocks(fromPlain: "Logo\tPackage\tVersion\nlogore\t\tnpm\n")
        XCTAssertEqual(texts(b), ["Logo \u{00B7} Package \u{00B7} Version", "logore \u{00B7} npm"])
    }

    // MARK: Quotes, code, rules, breaks

    func testBlockquoteParagraphsAreOneQuote() {
        let b = convert("<blockquote><p>First</p>\n<p>Second <i>line</i></p></blockquote><p>After</p>")
        XCTAssertEqual(kinds(b), [.quote(by: nil), .paragraph])
        XCTAssertEqual(texts(b), ["First\nSecond line", "After"])
        XCTAssertEqual(b[0].spans, [ArticleSpan(start: 13, len: 4, kind: .italic)])
    }

    func testPreBecomesCodeKeepingWhitespace() {
        let b = convert("<p>Example:</p><pre><code>\nlet a = 1\n  let b = a &lt; 2\n\tdone()\n</code></pre>")
        XCTAssertEqual(kinds(b), [.paragraph, .code])
        XCTAssertEqual(b[1].text, "let a = 1\n  let b = a < 2\n\tdone()")
        XCTAssertEqual(b[1].spans, [])
    }

    func testRuleAndBreaks() {
        let b = convert("<p>a<br>b<br><br>c</p><hr><hr/><p>d</p><hr>")
        XCTAssertEqual(kinds(b), [.paragraph, .paragraph, .divider, .paragraph])
        XCTAssertEqual(texts(b), ["a\nb", "c", "", "d"])
    }

    func testBreakInAListItemIsASpace() {
        let b = convert("<ul><li>one<br>two</li></ul>")
        XCTAssertEqual(texts(b), ["one two"])
    }

    // MARK: Clean-up

    func testScriptsStylesCommentsHiddenAndEntities() {
        let html = """
        <!--StartFragment--><style>p{margin:0}</style><script>document.write("<p>bad</p>")</script>
        <p>Fish &amp; chips&nbsp;&mdash; &#x263A; &#8212; &unknown; 5 &lt; 6</p>
        <p>Keep<span style="display: none">Hidden</span><span aria-hidden="true">#</span></p>
        <button>Copy</button><svg><title>icon</title><path d="M0"/></svg>
        <!--EndFragment-->
        """
        let b = convert(html)
        XCTAssertEqual(texts(b), ["Fish & chips \u{2014} \u{263A} \u{2014} &unknown; 5 < 6", "Keep"])
    }

    func testWhitespaceCollapses() {
        let b = convert("<div>\n   Hello\n\n   <span>world</span>   </div>\n<div>  next  </div>")
        XCTAssertEqual(texts(b), ["Hello world", "next"])
    }

    func testOfficeStyleSpans() {
        // Office/online docs: bold and italic as inline styles, a normal-weight wrapper <b>.
        let html = """
        <meta charset="utf-8"><b style="font-weight:normal;" id="docs-internal-guid-1">\
        <p dir="ltr"><span style="font-weight:700;">Bold</span><span style="font-weight:400;"> plain </span>\
        <span style="font-style:italic;">slanted</span> <span style="font-family:'Courier New';">mono</span></p></b>
        """
        let b = convert(html)
        XCTAssertEqual(texts(b), ["Bold plain slanted mono"])
        XCTAssertEqual(b[0].spans, [
            ArticleSpan(start: 0, len: 4, kind: .bold),
            ArticleSpan(start: 11, len: 7, kind: .italic),
            ArticleSpan(start: 19, len: 4, kind: .code),
        ])
    }

    func testUnclosedTagsAndBrokenMarkup() {
        let b = convert("<p>one<p>two<li>three<b>bold</p>four <x-tag a=1>five</x-tag> 1 < 2")
        // A browser shows: one / two / a list item "threebold four five 1 < 2".
        XCTAssertEqual(texts(b), ["one", "two", "threebold four five 1 < 2"])
        XCTAssertEqual(b.last?.kind, .bullet(level: 0))
        XCTAssertFalse(b.contains { $0.text.isEmpty && $0.isText })
    }

    func testLongParagraphIsCutToTheLimit() {
        let long = String(repeating: "word ", count: 1_500)   // 7,500 characters
        let b = convert("<p>\(long)</p><h1>\(String(repeating: "h", count: 300))</h1>")
        XCTAssertTrue(b.allSatisfy { ($0.textLimit ?? .max) >= $0.text.unicodeScalars.count })
        XCTAssertEqual(b.filter { $0.kind == .paragraph }.count, 3)   // 2 pieces + the too-long heading
        XCTAssertEqual(b.map(\.text).joined().filter { $0 == "w" }.count, 1_500)
    }

    func testManySoftBreaksBecomeLines() {
        let lines = (1...60).map { "l\($0)" }.joined(separator: "<br>")
        let b = convert("<p>\(lines)</p>")
        XCTAssertEqual(b.count, 60)
        XCTAssertTrue(b.allSatisfy { $0.kind == .paragraph && !$0.text.contains("\n") })
    }

    func testBlockIdsAreFreshAndUnique() {
        let b = convert("<p>a</p><p>b</p><ul><li>c</li></ul>")
        XCTAssertEqual(Set(b.map(\.id)).count, b.count)
        XCTAssertTrue(b.allSatisfy { ArticleContract.isBlockId($0.id) })
    }

    // MARK: Copy -> HTML -> paste

    func testCopiedHTMLRoundTrips() {
        let blocks: [ArticleBlock] = [
            ArticleBlock(id: "AAAAAAAA", kind: .heading, text: "Title"),
            ArticleBlock(id: "AAAAAAAB", kind: .paragraph, text: "Hi bold <tag> & link\nnext",
                         spans: [ArticleSpan(start: 3, len: 4, kind: .bold),
                                 ArticleSpan(start: 16, len: 4, kind: .link, url: "https://fariin.com/a?b=1&c=2")]),
            ArticleBlock(id: "AAAAAAAC", kind: .subheading, text: "Sub"),
            ArticleBlock(id: "AAAAAAAD", kind: .bullet(level: 0), text: "a"),
            ArticleBlock(id: "AAAAAAAE", kind: .bullet(level: 1), text: "b"),
            ArticleBlock(id: "AAAAAAAF", kind: .numbered(level: 0, start: 4), text: "c"),
            ArticleBlock(id: "AAAAAAAG", kind: .numbered(level: 0, start: nil), text: "d"),
            ArticleBlock(id: "AAAAAAAH", kind: .quote(by: nil), text: "q", spans: [ArticleSpan(start: 0, len: 1, kind: .italic)]),
            ArticleBlock(id: "AAAAAAAI", kind: .code, text: "x < 1\n  y"),
            ArticleBlock(id: "AAAAAAAJ", kind: .divider),
            ArticleBlock(id: "AAAAAAAK", kind: .paragraph, text: "end"),
        ]
        let back = convert(ArticleCopyHTML.html(blocks))
        XCTAssertEqual(kinds(back), kinds(blocks))
        XCTAssertEqual(texts(back), texts(blocks))
        XCTAssertEqual(back.map(\.spans), blocks.map(\.spans))
    }
}
