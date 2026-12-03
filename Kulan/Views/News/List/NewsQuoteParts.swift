import UIKit

// A NEWS ROW'S QUOTE AND REPLY (owner 2026-12-03: a quote post showed only its comment, a reply
// showed as plain text).
//   • the quoted post in Expanded rows: News's own outline card (owner 2026-12-03, his picks from
//     the options page: "B" for a text-only post, "C" when it has a picture). See `NewsQuoteCardPlan`.
//   • the quoted post in Compact rows: the chat's reply-style box (`BubbleQuoteView`: accent bar,
//     the quoted channel's name and seal, its words, its picture);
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

/// ⛔ THE FULL ROW'S QUOTE CARD (owner 2026-12-03, "B when text only, and when text and image make
/// it C"). No fill, no accent bar: a thin outline in the system separator grey, rounded continuous.
/// Header: the quoted channel's round 20 pt photo, its name (15 semibold) and seal. Under it up to
/// three lines of its words (15, 20 pt lines, "…" at the end).
///   • B, no picture: 12 pt inside, words 4 pt under the header. Corner 16.
///   • C, a picture: 10 pt inside, the picture 72 x 72 (corner 10) at the left, 10 pt gap, the
///     header and words beside it; the card is max(72, words) + 20 tall. Corner 14.
/// Every rect is in the card's own coordinates. The row's height and the cell read this one plan.
struct NewsQuoteCardPlan {
    let size: CGSize
    /// C only: the quoted post's picture.
    let picture: CGRect?
    let avatar: CGRect
    let name: CGRect
    let nameAttr: NSAttributedString
    /// nil when the post has no words to show.
    let body: CGRect?
    let bodyAttr: NSAttributedString?
    /// The quoted post has a picture (owner 2026-12-03, "B for everything"): a grey "Photo" line
    /// under its words instead of the picture. nil = no picture.
    var photoNote: CGRect? = nil
    var cornerRadius: CGFloat { picture == nil ? NewsQuoteCardPlan.radiusText : NewsQuoteCardPlan.radiusPicture }

    static let padText: CGFloat = 12
    static let padPicture: CGFloat = 10
    static let radiusText: CGFloat = 16
    static let radiusPicture: CGFloat = 14
    static let pictureSide: CGFloat = 72
    static let pictureRadius: CGFloat = 10
    static let pictureGap: CGFloat = 10
    static let avatarSide: CGFloat = 20
    static let avatarGap: CGFloat = 6
    static let bodyGap: CGFloat = 4
    static let pitch: CGFloat = 20
    static let maxLines = 3
    static var nameFont: UIFont { .systemFont(ofSize: 15, weight: .semibold) }
    static var bodyFont: UIFont { .systemFont(ofSize: 15) }

    /// The words column's height: the 20 pt header, then `lines` 20 pt lines 4 pt under it.
    static func textHeight(lines: Int) -> CGFloat {
        let n = min(max(0, lines), maxLines)
        return avatarSide + (n > 0 ? bodyGap + CGFloat(n) * pitch : 0)
    }

    /// The card's height for `lines` of words (capped at three), with or without a picture. Pure.
    static func height(lines: Int, picture: Bool) -> CGFloat {
        let text = textHeight(lines: lines)
        return picture ? max(pictureSide, text) + padPicture * 2 : text + padText * 2
    }

    /// The width the words get in a card `width` wide.
    static func textWidth(_ width: CGFloat, picture: Bool) -> CGFloat {
        picture ? max(1, width - padPicture * 2 - pictureSide - pictureGap) : max(1, width - padText * 2)
    }
}

enum NewsQuoteParts {
    /// The card's ink: the row's text colour. The card's grey is this at 8 % (the chat's recipe).
    static var ink: UIColor { .label }

    /// The words a full row's quote card shows: the chat's card words (a poll reads "Poll: ...", a
    /// feature marker "Post"), trimmed.
    static func cardWords(_ q: NewsQuote) -> String {
        q.card.body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The full row's quote card at `width` (`NewsQuoteCardPlan`).
    static func cardPlan(_ q: NewsQuote, width: CGFloat) -> NewsQuoteCardPlan {
        let w = max(1, width)
        // ⛔ OWNER 2026-12-03: "B for everything". Every quote is the plain outline box, never the
        // picture card (C). A quoted picture shows as a grey "Photo" line under the words (the
        // words then take at most two lines, so the box stays within three). The C geometry stays
        // in `NewsQuoteCardPlan` unused, in case he asks for it back.
        let hasPicture = false
        let quotedPhoto = q.image != nil
        let pad = hasPicture ? NewsQuoteCardPlan.padPicture : NewsQuoteCardPlan.padText
        let x = hasPicture ? pad + NewsQuoteCardPlan.pictureSide + NewsQuoteCardPlan.pictureGap : pad
        let textW = NewsQuoteCardPlan.textWidth(w, picture: hasPicture)
        let side = NewsQuoteCardPlan.avatarSide
        let avatar = CGRect(x: x, y: pad, width: side, height: side)
        let nameFont = NewsQuoteCardPlan.nameFont
        let nameX = avatar.maxX + NewsQuoteCardPlan.avatarGap
        let nameW = max(1, x + textW - nameX)
        let nameH = ceil(nameFont.lineHeight)
        let nameAttr = MessageRowLayout.quoteTitleAttr(q.card.heading, verified: q.verified, font: nameFont,
                                                       color: ink, width: nameW)
        let name = CGRect(x: nameX, y: pad + floor((side - nameH) / 2), width: nameW, height: nameH)
        // A picture with no words: the card's stand-in word is "Photo", and the grey line already
        // says it, so the words are left out (else "Photo" twice).
        let words = quotedPhoto && q.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : cardWords(q)
        var lines = 0
        var bodyAttr: NSAttributedString?
        var body: CGRect?
        if !words.isEmpty {
            let pitch = NewsQuoteCardPlan.pitch
            let a = NSAttributedString(string: words, attributes: NewsExpandedText.attributes(
                font: NewsQuoteCardPlan.bodyFont, pitch: pitch, rtl: NewsCompactText.isRightToLeft(words), color: ink))
            let cap = quotedPhoto ? NewsQuoteCardPlan.maxLines - 1 : NewsQuoteCardPlan.maxLines
            lines = min(cap, NewsExpandedText.lineCount(a, width: textW, pitch: pitch))
            bodyAttr = a
            body = CGRect(x: x, y: avatar.maxY + NewsQuoteCardPlan.bodyGap, width: textW, height: CGFloat(lines) * pitch)
        }
        var photoNote: CGRect?
        if quotedPhoto {
            photoNote = CGRect(x: x, y: avatar.maxY + NewsQuoteCardPlan.bodyGap + CGFloat(lines) * NewsQuoteCardPlan.pitch,
                               width: textW, height: NewsQuoteCardPlan.pitch)
            lines += 1
        }
        let picture = hasPicture ? CGRect(x: pad, y: pad, width: NewsQuoteCardPlan.pictureSide,
                                          height: NewsQuoteCardPlan.pictureSide) : nil
        var plan = NewsQuoteCardPlan(size: CGSize(width: w, height: NewsQuoteCardPlan.height(lines: lines, picture: hasPicture)),
                                     picture: picture, avatar: avatar, name: name, nameAttr: nameAttr,
                                     body: body, bodyAttr: bodyAttr)
        plan.photoNote = photoNote
        return plan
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
        // What the card shows, in order: its words, then the grey "Photo" line for a picture.
        let photo = q.image != nil
        let words = photo && q.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : cardWords(q)
        let said = [words, photo ? "Photo" : ""].filter { !$0.isEmpty }.joined(separator: ", ")
        return "Quoted from \(q.card.heading): \(said)"
    }
}

/// The full row's quote card (`NewsQuoteCardPlan`): it only places what the plan measured. The
/// pictures come through the chat's own loaders (`RowImageView`, `RowAvatarView`). A tap flashes
/// the card and calls `onTap`.
final class NewsQuoteCardView: UIView {
    private let picture = RowImageView(frame: .zero)
    private let avatar = RowAvatarView()
    private let nameLabel = UILabel()
    private let bodyLabel = UILabel()
    private let photoLabel = UILabel()
    var onTap: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        layer.cornerCurve = .continuous
        clipsToBounds = true
        picture.contentMode = .scaleAspectFill
        picture.clipsToBounds = true
        picture.isHidden = true
        addSubview(picture)
        avatar.placeholderSymbol = "megaphone.fill"   // a channel's photo, never a person
        addSubview(avatar)
        nameLabel.numberOfLines = 1
        nameLabel.lineBreakMode = .byTruncatingTail
        addSubview(nameLabel)
        bodyLabel.numberOfLines = NewsQuoteCardPlan.maxLines
        addSubview(bodyLabel)
        photoLabel.text = "Photo"
        photoLabel.font = NewsQuoteCardPlan.bodyFont.withSize(14)
        photoLabel.textColor = .secondaryLabel
        photoLabel.isHidden = true
        addSubview(photoLabel)
        isAccessibilityElement = false
        applyOutline()
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self]) {
            (view: NewsQuoteCardView, _: UITraitCollection) in
            view.applyOutline()
        }
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The outline: a layer colour does not follow light and dark by itself, so it is set again on
    /// a change. 1 pt on a 2x screen, 0.67 pt on a 3x (two device pixels).
    private func applyOutline() {
        // Owner's pick: a full 1 pt outline on every screen (0.67 pt looked faint on 3x in light mode).
        layer.borderWidth = 1
        layer.borderColor = UIColor.opaqueSeparator.resolvedColor(with: traitCollection).cgColor
    }

    func configure(_ q: NewsQuote, plan: NewsQuoteCardPlan) {
        layer.cornerRadius = plan.cornerRadius
        if let r = plan.picture, let url = q.image {
            picture.isHidden = false
            picture.frame = r
            // The radius goes in here: `configure` sets the layer's corner radius itself.
            picture.configure(url: url, enc: nil, cid: q.cid, cornerRadius: NewsQuoteCardPlan.pictureRadius)
        } else {
            picture.isHidden = true
            picture.reset()
        }
        avatar.frame = plan.avatar
        avatar.configure(name: q.card.heading, photoUrl: q.photo)
        nameLabel.frame = plan.name
        nameLabel.attributedText = plan.nameAttr
        nameLabel.lineBreakMode = .byTruncatingTail
        if let r = plan.body, let a = plan.bodyAttr {
            bodyLabel.isHidden = false
            bodyLabel.frame = r
            // Two lines when a "Photo" line follows, else three: the "…" lands on the last one.
            bodyLabel.numberOfLines = max(1, Int((r.height / NewsQuoteCardPlan.pitch).rounded()))
            bodyLabel.attributedText = a
            // Set after the text: the label puts it on the text, so the third line ends in "…".
            bodyLabel.lineBreakMode = .byTruncatingTail
        } else {
            bodyLabel.isHidden = true
            bodyLabel.attributedText = nil
        }
        if let r = plan.photoNote {
            photoLabel.isHidden = false
            photoLabel.frame = r
        } else {
            photoLabel.isHidden = true
        }
    }

    func reset() {
        picture.reset()
        layer.removeAllAnimations()
        backgroundColor = .clear
    }

    @objc private func tapped() {
        backgroundColor = NewsQuoteParts.ink.withAlphaComponent(0.08)
        UIView.animate(withDuration: 0.3, delay: 0, options: [.allowUserInteraction]) {
            self.backgroundColor = .clear
        }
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
