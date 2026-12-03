import UIKit

// Parts shared by the News rows (newsfeed SPEC 8.2, 8.3, 8.5, 6.3; stage 2): the views line, the
// "You stopped here" divider, the expanded rows' cards, and the copy-protection shield.

// MARK: - Views line (owner pick "Views C")

/// Eye + view count, then the top reaction and its count. 13 regular secondary, one line, left to
/// right. Part of the row's single accessibility element (the row reads it out).
final class NewsViewsLineView: UIView {
    private let eye = UIImageView()
    private let views = UILabel()
    private let reaction = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        eye.image = UIImage(systemName: "eye",
                            withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .medium))
        eye.tintColor = .secondaryLabel
        eye.contentMode = .center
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
        eye.frame = CGRect(x: 0, y: (h - m.eye) / 2, width: m.eye, height: m.eye)
        var x = eye.frame.maxX + m.eyeGap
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
        case .article(let t, _):
            return ("doc.richtext", t.isEmpty ? "Article" : t, "Article")
        }
    }

    func configure(_ card: NewsCard, cid: String, mid: String) {
        let w = Self.words(card)
        icon.image = UIImage(systemName: w.symbol,
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium))
        title.text = w.title
        subtitle.text = w.subtitle
        var ref: String?
        if case .article(_, let c) = card, let c, !c.isEmpty { ref = c }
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

// MARK: - Channel face (owner 2026-12-03: every row shows its channel's picture)

/// The picture a News row draws for its channel. A row built before its channel's head was read
/// (a channel past the live slots, or one drawn from the disk copy) carries no `photoRef`, and the
/// row used to keep a bare grey circle for good. This asks the chat list's own copy of the channel
/// for its photo, and when there is no photo at all it draws the channel's letter on its colour,
/// as the chat list does. Main actor, memory only: safe in a cell's configure.
@MainActor enum NewsChannelFace {
    /// The channel's photo ref: the row's own, else the followed channel's live document, else the
    /// chat list's conversation (a channel I run or joined as a member).
    static func photoRef(_ ch: NewsChannelRef) -> String? {
        if let r = ch.photoRef, !r.isEmpty { return r }
        if let r = ChannelFollows.shared.liveDoc(ch.cid)?.avatarUrl, !r.isEmpty { return r }
        if let c = ConversationsRepository.shared.conversations.first(where: { $0.id == ch.cid }),
           let r = c.avatarUrl, !r.isEmpty { return r }
        return nil
    }

    private static let letters = NSCache<NSString, UIImage>()

    /// The channel's first letter, white on its colour, `side` points across.
    static func letterImage(_ ch: NewsChannelRef, side: CGFloat) -> UIImage {
        let title = ch.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let letter = title.first.map { String($0).uppercased() } ?? "#"
        let key = "\(ch.cid)|\(letter)|\(Int(side))" as NSString
        if let hit = letters.object(forKey: key) { return hit }
        let colour = NewsChannelColor.color(cid: ch.cid, colorIndex: ch.colorIndex)
        let size = CGSize(width: side, height: side)
        let img = UIGraphicsImageRenderer(size: size).image { _ in
            colour.setFill()
            UIBezierPath(ovalIn: CGRect(origin: .zero, size: size)).fill()
            let font = UIFont.systemFont(ofSize: max(7, side * 0.46), weight: .semibold)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white]
            let s = NSAttributedString(string: letter, attributes: attrs)
            let b = s.size()
            s.draw(at: CGPoint(x: (side - b.width) / 2, y: (side - b.height) / 2))
        }
        letters.setObject(img, forKey: key)
        return img
    }
}
