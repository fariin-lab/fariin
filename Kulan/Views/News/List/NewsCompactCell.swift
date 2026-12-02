import UIKit

/// ONE COMPACT NEWS ROW (newsfeed SPEC 8.2, owner A/A/A 2026-12-02): 16 pt avatar, name, verified
/// seal, short age right after the name ("3h", live), up to 3 lines of grey text (or the summary),
/// an 82 pt thumbnail on the right, a hairline under it. No view count in compact. Frames come from
/// `NewsRowMetrics`; the controller measured the line count, so the row is never re-measured here.
final class NewsCompactCell: UICollectionViewCell {
    static let reuse = "NewsCompactCell"

    private let highlight = UIView()
    private let avatarView = UIImageView()
    private let nameLabel = UILabel()
    private let badgeView = UIImageView()
    private let ageLabel = UILabel()
    private let bodyLabel = UILabel()
    private let thumbView = UIImageView()
    private let videoLabel = UILabel()
    private let separator = UIView()

    private(set) var post: NewsPost?
    private var lines = 1
    private var display = ""
    private var ageText = ""
    private var avatarTask: Task<Void, Never>?
    private var thumbTask: Task<Void, Never>?
    /// The press highlight waits 0.08 s so a scroll that starts under the finger never flashes it.
    private var highlightWork: DispatchWorkItem?
    private var highlightShown = false

    private static var badgeImage: UIImage?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear
        backgroundColor = .clear

        highlight.backgroundColor = .tertiarySystemFill
        highlight.alpha = 0
        highlight.isUserInteractionEnabled = false
        contentView.addSubview(highlight)

        avatarView.contentMode = .scaleAspectFill
        avatarView.clipsToBounds = true
        avatarView.layer.cornerRadius = NewsRowMetrics.avatar / 2
        avatarView.backgroundColor = .secondarySystemFill
        contentView.addSubview(avatarView)

        nameLabel.font = NewsRowMetrics.nameFont
        nameLabel.textColor = .label
        nameLabel.numberOfLines = 1
        nameLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(nameLabel)

        badgeView.contentMode = .center
        badgeView.isHidden = true
        contentView.addSubview(badgeView)

        ageLabel.font = NewsRowMetrics.ageFont
        ageLabel.textColor = .secondaryLabel
        ageLabel.numberOfLines = 1
        contentView.addSubview(ageLabel)

        bodyLabel.numberOfLines = NewsRowMetrics.maxLines
        bodyLabel.textAlignment = .natural
        contentView.addSubview(bodyLabel)

        thumbView.contentMode = .scaleAspectFill
        thumbView.clipsToBounds = true
        thumbView.layer.cornerRadius = NewsRowMetrics.thumbCorner
        thumbView.layer.cornerCurve = .continuous
        thumbView.backgroundColor = .secondarySystemFill
        thumbView.isHidden = true
        contentView.addSubview(thumbView)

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
        contentView.addSubview(separator)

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
        highlightWork?.cancel()
        highlightWork = nil
        highlightShown = false
        highlight.layer.removeAllAnimations()
        highlight.alpha = 0
        post = nil
    }

    // MARK: Content

    /// `lines` and `display` come from the controller's measurement (the same strings it measured).
    func configure(post: NewsPost, lines: Int, display: String, nowMs: Int64) {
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

        let rtl = NewsCompactText.isRightToLeft(display)
        bodyLabel.attributedText = NSAttributedString(
            string: display,
            attributes: NewsCompactText.attributes(rtl: rtl, color: .secondaryLabel, truncating: false))
        // Set after the text so the third line truncates (the measured string wraps by words).
        bodyLabel.lineBreakMode = .byTruncatingTail
        bodyLabel.numberOfLines = NewsRowMetrics.maxLines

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
        avatarView.image = nil
        let ch = post.channel
        guard (ch.photoRef?.isEmpty == false) || ch.photoUrl != nil else { return }
        let media = NewsMedia(ref: ch.photoRef ?? "", url: ch.photoUrl, exp: nil, thumbRef: nil, thumbUrl: nil,
                              w: 0, h: 0, kind: .photo, durationSec: nil)
        let px = NewsRowMetrics.avatar * NewsRowMetrics.thumbRequestScale
        let id = post.id
        avatarTask = Task { @MainActor [weak self] in
            let img = await NewsMediaLoader.shared.image(for: media, size: CGSize(width: px, height: px),
                                                         cid: ch.cid, mid: post.pos.mid)
            guard !Task.isCancelled, let self, self.post?.id == id, let img else { return }
            self.avatarView.image = img
        }
    }

    private func loadThumb(_ post: NewsPost) {
        thumbTask?.cancel()
        thumbView.image = nil
        guard let m = post.media.first else { return }
        let px = NewsRowMetrics.thumb * NewsRowMetrics.thumbRequestScale
        let id = post.id
        let cid = post.channel.cid
        let mid = post.pos.mid
        thumbTask = Task { @MainActor [weak self] in
            let img = await NewsMediaLoader.shared.image(for: m, size: CGSize(width: px, height: px), cid: cid, mid: mid)
            guard !Task.isCancelled, let self, self.post?.id == id, let img else { return }
            self.thumbView.image = img
        }
    }

    private func updateAccessibility() {
        guard let post else { return }
        accessibilityLabel = "\(post.channel.title), \(ageText)"
        var value = display
        if post.media.count > 1 { value += ", \(post.media.count) photos" }
        accessibilityValue = value
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = contentView.bounds.width
        highlight.frame = contentView.bounds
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
        if hasThumb {
            let t = NewsRowMetrics.thumbFrame(width: w)
            thumbView.frame = t
            let vs = videoLabel.sizeThatFits(CGSize(width: t.width, height: 20))
            let inset = NewsRowMetrics.videoLabelInset
            videoLabel.frame = CGRect(x: inset, y: t.height - inset - vs.height, width: min(vs.width, t.width - inset),
                                      height: vs.height)
        }
        let hair = 1 / max(1, traitCollection.displayScale)
        separator.frame = CGRect(x: NewsRowMetrics.side, y: contentView.bounds.height - hair,
                                 width: max(0, w - 2 * NewsRowMetrics.side), height: hair)
    }

    // MARK: Press highlight (SPEC 8.2: after 0.08 s if no scroll began, fade out 0.4 s)

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            if isHighlighted {
                highlightWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.isHighlighted else { return }
                    self.highlight.layer.removeAllAnimations()
                    self.highlight.alpha = 1
                    self.highlightShown = true
                }
                highlightWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
            } else {
                let quickTap = highlightWork != nil && !highlightShown
                highlightWork?.cancel()
                highlightWork = nil
                highlightShown = false
                // A tap shorter than the delay still flashes once.
                if quickTap { highlight.alpha = 1 }
                UIView.animate(withDuration: 0.4, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState,
                                                                       .allowUserInteraction]) {
                    self.highlight.alpha = 0
                }
            }
        }
    }

    /// Instantly clears the highlight (a scroll began, the row is being reused).
    func clearHighlight() {
        highlightWork?.cancel()
        highlightWork = nil
        highlightShown = false
        highlight.layer.removeAllAnimations()
        highlight.alpha = 0
    }
}

/// A centred status row (SPEC 8.4): empty, error, load-more failed. 15 regular secondary text, side 32,
/// top 32, an optional 17 semibold accent button 12 below, bottom 32.
final class NewsStatusCell: UICollectionViewCell {
    static let reuse = "NewsStatusCell"

    private let label = UILabel()
    private let button = UIButton(type: .system)
    private(set) var status: NewsStatus?
    var onButton: (() -> Void)?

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
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        onButton = nil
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
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = contentView.bounds.width
        let m = NewsStatusMetrics.self
        let th = m.textHeight(label.text ?? "", width: w)
        label.frame = CGRect(x: m.side, y: m.top, width: max(0, w - 2 * m.side), height: th)
        if !button.isHidden {
            let bw = min(w - 2 * m.side, ceil(button.sizeThatFits(CGSize(width: w, height: m.buttonHeight)).width) + 16)
            button.frame = CGRect(x: (w - bw) / 2, y: label.frame.maxY + m.buttonGap, width: bw, height: m.buttonHeight)
        }
    }
}
