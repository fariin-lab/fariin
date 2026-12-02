import UIKit

// THE DOORS INTO ARTICLES FROM THE REST OF THE APP (SPEC 4.4, 4.3.2).
//
// Every place outside the reader and the editor that opens one of them comes through here: the
// card's tap in a channel, the attach sheet's "Article" tile, the long-press "Edit article", a post
// link that lands on an article. One file, so the card lane never reaches into the reader's or the
// editor's types beyond the two calls below.
//
//   * Reader: `ArticleOpener.open(cid:aid:from:card:)`, the single reader entry SPEC 4.2 names.
//   * Writer: `writerDoor` when a caller set one, else `ArticleWiring`'s door into the editor
//     (`ArticleEditor.start` / `openEdit`). The writer doors are hidden whenever
//     `ArticleFeature.canWrite` is false.

@MainActor enum ArticleEntry {

    // MARK: Reader

    private static var lastOpen: (aid: String, at: CFTimeInterval)?

    /// Opens the reader on a live article card. A second tap on the same card within 0.8 s is the
    /// same open (the row's tap and a quick second touch), never a second reader.
    /// - quoted: words quoted from the article; nil = a quote noted for this post by
    ///   `noteLandingQuote`, if one is still fresh (SPEC 11.7: open at the quoted part).
    /// - coverRef / coverBlurhash: the cover the card drew, so the reader's hero starts with it.
    static func openReader(cid: String, aid: String, card: ArticleCard, from source: UIView?,
                           quoted: String? = nil, coverRef: String? = nil, coverBlurhash: String? = nil) {
        guard !cid.isEmpty, !aid.isEmpty else { return }
        let now = CACurrentMediaTime()
        if let last = lastOpen, last.aid == aid, now - last.at < 0.8 { return }
        lastOpen = (aid, now)
        // No source view (the long-press "Open article", a post link) = a cross-fade, never a zoom
        // out of the whole screen.
        guard WebLink.topViewController() != nil else { return }
        let q = quoted ?? takeLandingQuote(aid: aid)
        DiagLog.add("ARTICLE# open cid=\(cid.suffix(5)) aid=\(aid.suffix(5)) rev=\(card.rev) q=\(q != nil)")
        ArticleOpener.open(cid: cid, aid: aid, from: source, card: card, quoted: q,
                           coverRef: coverRef, coverBlurhash: coverBlurhash)
    }

    // MARK: Quoted part (SPEC 11.7, quote flow step 12)

    /// The words of a quote whose card was just tapped, kept for the article post `mid` until the
    /// chat that lands on that post opens its reader (same 15 s as `openReaderOnLanding`).
    private static var landingQuote: (mid: String, text: String, until: CFTimeInterval)?

    /// Called by a quote's tap before it goes to the quoted article post. `text` is what the quote
    /// carries (the quoted sentence, maybe with the sender's own words); the reader looks for it in
    /// the body and opens there, or opens as usual when it is not found.
    static func noteLandingQuote(mid: String, text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mid.isEmpty, !t.isEmpty else { landingQuote = nil; return }
        landingQuote = (mid, t, CACurrentMediaTime() + 15)
    }

    /// The noted quote for `aid`, once; nil when none, another post's, or stale.
    static func takeLandingQuote(aid: String) -> String? {
        guard let q = landingQuote, q.mid == aid else { return nil }
        landingQuote = nil
        return CACurrentMediaTime() < q.until ? q.text : nil
    }

    // MARK: Writer

    /// What a writer door asks the editor for.
    struct WriterRequest {
        enum Kind {
            /// The attach tile: a new article, or the channel's drafts sheet when drafts exist.
            case start
            /// "Edit article" on a published card (`ArticleDraftSession.openEdit`).
            case edit(aid: String)
        }
        var cid: String
        var kind: Kind
        /// Where the sheet may grow from (the tile or the card); nil = from the bottom.
        weak var source: UIView?
    }

    /// Set by the editor lane: presents the editor (or its drafts sheet) for a request.
    static var writerDoor: ((WriterRequest) -> Void)?

    /// Opens the writer. `say` shows a short line in the chat (its toast) when it cannot open.
    static func openWriter(_ request: WriterRequest, say: (String) -> Void) {
        // The editor lane's door (`ArticleWiring`) stands behind any door set later.
        let door = writerDoor ?? ArticleWiring.defaultWriterDoor()
        DiagLog.add("ARTICLE# writer cid=\(request.cid.suffix(5))")
        door(request)
    }

    // MARK: Post links

    /// Set just before a post link is followed (a fariin.com link opened from outside, or tapped in
    /// a chat). The chat that lands on the post then opens the reader on top when the post is an
    /// article (SPEC 4.4 deep links). Spent by the first landing, or 15 s later.
    private static var readerOnLandUntil: CFTimeInterval = 0

    static func openReaderOnLanding() {
        readerOnLandUntil = CACurrentMediaTime() + 15
    }

    /// True once, for the landing that follows `openReaderOnLanding`.
    static func takeReaderOnLanding() -> Bool {
        let live = CACurrentMediaTime() < readerOnLandUntil
        readerOnLandUntil = 0
        return live
    }

    // MARK: Chat list

    /// The server writes a channel's last-message line for an article as "Article: <title>" (SPEC
    /// 2.2, the same helper scheduled posts use). New apps draw the glyph and the title instead.
    nonisolated static let lastLinePrefix = "Article: "

    /// The title from a channel's last-message line, or nil when the line is not an article's.
    nonisolated static func titleFromLastLine(_ line: String) -> String? {
        guard line.hasPrefix(lastLinePrefix) else { return nil }
        let t = line.dropFirst(lastLinePrefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : String(t)
    }

    /// Our own article glyph when the asset is in this build, else a system one of the same idea.
    static var listGlyph: String {
        UIImage(named: "ic_article") != nil ? "ic_article" : "doc.richtext"
    }

    // MARK: Attach sheet

    /// One tile's width when the attach bar holds five tiles (a channel with the Article tile), so
    /// the bar and the Album button still fit a 375 pt phone (SPEC 4.3.2, V-6). The row is the
    /// two 16 pt margins, the 56 pt Album button, a 12 pt gap, the bar's 12 pt padding and 8 pt of
    /// spacing, plus up to 16 pt of sheet side margin.
    static func fiveTileWidth() -> CGFloat {
        let screenW = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.screen.bounds.width }
            .first ?? 390
        let room = screenW - 32 - 56 - 12 - 12 - 8 - 16
        return max(44, min(58, floor(room / 5)))
    }
}
