import UIKit
import FirebaseFirestore

// ===== An article outside its channel: forwarded, linked, quoted (owner 2026-12-01, SPEC 11.6/11.7) =====
//
// A forward, a pasted post link and a channel quote of an article all reach a chat the same way: a
// quote of the article's card post (`QuoteStore`), checked by the server for each reader. The
// server's snapshot of that post is the post as old apps see it (kind "photo" with the cover, or
// "text"; the words are the old-app lines `ArticleCodec.fallbackText` writes). Nothing new travels:
//
//   * `ArticleQuoteLines` tells such a snapshot from any other post by its lines: the update line and
//     the post's own link `https://fariin.com/c/<cid>/<aid>`, whose last part must be the quoted
//     post's id. Title and summary are the first two paragraphs.
//   * `ArticleSourceCards` reads the card map of that post once (tint, reading time, direction,
//     cover size) when this reader may read it; until then, or when it may not, the card is drawn
//     from the lines alone (the channel colour, "ARTICLE" without minutes).
//   * A quoted SENTENCE ("Quote in chat") goes as the message's own words: “<sentence>” first, then
//     the sender's words after a blank line. An older app shows exactly that text over the quote.

// MARK: - The old-app lines

enum ArticleQuoteLines {
    static let updateLine = "Update Fariin to read the full article:"

    /// Title and summary when `text` is an article card post's old-app lines for post `mid`; nil for
    /// any other post. Pure, for any thread.
    static func parse(_ text: String, mid: String) -> (title: String, sum: String)? {
        guard !mid.isEmpty, let mark = text.range(of: "\n\n" + updateLine + "\n") else { return nil }
        // The post's own link right after the update line, ending in this post's id.
        let tail = text[mark.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard tail.hasPrefix("https://fariin.com/"), !tail.contains(" "), !tail.contains("\n"),
              tail.hasSuffix("/" + mid) else { return nil }
        let head = String(text[..<mark.lowerBound])
        let title: String
        var sum = ""
        if let gap = head.range(of: "\n\n") {
            title = String(head[..<gap.lowerBound])
            sum = String(head[gap.upperBound...])
        } else {
            title = head
        }
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        return (t, sum.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

// MARK: - The card map of the quoted post

/// The card map of an article post read straight from its channel (`conversations/{cid}/messages/
/// {aid}`), once per post per launch. Only what the card draws. A post this reader may not read,
/// or one deleted, stays unknown and the card is drawn from the quote's lines.
@MainActor final class ArticleSourceCards {
    static let shared = ArticleSourceCards()

    struct Entry: Equatable {
        var card: ArticleCard
        var width: Double?
        var height: Double?
        var blurhash: String?
        var imageUrl: String?
    }

    private var entries: [String: Entry] = [:]
    private var asked = Set<String>()
    private var order: [String] = []

    private static func key(_ cid: String, _ mid: String) -> String { cid + "/" + mid }

    /// What is known of post `mid` in channel `cid`; nil until the read lands. The first ask starts
    /// the read, and its answer redraws the open chat's cards (`LiveGroupCard.noteChanged`).
    func entry(cid: String, mid: String) -> Entry? {
        let k = Self.key(cid, mid)
        if let e = entries[k] { return e }
        start(cid: cid, mid: mid)
        return nil
    }

    /// Is the card map of post `mid` on hand? Starts nothing. For a row's signature (ThreadView):
    /// the map landing changes the card's height (cover size, title) and its eyebrow, and a row is
    /// re-measured only when its signature moves.
    func has(cid: String, mid: String) -> Bool {
        entries[Self.key(cid, mid)] != nil
    }

    /// The same, waited for (the share and quote sheets, which have time).
    func load(cid: String, mid: String) async -> Entry? {
        let k = Self.key(cid, mid)
        if let e = entries[k] { return e }
        guard Self.readable(cid, mid) else { return nil }
        asked.insert(k)
        let e = await Self.read(cid: cid, mid: mid)
        if let e { keep(k, e) }
        return e
    }

    private func start(cid: String, mid: String) {
        let k = Self.key(cid, mid)
        guard !asked.contains(k), Self.readable(cid, mid) else { return }
        asked.insert(k)
        Task { @MainActor in
            guard let e = await Self.read(cid: cid, mid: mid) else { return }
            keep(k, e)
            LiveGroupCard.noteChanged()
        }
    }

    private func keep(_ k: String, _ e: Entry) {
        if entries[k] == nil { order.append(k) }
        entries[k] = e
        // A small memory: the oldest go first.
        while order.count > 200 {
            let old = order.removeFirst()
            entries[old] = nil
        }
    }

    /// A channel id (no "_", which a 1:1 has) and a post id that are safe path parts.
    private static func readable(_ cid: String, _ mid: String) -> Bool {
        let ok: (String) -> Bool = { !$0.isEmpty && $0.count <= 128 && !$0.contains("/") }
        return ok(cid) && ok(mid) && !cid.contains("_")
    }

    private static func read(cid: String, mid: String) async -> Entry? {
        let ref = FirestoreHub.db.collection("conversations").document(cid)
            .collection("messages").document(mid)
        guard let snap = try? await ref.getDocument(), let d = snap.data(),
              d["deleted"] as? Bool != true,
              let map = d["article"] as? [String: Any], let card = ArticleCard(map: map) else { return nil }
        let num: (Any?) -> Double? = { v in
            guard let n = (v as? NSNumber)?.doubleValue, n.isFinite, n > 0 else { return nil }
            return n
        }
        let url = d["imageUrl"] as? String
        return Entry(card: card, width: num(d["width"]), height: num(d["height"]),
                     blurhash: d["blurhash"] as? String,
                     imageUrl: (url?.isEmpty ?? true) ? nil : url)
    }
}

// MARK: - Cards from quotes

@MainActor enum ArticleQuotes {

    /// Is this quote card of an article post (as far as its lines tell)?
    static func isArticle(_ c: QuoteCard) -> Bool {
        c.kind == "article" || ArticleQuoteLines.parse(c.text, mid: c.mid) != nil
    }

    /// The article card for a quote of an article post, drawn at `host`; nil when the quote is of
    /// any other post or not shown to this reader.
    static func body(_ c: QuoteCard, host: BubbleBody.ArticleCardHost) -> BubbleBody.ArticleCardBody? {
        guard c.state == .ok, !c.cid.isEmpty, !c.mid.isEmpty,
              let lines = ArticleQuoteLines.parse(c.text, mid: c.mid) else { return nil }
        let src = ArticleSourceCards.shared.entry(cid: c.cid, mid: c.mid)
        guard let card = src?.card ?? ArticleCard(map: ["title": lines.title, "sum": lines.sum]) else { return nil }
        // The quote's own picture: the one the server lets this reader see (its snapshot).
        let cover: String? = c.image.isEmpty ? nil : c.image
        return BubbleBody.ArticleCardBody(
            cid: c.cid, aid: c.mid, card: card,
            coverUrl: cover, coverEnc: nil,
            coverBlurhash: cover == nil ? nil : src?.blurhash,
            coverWidth: cover == nil ? nil : src?.width,
            coverHeight: cover == nil ? nil : src?.height,
            accentSeed: c.title.isEmpty ? c.cid : c.title,
            edited: false, host: host, minsKnown: src != nil)
    }

    /// The compact card's line (a channel quote with words or photos): "Article · 6 min read".
    static func compactLine(_ a: BubbleBody.ArticleCardBody) -> String {
        a.minsKnown ? "Article \u{00B7} \(a.card.mins) min read" : "Article"
    }

    // MARK: Quoted sentence

    static let open = "\u{201C}"
    static let close = "\u{201D}"

    /// The message words for a quoted sentence and the sender's own words.
    static func quoteText(sentence: String, words: String) -> String {
        let s = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        let w = words.trimmingCharacters(in: .whitespacesAndNewlines)
        return open + s + close + (w.isEmpty ? "" : "\n\n" + w)
    }

    /// The quoted sentence and the sender's words from a message's text made by `quoteText`; nil
    /// when the text does not start with a quoted sentence.
    static func sentence(in text: String) -> (sentence: String, words: String)? {
        guard text.hasPrefix(open) else { return nil }
        let rest = text.dropFirst(open.count)
        let words: String
        let sentence: Substring
        if let end = rest.range(of: close + "\n\n") {
            sentence = rest[..<end.lowerBound]
            words = String(rest[end.upperBound...])
        } else if rest.hasSuffix(close) {
            sentence = rest.dropLast(close.count)
            words = ""
        } else {
            return nil
        }
        let s = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.contains(close) else { return nil }
        return (s, words.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

// MARK: - The quoted sentence's box (11.7, quote flow step 11)

/// A white box inside the sender's bubble: a 4 pt bar in the cover colour beside the sentence
/// (SF 16 semibold), then a 30 pt thumb with the title and "<channel> · tap to open". Card
/// coordinates (the box's own origin).
struct ArticleQuoteBoxPlan {
    var size: CGSize
    var bar: CGRect
    var sentence: CGRect
    var sentenceAttr: NSAttributedString
    var thumb: CGRect
    var title: CGRect
    var titleAttr: NSAttributedString
    var line: CGRect
    var lineAttr: NSAttributedString
    var heroColor: UIColor
    var hasCover: Bool
}

enum ArticleQuoteBoxLayout {
    static let pad: CGFloat = 12
    static let corner: CGFloat = 14
    static let ink = UIColor(white: 0.07, alpha: 1)
    static let quiet = UIColor(red: 0x6E / 255, green: 0x71 / 255, blue: 0x76 / 255, alpha: 1)

    static func measure(_ a: BubbleBody.ArticleCardBody, sentence: String, channel: String,
                        width: CGFloat) -> ArticleQuoteBoxPlan {
        let w = max(1, width)
        let rtl = a.card.dir == .rtl
        let style = ArticleCardLayout.paragraph(lineHeight: 22, rtl: rtl)
        let sentenceAttr = NSAttributedString(string: sentence, attributes: [
            .font: UIFont.systemFont(ofSize: 16, weight: .semibold), .foregroundColor: ink,
            .paragraphStyle: style])
        let textX = pad + 4 + 10
        let textW = max(1, w - textX - pad)
        let full = BubbleText.size(sentenceAttr, width: textW).height
        let lines = max(1, min(8, Int((full / 22).rounded(.up))))
        let sentenceH = CGFloat(lines) * 22
        let sentenceRect = CGRect(x: textX, y: pad, width: textW, height: sentenceH)
        let bar = CGRect(x: pad, y: pad, width: 4, height: sentenceH)

        let rowTop = sentenceRect.maxY + 10
        let colX = pad + 30 + 8
        let colW = max(1, w - colX - pad)
        // Mockup step 11: the title SF 12 semibold on 15 pt lines (up to 2), the line SF 11.5.
        let titleAttr = NSAttributedString(string: a.card.title, attributes: [
            .font: UIFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: ink,
            .paragraphStyle: ArticleCardLayout.paragraph(lineHeight: 15, rtl: rtl)])
        let titleFull = BubbleText.size(titleAttr, width: colW).height
        let titleH = CGFloat(max(1, min(2, Int((titleFull / 15).rounded(.up))))) * 15
        let name = channel.trimmingCharacters(in: .whitespacesAndNewlines)
        let lineAttr = NSAttributedString(string: (name.isEmpty ? "" : name + " \u{00B7} ") + "tap to open", attributes: [
            .font: UIFont.systemFont(ofSize: 11.5), .foregroundColor: quiet])
        let lineH = ceil(UIFont.systemFont(ofSize: 11.5).lineHeight)
        let rowH = max(30, titleH + 1 + lineH)
        let thumb = CGRect(x: pad, y: rowTop + (rowH - 30) / 2, width: 30, height: 30)
        let titleRect = CGRect(x: colX, y: rowTop + (rowH - titleH - 1 - lineH) / 2, width: colW, height: titleH)
        let lineRect = CGRect(x: colX, y: titleRect.maxY + 1, width: colW, height: lineH)
        let y = rowTop + rowH + pad
        return ArticleQuoteBoxPlan(
            size: CGSize(width: w, height: ceil(y)), bar: bar,
            sentence: sentenceRect, sentenceAttr: sentenceAttr,
            thumb: thumb,
            title: titleRect, titleAttr: titleAttr, line: lineRect, lineAttr: lineAttr,
            heroColor: ArticleCardLook.heroColor(a), hasCover: a.coverUrl != nil)
    }
}

/// Draws an `ArticleQuoteBoxPlan`. Takes no touches: the cell's tap opens the reader.
final class ArticleQuoteBoxView: UIView {
    private let bar = UIView()
    private let sentence = UILabel()
    private let thumb = RowImageView(frame: .zero)
    private let title = UILabel()
    private let line = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .white
        layer.cornerRadius = ArticleQuoteBoxLayout.corner
        layer.cornerCurve = .continuous
        clipsToBounds = true
        bar.layer.cornerRadius = 2
        addSubview(bar)
        sentence.numberOfLines = 8
        title.numberOfLines = 2
        line.numberOfLines = 1
        for l in [sentence, title, line] {
            l.isAccessibilityElement = false
            addSubview(l)
        }
        thumb.contentMode = .scaleAspectFill
        thumb.clipsToBounds = true
        thumb.showsLoadingIndicator = false
        addSubview(thumb)
    }
    required init?(coder: NSCoder) { fatalError() }

    func prepareForReuse() { thumb.reset() }

    func configure(_ a: BubbleBody.ArticleCardBody, plan p: ArticleQuoteBoxPlan, cid: String) {
        bar.frame = p.bar
        bar.backgroundColor = p.heroColor
        sentence.frame = p.sentence
        sentence.attributedText = p.sentenceAttr
        sentence.lineBreakMode = .byTruncatingTail
        title.frame = p.title
        title.attributedText = p.titleAttr
        title.lineBreakMode = .byTruncatingTail
        line.frame = p.line
        line.attributedText = p.lineAttr
        line.lineBreakMode = .byTruncatingTail
        thumb.frame = p.thumb
        thumb.backgroundColor = p.heroColor
        thumb.configure(url: p.hasCover ? a.coverUrl : nil, enc: nil, cid: cid, cornerRadius: 7)
    }
}

// MARK: - The compact article card in a channel quote (11.7, mockup steps 16-17)

/// A channel quote of an article with words or photos added: inside the grey quote card, a
/// card in the cover colour (corner 14): the 52 pt cover (corner 10), the source channel's 16 pt
/// photo + "<SOURCE> · ARTICLE" (SF 11 semibold, +0.5 tracking), the title (SF 14 bold, 18 pt
/// lines, at most 3), then a full-width 34 pt white "Open article" button, 10 pt in. Card
/// coordinates (its own origin).
struct ArticleCompactPlan {
    var size: CGSize
    var thumb: CGRect
    var photo: CGRect
    var eyebrow: CGRect
    var eyebrowAttr: NSAttributedString
    var title: CGRect
    var titleAttr: NSAttributedString
    var button: CGRect
    var buttonLabel: CGRect
    var buttonAttr: NSAttributedString
    var chevron: CGRect
    var heroColor: UIColor
    var buttonFill: UIColor
    var buttonText: UIColor
    var hasCover: Bool
}

enum ArticleCompactLayout {
    static let pad: CGFloat = 10
    static let thumbSide: CGFloat = 52
    static let photoSide: CGFloat = 16
    static let buttonHeight: CGFloat = 34

    static func measure(_ a: BubbleBody.ArticleCardBody, source: String, width: CGFloat) -> ArticleCompactPlan {
        let w = max(1, width)
        let hero = ArticleCardLook.heroColor(a)
        let ink = ArticleCardLook.ink(on: hero)
        let colours = ArticleCardLook.buttonColors(on: hero)
        let colX = pad + thumbSide + 10
        let colW = max(1, w - colX - pad)

        let name = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let eyebrowWords = (name.isEmpty ? "" : name.uppercased() + " \u{00B7} ") + "ARTICLE"
        let eyebrowFont = UIFont.systemFont(ofSize: 11, weight: .semibold)
        let eyebrowAttr = NSAttributedString(string: eyebrowWords, attributes: [
            .font: eyebrowFont, .kern: 0.5, .foregroundColor: ink.withAlphaComponent(0.9)])
        let eyebrowH = max(photoSide, ceil(eyebrowFont.lineHeight))

        let rtl = a.card.dir == .rtl
        let titleAttr = NSAttributedString(string: a.card.title, attributes: [
            .font: UIFont.systemFont(ofSize: 14, weight: .bold), .foregroundColor: ink,
            .paragraphStyle: ArticleCardLayout.paragraph(lineHeight: 18, rtl: rtl)])
        let full = BubbleText.size(titleAttr, width: colW).height
        let lines = max(1, min(3, Int((full / 18).rounded(.up))))
        let titleH = CGFloat(lines) * 18

        let textH = eyebrowH + 2 + titleH
        let rowH = max(thumbSide, textH)
        let thumb = CGRect(x: pad, y: pad + (rowH - thumbSide) / 2, width: thumbSide, height: thumbSide)
        let textTop = pad + (rowH - textH) / 2
        let photo = CGRect(x: colX, y: textTop + (eyebrowH - photoSide) / 2, width: photoSide, height: photoSide)
        let eyebrow = CGRect(x: colX + photoSide + 5, y: textTop,
                             width: max(1, colW - photoSide - 5), height: eyebrowH)
        let title = CGRect(x: colX, y: textTop + eyebrowH + 2, width: colW, height: titleH)

        let button = CGRect(x: pad, y: pad + rowH + pad, width: max(1, w - pad * 2), height: buttonHeight)
        let buttonAttr = NSAttributedString(string: "Open article", attributes: [
            .font: UIFont.systemFont(ofSize: 13.5, weight: .bold), .foregroundColor: colours.text])
        let wordSize = BubbleText.lineSize(buttonAttr)
        let chev: CGFloat = 12
        let groupW = min(wordSize.width, button.width - 28 - 4 - chev) + 4 + chev
        let x0 = button.minX + ((button.width - groupW) / 2).rounded()
        let label = CGRect(x: x0, y: button.minY + (buttonHeight - wordSize.height) / 2,
                           width: groupW - 4 - chev, height: wordSize.height)
        let chevron = CGRect(x: label.maxX + 4, y: button.minY + (buttonHeight - chev) / 2,
                             width: chev, height: chev)
        return ArticleCompactPlan(
            size: CGSize(width: w, height: ceil(button.maxY + pad)),
            thumb: thumb, photo: photo, eyebrow: eyebrow, eyebrowAttr: eyebrowAttr,
            title: title, titleAttr: titleAttr,
            button: button, buttonLabel: label, buttonAttr: buttonAttr, chevron: chevron,
            heroColor: hero, buttonFill: colours.fill, buttonText: colours.text,
            hasCover: a.coverUrl != nil)
    }
}

/// Draws an `ArticleCompactPlan`. Takes no touches: the cell's tap opens the reader.
final class ArticleCompactCardView: UIView {
    private let thumb = RowImageView(frame: .zero)
    private let photo = RowAvatarView()
    private let eyebrow = UILabel()
    private let title = UILabel()
    private let button = UIView()
    private let buttonLabel = UILabel()
    private let chevron = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous
        clipsToBounds = true
        thumb.contentMode = .scaleAspectFill
        thumb.clipsToBounds = true
        thumb.showsLoadingIndicator = false
        addSubview(thumb)
        photo.squircle = false
        addSubview(photo)
        eyebrow.numberOfLines = 1
        eyebrow.lineBreakMode = .byTruncatingTail
        title.numberOfLines = 3
        title.lineBreakMode = .byTruncatingTail
        buttonLabel.numberOfLines = 1
        buttonLabel.lineBreakMode = .byTruncatingTail
        for l in [eyebrow, title, buttonLabel] { l.isAccessibilityElement = false }
        button.layer.cornerRadius = ArticleCompactLayout.buttonHeight / 2
        button.layer.cornerCurve = .continuous
        chevron.contentMode = .center
        addSubview(eyebrow)
        addSubview(title)
        addSubview(button)
        addSubview(buttonLabel)
        addSubview(chevron)
    }
    required init?(coder: NSCoder) { fatalError() }

    func prepareForReuse() { thumb.reset() }

    func configure(_ a: BubbleBody.ArticleCardBody, plan p: ArticleCompactPlan, source: String,
                   sourcePhoto: String?, cid: String) {
        backgroundColor = p.heroColor
        thumb.frame = p.thumb
        thumb.backgroundColor = UIColor.white.withAlphaComponent(0.18)
        thumb.configure(url: p.hasCover ? a.coverUrl : nil, enc: nil, cid: cid, cornerRadius: 10)
        photo.frame = p.photo
        photo.configure(name: source, photoUrl: sourcePhoto)
        eyebrow.frame = p.eyebrow
        eyebrow.attributedText = p.eyebrowAttr
        title.frame = p.title
        title.attributedText = p.titleAttr
        title.lineBreakMode = .byTruncatingTail
        button.frame = p.button
        button.backgroundColor = p.buttonFill
        buttonLabel.frame = p.buttonLabel
        buttonLabel.attributedText = p.buttonAttr
        let symbol = a.card.dir == .rtl ? "chevron.left" : "chevron.right"
        chevron.image = UIImage(systemName: symbol,
                                withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold))
        chevron.tintColor = p.buttonText
        chevron.frame = p.chevron
    }
}
