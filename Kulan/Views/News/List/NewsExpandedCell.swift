import UIKit

/// ONE EXPANDED NEWS ROW (newsfeed SPEC 8.3; owner's "Full" picture 2026-12-03): the channel line
/// (bold name, " · 2h" right after it, bar-chart views on the right; no clock time, no chevron),
/// "Forwarded from", the full text in the chat's text size up to 10 lines with "Show more", the big
/// photo gallery, and the poll / file / voice / article card. No avatar of its own: the list floats
/// the round 46 pt avatar over each row. No reactions, no comment pill, no press highlight.
///
/// Every frame comes from `NewsExpandedMetrics.layout` (the controller measured it), so the row never
/// measures itself. Everything draws inside `root`, which moves into the secure canvas for No
/// Screenshots channels.
final class NewsExpandedCell: UICollectionViewCell, UIScrollViewDelegate {
    static let reuse = "NewsExpandedCell"

    /// What the swipe moves (2026-12-03 fix): the cell's own layout rewrites `contentView.frame`, which
    /// cancelled a transform set on `contentView`, so the text stayed put while the action slid.
    private let slide = UIView()
    private let root = UIView()
    private let shield = NewsCaptureShield()
    private let nameLabel = UILabel()
    private let eyeView = UIImageView()
    private let viewsLabel = UILabel()
    /// " · 2h": the post's age right after the name (the morph's `.age` piece).
    private let timeLabel = UILabel()
    private let forwardLabel = UILabel()
    /// The forward source's small photo loading (owner 2026-12-03, design 3); cancelled on reuse.
    private var forwardFaceTask: Task<Void, Never>?
    private let textLabel = UILabel()
    private let showMoreLabel = UILabel()
    /// Show more's tap target: the whole column wide, at least 44 tall from the line down (into the
    /// gap before the gallery, which sits above it and keeps its own taps), so it never covers a link
    /// on the last text line.
    private let showMoreHit = UIView()
    private let gallery = UIScrollView()
    private var items: [NewsGalleryItemView] = []
    private let card = NewsCardView()
    /// An article post's card (owner's design 5, 2026-12-03): the cover with the title on it.
    private let articleCard = NewsArticleCardView()
    /// A sticker post's sticker (owner's sticker design 2, 2026-12-03). Takes no touches: a tap on
    /// it opens the post like the rest of the row.
    private let stickerView = NewsStickerView()
    private let separator = UIView()
    /// The quoted post's card under the text and the reply box above it (2026-12-03).
    private let quoteCard = NewsQuoteCardView()
    private let replyStrip = NewsQuoteStripView()
    private var quoteSpoken = ""
    private var replySpoken = ""

    private(set) var post: NewsPost?
    private(set) var shape = NewsExpandedLayout()
    private var separatorFull = false
    private var ageText = ""
    private var spokenText = ""
    private var viewsSpoken = ""
    private var unread = false

    /// Show more tapped (the controller grows the row on its spring).
    var onShowMore: (() -> Void)?
    var onLink: ((URL) -> Void)?
    /// (media index, the item's view)
    var onMedia: ((Int, UIView) -> Void)?
    var onCard: (() -> Void)?
    /// The quoted post's card was tapped.
    var onQuote: (() -> Void)?
    /// "Forwarded from X" was tapped; nil = the line is no door (no source known).
    var onForward: (() -> Void)? {
        didSet { forwardLabel.isUserInteractionEnabled = onForward != nil }
    }
    /// A tap on plain text: the same as a row tap.
    var onRowTap: (() -> Void)?
    /// The gallery moved (the floating avatar follows it).
    var onGalleryScroll: (() -> Void)?
    /// Stage 3/4: the For you swipe, made once per cell by the list and kept for the cell's life. It
    /// moves `swipeContent` (clear), so the row's fades and the Undo rise go on `motionView` inside it.
    var swipe: NewsSwipeController?
    /// The view the swipe moves: the whole row (secure canvas included), never `contentView`.
    var swipeContent: UIView { slide }
    var motionView: UIView { root }
    var separatorView: UIView { separator }

    /// SPEC 8.7: no swipe starts on a gallery that can scroll. `point` is in this cell's coordinates.
    func galleryCanScroll(at point: CGPoint) -> Bool {
        guard !gallery.isHidden, gallery.window != nil,
              gallery.contentSize.width + gallery.contentInset.left + gallery.contentInset.right > gallery.bounds.width + 1
        else { return false }
        return gallery.bounds.contains(convert(point, to: gallery))
    }

    /// The link under `point` (this cell's coordinates), nil when there is none: the long-press menu
    /// stays off links, whose own menu wins (SPEC 8.7 [m15]).
    func link(at point: CGPoint) -> URL? {
        guard let post, !shape.isSummary, !post.links.isEmpty, !textLabel.isHidden else { return nil }
        let p = convert(point, to: textLabel)
        guard textLabel.bounds.contains(p) else { return nil }
        return linkURL(atLabelPoint: p)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        root.backgroundColor = .clear
        slide.backgroundColor = .clear
        contentView.addSubview(slide)
        slide.addSubview(root)

        let m = NewsExpandedMetrics.self
        nameLabel.font = m.nameFont
        nameLabel.numberOfLines = 1
        nameLabel.lineBreakMode = .byTruncatingTail
        root.addSubview(nameLabel)

        // The views line's own drawing and size (bars, no eye), as on the compact rows.
        eyeView.image = UIImage(named: NewsViewsLineMetrics.iconName)?.withRenderingMode(.alwaysTemplate)
        eyeView.tintColor = .secondaryLabel
        eyeView.contentMode = .scaleAspectFit
        root.addSubview(eyeView)
        viewsLabel.font = NewsViewsLineMetrics.font
        timeLabel.font = m.ageFont
        for l in [viewsLabel, timeLabel] {
            l.textColor = .secondaryLabel
            l.numberOfLines = 1
            root.addSubview(l)
        }

        forwardLabel.font = m.forwardFont
        forwardLabel.textColor = .secondaryLabel
        forwardLabel.numberOfLines = 1
        forwardLabel.lineBreakMode = .byTruncatingTail
        forwardLabel.isUserInteractionEnabled = false
        forwardLabel.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(forwardTapped)))
        root.addSubview(forwardLabel)
        // The forward line's placeholder face is a fixed light or dark copy inside the text: drawn
        // again when the mode changes (the words recolour on their own, the picture does not).
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (cell: NewsExpandedCell, _: UITraitCollection) in
            guard let title = cell.forwardPlaceholderTitle, !cell.forwardLabel.isHidden else { return }
            cell.forwardLabel.attributedText = Self.forwardLine(title: title, face: cell.forwardPlaceholderFace())
        }

        replyStrip.isHidden = true
        root.addSubview(replyStrip)
        quoteCard.isHidden = true
        quoteCard.onTap = { [weak self] in self?.onQuote?() }
        root.addSubview(quoteCard)

        textLabel.numberOfLines = 0
        // Show more: the label takes its full height at once and the row's clip reveals it
        // (ANIMATIONS 13.1); top-left so a frame change never stretches the drawn text.
        textLabel.contentMode = .topLeft
        textLabel.isUserInteractionEnabled = true
        textLabel.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(textTapped(_:))))
        root.addSubview(textLabel)

        showMoreLabel.text = "Show more"
        showMoreLabel.textColor = .fariinAction
        showMoreLabel.isUserInteractionEnabled = false
        root.addSubview(showMoreLabel)
        showMoreHit.backgroundColor = .clear
        showMoreHit.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(showMoreTapped)))
        root.addSubview(showMoreHit)

        gallery.showsHorizontalScrollIndicator = false
        gallery.showsVerticalScrollIndicator = false
        gallery.alwaysBounceHorizontal = false
        gallery.alwaysBounceVertical = false
        gallery.contentInsetAdjustmentBehavior = .never
        gallery.scrollsToTop = false
        gallery.decelerationRate = .fast
        gallery.contentInset = UIEdgeInsets(top: 0, left: m.column, bottom: 0, right: m.galleryTrailing)
        gallery.delegate = self
        root.addSubview(gallery)

        card.onTap = { [weak self] in self?.onCard?() }
        root.addSubview(card)
        articleCard.onTap = { [weak self] in self?.onCard?() }
        articleCard.isHidden = true
        root.addSubview(articleCard)
        stickerView.isHidden = true
        root.addSubview(stickerView)

        separator.backgroundColor = .separator
        separator.isUserInteractionEnabled = false
        root.addSubview(separator)

        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        viewWithTag(0x4E46_4143)?.removeFromSuperview()   // a lift's face copy (NewsFeedListController)
        for i in items { i.reset() }
        onShowMore = nil
        onLink = nil
        onMedia = nil
        onCard = nil
        onQuote = nil
        onForward = nil
        forwardFaceTask?.cancel()
        forwardFaceTask = nil
        forwardPlaceholderTitle = nil
        quoteCard.reset()
        onRowTap = nil
        onGalleryScroll = nil
        // An album row starts at its first tile again (a reused row never keeps another's scroll).
        // After the callbacks are cleared: the offset change calls the gallery's scroll callback, and
        // the list's (floating avatars) must not run from inside a dequeue.
        gallery.layer.removeAllAnimations()
        let home = CGPoint(x: -gallery.contentInset.left, y: 0)
        if gallery.contentOffset != home { gallery.setContentOffset(home, animated: false) }
        accessibilityCustomActions = nil
        post = nil
        layer.removeAllAnimations()
        clipsToBounds = false
        swipe?.reset()
        root.layer.removeAllAnimations()
        root.alpha = 1
        root.transform = .identity
        endMorph()
    }

    // MARK: Mode morph (ANIMATIONS 2.8-2.18, stage 5)

    /// The gallery's first photo when the gallery shows.
    private var firstItem: NewsGalleryItemView? {
        guard !gallery.isHidden, let f = items.first, !f.isHidden else { return nil }
        return f
    }

    /// The views each shared piece is drawn with (`NewsMorphFlight`). No avatar: the list floats it.
    func morphViews(_ part: NewsMorphPart) -> [UIView] {
        switch part {
        case .avatar: return []
        case .name: return [nameLabel]
        case .age: return [timeLabel]
        case .views: return [eyeView, viewsLabel]
        case .text: return textLabel.isHidden ? [] : [textLabel]
        case .picture:
            guard let f = firstItem else { return [] }
            return [f]
        case .video:
            guard let f = firstItem, let l = f.videoLabelView else { return [] }
            return [l]
        }
    }

    var morphPictureImage: UIImage? { firstItem?.pictureImage }
    var morphGalleryAtRest: Bool { galleryScrollX < 1 }

    func endMorph() {
        var pieces: [UIView] = [nameLabel, timeLabel, eyeView, viewsLabel, textLabel]
        if let f = items.first { pieces.append(f) }
        NewsMorphRender.reset(root: root, pieces: pieces)
    }

    // MARK: Content

    /// `shape` and `text` come from the controller's measurement. `text` is the body (links coloured)
    /// or, for a post with nothing else to show, its summary.
    /// `unread`: Added only, newer than where the reader stopped (spoken; the dot is Compact's).
    /// `quote` / `reply`: the quoted post's card and the reply box the controller measured (nil for none).
    func configure(post: NewsPost, shape: NewsExpandedLayout, text: NSAttributedString?, nowMs: Int64,
                   unread: Bool, separatorFull: Bool, protected: Bool, quote: NewsQuoteCardPlan? = nil,
                   reply: NewsStripPlan? = nil) {
        let samePost = self.post?.id == post.id
        self.post = post
        self.shape = shape
        self.unread = unread
        self.separatorFull = separatorFull
        shield.set(protected, root: root, host: slide)

        nameLabel.text = NewsExpandedCell.shownName(post)
        nameLabel.textColor = .label   // owner 2026-12-03: one colour, white in dark, black in light
        viewsLabel.text = NewsCount.short(post.views)
        timeLabel.text = NewsExpandedMetrics.ageText(postMs: post.pos.ms, nowMs: nowMs)
        ageText = NewsAge.string(postMs: post.pos.ms, nowMs: nowMs)
        viewsSpoken = NewsViewsLineMetrics.spoken(views: post.views, reaction: nil)

        forwardFaceTask?.cancel()
        forwardFaceTask = nil
        forwardPlaceholderTitle = nil
        if let f = post.forwardedFrom, !f.isEmpty, shape.forward != nil {
            showForwardLine(post, title: f)
            forwardLabel.isHidden = false
        } else {
            forwardLabel.attributedText = nil
            forwardLabel.isHidden = true
        }

        textLabel.attributedText = text
        textLabel.isHidden = text == nil || shape.text == nil
        // Set after the text so the 10th line of a cut post truncates (the measured string wraps).
        textLabel.lineBreakMode = shape.isCut ? .byTruncatingTail : .byWordWrapping
        textLabel.numberOfLines = shape.isSummary ? 1 : (shape.isCut ? shape.textLines : 0)
        spokenText = text?.string ?? ""
        showMoreLabel.font = BubbleMetrics.bodyFont
        showMoreLabel.isHidden = shape.showMore == nil
        showMoreHit.isHidden = showMoreLabel.isHidden

        configureGallery(post, samePost: samePost)

        if let q = post.quote, let plan = quote, shape.quote != nil {
            quoteCard.configure(q, plan: plan)
            quoteCard.isHidden = false
            quoteSpoken = NewsQuoteParts.spoken(q)
        } else {
            quoteCard.isHidden = true
            quoteSpoken = ""
        }
        if let r = reply, shape.reply != nil {
            replyStrip.configure(r)
            replyStrip.isHidden = false
            replySpoken = "Reply to " + r.chrome.snippet
        } else {
            replyStrip.isHidden = true
            replySpoken = ""
        }

        if case .article(let t, let cover, let mins)? = post.card, let box = shape.card {
            articleCard.configure(title: t, coverRef: cover, mins: mins, channel: post.channel,
                                  cid: post.channel.cid, mid: post.pos.mid, size: box.size)
            articleCard.isHidden = false
            card.isHidden = true
        } else if let c = post.card, shape.card != nil {
            card.configure(c, cid: post.channel.cid, mid: post.pos.mid)
            card.isHidden = false
            articleCard.isHidden = true
        } else {
            card.isHidden = true
            articleCard.isHidden = true
        }

        if let s = post.sticker, shape.sticker != nil {
            stickerView.configure(s, cid: post.channel.cid, mid: post.pos.mid)
            stickerView.isHidden = false
        } else if !stickerView.isHidden {
            stickerView.reset()
            stickerView.isHidden = true
        }

        updateAccessibility()
        setNeedsLayout()
    }

    /// Show more: the whole text, crossfading the cut's last lines (0.2 s, kept under Reduce Motion,
    /// ANIMATIONS 13.2). The label takes its full frame now, outside any animation, so the text never
    /// stretches; the row's own height grows on the controller's spring pass and its clip reveals it.
    func reveal(shape newShape: NewsExpandedLayout) {
        shape = newShape
        showMoreLabel.isHidden = true
        showMoreHit.isHidden = true
        clipsToBounds = true
        UIView.performWithoutAnimation {
            if let t = newShape.text { textLabel.frame = t }
        }
        UIView.transition(with: textLabel, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction],
                          animations: { [weak self] in self?.showAllText() }, completion: nil)
        updateAccessibility()
        setNeedsLayout()
    }

    /// The live age on the channel line and the spoken age (the controller's 0.5 s tick).
    @discardableResult
    func refreshAge(nowMs: Int64) -> Bool {
        guard let post else { return false }
        let t = NewsExpandedMetrics.ageText(postMs: post.pos.ms, nowMs: nowMs)
        let a = NewsAge.string(postMs: post.pos.ms, nowMs: nowMs)
        guard t != timeLabel.text || a != ageText else { return false }
        timeLabel.text = t
        ageText = a
        updateAccessibility()
        setNeedsLayout()
        return true
    }

    private func showAllText() {
        textLabel.lineBreakMode = .byWordWrapping
        textLabel.numberOfLines = 0
    }

    /// The row's height pass ended: lift the clip again.
    func revealEnded() {
        clipsToBounds = false
    }

    private func configureGallery(_ post: NewsPost, samePost: Bool) {
        let frames = shape.galleryItems
        gallery.isHidden = frames.isEmpty
        guard !frames.isEmpty else {
            for i in items { i.isHidden = true }
            return
        }
        while items.count < frames.count {
            let v = NewsGalleryItemView()
            let index = items.count
            v.onTap = { [weak self, weak v] in
                guard let self, let v else { return }
                self.onMedia?(index, v)
            }
            gallery.addSubview(v)
            items.append(v)
        }
        let shown = min(frames.count, post.media.count)
        let more = max(0, post.totalMedia - shown)
        for (i, v) in items.enumerated() {
            guard i < frames.count, i < post.media.count else {
                v.isHidden = true
                continue
            }
            v.isHidden = false
            v.frame = frames[i]
            v.show(post.media[i], cid: post.channel.cid, mid: post.pos.mid, more: i == shown - 1 ? more : 0)
        }
        gallery.contentSize = CGSize(width: shape.galleryContentWidth, height: shape.gallery?.height ?? 0)
        // The gallery's scroll is not kept across reuse (SPEC 8.3).
        if !samePost {
            gallery.contentOffset = CGPoint(x: -gallery.contentInset.left, y: 0)
        }
    }

    // MARK: Channel tap (owner 2026-12-03)

    /// Where a tap on the channel name opens the channel, in this cell's coordinates: the name with
    /// 8 pt either side, down to the first part under the channel line (a tap there stays the post's),
    /// up to 44 tall by reaching into the row's top and, by `reachAbove`, the empty gap the row above
    /// ends with. Nil with no post or no name. (The avatar floats on the list: the list hits it.)
    func channelHitRect(reachAbove: CGFloat) -> CGRect? {
        guard post != nil, !nameLabel.isHidden, nameLabel.bounds.width > 0 else { return nil }
        let name = nameLabel.frame   // in `root`
        let under = [shape.forward, shape.reply, shape.text, shape.showMore, shape.gallery, shape.card, shape.quote,
                     shape.sticker]
            .compactMap { $0?.minY }.filter { $0 >= name.midY }.min() ?? root.bounds.height
        let bottom = max(name.maxY, under)
        let top = max(-max(0, reachAbove), min(name.minY, bottom - 44))
        let r = CGRect(x: name.minX - 8, y: top, width: name.width + 16, height: bottom - top)
        return root.convert(r, to: self)
    }

    // MARK: Floating avatar hand-off

    /// How far the gallery is scrolled from its rest (0 at rest).
    var galleryScrollX: CGFloat {
        gallery.isHidden ? 0 : gallery.contentOffset.x + gallery.contentInset.left
    }

    /// The x push for a floating avatar whose top is at `top` in this row's coordinates: a gallery
    /// that overlaps the avatar's band and is scrolled pushes it left (SPEC 8.3 [M55]).
    func avatarPush(avatarTop top: CGFloat) -> CGFloat {
        guard let g = shape.gallery, !gallery.isHidden else { return 0 }
        let side = NewsExpandedMetrics.avatar
        guard g.minY < top + side, g.maxY > top else { return 0 }
        return NewsFloatMath.galleryPush(scrollX: galleryScrollX)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // A finger on the gallery is input for the read metrics; an offset the code set is not.
        if scrollView.isTracking || scrollView.isDecelerating { NewsReadMetrics.shared.noteInput() }
        onGalleryScroll?()
    }

    // MARK: Forwarded from

    /// Owner 2026-12-03, design 3: "Forwarded from" in grey, the source channel's 16 pt squircle
    /// photo (the placeholder until it loads, or when it has none), then its name brighter. One line
    /// in the same frame, cut at the end; the whole line stays the door to the source. A forward
    /// with no known source channel (a person's, an older row) keeps the plain grey line.
    private func showForwardLine(_ post: NewsPost, title: String) {
        guard let source = post.forwardRef else {
            forwardLabel.attributedText = Self.forwardLine(title: title, face: nil)
            return
        }
        let url = NewsChannelFace.forwardPhoto(post)
        let side = NewsChannelFace.forwardSide
        if let hit = NewsChannelFace.cachedForwardFace(url) {
            forwardLabel.attributedText = Self.forwardLine(title: title, face: hit)
            return
        }
        forwardLabel.attributedText = Self.forwardLine(title: title, face: forwardPlaceholderFace(side: side))
        forwardPlaceholderTitle = title
        guard let url, !url.isEmpty else { return }
        let id = post.id
        forwardFaceTask = Task { @MainActor [weak self] in
            let img = await NewsChannelFace.loadForwardFace(url, cid: source.cid)
            guard !Task.isCancelled, let self, let img, self.post?.id == id, !self.forwardLabel.isHidden else { return }
            self.forwardPlaceholderTitle = nil
            self.forwardLabel.attributedText = Self.forwardLine(title: title, face: img)
        }
    }

    /// The forward line's title while it shows the placeholder face (nil once a photo is in).
    private var forwardPlaceholderTitle: String?

    /// A text attachment draws its image as given: the placeholder's light / dark copy picked here.
    private func forwardPlaceholderFace(side: CGFloat = NewsChannelFace.forwardSide) -> UIImage? {
        let ph = AvatarPalette.channelPlaceholder(size: side)
        return ph?.imageAsset?.image(with: traitCollection) ?? ph
    }

    /// The source's name: the line's size, semibold (the owner's picture: one size, the name bold).
    static let forwardNameFont = UIFont.systemFont(ofSize: NewsExpandedMetrics.forwardFont.pointSize, weight: .semibold)

    /// The line's words: grey "Forwarded from ", then (with a face) the face 4 pt before the name in
    /// the label colour, semibold; without one, the old all-grey line.
    static func forwardLine(title: String, face: UIImage?) -> NSAttributedString {
        let m = NewsExpandedMetrics.self
        let grey: [NSAttributedString.Key: Any] = [.font: m.forwardFont, .foregroundColor: UIColor.secondaryLabel]
        guard let face else { return NSAttributedString(string: "Forwarded from " + title, attributes: grey) }
        let out = NSMutableAttributedString(string: "Forwarded from ", attributes: grey)
        let side = NewsChannelFace.forwardSide
        let att = NSTextAttachment()
        att.image = face
        // Centred on the small letters' middle, inside the line's 16 pt.
        att.bounds = CGRect(x: 0, y: ((m.forwardFont.capHeight - side) / 2).rounded(), width: side, height: side)
        let pic = NSMutableAttributedString(attachment: att)
        pic.addAttributes([.kern: 4, .font: m.forwardFont], range: NSRange(location: 0, length: pic.length))
        out.append(pic)
        out.append(NSAttributedString(string: title, attributes: [.font: forwardNameFont, .foregroundColor: UIColor.label]))
        return out
    }

    // MARK: Taps

    @objc private func showMoreTapped() { onShowMore?() }

    @objc private func forwardTapped() {
        if let onForward { onForward() } else { onRowTap?() }
    }

    /// A link opens; any other text of a cut post shows the rest (ANIMATIONS 13.1), of a whole one is a
    /// row tap (mentions, hashtags and code do nothing of their own).
    @objc private func textTapped(_ g: UITapGestureRecognizer) {
        guard let post, !shape.isSummary, !post.links.isEmpty else {
            plainTextTapped()
            return
        }
        if let url = linkURL(atLabelPoint: g.location(in: textLabel)) {
            onLink?(url)
            return
        }
        plainTextTapped()
    }

    /// The link drawn under `p` (in `textLabel`'s coordinates), nil when none.
    private func linkURL(atLabelPoint p: CGPoint) -> URL? {
        guard let post, let a = textLabel.attributedText, a.length > 0 else { return nil }
        let storage = NSTextStorage(attributedString: a)
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        let container = NSTextContainer(size: textLabel.bounds.size)
        container.lineFragmentPadding = 0
        container.maximumNumberOfLines = textLabel.numberOfLines
        container.lineBreakMode = textLabel.lineBreakMode
        manager.addTextContainer(container)
        var fraction: CGFloat = 0
        let glyph = manager.glyphIndex(for: p, in: container, fractionOfDistanceThroughGlyph: &fraction)
        let box = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        if box.insetBy(dx: -4, dy: -4).contains(p) {
            let ch = manager.characterIndexForGlyph(at: glyph)
            if let l = NewsExpandedText.link(at: ch, in: post.links), let url = Self.url(l.url) {
                return url
            }
        }
        return nil
    }

    private func plainTextTapped() {
        if shape.isCut, !showMoreLabel.isHidden {
            onShowMore?()
        } else {
            onRowTap?()
        }
    }

    static func url(_ s: String) -> URL? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if let u = URL(string: t), u.scheme != nil { return u }
        return URL(string: "https://" + t)
    }

    /// The channel's name, or "Kasim & Tech Daily" on a collab post (owner 2026-12-19), the
    /// original's channel first as in the chat.
    static func shownName(_ post: NewsPost) -> String {
        guard let other = post.collabWith, !other.isEmpty else { return post.channel.title }
        return post.collabWithFirst == true ? "\(other) & \(post.channel.title)" : "\(post.channel.title) & \(other)"
    }

    // MARK: Accessibility (SPEC 8.11)

    private func updateAccessibility() {
        guard let post else { return }
        accessibilityLabel = "\(NewsExpandedCell.shownName(post)), \(ageText)"
        var parts: [String] = []
        if let f = post.forwardedFrom, !f.isEmpty { parts.append("Forwarded from " + f) }
        if !replySpoken.isEmpty { parts.append(replySpoken) }
        let body = spokenText.isEmpty ? post.summary : spokenText
        if !body.isEmpty { parts.append(body) }
        if !quoteSpoken.isEmpty { parts.append(quoteSpoken) }
        if let c = post.card {
            let w = NewsCardView.words(c)
            parts.append(w.title + ", " + w.subtitle)
        }
        if post.totalMedia > 1 {
            parts.append("\(post.totalMedia) photos")
        } else if post.media.count == 1, spokenText.isEmpty {
            parts.append(post.media[0].kind == .video ? "Video" : "Photo")
        }
        parts.append(viewsSpoken)
        if unread { parts.append("unread") }
        accessibilityValue = parts.joined(separator: ", ")
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        // Bounds and centre, never frame: the swipe moves `slide` by its transform.
        let cb = contentView.bounds
        slide.bounds = CGRect(origin: .zero, size: cb.size)
        slide.center = CGPoint(x: cb.midX, y: cb.midY)
        shield.layout(root: root, host: slide)
        let w = root.bounds.width
        let m = NewsExpandedMetrics.self
        let line = shape.channelLine

        // Channel line (owner's "Full" picture 2026-12-03): the name, " · 2h" right after it; the
        // bar-chart icon + views at the right end. Everything centred on the line.
        let vm = NewsViewsLineMetrics.self
        let vw = ceil(viewsLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: line.height)).width)
        viewsLabel.frame = CGRect(x: w - m.viewsTrailing - vw, y: line.minY, width: vw, height: line.height)
        eyeView.frame = CGRect(x: viewsLabel.frame.minX - vm.iconGap - vm.icon, y: line.midY - vm.icon / 2,
                               width: vm.icon, height: vm.icon)
        // The 15 / 16 pt name and age are a little taller than the 18 pt line: centre them in a
        // slightly taller frame.
        let tw = ceil(timeLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: line.height)).width)
        let room = max(0, eyeView.frame.minX - m.metaGap - m.column - m.ageGap - tw)
        let nw = min(room, ceil(nameLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: line.height)).width))
        nameLabel.frame = CGRect(x: m.column, y: line.minY - 2, width: nw, height: line.height + 4)
        timeLabel.frame = CGRect(x: nameLabel.frame.maxX + m.ageGap, y: line.minY - 2, width: tw, height: line.height + 4)

        if let f = shape.forward { forwardLabel.frame = f }
        if let t = shape.text { textLabel.frame = t }
        if let s = shape.showMore {
            let sw = ceil(showMoreLabel.sizeThatFits(CGSize(width: s.width, height: s.height)).width)
            showMoreLabel.frame = CGRect(x: s.minX, y: s.minY, width: min(sw, s.width), height: s.height)
            // 44 tall, but never over the reply strip that now sits 6 pt under the line (its taps
            // open the post, not Show more).
            let room = shape.reply.map { $0.minY - s.minY } ?? 44
            showMoreHit.frame = CGRect(x: s.minX, y: s.minY, width: s.width, height: max(s.height, min(44, room)))
        }
        if let g = shape.gallery {
            gallery.frame = CGRect(x: 0, y: g.minY, width: w, height: g.height)
        }
        if let c = shape.card {
            card.frame = c
            articleCard.frame = c
        }
        if let s = shape.sticker { stickerView.frame = s }
        if let r = shape.reply { replyStrip.frame = r }
        if let q = shape.quote { quoteCard.frame = q }

        let hair = 1 / max(1, traitCollection.displayScale)
        // Owner 2026-12-03: the line under a full post runs edge to edge, left to right.
        separator.frame = CGRect(x: 0, y: root.bounds.height - hair, width: w, height: hair)
    }
}

/// One photo / video / GIF in the expanded gallery: corner 16 continuous, aspect fill, the video's length 8 pt in.
final class NewsGalleryItemView: UIView {
    private let image = UIImageView()
    private let videoLabel = UILabel()
    /// "+N" over the last tile when the album holds more than the feed carries.
    private let moreLabel = UILabel()
    private var ref: String?
    private var task: Task<Void, Never>?
    var onTap: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .secondarySystemFill
        layer.cornerRadius = NewsExpandedMetrics.galleryCorner
        layer.cornerCurve = .continuous
        clipsToBounds = true
        image.contentMode = .scaleAspectFill
        image.clipsToBounds = true
        addSubview(image)
        videoLabel.font = NewsRowMetrics.videoFont
        videoLabel.textColor = .white
        videoLabel.layer.shadowColor = UIColor.black.cgColor
        videoLabel.layer.shadowOpacity = 0.35
        videoLabel.layer.shadowRadius = 1.5
        videoLabel.layer.shadowOffset = .zero
        videoLabel.isHidden = true
        addSubview(videoLabel)
        moreLabel.font = UIFont.systemFont(ofSize: 22, weight: .semibold)
        moreLabel.textColor = .white
        moreLabel.textAlignment = .center
        moreLabel.backgroundColor = UIColor.black.withAlphaComponent(0.4)
        moreLabel.isHidden = true
        addSubview(moreLabel)
        isAccessibilityElement = false
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func tapped() { onTap?() }

    /// The mode morph flies these (ANIMATIONS 2.15-2.17).
    var pictureImage: UIImage? { image.image }
    var videoLabelView: UIView? { videoLabel.isHidden ? nil : videoLabel }

    func reset() {
        task?.cancel()
        task = nil
        ref = nil
        image.image = nil
    }

    func show(_ m: NewsMedia, cid: String, mid: String, more: Int = 0) {
        moreLabel.isHidden = more <= 0
        moreLabel.text = more > 0 ? "+\(more)" : nil
        if m.kind == .video {
            videoLabel.text = "\u{25B6}\u{FE0E} " + NewsRowMetrics.durationLabel(m.durationSec ?? 0)
            videoLabel.isHidden = false
        } else {
            videoLabel.isHidden = true
        }
        guard m.ref != ref else { return }
        task?.cancel()
        task = nil
        ref = m.ref
        image.image = nil
        let size = bounds.size == .zero ? CGSize(width: 270, height: 270) : bounds.size
        // The thumbnail first (always loads, SPEC 6.9); then the loader's gallery picture, which
        // follows News's one media policy (NewsMediaPolicy: a photo's full file when the app's photo
        // auto-download allows it on this network; a GIF or video keeps its poster).
        let thumbKey: String? = m.thumbRef ?? (m.kind == .video ? nil : m.ref)
        if let k = thumbKey, !k.isEmpty, let hit = NewsMediaLoader.shared.cached(ref: k, size: size) {
            image.image = hit
        }
        let wantsFull = m.kind == .photo && m.thumbRef != nil && NewsMediaPolicy.fullAllowed(.photo)
        if wantsFull, let hit = NewsMediaLoader.shared.cached(ref: m.ref, size: size) {
            image.image = hit
            return
        }
        if !wantsFull, image.image != nil { return }
        let want = m.ref
        let needThumb = image.image == nil
        task = Task { @MainActor [weak self] in
            if needThumb {
                let img = await NewsMediaLoader.shared.image(for: m, size: size, cid: cid, mid: mid)
                guard !Task.isCancelled, let self, self.ref == want else { return }
                if let img { self.image.image = img }
            }
            guard wantsFull else { return }
            let big = await NewsMediaLoader.shared.galleryImage(for: m, size: size, cid: cid, mid: mid)
            guard !Task.isCancelled, let self, self.ref == want, let big else { return }
            self.image.image = big
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        image.frame = bounds
        moreLabel.frame = bounds
        let inset = NewsExpandedMetrics.videoLabelInset
        let vs = videoLabel.sizeThatFits(CGSize(width: bounds.width, height: 20))
        videoLabel.frame = CGRect(x: inset, y: bounds.height - inset - vs.height,
                                  width: min(vs.width, max(0, bounds.width - 2 * inset)), height: vs.height)
    }
}
