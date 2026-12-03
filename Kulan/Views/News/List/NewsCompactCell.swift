import UIKit

/// ONE COMPACT NEWS ROW (newsfeed SPEC 8.2, owner A/A/A 2026-12-02): 16 pt avatar, name, verified
/// seal, short age right after the name ("3h", live), up to 3 lines of grey text (or the summary),
/// the views line under the text (stage 2, owner pick "Views C": bar-chart icon + views, top reaction + count),
/// an 82 pt thumbnail on the right, a hairline under it, and in Added a 6 pt unread dot. Frames come
/// from `NewsRowMetrics`; the controller measured the line count, so the row is never re-measured here.
/// Everything draws inside `root`, which moves into the secure canvas for No Screenshots channels.
final class NewsCompactCell: UICollectionViewCell {
    static let reuse = "NewsCompactCell"

    /// What the swipe moves (2026-12-03 fix): the cell's own layout rewrites `contentView.frame`, which
    /// cancelled a transform set on `contentView`, so the text stayed put while the action slid.
    private let slide = UIView()
    private let root = UIView()
    private let shield = NewsCaptureShield()
    private let unreadDot = UIView()
    private let viewsLine = NewsViewsLineView()
    private let highlight = UIView()
    private let avatarView = UIImageView()
    private let nameLabel = UILabel()
    private let badgeView = UIImageView()
    private let ageLabel = UILabel()
    private let bodyLabel = UILabel()
    private let thumbView = UIImageView()
    private let videoLabel = UILabel()
    private let separator = UIView()
    /// The quoted post's box under the text (2026-12-03), hidden for any other post.
    private let quoteView = NewsQuoteStripView()
    private var quoteHeight: CGFloat = 0
    private var quoteSpoken = ""
    /// The quote box was tapped (the list opens the quoted post).
    var onQuote: (() -> Void)?

    private(set) var post: NewsPost?
    /// Stage 3/4: the For you swipe, made once per cell by the list and kept for the cell's life. It
    /// moves `swipeContent` (clear), so the row's fades and the Undo rise go on `motionView` inside it.
    var swipe: NewsSwipeController?
    /// The view the swipe moves: the whole row (secure canvas included), never `contentView`.
    var swipeContent: UIView { slide }
    /// The view the hidden-panel fade, the leaving fade and the Undo return animate (inside the swipe's
    /// moving `swipeContent`, never that view itself).
    var motionView: UIView { root }
    var separatorView: UIView { separator }
    private var lines = 1
    private var display = ""
    private var ageText = ""
    private var viewsSpoken = ""
    private var unread = false
    private var avatarTask: Task<Void, Never>?
    private var thumbTask: Task<Void, Never>?

    private static var badgeImage: UIImage?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear
        backgroundColor = .clear
        root.backgroundColor = .clear
        slide.backgroundColor = .clear
        contentView.addSubview(slide)
        slide.addSubview(root)

        highlight.backgroundColor = .tertiarySystemFill
        highlight.alpha = 0
        highlight.isUserInteractionEnabled = false
        root.addSubview(highlight)

        // The channel squircle, like every channel avatar in the app (owner 2026-12-03, build 1304:
        // "avatar use types of channel, now is circle fix"). The face itself is `NewsChannelFace`'s.
        NewsChannelFace.shape(avatarView, side: NewsRowMetrics.avatar)
        root.addSubview(avatarView)

        nameLabel.font = NewsRowMetrics.nameFont
        nameLabel.textColor = .label
        nameLabel.numberOfLines = 1
        nameLabel.lineBreakMode = .byTruncatingTail
        root.addSubview(nameLabel)

        badgeView.contentMode = .center
        badgeView.isHidden = true
        root.addSubview(badgeView)

        ageLabel.font = NewsRowMetrics.ageFont
        ageLabel.textColor = .secondaryLabel
        ageLabel.numberOfLines = 1
        root.addSubview(ageLabel)

        bodyLabel.numberOfLines = NewsRowMetrics.maxLines
        bodyLabel.textAlignment = .natural
        root.addSubview(bodyLabel)

        thumbView.contentMode = .scaleAspectFill
        thumbView.clipsToBounds = true
        thumbView.layer.cornerRadius = NewsRowMetrics.thumbCorner
        thumbView.layer.cornerCurve = .continuous
        thumbView.backgroundColor = .secondarySystemFill
        thumbView.isHidden = true
        root.addSubview(thumbView)

        videoLabel.font = NewsRowMetrics.videoFont
        videoLabel.textColor = .white
        videoLabel.layer.shadowColor = UIColor.black.cgColor
        videoLabel.layer.shadowOpacity = 0.35
        videoLabel.layer.shadowRadius = 1.5
        videoLabel.layer.shadowOffset = .zero
        videoLabel.isHidden = true
        thumbView.addSubview(videoLabel)

        separator.backgroundColor = .separator
        separator.isUserInteractionEnabled = false
        root.addSubview(separator)

        root.addSubview(viewsLine)

        quoteView.isHidden = true
        quoteView.plainLine = true
        quoteView.onTap = { [weak self] in self?.onQuote?() }
        root.addSubview(quoteView)

        unreadDot.backgroundColor = .fariinAction
        unreadDot.layer.cornerRadius = NewsRowMetrics.unreadDot / 2
        unreadDot.isUserInteractionEnabled = false
        unreadDot.isHidden = true
        root.addSubview(unreadDot)

        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        avatarTask?.cancel()
        thumbTask?.cancel()
        avatarTask = nil
        thumbTask = nil
        avatarView.image = nil
        thumbView.image = nil
        highlight.layer.removeAllAnimations()
        highlight.alpha = 0
        post = nil
        onQuote = nil
        accessibilityCustomActions = nil
        swipe?.reset()
        root.layer.removeAllAnimations()
        root.alpha = 1
        root.transform = .identity
        endMorph()
    }

    // MARK: Channel tap (owner 2026-12-03)

    /// Where a tap on the channel's avatar or name opens the channel, in this cell's coordinates: from
    /// the row's left edge across the avatar, the name and the verified badge (6 pt past the last),
    /// down to the post text (a tap there stays the post's), up to 44 tall by reaching into the row's
    /// top and, by `reachAbove`, the empty gap the row above ends with. Nil with no post.
    func channelHitRect(reachAbove: CGFloat) -> CGRect? {
        guard post != nil, !avatarView.isHidden else { return nil }
        var head = avatarView.frame.union(nameLabel.frame)   // in `root`
        if !badgeView.isHidden { head = head.union(badgeView.frame) }
        let bottom = max(head.maxY, bodyLabel.frame.minY)
        let top = max(-max(0, reachAbove), min(head.minY, bottom - 44))
        let r = CGRect(x: 0, y: top, width: head.maxX + 6, height: bottom - top)
        return root.convert(r, to: self)
    }

    // MARK: Mode morph (ANIMATIONS 2.8-2.18, stage 5)

    /// The views each shared piece is drawn with (`NewsMorphFlight`).
    func morphViews(_ part: NewsMorphPart) -> [UIView] {
        switch part {
        case .avatar: return [avatarView]
        case .name: return [nameLabel]
        case .age: return [ageLabel]
        case .views: return [viewsLine]
        case .text: return (bodyLabel.attributedText?.length ?? 0) > 0 ? [bodyLabel] : []
        case .picture: return thumbView.isHidden ? [] : [thumbView]
        case .video: return thumbView.isHidden || videoLabel.isHidden ? [] : [videoLabel]
        }
    }

    var morphPictureImage: UIImage? { thumbView.isHidden ? nil : thumbView.image }
    var morphGalleryAtRest: Bool { true }

    func endMorph() {
        NewsMorphRender.reset(root: root, pieces: [avatarView, nameLabel, ageLabel, viewsLine, bodyLabel,
                                                   thumbView, videoLabel])
    }

    // MARK: Content

    /// `lines` and `display` come from the controller's measurement (the same strings it measured).
    /// `unread`: Added only, the post is newer than where the reader stopped. `reaction`: the top
    /// reaction for the views line. `protected`: the channel has No Screenshots on.
    /// `quote`: the quoted post's box the controller measured (nil for none).
    func configure(post: NewsPost, lines: Int, display: String, nowMs: Int64, unread: Bool,
                   reaction: (emoji: String, count: Int)?, protected: Bool, quote: NewsStripPlan? = nil) {
        let samePost = self.post?.id == post.id
        let oldPost = self.post
        self.post = post
        self.lines = lines
        self.display = display

        nameLabel.text = post.channel.title
        if post.channel.verified {
            if Self.badgeImage == nil {
                Self.badgeImage = VerifiedMark.badge(size: NewsRowMetrics.verified * VerifiedMark.scale,
                                                     blue: VerifiedMark.blue, weight: VerifiedMark.weight)
            }
            badgeView.image = Self.badgeImage
            badgeView.isHidden = false
        } else {
            badgeView.image = nil
            badgeView.isHidden = true
        }
        ageText = NewsAge.string(postMs: post.pos.ms, nowMs: nowMs)
        ageLabel.text = ageText
        self.unread = unread
        unreadDot.isHidden = !unread
        viewsLine.set(views: post.views, reaction: reaction)
        viewsSpoken = NewsViewsLineMetrics.spoken(views: post.views, reaction: reaction)
        shield.set(protected, root: root, host: slide)

        let rtl = NewsCompactText.isRightToLeft(display)
        bodyLabel.attributedText = NSAttributedString(
            string: display,
            attributes: NewsCompactText.attributes(rtl: rtl, color: .secondaryLabel, truncating: false))
        // Set after the text so the third line truncates (the measured string wraps by words).
        bodyLabel.lineBreakMode = .byTruncatingTail
        bodyLabel.numberOfLines = NewsRowMetrics.maxLines

        if let quote {
            quoteView.configure(quote)
            quoteView.isHidden = false
            quoteHeight = quote.size.height
            quoteSpoken = post.quote.map(NewsQuoteParts.spoken) ?? ""
        } else {
            quoteView.isHidden = true
            quoteHeight = 0
            quoteSpoken = ""
        }

        let thumb = post.media.first
        thumbView.isHidden = thumb == nil
        if let m = thumb, m.kind == .video {
            videoLabel.text = "\u{25B6}\u{FE0E} " + NewsRowMetrics.durationLabel(m.durationSec ?? 0)
            videoLabel.isHidden = false
        } else {
            videoLabel.isHidden = true
        }

        // Images: keep what is shown when the same picture is configured again (an edit, an age tick).
        if !samePost || oldPost?.channel.photoRef != post.channel.photoRef
            || oldPost?.channel.photoUrl != post.channel.photoUrl {
            loadAvatar(post)
        }
        if !samePost || oldPost?.media.first?.ref != thumb?.ref {
            loadThumb(post)
        }

        updateAccessibility()
        setNeedsLayout()
    }

    /// The live age: true when the text changed (the header is laid out again).
    @discardableResult
    func refreshAge(nowMs: Int64) -> Bool {
        guard let post else { return false }
        let s = NewsAge.string(postMs: post.pos.ms, nowMs: nowMs)
        guard s != ageText else { return false }
        ageText = s
        ageLabel.text = s
        updateAccessibility()
        setNeedsLayout()
        return true
    }

    private func loadAvatar(_ post: NewsPost) {
        avatarTask?.cancel()
        // The channel placeholder first (never a bare dark circle), the photo over it when it lands.
        let id = post.id
        avatarTask = NewsChannelFace.show(post.channel, in: avatarView, side: NewsRowMetrics.avatar,
                                          still: { [weak self] in self?.post?.id == id })
    }

    private func loadThumb(_ post: NewsPost) {
        thumbTask?.cancel()
        thumbView.image = nil
        guard let m = post.media.first else { return }
        let size = CGSize(width: NewsRowMetrics.thumb, height: NewsRowMetrics.thumb)
        let firstRef: String? = m.thumbRef ?? (m.kind == .video ? nil : m.ref)
        if let r = firstRef, !r.isEmpty, let hit = NewsMediaLoader.shared.cached(ref: r, size: size) {
            thumbView.image = hit
            return
        }
        let id = post.id
        let cid = post.channel.cid
        let mid = post.pos.mid
        thumbTask = Task { @MainActor [weak self] in
            let img = await NewsMediaLoader.shared.image(for: m, size: size, cid: cid, mid: mid)
            guard !Task.isCancelled, let self, self.post?.id == id, let img else { return }
            self.thumbView.image = img
        }
    }

    private func updateAccessibility() {
        guard let post else { return }
        accessibilityLabel = "\(post.channel.title), \(ageText)"
        var value = display
        if !quoteSpoken.isEmpty { value += ", " + quoteSpoken }
        if post.totalMedia > 1 { value += ", \(post.totalMedia) photos" }
        value += ", " + viewsSpoken
        if unread { value += ", unread" }
        accessibilityValue = value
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
        highlight.frame = root.bounds
        guard let post else { return }
        let hasThumb = !post.media.isEmpty
        let nameW = nameLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: 22)).width
        let ageW = ageLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: 22)).width
        let h = NewsRowMetrics.header(width: w, hasThumb: hasThumb, nameWidth: nameW, ageWidth: ageW,
                                      isVerified: post.channel.verified)
        avatarView.frame = h.avatar
        nameLabel.frame = h.name
        if let b = h.verified { badgeView.frame = b }
        ageLabel.frame = h.age
        bodyLabel.frame = NewsRowMetrics.textFrame(width: w, hasThumb: hasThumb, lines: lines)
        viewsLine.frame = NewsRowMetrics.viewsFrame(width: w, hasThumb: hasThumb, lines: lines, quote: quoteHeight)
        if !quoteView.isHidden {
            quoteView.frame = NewsRowMetrics.quoteFrame(width: w, hasThumb: hasThumb, lines: lines, quote: quoteHeight)
        }
        unreadDot.frame = NewsRowMetrics.unreadDotFrame()
        if hasThumb {
            let t = NewsRowMetrics.thumbFrame(width: w)
            thumbView.frame = t
            let vs = videoLabel.sizeThatFits(CGSize(width: t.width, height: 20))
            let inset = NewsRowMetrics.videoLabelInset
            videoLabel.frame = CGRect(x: inset, y: t.height - inset - vs.height, width: min(vs.width, t.width - inset),
                                      height: vs.height)
        }
        let hair = 1 / max(1, traitCollection.displayScale)
        separator.frame = CGRect(x: NewsRowMetrics.side, y: root.bounds.height - hair,
                                 width: max(0, w - 2 * NewsRowMetrics.side), height: hair)
    }

    // MARK: Press highlight (SPEC 8.2: shown once no scroll began, fade out 0.4 s)
    //
    // The collection view itself only sets `isHighlighted` after its `delaysContentTouches` wait, which
    // already filters a scroll that starts under the finger. A second delay here put the plate at about
    // 0.23 s, so the plate shows at once. A tap shorter than the wait still gets highlighted-then-not
    // from the collection view, which reads as one flash.

    /// The swipe moved the row: the press highlight goes at once, not over 0.4 s.
    func endPressHighlight() {
        guard highlight.alpha != 0 || highlight.layer.animationKeys() != nil else { return }
        highlight.layer.removeAllAnimations()
        highlight.alpha = 0
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            if isHighlighted {
                highlight.layer.removeAllAnimations()
                highlight.alpha = 1
            } else if NewsMotion.reduceMotion {
                // ANIMATIONS 10.2: under Reduce Motion the plate goes at once.
                highlight.layer.removeAllAnimations()
                highlight.alpha = 0
            } else {
                UIView.animate(withDuration: 0.4, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState,
                                                                       .allowUserInteraction]) {
                    self.highlight.alpha = 0
                }
            }
        }
    }
}

/// A centred status row (SPEC 8.4): empty, error, load-more failed. 15 regular secondary text, side 32,
/// top 32, an optional 17 semibold accent button 12 below, bottom 32.
final class NewsStatusCell: UICollectionViewCell {
    static let reuse = "NewsStatusCell"

    private let label = UILabel()
    /// 22 pt drawn, but the tap area reaches 44 pt tall (11 above and below).
    private let button: OutsetHitButton = {
        let b = OutsetHitButton(type: .system)
        b.hitOutset = UIEdgeInsets(top: 11, left: 8, bottom: 11, right: 8)
        return b
    }()
    private(set) var status: NewsStatus?
    var onButton: (() -> Void)?
    /// Caught up's "Find channels" (stage 3).
    var onSecondButton: (() -> Void)?
    private let secondButton: OutsetHitButton = {
        let b = OutsetHitButton(type: .system)
        b.hitOutset = UIEdgeInsets(top: 11, left: 8, bottom: 11, right: 8)
        return b
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.font = NewsStatusMetrics.textFont
        label.textColor = .secondaryLabel
        label.textAlignment = .center
        label.numberOfLines = 0
        contentView.addSubview(label)

        button.titleLabel?.font = NewsStatusMetrics.buttonFont
        button.setTitleColor(.fariinAction, for: .normal)
        button.addAction(UIAction { [weak self] _ in self?.onButton?() }, for: .primaryActionTriggered)
        contentView.addSubview(button)

        secondButton.titleLabel?.font = NewsStatusMetrics.buttonFont
        secondButton.setTitleColor(.fariinAction, for: .normal)
        secondButton.addAction(UIAction { [weak self] _ in self?.onSecondButton?() }, for: .primaryActionTriggered)
        secondButton.isHidden = true
        contentView.addSubview(secondButton)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        onButton = nil
        onSecondButton = nil
    }

    func configure(_ status: NewsStatus) {
        self.status = status
        label.text = NewsStatusMetrics.text(status)
        if let title = NewsStatusMetrics.button(status) {
            button.setTitle(title, for: .normal)
            button.isHidden = false
        } else {
            button.isHidden = true
        }
        if let title = NewsStatusMetrics.secondButton(status) {
            secondButton.setTitle(title, for: .normal)
            secondButton.isHidden = false
        } else {
            secondButton.isHidden = true
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = contentView.bounds.width
        let m = NewsStatusMetrics.self
        let th = m.textHeight(label.text ?? "", width: w)
        label.frame = CGRect(x: m.side, y: m.top, width: max(0, w - 2 * m.side), height: th)
        guard !button.isHidden else { return }
        let fit = CGSize(width: w, height: m.buttonHeight)
        let bw = min(w - 2 * m.side, ceil(button.sizeThatFits(fit).width) + 16)
        let y = label.frame.maxY + m.buttonGap
        if secondButton.isHidden {
            button.frame = CGRect(x: (w - bw) / 2, y: y, width: bw, height: m.buttonHeight)
        } else {
            // Two buttons on one line, centred as a pair.
            let room = max(0, (w - 2 * m.side - m.buttonSpacing) / 2)
            let b1 = min(room, bw)
            let b2 = min(room, ceil(secondButton.sizeThatFits(fit).width) + 16)
            let x = (w - (b1 + m.buttonSpacing + b2)) / 2
            button.frame = CGRect(x: x, y: y, width: b1, height: m.buttonHeight)
            secondButton.frame = CGRect(x: x + b1 + m.buttonSpacing, y: y, width: b2, height: m.buttonHeight)
        }
    }
}
