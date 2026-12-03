import UIKit

// A NEWS ROW'S QUOTE AND REPLY (owner 2026-12-03: a quote post showed only its comment, a reply
// showed as plain text). Both are the chat's own parts, measured by the chat's own layout:
//   • the quoted post: the chat's quote card (`LinkPreviewBubbleView`, the compact form with a
//     picture beside the words) in Expanded rows, and the chat's reply-style box (`BubbleQuoteView`:
//     accent bar, the quoted channel's name and seal, its words, its picture) in Compact rows;
//   • a reply: the chat's reply box above the text (Expanded).
// Everything is measured on the main thread with the rest of the row (the controller), so the
// row's height is exact and the cells only place what was measured.

/// The reply-style box, filled to its width, and what it draws.
struct NewsStripPlan {
    let chrome: QuoteChrome
    var inner: QuoteInnerPlan
    let size: CGSize
    /// The chat whose files the thumbnail is read from.
    let cid: String
}

enum NewsQuoteParts {
    /// The card's ink: the row's text colour. The card's grey is this at 8 % (the chat's recipe).
    static var ink: UIColor { .label }

    /// The chat's card for a News quote, as `MessageRowModelBuilder.quoteBody` builds a shown one.
    static func body(_ q: NewsQuote) -> BubbleBody.LinkPreview {
        let c = q.card
        return BubbleBody.LinkPreview(shape: .article, url: "fariin-quote://news-\(q.cid)-\(q.mid)",
                                      title: c.heading, desc: c.body, host: "",
                                      imageUrl: c.image.isEmpty ? nil : c.image, imageEnc: nil,
                                      avatarUrl: c.photoUrl.isEmpty ? nil : c.photoUrl,
                                      titleVerified: q.verified)
    }

    /// The card at `width` (its `card` rect starts at the origin).
    static func cardPlan(_ q: NewsQuote, width: CGFloat) -> LinkPreviewPlan {
        MessageRowLayout.newsQuoteCard(body(q), textColor: ink, width: max(1, width))
    }

    /// The Compact row's quote: the chat's reply box naming the quoted channel (and its seal), its
    /// words on one or two lines, its picture at the left.
    static func quoteStrip(_ q: NewsQuote, width: CGFloat) -> NewsStripPlan {
        let c = q.card
        var thumb = QuoteChrome.Thumb.none
        if let image = q.image { thumb = .media(url: image, enc: nil, play: false) }
        let chrome = QuoteChrome(targetId: q.mid, authorLine: c.heading,
                                 snippet: NewsCompactText.flatten(c.body), thumb: thumb, isStatus: false)
        return strip(chrome, verified: q.verified, width: width, cid: q.cid)
    }

    /// A reply's box: the replied post's channel (the row's own) over its words.
    static func replyStrip(author: String, text: String, width: CGFloat, cid: String) -> NewsStripPlan {
        let chrome = QuoteChrome(targetId: "", authorLine: author, snippet: text, thumb: .none, isStatus: false)
        return strip(chrome, verified: false, width: width, cid: cid)
    }

    private static func strip(_ chrome: QuoteChrome, verified: Bool, width: CGFloat, cid: String) -> NewsStripPlan {
        let w = max(1, width)
        let (size, inner) = MessageRowLayout.newsQuoteStrip(chrome, textColor: ink, maxWidth: w)
        var plan = NewsStripPlan(chrome: chrome, inner: inner, size: CGSize(width: w, height: size.height), cid: cid)
        if verified {
            // The seal after the name, cut short before it as the quote card does.
            let room = max(1, w - inner.name.minX - inner.trailingInset)
            plan.inner.nameAttr = MessageRowLayout.quoteTitleAttr(
                chrome.authorLine, verified: true, font: BubbleMetrics.quoteNameFont,
                color: ink.withAlphaComponent(0.9), width: room)
        }
        return plan
    }

    /// The quoted post as a row of its own, for `NewsOpenRouter.openPost` (the route only reads
    /// the channel and the post id).
    static func target(cid: String, mid: String, title: String, photo: String?, verified: Bool) -> NewsPost {
        let channel = NewsChannelRef(cid: cid, title: title, photoRef: photo, photoUrl: nil, verified: verified,
                                     colorIndex: nil)
        return NewsPost(id: "post-\(cid)-\(mid)", pos: NewsPosition(ms: 0, cid: cid, mid: mid), postSeq: 0,
                        channel: channel, type: .text, text: "", truncated: false, links: [], summary: "",
                        media: [], card: nil, forwardedFrom: nil, views: 0, edited: false, rec: nil)
    }

    /// What VoiceOver reads for a quote.
    static func spoken(_ q: NewsQuote) -> String {
        let c = q.card
        return "Quoted from \(c.heading): \(c.body)"
    }
}

/// The chat's quote card inside a News row. The card itself takes no touches (as in the chat);
/// this box does: a tap plays the card's own press and calls `onTap`.
final class NewsQuoteCardView: UIView {
    private let card = LinkPreviewBubbleView(frame: .zero)
    var onTap: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        addSubview(card)
        isAccessibilityElement = false
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ q: NewsQuote, plan: LinkPreviewPlan) {
        card.frame = CGRect(origin: .zero, size: plan.card.size)
        card.configure(NewsQuoteParts.body(q), plan: plan, tint: NewsQuoteParts.ink, cid: q.cid)
    }

    func reset() {
        card.prepareForReuse()
    }

    @objc private func tapped() {
        card.setPressed(true)
        card.setPressed(false, tapped: true)
        onTap?()
    }
}

/// The chat's reply box inside a News row (a reply above the text, or Compact's quote).
final class NewsQuoteStripView: UIView {
    private let box = BubbleQuoteView()
    var onTap: (() -> Void)? {
        didSet { tap.isEnabled = onTap != nil }
    }
    private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(tapped))

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        addSubview(box)
        isAccessibilityElement = false
        tap.isEnabled = false
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ plan: NewsStripPlan) {
        box.frame = CGRect(origin: .zero, size: plan.size)
        box.configure(plan.chrome, plan: plan.inner, textColor: NewsQuoteParts.ink, cid: plan.cid)
        box.apply(plan.inner)
    }

    @objc private func tapped() { onTap?() }
}
