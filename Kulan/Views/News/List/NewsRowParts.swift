import UIKit

// Parts shared by the News rows (newsfeed SPEC 8.2, 8.3, 8.5, 6.3; stage 2): the views line, the
// "You stopped here" divider, the expanded rows' cards, and the copy-protection shield.

// MARK: - Views line (owner pick "Views C")

/// Bar-chart views icon + view count, then the top reaction and its count. 13 regular secondary, one
/// line, left to right. Part of the row's single accessibility element (the row reads it out).
final class NewsViewsLineView: UIView {
    private let eye = UIImageView()
    private let views = UILabel()
    private let reaction = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        eye.image = UIImage(named: NewsViewsLineMetrics.iconName)?.withRenderingMode(.alwaysTemplate)
        eye.tintColor = .secondaryLabel
        eye.contentMode = .scaleAspectFit
        addSubview(eye)
        for l in [views, reaction] {
            l.font = NewsViewsLineMetrics.font
            l.textColor = .secondaryLabel
            l.numberOfLines = 1
            l.lineBreakMode = .byClipping
            addSubview(l)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(views n: Int, reaction r: (emoji: String, count: Int)?) {
        views.text = NewsCount.short(n)
        if let r {
            reaction.text = r.emoji + " " + NewsCount.short(r.count)
            reaction.isHidden = false
        } else {
            reaction.text = nil
            reaction.isHidden = true
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = bounds.height
        let m = NewsViewsLineMetrics.self
        eye.frame = CGRect(x: 0, y: (h - m.icon) / 2, width: m.icon, height: m.icon)
        var x = eye.frame.maxX + m.iconGap
        let vw = ceil(views.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: h)).width)
        views.frame = CGRect(x: x, y: 0, width: min(vw, max(0, bounds.width - x)), height: h)
        x = views.frame.maxX + m.partGap
        if !reaction.isHidden {
            let rw = ceil(reaction.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: h)).width)
            reaction.frame = CGRect(x: x, y: 0, width: min(rw, max(0, bounds.width - x)), height: h)
        }
    }
}

// MARK: - "You stopped here" (SPEC 6.3 option, the owner's stage 2 design)

final class NewsDividerCell: UICollectionViewCell {
    static let reuse = "NewsDividerCell"
    private let label = UILabel()
    private let left = UIView()
    private let right = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.text = NewsDividerMetrics.text
        label.font = NewsDividerMetrics.font
        label.textColor = .fariinAction
        label.textAlignment = .center
        contentView.addSubview(label)
        for v in [left, right] {
            v.backgroundColor = UIColor.fariinAction.withAlphaComponent(0.5)
            v.isUserInteractionEnabled = false
            contentView.addSubview(v)
        }
        isAccessibilityElement = true
        accessibilityLabel = NewsDividerMetrics.text
        accessibilityTraits = .staticText
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = contentView.bounds.width
        let h = contentView.bounds.height
        let m = NewsDividerMetrics.self
        let lw = min(ceil(label.sizeThatFits(CGSize(width: w, height: h)).width), max(0, w - 2 * m.side))
        label.frame = CGRect(x: ((w - lw) / 2).rounded(), y: 0, width: lw, height: h)
        let hair = 1 / max(1, traitCollection.displayScale)
        let y = (h / 2).rounded() - hair / 2
        left.frame = CGRect(x: m.side, y: y, width: max(0, label.frame.minX - m.lineGap - m.side), height: hair)
        let rx = label.frame.maxX + m.lineGap
        right.frame = CGRect(x: rx, y: y, width: max(0, w - m.side - rx), height: hair)
    }
}

// MARK: - Cards (SPEC 8.3: poll / file / voice / article)

/// A 56 pt card in the expanded column: a 24 pt icon, the title (15 semibold) and one subtitle line
/// (13 secondary) on `secondarySystemFill`, corner 12. The article card shows its cover on the right.
final class NewsCardView: UIView {
    private let icon = UIImageView()
    private let title = UILabel()
    private let subtitle = UILabel()
    private let cover = UIImageView()
    private var coverTask: Task<Void, Never>?
    private var coverRef: String?
    var onTap: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .secondarySystemFill
        layer.cornerRadius = NewsExpandedMetrics.cardCorner
        layer.cornerCurve = .continuous
        clipsToBounds = true
        icon.tintColor = .secondaryLabel
        icon.contentMode = .center
        addSubview(icon)
        title.font = NewsExpandedMetrics.cardTitleFont
        title.textColor = .label
        title.lineBreakMode = .byTruncatingTail
        addSubview(title)
        subtitle.font = NewsExpandedMetrics.cardSubtitleFont
        subtitle.textColor = .secondaryLabel
        subtitle.lineBreakMode = .byTruncatingTail
        addSubview(subtitle)
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.backgroundColor = .tertiarySystemFill
        cover.isHidden = true
        addSubview(cover)
        isAccessibilityElement = false
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func tapped() { onTap?() }

    /// What the card says, also read by VoiceOver as part of the row.
    static func words(_ card: NewsCard) -> (symbol: String, title: String, subtitle: String) {
        switch card {
        case .poll(let q):
            return ("chart.bar.xaxis", q.isEmpty ? "Poll" : q, "Poll")
        case .file(let name, let size):
            let s = size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "File"
            return ("doc", name.isEmpty ? "File" : name, s)
        case .voice(let d):
            return ("waveform", "Voice message", NewsRowMetrics.durationLabel(d))
        case .article(let t, _, let mins):
            return ("doc.richtext", t.isEmpty ? "Article" : t, NewsExpandedMetrics.articleLabel(mins: mins))
        }
    }

    func configure(_ card: NewsCard, cid: String, mid: String) {
        let w = Self.words(card)
        icon.image = UIImage(systemName: w.symbol,
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium))
        title.text = w.title
        subtitle.text = w.subtitle
        var ref: String?
        if case .article(_, let c, _) = card, let c, !c.isEmpty { ref = c }
        cover.isHidden = ref == nil
        if ref != coverRef {
            coverRef = ref
            coverTask?.cancel()
            coverTask = nil
            cover.image = nil
            if let ref {
                let media = NewsMedia(ref: ref, url: nil, exp: nil, thumbRef: nil, thumbUrl: nil, w: 0, h: 0,
                                      kind: .photo, durationSec: nil)
                let side = NewsExpandedMetrics.cardHeight
                let size = CGSize(width: side, height: side)
                if let hit = NewsMediaLoader.shared.cached(ref: ref, size: size) {
                    cover.image = hit
                } else {
                    coverTask = Task { @MainActor [weak self] in
                        let img = await NewsMediaLoader.shared.image(for: media, size: size, cid: cid, mid: mid)
                        guard !Task.isCancelled, let self, self.coverRef == ref, let img else { return }
                        self.cover.image = img
                    }
                }
            }
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height
        let s = NewsExpandedMetrics.cardIcon
        icon.frame = CGRect(x: 12, y: (h - s) / 2, width: s, height: s)
        let right: CGFloat = cover.isHidden ? w - 12 : w - h - 12
        if !cover.isHidden { cover.frame = CGRect(x: w - h, y: 0, width: h, height: h) }
        let tx = icon.frame.maxX + 12
        title.frame = CGRect(x: tx, y: 9, width: max(0, right - tx), height: 20)
        subtitle.frame = CGRect(x: tx, y: 29, width: max(0, right - tx), height: 18)
    }
}

// MARK: - Article card (owner's design 5, 2026-12-03)

/// An article post in a Full row: the cover the column's width (aspect fill, corner 16 continuous)
/// with a dark fade behind the words, and on it, 12 pt in, "Article · 4 min read" (13, light grey) over
/// the title (19 semibold white, two lines, "…"). No cover: the channel's colour under the same fade
/// and words. The height is the layout's (`NewsExpandedMetrics.cardBoxHeight`), measured with the
/// same fonts; the words sit at the bottom.
final class NewsArticleCardView: UIView {
    private let cover = UIImageView()
    private let fade = CAGradientLayer()
    private let label = UILabel()
    private let title = UILabel()
    private var coverTask: Task<Void, Never>?
    private var coverRef: String?
    private var loadSize: CGSize = .zero
    var onTap: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = NewsExpandedMetrics.articleCorner
        layer.cornerCurve = .continuous
        clipsToBounds = true
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.isHidden = true
        addSubview(cover)
        // clear -> black 80%, fixed colours: the words are white in light and dark mode alike.
        fade.colors = [UIColor.black.withAlphaComponent(0).cgColor, UIColor.black.withAlphaComponent(0.8).cgColor]
        fade.startPoint = CGPoint(x: 0.5, y: 0)
        fade.endPoint = CGPoint(x: 0.5, y: 1)
        layer.addSublayer(fade)
        label.textColor = UIColor(white: 0.87, alpha: 1)
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        title.textColor = .white
        title.numberOfLines = NewsExpandedMetrics.articleTitleLines
        title.lineBreakMode = .byTruncatingTail
        addSubview(title)
        isAccessibilityElement = false
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func tapped() { onTap?() }

    /// `size`: the card's frame size from the layout (the cover is loaded at it).
    func configure(title t: String, coverRef ref0: String?, mins: Int?, channel: NewsChannelRef, cid: String,
                   mid: String, size: CGSize) {
        backgroundColor = NewsChannelColor.color(cid: channel.cid, colorIndex: channel.colorIndex)
        label.font = NewsExpandedMetrics.articleLabelFont
        title.font = NewsExpandedMetrics.articleTitleFont
        label.text = NewsExpandedMetrics.articleLabel(mins: mins)
        title.text = t.isEmpty ? "Article" : t
        let ref = (ref0?.isEmpty ?? true) ? nil : ref0
        cover.isHidden = ref == nil
        if ref != coverRef || (ref != nil && cover.image == nil && size != loadSize) {
            coverRef = ref
            loadSize = size
            coverTask?.cancel()
            coverTask = nil
            cover.image = nil
            if let ref, size.width > 0, size.height > 0 {
                let media = NewsMedia(ref: ref, url: nil, exp: nil, thumbRef: nil, thumbUrl: nil, w: 0, h: 0,
                                      kind: .photo, durationSec: nil)
                if let hit = NewsMediaLoader.shared.cached(ref: ref, size: size) {
                    cover.image = hit
                } else {
                    coverTask = Task { @MainActor [weak self] in
                        let img = await NewsMediaLoader.shared.image(for: media, size: size, cid: cid, mid: mid)
                        guard !Task.isCancelled, let self, self.coverRef == ref, let img else { return }
                        self.cover.image = img
                    }
                }
            }
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let m = NewsExpandedMetrics.self
        let w = bounds.width
        let h = bounds.height
        cover.frame = bounds
        let inner = max(0, w - 2 * m.articleInset)
        let th = m.articleTitleHeight(title.text ?? "", width: inner, font: title.font)
        let lh = ceil(label.font.lineHeight)
        title.frame = CGRect(x: m.articleInset, y: h - m.articleInset - th, width: inner, height: th)
        label.frame = CGRect(x: m.articleInset, y: title.frame.minY - lh, width: inner, height: lh)
        // The fade starts 30 pt above the words (the mock) and runs to the bottom.
        let top = max(0, label.frame.minY - 30)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = CGRect(x: 0, y: top, width: w, height: max(0, h - top))
        CATransaction.commit()
    }
}

// MARK: - Sticker (owner's sticker design 2, 2026-12-03)

/// A sticker post's sticker in a Full row: the chat's own sticker view (`RowStickerView`: the pack's
/// copy, the public copy or the sealed file, cached and decoded the same way), no box, no
/// background. A video sticker shows its still poster with the chat's 22% continuous corners; the
/// feed does not play it. Takes no touches.
final class NewsStickerView: UIView {
    private let art = RowStickerView(frame: .zero)
    private var isVideo = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        layer.cornerCurve = .continuous
        addSubview(art)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ s: NewsSticker, cid: String, mid: String) {
        isVideo = s.video
        clipsToBounds = s.video
        art.configure(s.art, url: s.url, enc: s.enc, cid: cid, mid: mid, localData: nil, video: nil)
        setNeedsLayout()
    }

    func reset() {
        art.reset()
        isVideo = false
        clipsToBounds = false
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        art.frame = bounds
        layer.cornerRadius = isVideo ? min(bounds.width, bounds.height) * VideoStickerSpec.cornerFraction : 0
    }
}

// MARK: - Copy protection (SPEC 8.5 [M34])

/// Keeps a row out of screenshots and recordings when its channel has No Screenshots on: the row's
/// content view moves into the system's secure canvas (the chat list's own mechanism, see
/// `SecureCanvas`). When UIKit does not hand the canvas over, the row shows unshielded, as the chat
/// does. One shield per cell; the text field that owns the canvas lives as long as the cell.
@MainActor final class NewsCaptureShield {
    private let field = UITextField()
    private var canvas: UIView?
    private(set) var isOn = false

    /// `root` holds everything the row draws; `host` is the cell's content view.
    func set(_ on: Bool, root: UIView, host: UIView) {
        guard on != isOn else { return }
        if on {
            if canvas == nil, let c = SecureCanvas.of(field) {
                c.subviews.forEach { $0.removeFromSuperview() }
                c.isUserInteractionEnabled = true
                canvas = c
            }
            guard let c = canvas else { return }
            isOn = true
            root.removeFromSuperview()
            c.removeFromSuperview()
            host.insertSubview(c, at: 0)
            c.addSubview(root)
        } else {
            isOn = false
            root.removeFromSuperview()
            canvas?.removeFromSuperview()
            host.insertSubview(root, at: 0)
        }
        layout(root: root, host: host)
    }

    /// Bounds and centre, never `frame`: the Undo rise and the mode morph move `root` by its
    /// transform, and a frame set under a transform is undefined.
    func layout(root: UIView, host: UIView) {
        let area: CGRect
        if isOn, let c = canvas {
            c.frame = host.bounds
            area = c.bounds
        } else {
            area = host.bounds
        }
        root.bounds = CGRect(origin: .zero, size: area.size)
        root.center = CGPoint(x: area.midX, y: area.midY)
    }
}

// MARK: - Channel face (owner 2026-12-03: every row shows its channel's picture, as channels look elsewhere)

/// The picture a News row draws for its channel, the way the rest of the app draws a channel: the
/// channel squircle (`AvatarShape`), the photo when there is one, else the grey squircle with the
/// megaphone (`AvatarPalette.channelPlaceholder`, the same picture as `AvatarView` and the chat
/// header). A row built before its channel's head was read (a channel past the live slots, or one
/// drawn from the disk copy) carries no `photoRef`: the chat list's copy of the channel is asked
/// then, and that `avatarUrl` loads through the chat list's own loader (`ProfilePhotoLoader`).
/// Main actor, memory only on the first frame: safe in a cell's configure.
@MainActor enum NewsChannelFace {
    /// Where the photo comes from: the row's own ref (News media loader), or the channel's
    /// `avatarUrl` from the followed channel's live document or the chat list (avatar loader).
    enum Photo: Equatable {
        case ref(String)
        case url(String)
    }

    static func photo(_ ch: NewsChannelRef) -> Photo? {
        if let r = ch.photoRef, !r.isEmpty { return .ref(r) }
        if let r = ChannelFollows.shared.liveDoc(ch.cid)?.avatarUrl, !r.isEmpty { return .url(r) }
        if let c = ConversationsRepository.shared.conversations.first(where: { $0.id == ch.cid }),
           let r = c.avatarUrl, !r.isEmpty { return .url(r) }
        return nil
    }

    /// One string per photo source ("" = none), for callers that skip a reload of the same face.
    static func key(_ ch: NewsChannelRef) -> String {
        switch photo(ch) {
        case .ref(let r)?: return "r|" + r
        case .url(let u)?: return "u|" + u
        case nil: return ""
        }
    }

    /// Shapes an image view `side` points across as a channel avatar: the squircle mask, no fill
    /// behind it (a missing picture shows the placeholder, never a bare dark disc). `round`: a circle
    /// instead (the News rows, owner's pictures 2026-12-03).
    static func shape(_ v: UIImageView, side: CGFloat, round: Bool = false) {
        v.contentMode = .scaleAspectFill
        v.clipsToBounds = true
        v.layer.cornerRadius = 0
        v.backgroundColor = .clear
        let mask = CAShapeLayer()
        let box = CGRect(x: 0, y: 0, width: side, height: side)
        mask.path = round ? UIBezierPath(ovalIn: box).cgPath : AvatarShape.cgPath(in: box)
        v.layer.mask = mask
    }

    // MARK: The forward source's small face (owner 2026-12-03, design 3)

    /// The 16 pt photo on the "Forwarded from" line.
    static let forwardSide: CGFloat = 16

    /// The forward source channel's photo: the copy the app holds now (my chats, the channels I
    /// follow, the public previews seen this run: memory only, never the network), else the row's
    /// own (`NewsPost.forwardPhoto`: the server's `fwp`, or the message's copy from forward time).
    /// The chat's forward header reads it in the same order. nil = the placeholder.
    static func forwardPhoto(_ post: NewsPost) -> String? {
        if let cid = post.forwardRef?.cid {
            let some: (String?) -> String? = { ($0?.isEmpty ?? true) ? nil : $0 }
            if let held = some(ConversationsRepository.shared.conversations.first(where: { $0.id == cid })?.avatarUrl)
                ?? some(ChannelFollows.shared.liveDoc(cid)?.avatarUrl)
                ?? some(GroupDirectory.cachedPreview(name: nil, cid: cid)?.photoUrl) {
                return held
            }
        }
        return post.forwardPhoto
    }

    private static let smallFaces: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 120
        return c
    }()

    /// `img` cut to the channel squircle at `forwardSide` (aspect fill).
    private static func squircled(_ img: UIImage) -> UIImage {
        let side = forwardSide
        let box = CGRect(x: 0, y: 0, width: side, height: side)
        return UIGraphicsImageRenderer(size: box.size).image { ctx in
            ctx.cgContext.addPath(AvatarShape.cgPath(in: box))
            ctx.cgContext.clip()
            let s = img.size
            let k = s.width > 0 && s.height > 0 ? max(side / s.width, side / s.height) : 1
            let w = s.width * k, h = s.height * k
            img.draw(in: CGRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h))
        }
    }

    /// The small face in memory now (nil: not loaded yet, or no photo). A channel's R2 file
    /// ("r2:chat/{cid}/...") goes through the News media loader as a row's own photo does; any
    /// other photo through the chat list's avatar loader.
    static func cachedForwardFace(_ url: String?) -> UIImage? {
        guard let url, !url.isEmpty else { return nil }
        if let hit = smallFaces.object(forKey: url as NSString) { return hit }
        let side = forwardSide
        let big = url.hasPrefix("r2:") ? NewsMediaLoader.shared.cached(ref: url, size: CGSize(width: side, height: side))
                                       : ProfilePhotoLoader.shared.cachedAvatar(url)
        guard let big else { return nil }
        let img = squircled(big)
        smallFaces.setObject(img, forKey: url as NSString)
        return img
    }

    /// The small face from memory, disk or network. `cid`: the source channel (an R2 file's folder).
    static func loadForwardFace(_ url: String, cid: String) async -> UIImage? {
        if let hit = cachedForwardFace(url) { return hit }
        let side = forwardSide
        let big: UIImage?
        if url.hasPrefix("r2:") {
            big = await NewsMediaLoader.shared.avatar(ref: url, size: CGSize(width: side, height: side), cid: cid)
        } else {
            big = await ProfilePhotoLoader.shared.avatar(url)
        }
        guard let big else { return nil }
        let img = squircled(big)
        smallFaces.setObject(img, forKey: url as NSString)
        return img
    }

    /// The channel's face drawn for `side` points, if it is in memory now: the photo at that size,
    /// or the placeholder at that size when the channel has no photo. nil: the photo is not loaded yet.
    static func cachedFace(_ ch: NewsChannelRef, side: CGFloat) -> UIImage? {
        switch photo(ch) {
        case nil: return AvatarPalette.channelPlaceholder(size: side)
        case .ref(let ref)?: return NewsMediaLoader.shared.cached(ref: ref, size: CGSize(width: side, height: side))
        case .url(let url)?: return ProfilePhotoLoader.shared.cachedAvatar(url)
        }
    }

    /// The channel's photo drawn for `side` points, from memory, disk or network (nil: none).
    static func loadFace(_ ch: NewsChannelRef, side: CGFloat) async -> UIImage? {
        switch photo(ch) {
        case nil: return AvatarPalette.channelPlaceholder(size: side)
        case .ref(let ref)?:
            return await NewsMediaLoader.shared.avatar(ref: ref, size: CGSize(width: side, height: side),
                                                       cid: ch.cid, direct: ch.photoUrl)
        case .url(let url)?: return await ProfilePhotoLoader.shared.avatar(url)
        }
    }

    /// Puts the channel's face in `v`: a photo already in memory at once, else the placeholder and
    /// the photo over it when it lands, if `still()` says the view still shows this channel. The
    /// returned task is the load (nil when nothing loads); the caller cancels it on reuse.
    @discardableResult
    static func show(_ ch: NewsChannelRef, in v: UIImageView, side: CGFloat,
                     still: @escaping @MainActor () -> Bool) -> Task<Void, Never>? {
        let placeholder = AvatarPalette.channelPlaceholder(size: side)
        switch photo(ch) {
        case nil:
            v.image = placeholder
            return nil
        case .ref(let ref)?:
            // Sizes are POINTS: the loader multiplies by the screen scale itself.
            let size = CGSize(width: side, height: side)
            if let hit = NewsMediaLoader.shared.cached(ref: ref, size: size) {
                v.image = hit
                return nil
            }
            v.image = placeholder
            let cid = ch.cid
            let direct = ch.photoUrl
            return Task { @MainActor [weak v] in
                let img = await NewsMediaLoader.shared.avatar(ref: ref, size: size, cid: cid, direct: direct)
                guard !Task.isCancelled, let v, let img, still() else { return }
                v.image = img
            }
        case .url(let url)?:
            if let hit = ProfilePhotoLoader.shared.cachedAvatar(url) {
                v.image = hit
                return nil
            }
            v.image = placeholder
            return Task { @MainActor [weak v] in
                let img = await ProfilePhotoLoader.shared.avatar(url)
                guard !Task.isCancelled, let v, let img, still() else { return }
                v.image = img
            }
        }
    }
}
