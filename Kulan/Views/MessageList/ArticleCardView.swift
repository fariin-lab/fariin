import UIKit

// ===== A channel article's card in the message list (SPEC 4.4.1, FINAL CARD 11.5) =====
//
// Owner pick "5, cover colour bubble" (2026-12-01, wins over 11.2 and 11.4): the WHOLE bubble is the
// cover's own average colour (`tint`, the hero colour), and the cover's lower 55% fades into it, so
// picture and bubble read as one piece. On the cover: "ARTICLE · 6 MIN READ" and the title. Under it:
// the summary, then a full-width white "Read article" button, then the normal post footer.
// It has to look like something that opens (owner 2026-12-01: "users don't feel that it opens").
//
// Three pieces, so the list's rules hold:
//   * `ArticleCardLook`   pure helpers (colours, words). Thread safe: the planner runs off main.
//   * `ArticleCardLayout` the geometry, measured once into `ArticleCardPlan` with the row plan.
//   * `ArticleCardView`   draws a plan. Reading progress is read HERE from the in-memory
//     `ArticlePositions` (never disk, R43) and never changes the plan, so a reader closing does not
//     re-plan the row; the eyebrow's words, the button's word and the progress line are the only
//     things that move.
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

    /// The hero colour the cover fades into and the bubble is filled with: the cover's own average
    /// tint (computed at publish), else the channel colour. Always opaque.
    static func heroColor(_ body: BubbleBody.ArticleCardBody) -> UIColor {
        if body.coverUrl != nil, let tint = ArticleColor.hex(body.card.coverTint) { return tint }
        return channelAccent(seed: body.accentSeed)
    }

    /// A LIGHT hero colour (11.5 / S1: "luminance > 0.6") flips the words to near-black and the
    /// button to a near-black fill. Read as perceptual lightness (OKLab L 0.6 = relative luminance
    /// 0.6^3 = 0.216), which is also where white and near-black words trade places for contrast.
    static func inkIsDark(on hero: UIColor) -> Bool {
        ArticleColor.luminance(hero) > 0.216
    }

    static let nearBlack = UIColor(white: 0.08, alpha: 1)

    /// Title and eyebrow colour on the hero: white, or near-black on a light hero.
    static func ink(on hero: UIColor) -> UIColor {
        inkIsDark(on: hero) ? nearBlack : .white
    }

    /// The button (11.5): WHITE fill with the hero colour darkened to 4.5:1 as its words; on a light
    /// hero a near-black fill with white words.
    static func buttonColors(on hero: UIColor) -> (fill: UIColor, text: UIColor) {
        if inkIsDark(on: hero) { return (nearBlack, .white) }
        return (.white, ArticleColor.ensureContrast(hero, on: .white, lighten: false))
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

    /// The eyebrow on the cover (11.4/11.5): "ARTICLE · 6 MIN READ" or "ARTICLE · 3 MIN LEFT".
    static func eyebrowLine(_ card: ArticleCard, _ p: Progress) -> String {
        "Article \u{00B7} \(minutesLine(card, p))".uppercased()
    }

    /// The button's word (11.5, owner wording 2026-12-01).
    static func buttonWord(_ p: Progress) -> String {
        switch p {
        case .unread: return "Read article"
        case .part: return "Open article"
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
    /// The cover, or the flat hero-colour block when there is no cover. Flush to the bubble's top
    /// and sides (it wears the bubble's corners through the view's mask).
    var hero: CGRect
    var hasCover: Bool
    /// The lower part of the cover the gradient covers (55%, 11.5).
    var fade: CGRect
    /// The eyebrow's box; its words follow the reading progress, so the view writes them.
    var eyebrow: CGRect
    var title: CGRect
    var titleAttr: NSAttributedString
    var titleLines: Int
    var summary: CGRect?
    var summaryAttr: NSAttributedString?
    /// The full-width button under the summary.
    var button: CGRect
    var heroColor: UIColor
    /// Title / eyebrow colour on the hero.
    var ink: UIColor
    var buttonFill: UIColor
    var buttonText: UIColor
    /// The post footer's colour on the hero (white @ 60%, or near-black @ 60% on a light hero).
    var footer: UIColor
    var rtl: Bool
    /// Text size factor (the phone's text size, clamped), for the row's own fonts.
    var scale: CGFloat
}

enum ArticleCardLayout {
    static let sidePad: CGFloat = 14
    /// The title block's bottom inset on the cover (11.4: 14 pt sides, 12 pt bottom).
    static let bottomPad: CGFloat = 12
    static let buttonHeight: CGFloat = 42
    static let buttonInset: CGFloat = 10
    static let progressHeight: CGFloat = 3

    /// The text factor: the bubble's body size against its 17 pt default, kept within reason so a
    /// huge accessibility size cannot push the title off the cover.
    static func scale() -> CGFloat {
        min(1.35, max(0.85, BubbleMetrics.bodyFont.pointSize / 17))
    }

    static func titleFont(_ s: CGFloat) -> UIFont { UIFont.systemFont(ofSize: 21 * s, weight: .bold) }
    static func eyebrowFont(_ s: CGFloat) -> UIFont { UIFont.systemFont(ofSize: 12 * s, weight: .semibold) }
    static func buttonFont(_ s: CGFloat) -> UIFont { UIFont.systemFont(ofSize: 15 * s, weight: .bold) }
    static func summaryFont(_ s: CGFloat) -> UIFont { UIFont.systemFont(ofSize: 14 * s, weight: .regular) }

    static func paragraph(lineHeight: CGFloat, rtl: Bool) -> NSMutableParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = lineHeight
        p.maximumLineHeight = lineHeight
        p.alignment = rtl ? .right : .left
        p.baseWritingDirection = rtl ? .rightToLeft : .natural
        p.lineBreakMode = .byWordWrapping
        return p
    }

    /// The eyebrow's words in the plan's colours (the view calls this when the progress changes).
    static func eyebrowAttr(_ text: String, plan p: ArticleCardPlan) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: eyebrowFont(p.scale), .kern: 0.6,
            .foregroundColor: p.ink.withAlphaComponent(0.8),
            .paragraphStyle: paragraph(lineHeight: p.eyebrow.height, rtl: p.rtl)])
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
    /// in-bubble name; 0 otherwise). Returns the plan and the y where the button ends.
    static func measure(_ body: BubbleBody.ArticleCardBody, width: CGFloat,
                        top: CGFloat) -> (plan: ArticleCardPlan, bottom: CGFloat) {
        let s = scale()
        let w = max(1, width)
        let rtl = body.card.dir == .rtl
        let hero = ArticleCardLook.heroColor(body)
        let ink = ArticleCardLook.ink(on: hero)
        let dark = ArticleCardLook.inkIsDark(on: hero)
        let button = ArticleCardLook.buttonColors(on: hero)
        let textW = max(1, w - sidePad * 2)

        let eyebrowH = ceil(16 * s)
        let titleLH = ceil(25 * s)
        let titleAttr = NSAttributedString(string: body.card.title, attributes: [
            .font: titleFont(s), .foregroundColor: ink,
            .paragraphStyle: paragraph(lineHeight: titleLH, rtl: rtl)])
        let titleBox = cappedHeight(titleAttr, width: textW, lineHeight: titleLH, maxLines: 3)

        // Text block on the hero, measured from its bottom edge: 12 | title | 6 | eyebrow.
        let block = bottomPad + titleBox.height + 6 + eyebrowH
        let hasCover = body.coverUrl != nil
        var heroH: CGFloat
        if hasCover {
            // 4:3.6, up to 1:1 when the picture is tall (11.4). Unknown size: 4:3.6.
            var ratio: CGFloat = 0.9
            if let pw = body.coverWidth, let ph = body.coverHeight, pw > 0, ph > 0 {
                ratio = CGFloat(ph / pw)
            }
            heroH = (w * min(1, max(0.9, ratio))).rounded()
        } else {
            heroH = (w * 2 / 3).rounded()   // a flat 3:2 block of the channel colour (11.5)
        }
        // Never shorter than its words: a long title on a narrow phone keeps air above it.
        heroH = max(heroH, ceil(block + 40))

        let heroRect = CGRect(x: 0, y: top, width: w, height: heroH)
        let titleRect = CGRect(x: sidePad, y: heroRect.maxY - bottomPad - titleBox.height,
                               width: textW, height: titleBox.height)
        let eyebrowRect = CGRect(x: sidePad, y: titleRect.minY - 6 - eyebrowH, width: textW, height: eyebrowH)
        let fadeH = (heroH * 0.55).rounded()
        let fade = CGRect(x: 0, y: heroRect.maxY - fadeH, width: w, height: fadeH)

        var y = heroRect.maxY
        var summaryRect: CGRect?
        var summaryAttr: NSAttributedString?
        let sum = body.card.sum.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sum.isEmpty {
            // 14/19, white @ 75% (or text @ 70% on a light hero), 10 pt top, 14 pt sides, 2 lines.
            let lh = ceil(19 * s)
            let attr = NSAttributedString(string: sum, attributes: [
                .font: summaryFont(s), .foregroundColor: ink.withAlphaComponent(dark ? 0.7 : 0.75),
                .paragraphStyle: paragraph(lineHeight: lh, rtl: rtl)])
            let box = cappedHeight(attr, width: textW, lineHeight: lh, maxLines: 2)
            summaryRect = CGRect(x: sidePad, y: y + 10, width: textW, height: box.height)
            summaryAttr = attr
            y = summaryRect!.maxY
        }

        // The full-width button: 10 pt above, 10 pt side insets, 42 tall (grows a little with the
        // text size so its words never clip).
        let bh = ceil(buttonHeight * min(max(s, 1), 1.2))
        let buttonRect = CGRect(x: buttonInset, y: y + 10, width: max(1, w - buttonInset * 2), height: bh)
        y = buttonRect.maxY

        let plan = ArticleCardPlan(
            hero: heroRect, hasCover: hasCover, fade: fade,
            eyebrow: eyebrowRect,
            title: titleRect, titleAttr: titleAttr, titleLines: max(1, titleBox.lines),
            summary: summaryRect, summaryAttr: summaryAttr,
            button: buttonRect,
            heroColor: hero, ink: ink, buttonFill: button.fill, buttonText: button.text,
            footer: ink.withAlphaComponent(0.6), rtl: rtl, scale: s)
        return (plan, y)
    }
}

// MARK: - View

/// Draws an `ArticleCardPlan` over the whole bubble (its background IS the hero colour). Takes no
/// touches: the cell's own tap opens the reader (one tap, no double-tap wait), as the other cards
/// do, so the button and the rest of the card open it alike.
final class ArticleCardView: UIView {
    private let cover = RowImageView(frame: .zero)
    /// Clips the cover to the hero. The cover inside is drawn at the picture's own shape, placed so
    /// the writer's focus point (`cv.fx/fy`) sits at the hero's centre, clamped to the picture's edges.
    private let coverClip = UIView()
    private let panel = UIView()
    private let fade = CAGradientLayer()
    private let eyebrow = UILabel()
    private let title = UILabel()
    private let button = UIView()
    private let buttonLabel = UILabel()
    private let chevron = UIImageView()
    private let progressTrack = UIView()
    private let progressFill = UIView()
    private let summary = UILabel()
    /// The press dim (8%, 11.2), on as the finger lands so the card reads as something that opens.
    private let press = UIView()

    private var body: BubbleBody.ArticleCardBody?
    private var plan: ArticleCardPlan?
    private var shownProgress: ArticleCardLook.Progress?
    private var observer: NSObjectProtocol?

    /// The cover (or colour block): where the reader's open grows from and its close shrinks to.
    var heroSourceView: UIView { plan?.hasCover == true ? coverClip : panel }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.showsLoadingIndicator = false
        cover.fadesArrival = true
        coverClip.clipsToBounds = true
        coverClip.isUserInteractionEnabled = false
        coverClip.addSubview(cover)
        addSubview(coverClip)
        addSubview(panel)
        fade.startPoint = CGPoint(x: 0.5, y: 0)
        fade.endPoint = CGPoint(x: 0.5, y: 1)
        layer.addSublayer(fade)
        for l in [eyebrow, title, summary] {
            l.isAccessibilityElement = false
            addSubview(l)
        }
        title.numberOfLines = 3
        summary.numberOfLines = 2
        eyebrow.numberOfLines = 1
        button.layer.cornerCurve = .continuous
        button.clipsToBounds = true
        addSubview(button)
        buttonLabel.isAccessibilityElement = false
        button.addSubview(buttonLabel)
        chevron.contentMode = .scaleAspectFit
        button.addSubview(chevron)
        progressTrack.isUserInteractionEnabled = false
        addSubview(progressTrack)
        progressTrack.addSubview(progressFill)
        press.backgroundColor = .black
        press.alpha = 0
        press.isUserInteractionEnabled = false
        addSubview(press)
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

    /// The cover's frame inside a hero of `hero` size: the picture aspect-filled, then moved so the
    /// focus point (0...1 of the picture) lands at the hero's centre, without showing past an edge.
    /// No known picture size (old posts) = the plain centred fill, the same as before.
    static func focusedCoverFrame(hero: CGSize, picture: CGSize, focus: CGPoint, scale: CGFloat) -> CGRect {
        let full = CGRect(origin: .zero, size: hero)
        guard hero.width > 0, hero.height > 0, picture.width > 0, picture.height > 0,
              picture.width.isFinite, picture.height.isFinite else { return full }
        let s = max(hero.width / picture.width, hero.height / picture.height)
        let w = picture.width * s
        let h = picture.height * s
        let fx = min(max(focus.x.isFinite ? focus.x : 0.5, 0), 1)
        let fy = min(max(focus.y.isFinite ? focus.y : 0.5, 0), 1)
        let px = max(scale, 1)
        let x = min(max(hero.width / 2 - fx * w, hero.width - w), 0)
        let y = min(max(hero.height / 2 - fy * h, hero.height - h), 0)
        // Whole pixels, and never smaller than the hero, so no hairline of colour shows at an edge.
        let rx = (x * px).rounded(.down) / px
        let ry = (y * px).rounded(.down) / px
        let rw = max(((w * px).rounded(.up)) / px, hero.width - rx)
        let rh = max(((h * px).rounded(.up)) / px, hero.height - ry)
        return CGRect(x: rx, y: ry, width: rw, height: rh)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        press.frame = bounds
    }

    /// The press tint: on at once as the finger lands, off with a short fade.
    func setPressed(_ on: Bool) {
        if on {
            press.layer.removeAllAnimations()
            press.alpha = 0.08
        } else {
            UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.press.alpha = 0
            }
        }
    }

    func prepareForReuse() {
        press.layer.removeAllAnimations()
        press.alpha = 0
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

    private var glassAction = false

    func configure(_ b: BubbleBody.ArticleCardBody, plan p: ArticleCardPlan, cid: String, glass: Bool = false) {
        glassAction = glass
        let sameCard = body?.aid == b.aid
        body = b
        plan = p

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        // The whole bubble is the hero colour (11.5), so the picture and the bubble read as one.
        backgroundColor = p.heroColor

        // Hero: the cover picture, or a flat block of the channel colour.
        if p.hasCover {
            panel.isHidden = true
            coverClip.isHidden = false
            cover.isHidden = false
            coverClip.frame = p.hero
            coverClip.backgroundColor = p.heroColor
            cover.frame = ArticleCardView.focusedCoverFrame(
                hero: p.hero.size, picture: CGSize(width: b.coverWidth ?? 0, height: b.coverHeight ?? 0),
                focus: CGPoint(x: b.card.coverFocusX ?? 0.5, y: b.card.coverFocusY ?? 0.5),
                scale: traitCollection.displayScale)
            cover.backgroundColor = p.heroColor
            if !sameCard { cover.reset() }
            let placeholder = b.coverBlurhash.flatMap { ArticleCardView.blur($0) }
            cover.configure(url: b.coverUrl, enc: b.coverEnc, cid: cid, placeholder: placeholder)
        } else {
            coverClip.isHidden = true
            cover.isHidden = true
            if !sameCard { cover.reset() }
            panel.isHidden = false
            panel.frame = p.hero
            panel.backgroundColor = p.heroColor
        }
        fade.frame = p.fade
        fade.colors = [p.heroColor.withAlphaComponent(0).cgColor, p.heroColor.cgColor]
        fade.locations = [0, 1]
        fade.isHidden = !p.hasCover   // the colour block is already the hero colour

        eyebrow.frame = p.eyebrow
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

        button.frame = p.button
        button.layer.cornerRadius = p.button.height / 2   // 21 at the default size
        button.backgroundColor = glass ? .clear : p.buttonFill
        button.clipsToBounds = !glass
        button.overrideUserInterfaceStyle = glass ? (ArticleCardLook.inkIsDark(on: p.heroColor) ? .light : .dark) : .unspecified
        PlainGlass.set(glass ? .neutral : nil, on: button)

        shownProgress = nil
        refreshProgress()
    }

    /// A picture in hand instead of a posted file (the editor's cover preview). Call right after
    /// `configure` with a body whose `coverUrl` is "": an empty url starts no download.
    func showCoverImage(_ image: UIImage) {
        cover.image = image
    }

    /// The parts that follow the reader's saved place: the eyebrow's words, the button's word, the
    /// line along the cover's bottom. Memory only.
    func refreshProgress() {
        guard let b = body, let p = plan else { return }
        let progress = ArticleCardLook.progress(ArticlePositions.shared.readFraction(b.aid))
        guard progress != shownProgress else { return }
        shownProgress = progress
        applyProgress(b, p, progress)
    }

    private func applyProgress(_ b: BubbleBody.ArticleCardBody, _ p: ArticleCardPlan,
                               _ progress: ArticleCardLook.Progress) {
        let s = p.scale

        // A card drawn from a quote's lines alone does not know its reading time (2026-12-01).
        let words = b.minsKnown ? ArticleCardLook.eyebrowLine(b.card, progress) : "ARTICLE"
        eyebrow.attributedText = ArticleCardLayout.eyebrowAttr(words, plan: p)
        eyebrow.lineBreakMode = .byTruncatingTail

        // The button: its word + a chevron, centred as one piece.
        // Outside its channel (forwarded F1, pasted link L1, channel quote) a card not started says
        // "Open article", as in the mockup (owner 2026-12-01, SPEC 11.7).
        let label = b.host != .post && progress == .unread ? "Open article" : ArticleCardLook.buttonWord(progress)
        let word = NSAttributedString(string: label, attributes: [
            .font: ArticleCardLayout.buttonFont(s), .foregroundColor: glassAction ? UIColor.label : p.buttonText])
        let wordSize = BubbleText.lineSize(word)
        let chevronSide = ceil(12 * s)
        let gap: CGFloat = 5
        let inner = p.button.size
        let labelW = min(wordSize.width, max(1, inner.width - 28 - gap - chevronSide))
        let groupW = labelW + gap + chevronSide
        let x0 = ((inner.width - groupW) / 2).rounded()
        buttonLabel.attributedText = word
        let symbol = p.rtl ? "chevron.left" : "chevron.right"
        chevron.image = UIImage(systemName: symbol,
                                withConfiguration: UIImage.SymbolConfiguration(pointSize: 12 * s, weight: .bold))
        chevron.tintColor = glassAction ? .label : p.buttonText
        if p.rtl {
            chevron.frame = CGRect(x: x0, y: (inner.height - chevronSide) / 2, width: chevronSide, height: chevronSide)
            buttonLabel.frame = CGRect(x: chevron.frame.maxX + gap, y: (inner.height - wordSize.height) / 2,
                                       width: labelW, height: wordSize.height)
        } else {
            buttonLabel.frame = CGRect(x: x0, y: (inner.height - wordSize.height) / 2,
                                       width: labelW, height: wordSize.height)
            chevron.frame = CGRect(x: buttonLabel.frame.maxX + gap, y: (inner.height - chevronSide) / 2,
                                   width: chevronSide, height: chevronSide)
        }

        // The 3 pt line along the cover's bottom edge while part read (11.5: 3-97%).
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
