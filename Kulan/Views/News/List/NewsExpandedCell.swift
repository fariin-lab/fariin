import UIKit

/// ONE EXPANDED NEWS ROW (newsfeed SPEC 8.3; owner's "full posts" screens 1 and 2, 2026-12-02): the
/// channel line (name in the channel colour, eye + views, time, chevron), "Forwarded from", the full
/// text in the chat's text size up to 10 lines with "Show more", the big photo gallery, and the
/// poll / file / voice / article card. No avatar of its own: the list floats ONE 36 pt avatar per run
/// of same-channel posts over the rows. No reactions, no comment pill, no press highlight.
///
/// Every frame comes from `NewsExpandedMetrics.layout` (the controller measured it), so the row never
/// measures itself. Everything draws inside `root`, which moves into the secure canvas for No
/// Screenshots channels.
final class NewsExpandedCell: UICollectionViewCell, UIScrollViewDelegate {
    static let reuse = "NewsExpandedCell"

    private let root = UIView()
    private let shield = NewsCaptureShield()
    private let nameLabel = UILabel()
    private let eyeView = UIImageView()
    private let viewsLabel = UILabel()
    private let timeLabel = UILabel()
    private let chevron = UIImageView()
    private let forwardLabel = UILabel()
    private let textLabel = UILabel()
    private let showMoreLabel = UILabel()
    private let gallery = UIScrollView()
    private var items: [NewsGalleryItemView] = []
    private let card = NewsCardView()
    private let separator = UIView()

    private(set) var post: NewsPost?
    private(set) var shape = NewsExpandedLayout()
    private var separatorFull = false
    private var ageText = ""
    private var spokenText = ""
    private var viewsSpoken = ""

    /// Show more tapped (the controller grows the row on its spring).
    var onShowMore: (() -> Void)?
    var onLink: ((URL) -> Void)?
    /// (media index, the item's view)
    var onMedia: ((Int, UIView) -> Void)?
    var onCard: (() -> Void)?
    /// A tap on plain text: the same as a row tap.
    var onRowTap: (() -> Void)?
    /// The gallery moved (the floating avatar follows it).
    var onGalleryScroll: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        root.backgroundColor = .clear
        contentView.addSubview(root)

        let m = NewsExpandedMetrics.self
        nameLabel.font = m.nameFont
        nameLabel.numberOfLines = 1
        nameLabel.lineBreakMode = .byTruncatingTail
        root.addSubview(nameLabel)

        eyeView.image = UIImage(systemName: "eye",
                                withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .medium))
        eyeView.tintColor = .secondaryLabel
        eyeView.contentMode = .center
        root.addSubview(eyeView)
        for l in [viewsLabel, timeLabel] {
            l.font = m.metaFont
            l.textColor = .secondaryLabel
            l.numberOfLines = 1
            root.addSubview(l)
        }
        chevron.image = UIImage(systemName: "chevron.right",
                                withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
        chevron.tintColor = .tertiaryLabel
        chevron.contentMode = .center
        root.addSubview(chevron)

        forwardLabel.font = m.forwardFont
        forwardLabel.textColor = .secondaryLabel
        forwardLabel.numberOfLines = 1
        forwardLabel.lineBreakMode = .byTruncatingTail
        root.addSubview(forwardLabel)

        textLabel.numberOfLines = 0
        textLabel.isUserInteractionEnabled = true
        textLabel.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(textTapped(_:))))
        root.addSubview(textLabel)

        showMoreLabel.text = "Show more"
        showMoreLabel.textColor = .fariinAction
        showMoreLabel.isUserInteractionEnabled = true
        showMoreLabel.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(showMoreTapped)))
        root.addSubview(showMoreLabel)

        gallery.showsHorizontalScrollIndicator = false
        gallery.showsVerticalScrollIndicator = false
        gallery.alwaysBounceHorizontal = false
        gallery.alwaysBounceVertical = false
        gallery.contentInsetAdjustmentBehavior = .never
        gallery.scrollsToTop = false
        gallery.decelerationRate = .fast
        gallery.contentInset = UIEdgeInsets(top: 0, left: m.column, bottom: 0, right: m.trailing)
        gallery.delegate = self
        root.addSubview(gallery)

        card.onTap = { [weak self] in self?.onCard?() }
        root.addSubview(card)

        separator.backgroundColor = .separator
        separator.isUserInteractionEnabled = false
        root.addSubview(separator)

        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        for i in items { i.reset() }
        onShowMore = nil
        onLink = nil
        onMedia = nil
        onCard = nil
        onRowTap = nil
        onGalleryScroll = nil
        accessibilityCustomActions = nil
        post = nil
        layer.removeAllAnimations()
        clipsToBounds = false
    }

    // MARK: Content

    /// `shape` and `text` come from the controller's measurement. `text` is the body (links coloured)
    /// or, for a post with nothing else to show, its summary.
    func configure(post: NewsPost, shape: NewsExpandedLayout, text: NSAttributedString?, nowMs: Int64,
                   separatorFull: Bool, protected: Bool) {
        let samePost = self.post?.id == post.id
        self.post = post
        self.shape = shape
        self.separatorFull = separatorFull
        shield.set(protected, root: root, host: contentView)

        nameLabel.text = post.channel.title
        nameLabel.textColor = NewsChannelColor.color(cid: post.channel.cid, colorIndex: post.channel.colorIndex)
        viewsLabel.text = NewsCount.short(post.views)
        timeLabel.text = NewsExpandedTime.string(postMs: post.pos.ms, nowMs: nowMs)
        ageText = NewsAge.string(postMs: post.pos.ms, nowMs: nowMs)
        viewsSpoken = NewsViewsLineMetrics.spoken(views: post.views, reaction: nil)

        if let f = post.forwardedFrom, !f.isEmpty, shape.forward != nil {
            forwardLabel.text = "Forwarded from " + f
            forwardLabel.isHidden = false
        } else {
            forwardLabel.text = nil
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

        configureGallery(post, samePost: samePost)

        if let c = post.card, shape.card != nil {
            card.configure(c, cid: post.channel.cid, mid: post.pos.mid)
            card.isHidden = false
        } else {
            card.isHidden = true
        }

        updateAccessibility()
        setNeedsLayout()
    }

    /// Show more: the whole text, crossfading the cut's last lines (0.2 s); the row's own height grows
    /// on the controller's spring pass.
    func reveal(shape newShape: NewsExpandedLayout) {
        shape = newShape
        showMoreLabel.isHidden = true
        if UIAccessibility.isReduceMotionEnabled {
            showAllText()
        } else {
            UIView.transition(with: textLabel, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction],
                              animations: { [weak self] in self?.showAllText() }, completion: nil)
        }
        clipsToBounds = true
        updateAccessibility()
        setNeedsLayout()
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
        for (i, v) in items.enumerated() {
            guard i < frames.count, i < post.media.count else {
                v.isHidden = true
                continue
            }
            v.isHidden = false
            v.frame = frames[i]
            v.show(post.media[i], cid: post.channel.cid, mid: post.pos.mid)
        }
        gallery.contentSize = CGSize(width: shape.galleryContentWidth, height: shape.gallery?.height ?? 0)
        // The gallery's scroll is not kept across reuse (SPEC 8.3).
        if !samePost {
            gallery.contentOffset = CGPoint(x: -gallery.contentInset.left, y: 0)
        }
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
        onGalleryScroll?()
    }

    // MARK: Taps

    @objc private func showMoreTapped() { onShowMore?() }

    /// A link opens; any other text is a row tap (mentions, hashtags and code do nothing of their own).
    @objc private func textTapped(_ g: UITapGestureRecognizer) {
        guard let post, !shape.isSummary, !post.links.isEmpty, let a = textLabel.attributedText, a.length > 0 else {
            onRowTap?()
            return
        }
        let p = g.location(in: textLabel)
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
                onLink?(url)
                return
            }
        }
        onRowTap?()
    }

    static func url(_ s: String) -> URL? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if let u = URL(string: t), u.scheme != nil { return u }
        return URL(string: "https://" + t)
    }

    // MARK: Accessibility (SPEC 8.11)

    private func updateAccessibility() {
        guard let post else { return }
        accessibilityLabel = "\(post.channel.title), \(ageText)"
        var parts: [String] = []
        if let f = post.forwardedFrom, !f.isEmpty { parts.append("Forwarded from " + f) }
        let body = spokenText.isEmpty ? post.summary : spokenText
        if !body.isEmpty { parts.append(body) }
        if let c = post.card {
            let w = NewsCardView.words(c)
            parts.append(w.title + ", " + w.subtitle)
        }
        if post.media.count > 1 {
            parts.append("\(post.media.count) photos")
        } else if post.media.count == 1, spokenText.isEmpty {
            parts.append(post.media[0].kind == .video ? "Video" : "Photo")
        }
        parts.append(viewsSpoken)
        accessibilityValue = parts.joined(separator: ", ")
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        shield.layout(root: root, host: contentView)
        let w = root.bounds.width
        let m = NewsExpandedMetrics.self
        let line = shape.channelLine

        // Right side of the channel line, from the trailing edge: chevron, time, eye + views.
        let cs = chevron.image?.size ?? CGSize(width: 6, height: 10)
        chevron.frame = CGRect(x: w - m.trailing - ceil(cs.width), y: line.minY, width: ceil(cs.width), height: line.height)
        let tw = ceil(timeLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: line.height)).width)
        timeLabel.frame = CGRect(x: chevron.frame.minX - m.metaGap - tw, y: line.minY, width: tw, height: line.height)
        let vw = ceil(viewsLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: line.height)).width)
        viewsLabel.frame = CGRect(x: timeLabel.frame.minX - m.metaGap - vw, y: line.minY, width: vw, height: line.height)
        let es = ceil(eyeView.image?.size.width ?? 14)
        eyeView.frame = CGRect(x: viewsLabel.frame.minX - 3 - es, y: line.minY, width: es, height: line.height)
        nameLabel.frame = CGRect(x: m.column, y: line.minY,
                                 width: max(0, eyeView.frame.minX - m.metaGap - m.column), height: line.height)

        if let f = shape.forward { forwardLabel.frame = f }
        if let t = shape.text { textLabel.frame = t }
        if let s = shape.showMore {
            let sw = ceil(showMoreLabel.sizeThatFits(CGSize(width: s.width, height: s.height)).width)
            showMoreLabel.frame = CGRect(x: s.minX, y: s.minY, width: min(sw, s.width), height: s.height)
        }
        if let g = shape.gallery {
            gallery.frame = CGRect(x: 0, y: g.minY, width: w, height: g.height)
        }
        if let c = shape.card { card.frame = c }

        let hair = 1 / max(1, traitCollection.displayScale)
        let sx: CGFloat = separatorFull ? NewsRowMetrics.side : m.column
        separator.frame = CGRect(x: sx, y: root.bounds.height - hair, width: max(0, w - sx - m.trailing), height: hair)
    }
}

/// One photo / video / GIF in the expanded gallery: corner 8, aspect fill, the video's length 8 pt in.
final class NewsGalleryItemView: UIView {
    private let image = UIImageView()
    private let videoLabel = UILabel()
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
        isAccessibilityElement = false
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func tapped() { onTap?() }

    func reset() {
        task?.cancel()
        task = nil
        ref = nil
        image.image = nil
    }

    func show(_ m: NewsMedia, cid: String, mid: String) {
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
        // The thumbnail first (always loads, SPEC 6.9); then, for a photo or GIF with its own file, the
        // full picture when the app's photo auto-download policy allows it on this network.
        let thumbKey: String? = m.thumbRef ?? (m.kind == .video ? nil : m.ref)
        if let k = thumbKey, !k.isEmpty, let hit = NewsMediaLoader.shared.cached(ref: k, size: size) {
            image.image = hit
        }
        var full: NewsMedia?
        if m.kind != .video, m.thumbRef != nil, AutoDownloadPrefs.allowedNow(.photos) {
            full = NewsMedia(ref: m.ref, url: m.url, exp: m.exp, thumbRef: nil, thumbUrl: nil, w: m.w, h: m.h,
                             kind: m.kind, durationSec: m.durationSec)
        }
        if let f = full, let hit = NewsMediaLoader.shared.cached(ref: f.ref, size: size) {
            image.image = hit
            return
        }
        if full == nil, image.image != nil { return }
        let want = m.ref
        let needThumb = image.image == nil
        let fullMedia = full
        task = Task { @MainActor [weak self] in
            if needThumb {
                let img = await NewsMediaLoader.shared.image(for: m, size: size, cid: cid, mid: mid)
                guard !Task.isCancelled, let self, self.ref == want else { return }
                if let img { self.image.image = img }
            }
            guard let fullMedia else { return }
            let big = await NewsMediaLoader.shared.image(for: fullMedia, size: size, cid: cid, mid: mid)
            guard !Task.isCancelled, let self, self.ref == want, let big else { return }
            self.image.image = big
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        image.frame = bounds
        let inset = NewsExpandedMetrics.videoLabelInset
        let vs = videoLabel.sizeThatFits(CGSize(width: bounds.width, height: 20))
        videoLabel.frame = CGRect(x: inset, y: bounds.height - inset - vs.height,
                                  width: min(vs.width, max(0, bounds.width - 2 * inset)), height: vs.height)
    }
}
