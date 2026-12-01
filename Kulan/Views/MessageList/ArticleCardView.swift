import UIKit

// ===== A channel article's card in the message list (SPEC 4.4.1, owner override 11.2) =====
//
// The card is a small version of the reader's hero: the cover (or the channel colour) with the
// title written on its lower part, a "6 min read" line and a glass "Read" button, then the summary
// under it and the normal post footer. It has to look like something that opens (owner
// 2026-12-01: "users don't feel that it opens").
//
// Three pieces, so the list's rules hold:
//   * `ArticleCardLook`   pure helpers (colours, words). Thread safe: the planner runs off main.
//   * `ArticleCardLayout` the geometry, measured once into `ArticleCardPlan` with the row plan.
//   * `ArticleCardView`   draws a plan. Reading progress is read HERE from the in-memory
//     `ArticlePositions` (never disk, R43) and never changes the plan, so a reader closing does not
//     re-plan the row; the button's word and the progress line are the only things that move.
//
// The post's `text` is the old-app fallback (title, summary, "Update Fariin ..." and a link) and is
// never drawn by this build.

// MARK: - Look

enum ArticleCardLook {
    /// The channel colours used when a card has no cover tint: the same eight hues as the avatar
    /// gradients' first stops (`AvatarPalette.gradients`), chosen by the same name hash, written as
    /// plain values so the planner can use them off the main thread.
    private static let channelHues: [UInt32] = [
        0x2563EB, 0x7C3AED, 0xEC4899, 0x059669, 0xD97706, 0xDC2626, 0x0891B2, 0x4F46E5,
    ]

    /// The channel's colour for this seed (its title, or its id when the title is unknown).
    static func channelAccent(seed: String) -> UIColor {
        let clean = seed.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return ArticleColor.fariinAccent }
        var h = 0
        for ch in clean.unicodeScalars { h = (h &* 31 &+ Int(ch.value)) & 0x7fffffff }
        return ArticleColor.rgb(channelHues[h % channelHues.count])
    }

    /// The hero colour the cover fades into: the cover's own average tint (computed at publish),
    /// else the channel colour. Always opaque.
    static func heroColor(_ body: BubbleBody.ArticleCardBody) -> UIColor {
        if body.coverUrl != nil, let tint = ArticleColor.hex(body.card.coverTint) { return tint }
        return channelAccent(seed: body.accentSeed)
    }

    /// Dark words on a light hero colour, white words otherwise (11.1: "black when the hero colour
    /// is light").
    static func inkIsDark(on hero: UIColor) -> Bool {
        ArticleColor.luminance(hero) > 0.42
    }

    static func ink(on hero: UIColor) -> UIColor {
        inkIsDark(on: hero) ? UIColor(white: 0.08, alpha: 1) : .white
    }

    /// What is read, as the card shows it.
    enum Progress: Equatable {
        case unread
        case part(Double)       // 0.03 ..< 0.97
        case finished
    }

    static func progress(_ fraction: Double?) -> Progress {
        guard let f = fraction, f.isFinite else { return .unread }
        if f > 0.96 { return .finished }
        if f >= 0.03 { return .part(min(max(f, 0), 1)) }
        return .unread
    }

    /// "6 min read", "3 min left", "Read" (SPEC 4.4.1 words).
    static func minutesLine(_ card: ArticleCard, _ p: Progress) -> String {
        switch p {
        case .unread: return "\(card.mins) min read"
        case .part(let f):
            let left = max(1, Int((Double(card.mins) * (1 - f)).rounded()))
            return "\(left) min left"
        case .finished: return "Read"
        }
    }

    /// The button's word (11.2).
    static func buttonWord(_ p: Progress) -> String {
        switch p {
        case .unread: return "Read"
        case .part: return "Continue"
        case .finished: return "Read again"
        }
    }

    /// One line for chat lists, reply quotes and pinned bars: the title, never the fallback text.
    static func previewLine(_ card: ArticleCard) -> String {
        let t = card.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "Article" : "Article: \(t)"
    }

    /// VoiceOver (SPEC 4.4.1): "Article. <title>. <summary>. 6 minute read."
    static func spoken(_ card: ArticleCard) -> String {
        var parts = ["Article", card.title]
        if !card.sum.isEmpty { parts.append(card.sum) }
        parts.append(card.mins == 1 ? "1 minute read" : "\(card.mins) minute read")
        return parts.joined(separator: ". ")
    }
}

// MARK: - Plan

/// Every rect is in BUBBLE coordinates. Built off the main thread with the row plan.
struct ArticleCardPlan {
    /// The cover, or the channel-colour panel when there is no cover. Flush to the bubble's top and
    /// sides (it wears the bubble's corners through the view's mask).
    var hero: CGRect
    var hasCover: Bool
    /// The lower part of the hero the gradient covers (50%, 11.2).
    var fade: CGRect
    var eyebrow: CGRect
    var eyebrowAttr: NSAttributedString
    var title: CGRect
    var titleAttr: NSAttributedString
    var titleLines: Int
    /// The "6 min read" + button row. The view splits it (the words change with progress).
    var actionRow: CGRect
    var summary: CGRect?
    var summaryAttr: NSAttributedString?
    var heroColor: UIColor
    var ink: UIColor
    var rtl: Bool
    /// Text size factor (the phone's text size, clamped), for the row's own fonts.
    var scale: CGFloat
}

enum ArticleCardLayout {
    static let sidePad: CGFloat = 14
    static let bottomPad: CGFloat = 14
    static let buttonHeight: CGFloat = 34
    static let progressHeight: CGFloat = 3

    /// The text factor: the bubble's body size against its 17 pt default, kept within reason so a
    /// huge accessibility size cannot push the title off the cover.
    static func scale() -> CGFloat {
        min(1.35, max(0.85, BubbleMetrics.bodyFont.pointSize / 17))
    }

    static func titleFont(_ s: CGFloat) -> UIFont { UIFont.systemFont(ofSize: 20 * s, weight: .bold) }
    static func eyebrowFont(_ s: CGFloat) -> UIFont { UIFont.systemFont(ofSize: 12 * s, weight: .semibold) }
    static func minutesFont(_ s: CGFloat) -> UIFont { UIFont.systemFont(ofSize: 13 * s, weight: .regular) }
    static func buttonFont(_ s: CGFloat) -> UIFont { UIFont.systemFont(ofSize: 15 * s, weight: .semibold) }
    static func summaryFont(_ s: CGFloat) -> UIFont { UIFont.systemFont(ofSize: 15 * s, weight: .regular) }

    private static func paragraph(lineHeight: CGFloat, rtl: Bool) -> NSMutableParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = lineHeight
        p.maximumLineHeight = lineHeight
        p.alignment = rtl ? .right : .left
        p.baseWritingDirection = rtl ? .rightToLeft : .natural
        p.lineBreakMode = .byWordWrapping
        return p
    }

    /// The height `lines` lines of an exact-line-height paragraph take, capped at `maxLines`.
    private static func cappedHeight(_ attr: NSAttributedString, width: CGFloat, lineHeight: CGFloat,
                                     maxLines: Int) -> (height: CGFloat, lines: Int) {
        guard attr.length > 0 else { return (0, 0) }
        let full = BubbleText.size(attr, width: width).height
        let lines = max(1, min(maxLines, Int((full / lineHeight).rounded(.up))))
        return (CGFloat(lines) * lineHeight, lines)
    }

    /// The card's geometry for a bubble `width` wide, starting at `top` (under a reply quote or an
    /// in-bubble name; 0 otherwise). Returns the plan and the y where the summary block ends.
    static func measure(_ body: BubbleBody.ArticleCardBody, width: CGFloat,
                        top: CGFloat) -> (plan: ArticleCardPlan, bottom: CGFloat) {
        let s = scale()
        let w = max(1, width)
        let rtl = body.card.dir == .rtl
        let hero = ArticleCardLook.heroColor(body)
        let ink = ArticleCardLook.ink(on: hero)
        let textW = max(1, w - sidePad * 2)

        let eyebrowAttr = NSAttributedString(string: "ARTICLE", attributes: [
            .font: eyebrowFont(s), .kern: 0.6,
            .foregroundColor: ink.withAlphaComponent(0.8),
            .paragraphStyle: paragraph(lineHeight: ceil(16 * s), rtl: rtl)])
        let eyebrowH = ceil(16 * s)

        let titleLH = ceil(24 * s)
        let titleAttr = NSAttributedString(string: body.card.title, attributes: [
            .font: titleFont(s), .foregroundColor: ink,
            .paragraphStyle: paragraph(lineHeight: titleLH, rtl: rtl)])
        let titleBox = cappedHeight(titleAttr, width: textW, lineHeight: titleLH, maxLines: 3)
        let rowH = ceil(buttonHeight * min(s, 1.2))

        // Text block on the hero, measured from its bottom edge: 14 | row | 10 | title | 6 | eyebrow.
        let block = bottomPad + rowH + 10 + titleBox.height + 6 + eyebrowH
        let hasCover = body.coverUrl != nil
        var heroH: CGFloat
        if hasCover {
            // 4:5 at most, 1:1 at least (11.2). Unknown size: square.
            var ratio: CGFloat = 1
            if let pw = body.coverWidth, let ph = body.coverHeight, pw > 0, ph > 0 {
                ratio = CGFloat(ph / pw)
            }
            heroH = (w * min(1.25, max(1, ratio))).rounded()
        } else {
            heroH = (w * 0.6).rounded()   // the channel colour, 1:1 at 60% height (11.2)
        }
        // Never shorter than its words: a long title on a narrow phone keeps air above it.
        heroH = max(heroH, ceil(block + 40))

        let heroRect = CGRect(x: 0, y: top, width: w, height: heroH)
        let rowRect = CGRect(x: sidePad, y: heroRect.maxY - bottomPad - rowH, width: textW, height: rowH)
        let titleRect = CGRect(x: sidePad, y: rowRect.minY - 10 - titleBox.height,
                               width: textW, height: titleBox.height)
        let eyebrowRect = CGRect(x: sidePad, y: titleRect.minY - 6 - eyebrowH, width: textW, height: eyebrowH)
        let fadeH = (heroH * 0.5).rounded()
        let fade = CGRect(x: 0, y: heroRect.maxY - fadeH, width: w, height: fadeH)

        var y = heroRect.maxY
        var summaryRect: CGRect?
        var summaryAttr: NSAttributedString?
        let sum = body.card.sum.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sum.isEmpty {
            let lh = ceil(20 * s)
            let attr = NSAttributedString(string: sum, attributes: [
                .font: summaryFont(s), .foregroundColor: UIColor.secondaryLabel,
                .paragraphStyle: paragraph(lineHeight: lh, rtl: rtl)])
            let box = cappedHeight(attr, width: textW, lineHeight: lh, maxLines: 2)
            summaryRect = CGRect(x: sidePad, y: y + 10, width: textW, height: box.height)
            summaryAttr = attr
            y = summaryRect!.maxY
        }

        let plan = ArticleCardPlan(
            hero: heroRect, hasCover: hasCover, fade: fade,
            eyebrow: eyebrowRect, eyebrowAttr: eyebrowAttr,
            title: titleRect, titleAttr: titleAttr, titleLines: max(1, titleBox.lines),
            actionRow: rowRect,
            summary: summaryRect, summaryAttr: summaryAttr,
            heroColor: hero, ink: ink, rtl: rtl, scale: s)
        return (plan, y)
    }
}

// MARK: - View

/// Draws an `ArticleCardPlan` inside the bubble box. Takes no touches: the cell's own tap opens the
/// reader (one tap, no double-tap wait), as the other cards do.
final class ArticleCardView: UIView {
    private let cover = RowImageView()
    private let panel = UIView()
    private let fade = CAGradientLayer()
    private let eyebrow = UILabel()
    private let title = UILabel()
    private let minutes = UILabel()
    private let button = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private let buttonLabel = UILabel()
    private let chevron = UIImageView()
    private let progressTrack = UIView()
    private let progressFill = UIView()
    private let summary = UILabel()

    private var body: BubbleBody.ArticleCardBody?
    private var plan: ArticleCardPlan?
    private var shownProgress: ArticleCardLook.Progress?
    private var observer: NSObjectProtocol?

    /// The cover (or colour panel): where the reader's open grows from and its close shrinks to.
    var heroSourceView: UIView { plan?.hasCover == true ? cover : panel }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.showsLoadingIndicator = false
        cover.fadesArrival = true
        addSubview(cover)
        addSubview(panel)
        fade.startPoint = CGPoint(x: 0.5, y: 0)
        fade.endPoint = CGPoint(x: 0.5, y: 1)
        layer.addSublayer(fade)
        for l in [eyebrow, title, minutes, summary] {
            l.isAccessibilityElement = false
            addSubview(l)
        }
        title.numberOfLines = 3
        summary.numberOfLines = 2
        button.cornerConfiguration = .capsule()
        button.clipsToBounds = true
        addSubview(button)
        buttonLabel.isAccessibilityElement = false
        button.contentView.addSubview(buttonLabel)
        chevron.contentMode = .scaleAspectFit
        button.contentView.addSubview(chevron)
        progressTrack.isUserInteractionEnabled = false
        addSubview(progressTrack)
        progressTrack.addSubview(progressFill)
        // A reader closing saves where it stopped; only this card's words and line follow it.
        observer = NotificationCenter.default.addObserver(forName: .articlePositionChanged, object: nil,
                                                          queue: .main) { [weak self] note in
            let aid = note.object as? String
            MainActor.assumeIsolated {
                guard let self, let aid, aid == self.body?.aid else { return }
                self.refreshProgress()
            }
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func prepareForReuse() {
        cover.reset()
        body = nil
        plan = nil
        shownProgress = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Back from the reader (the list comes back into the window): the saved place may be new.
        if window != nil { refreshProgress() }
    }

    func configure(_ b: BubbleBody.ArticleCardBody, plan p: ArticleCardPlan, cid: String) {
        let sameCard = body?.aid == b.aid
        body = b
        plan = p

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        // Hero: the cover picture, or the channel colour.
        if p.hasCover {
            panel.isHidden = true
            cover.isHidden = false
            cover.frame = p.hero
            cover.backgroundColor = p.heroColor
            if !sameCard { cover.reset() }
            let placeholder = b.coverBlurhash.flatMap { ArticleCardView.blur($0) }
            cover.configure(url: b.coverUrl, enc: b.coverEnc, cid: cid, placeholder: placeholder)
        } else {
            cover.isHidden = true
            if !sameCard { cover.reset() }
            panel.isHidden = false
            panel.frame = p.hero
            panel.backgroundColor = p.heroColor
        }
        fade.frame = p.fade
        fade.colors = [p.heroColor.withAlphaComponent(0).cgColor, p.heroColor.cgColor]
        fade.locations = [0, 1]
        fade.isHidden = !p.hasCover   // the colour panel is already the hero colour

        eyebrow.frame = p.eyebrow
        eyebrow.attributedText = p.eyebrowAttr
        title.frame = p.title
        title.attributedText = p.titleAttr
        title.lineBreakMode = .byTruncatingTail   // after the text: it rewrites the paragraph's mode
        title.numberOfLines = 3

        if let r = p.summary, let a = p.summaryAttr {
            summary.isHidden = false
            summary.frame = r
            summary.attributedText = a
            summary.lineBreakMode = .byTruncatingTail
            summary.numberOfLines = 2
        } else {
            summary.isHidden = true
            summary.attributedText = nil
        }

        shownProgress = nil
        refreshProgress()
    }

    /// The parts that follow the reader's saved place: the minutes words, the button's word and
    /// width, the line along the cover's bottom. Memory only.
    func refreshProgress() {
        guard let b = body, let p = plan else { return }
        let progress = ArticleCardLook.progress(ArticlePositions.shared.readFraction(b.aid))
        guard progress != shownProgress else { return }
        shownProgress = progress
        layoutActionRow(b, p, progress)
    }

    private func layoutActionRow(_ b: BubbleBody.ArticleCardBody, _ p: ArticleCardPlan,
                                 _ progress: ArticleCardLook.Progress) {
        let s = p.scale
        let row = p.actionRow

        // The button: "Read" + chevron, 14 side padding, the row's height (34 at the default size).
        let word = NSAttributedString(string: ArticleCardLook.buttonWord(progress), attributes: [
            .font: ArticleCardLayout.buttonFont(s), .foregroundColor: p.ink])
        let wordSize = BubbleText.lineSize(word)
        let chevronSide = ceil(12 * s)
        let pad: CGFloat = 14
        let buttonW = min(row.width * 0.6, ceil(pad + wordSize.width + 4 + chevronSide + pad))
        let buttonX = p.rtl ? row.minX : row.maxX - buttonW
        button.frame = CGRect(x: buttonX, y: row.minY, width: buttonW, height: row.height)
        buttonLabel.attributedText = word
        let symbol = p.rtl ? "chevron.left" : "chevron.right"
        chevron.image = UIImage(systemName: symbol,
                                withConfiguration: UIImage.SymbolConfiguration(pointSize: 12 * s, weight: .semibold))
        chevron.tintColor = p.ink
        let inner = CGSize(width: buttonW, height: row.height)
        let labelW = min(wordSize.width, max(1, inner.width - pad * 2 - 4 - chevronSide))
        if p.rtl {
            chevron.frame = CGRect(x: pad, y: (inner.height - chevronSide) / 2, width: chevronSide, height: chevronSide)
            buttonLabel.frame = CGRect(x: chevron.frame.maxX + 4, y: (inner.height - wordSize.height) / 2,
                                       width: labelW, height: wordSize.height)
        } else {
            buttonLabel.frame = CGRect(x: pad, y: (inner.height - wordSize.height) / 2,
                                       width: labelW, height: wordSize.height)
            chevron.frame = CGRect(x: buttonLabel.frame.maxX + 4, y: (inner.height - chevronSide) / 2,
                                   width: chevronSide, height: chevronSide)
        }
        // A light hero reads better under light glass; a dark one under dark glass.
        button.overrideUserInterfaceStyle = ArticleCardLook.inkIsDark(on: p.heroColor) ? .light : .dark

        // "6 min read" in what is left of the row.
        let minutesAttr = NSAttributedString(string: ArticleCardLook.minutesLine(b.card, progress), attributes: [
            .font: ArticleCardLayout.minutesFont(s), .foregroundColor: p.ink.withAlphaComponent(0.8)])
        let mSize = BubbleText.lineSize(minutesAttr)
        let mW = max(1, min(mSize.width, row.width - buttonW - 10))
        minutes.attributedText = minutesAttr
        minutes.lineBreakMode = .byTruncatingTail
        minutes.frame = CGRect(x: p.rtl ? row.maxX - mW : row.minX, y: row.midY - mSize.height / 2,
                               width: mW, height: mSize.height)

        // The 3 pt line along the hero's bottom edge while part read (11.2).
        if case .part(let f) = progress {
            progressTrack.isHidden = false
            let h = ArticleCardLayout.progressHeight
            progressTrack.frame = CGRect(x: p.hero.minX, y: p.hero.maxY - h, width: p.hero.width, height: h)
            progressTrack.backgroundColor = p.ink.withAlphaComponent(0.25)
            progressFill.backgroundColor = p.ink
            let fillW = (p.hero.width * CGFloat(f)).rounded()
            progressFill.frame = CGRect(x: p.rtl ? p.hero.width - fillW : 0, y: 0, width: fillW, height: h)
        } else {
            progressTrack.isHidden = true
        }
    }

    // Blurhash decodes are small but not free; a card scrolling past many times decodes once.
    private static let blurCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 64
        return c
    }()

    private static func blur(_ hash: String) -> UIImage? {
        let key = hash as NSString
        if let hit = blurCache.object(forKey: key) { return hit }
        guard let img = BlurHash.decode(hash) else { return nil }
        blurCache.setObject(img, forKey: key)
        return img
    }
}
