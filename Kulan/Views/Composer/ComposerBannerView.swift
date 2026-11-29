import UIKit

/// One card above the field, inside the pill: "Reply to …" with the quoted content, "Edit Message"
/// with the old text, or the link preview (thumb · title · description · host). Full pill width so
/// the X sits at the far right, a hairline divider underneath. Same paddings as before:
/// 14 leading, 12 trailing, 8 vertical.
final class ComposerBannerView: UIView, UIGestureRecognizerDelegate {
    private enum M {
        static let leading: CGFloat = 14, trailing: CGFloat = 12, vertical: CGFloat = 8
        static let spacing: CGFloat = 10
        static let barW: CGFloat = 3, barH: CGFloat = 34
        static let thumb: CGFloat = 36, linkThumb: CGFloat = 44
        static let close: CGFloat = 24
        static let dividerInset: CGFloat = 12
        static let title = UIFont.systemFont(ofSize: 12, weight: .semibold)   // .caption.weight(.semibold)
        static let caption = UIFont.systemFont(ofSize: 12)
        static let caption2 = UIFont.systemFont(ofSize: 11)
    }

    var onClose: () -> Void = {}
    /// The card itself tapped, not its X (2026-11-21: the quote bar opens its preview).
    var onTap: () -> Void = {}
    private var banner: ChatComposerBanner?
    /// "›" on a card that opens something (the quote bar), so it reads as tappable.
    private let chevron = UIImageView(image: UIImage(systemName: "chevron.right",
                                                     withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)))

    private let bar = UIView()
    private let pencil = UIImageView(image: UIImage(systemName: "pencil",
                                                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)))
    private let thumb = ThumbImageView(frame: .zero)
    private let title = UILabel()
    private let detailIcon = UIImageView()
    private let bars = MiniBarsView()
    private let detail = UILabel()
    private let foot = UILabel()
    private let close = IconButton(image: UIImage(systemName: "xmark.circle.fill",
                                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 20)),
                                   size: CGSize(width: 24, height: 24))
    private let divider = UIView()
    /// Title / description / host placeholders while a link's page loads (owner 2026-10-13: a
    /// skeleton, not the spinner and the bare host). Made on first use.
    private lazy var skeletonBars: [ShimmerView] = (0..<3).map { _ in
        let v = ShimmerView()
        v.layer.cornerRadius = 4
        addSubview(v)
        return v
    }
    private var isLoadingLink: Bool { banner?.thumb == .loading }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        bar.layer.cornerRadius = 1.5
        pencil.contentMode = .center
        addSubview(bar)
        addSubview(pencil)
        addSubview(thumb)
        title.font = M.title
        title.lineBreakMode = .byTruncatingTail
        addSubview(title)
        detailIcon.contentMode = .center
        detailIcon.tintColor = .secondaryLabel
        addSubview(detailIcon)
        addSubview(bars)
        detail.textColor = .secondaryLabel
        detail.lineBreakMode = .byTruncatingTail
        addSubview(detail)
        foot.font = M.caption2
        foot.textColor = .tertiaryLabel
        foot.lineBreakMode = .byTruncatingTail
        addSubview(foot)
        close.icon.tintColor = .secondaryLabel
        close.accessibilityLabel = "Dismiss"
        close.addAction(UIAction { [weak self] _ in self?.onClose() }, for: .touchUpInside)
        addSubview(close)
        divider.backgroundColor = .separator
        addSubview(divider)
        chevron.tintColor = .tertiaryLabel
        chevron.contentMode = .center
        chevron.isHidden = true
        addSubview(chevron)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.delegate = self
        addGestureRecognizer(tap)
    }

    @objc private func tapped() {
        guard banner?.style == .quote, banner?.opensPreview == true else { return }
        onTap()
    }

    /// The X's finger area (owner 2026-11-22: "x button touch area is so small, sometimes it opens
    /// the quote sheet"). The 24pt circle alone was easy to miss, and a miss landed on the bar's
    /// open-the-card tap. Now the whole trailing strip from just left of the X to the edge, full
    /// height, belongs to the X: at least 44pt wide.
    private var closeZone: CGRect {
        guard !close.isHidden, close.alpha > 0.01 else { return .null }
        var minX = min(close.frame.minX - 6, bounds.maxX - 44)
        // The chevron beside it still opens the card: the X's strip stops at its right edge.
        if !chevron.isHidden { minX = max(minX, chevron.frame.maxX) }
        return CGRect(x: minX, y: bounds.minY, width: bounds.maxX - minX, height: bounds.height)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if isUserInteractionEnabled, !isHidden, closeZone.contains(point) { return close }
        return super.hitTest(point, with: event)
    }

    // The X keeps its own tap, and so does the strip around it.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if closeZone.contains(touch.location(in: self)) { return false }
        guard let v = touch.view else { return true }
        return !v.isDescendant(of: close)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - Size

    /// What `configure` will size `detail` to, worked out from the banner alone (no live view yet).
    private static func detailHeight(for b: ChatComposerBanner) -> CGFloat {
        switch b.detail {
        case .text(let t):
            guard !t.isEmpty else { return 0 }
            return ceil((b.style == .link ? M.caption2 : M.caption).lineHeight)
        case .labelled:
            return ceil(M.caption.lineHeight)
        case .voice:
            return ceil(max(M.caption2.lineHeight, 14))
        }
    }

    private static func contentHeight(for b: ChatComposerBanner) -> CGFloat {
        // The text column: title, then the detail row, then the footnote — any style can carry a
        // footnote (only the link card does today), so this is not just the `.link` case.
        var text = ceil(M.title.lineHeight)
        let detailH = detailHeight(for: b)
        if detailH > 0 { text += 2 + detailH }
        if b.footnote != nil { text += 2 + ceil(M.caption2.lineHeight) }
        switch b.style {
        case .reply, .quote, .forward: return max(b.thumb != nil ? M.thumb : M.barH, text)
        case .edit:  return max(b.thumb != nil ? M.thumb : M.barH, text)   // a photo/video edit shows its picture
        case .link:  return max(b.thumb != nil ? M.linkThumb : 0, text)
        }
    }

    /// The card's full height: content, the two 8s, and the divider.
    static func height(for b: ChatComposerBanner) -> CGFloat {
        contentHeight(for: b) + 2 * M.vertical + Theme.hairline
    }

    // MARK: - Content

    func configure(_ b: ChatComposerBanner, accent: UIColor) {
        banner = b
        bar.isHidden = b.style == .link
        bar.backgroundColor = accent
        // Editing a photo/video: its picture stands where the pencil would (owner 2026-11-15).
        pencil.isHidden = b.style != .edit || b.thumb != nil
        pencil.tintColor = accent
        thumb.isHidden = b.thumb == nil
        thumb.load(b.thumb)
        title.text = b.title
        title.textColor = b.style == .link ? .label : accent
        titleColor = title.textColor
        switch b.detail {
        case .text(let t):
            detailIcon.isHidden = true
            bars.isHidden = true
            let font = b.style == .link ? M.caption2 : M.caption
            detail.font = font
            if !b.detailEmoji.isEmpty, t.contains(CustomEmojiText.alt) {
                // The pictures, not the ⭐ (`CustomEmojiText.inline`; one that cannot be drawn keeps it).
                let words = NSMutableAttributedString(string: t, attributes: [
                    .font: font, .foregroundColor: UIColor.secondaryLabel])
                CustomEmojiText.inline(words, links: b.detailEmoji, font: font)
                detail.attributedText = words
            } else {
                detail.text = t
            }
            detail.isHidden = t.isEmpty
        case .labelled(let symbol, let t):
            detailIcon.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 11))
            detailIcon.isHidden = false
            bars.isHidden = true
            detail.text = t
            detail.font = M.caption
            detail.isHidden = false
        case .voice(let stored, let duration):
            detailIcon.image = UIImage(systemName: "mic.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11))
            detailIcon.isHidden = false
            bars.bars = stored
            bars.isHidden = false
            detail.text = duration
            detail.font = M.caption2
            detail.isHidden = false
        }
        foot.text = b.footnote
        foot.isHidden = b.footnote == nil
        let opens = b.style == .quote && b.opensPreview
        chevron.isHidden = !opens
        accessibilityTraits = opens ? .button : []
        let loading = b.thumb == .loading
        title.alpha = loading ? 0 : 1
        if loading || skeletonsMade { skeletonBars.forEach { $0.isHidden = !loading } }
        if loading { skeletonsMade = true }
        setNeedsLayout()
    }
    private var skeletonsMade = false
    private var titleColor: UIColor = .label

    // MARK: - Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let b = banner else { return }
        let W = bounds.width
        let content = Self.contentHeight(for: b)
        let mid = M.vertical + content / 2
        var x = M.leading
        if !bar.isHidden {
            bar.frame = CGRect(x: x, y: mid - M.barH / 2, width: M.barW, height: M.barH)
            x += M.barW + M.spacing
        }
        if !pencil.isHidden {
            pencil.frame = CGRect(x: x, y: mid - 10, width: 18, height: 20)
            x += 18 + M.spacing
        }
        if !thumb.isHidden {
            let s = b.style == .link ? M.linkThumb : M.thumb
            thumb.frame = CGRect(x: x, y: mid - s / 2, width: s, height: s)
            x += s + M.spacing
        }
        close.frame = CGRect(x: W - M.trailing - M.close, y: mid - M.close / 2, width: M.close, height: M.close)
        var right = close.frame.minX - 8
        if !chevron.isHidden {
            chevron.frame = CGRect(x: right - 10, y: mid - 8, width: 10, height: 16)
            right = chevron.frame.minX - 6
        }
        let colW = max(0, right - x)

        // The text column: title, then the detail row, then the host — centred against the bar/thumb.
        let titleH = ceil(M.title.lineHeight)
        let detailH = detail.isHidden ? 0 : ceil(max(detail.font.lineHeight, bars.isHidden ? 0 : 14))
        let footH = foot.isHidden ? 0 : ceil(M.caption2.lineHeight)
        var colH = titleH
        if detailH > 0 { colH += 2 + detailH }
        if footH > 0 { colH += 2 + footH }
        var y = mid - colH / 2
        title.frame = CGRect(x: x, y: y, width: colW, height: titleH)
        if b.titleVerified {
            // "Quote from VE3" and the seal right after the name (2026-11-21). A long title is cut
            // with "…" before the seal, which stays (`MessageRowLayout.quoteTitleAttr`).
            title.attributedText = MessageRowLayout.quoteTitleAttr(b.title, verified: true, font: M.title,
                                                                   color: titleColor, width: colW)
        }
        y += titleH
        if detailH > 0 {
            y += 2
            var dx = x
            if !detailIcon.isHidden {
                detailIcon.frame = CGRect(x: dx, y: y, width: 14, height: detailH)
                dx += 14 + (bars.isHidden ? 4 : 6)
            }
            if !bars.isHidden {
                bars.frame = CGRect(x: dx, y: y + (detailH - 14) / 2, width: 72, height: 14)
                dx += 72 + 6
            }
            detail.frame = CGRect(x: dx, y: y, width: max(0, right - dx), height: detailH)
            y += detailH
        }
        if footH > 0 {
            y += 2
            foot.frame = CGRect(x: x, y: y, width: colW, height: footH)
        }
        if isLoadingLink {
            // Three bars where the title, description and host will be, centred on the thumb.
            let widths: [CGFloat] = [0.62, 0.9, 0.38]
            let heights: [CGFloat] = [10, 8, 7]
            let gap: CGFloat = 6
            let total = heights.reduce(0, +) + gap * 2
            var by = mid - total / 2
            for (i, v) in skeletonBars.enumerated() {
                v.frame = CGRect(x: x, y: by, width: colW * widths[i], height: heights[i])
                by += heights[i] + gap
            }
        }
        divider.frame = CGRect(x: M.dividerInset, y: bounds.height - Theme.hairline,
                               width: max(0, W - 2 * M.dividerInset), height: Theme.hairline)
    }
}

/// The 36pt (44 for a link) rounded thumbnail. A chat photo comes from `DiskImageCache`, where the
/// bubble put it; a GIF from `GifBytesCache`; a link image arrives decoded.
final class ThumbImageView: UIImageView {
    private var key = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentMode = .scaleAspectFill
        clipsToBounds = true
        layer.cornerRadius = 7
        layer.cornerCurve = .continuous
        backgroundColor = .secondarySystemFill
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The link card's loading state: a skeleton block, not a spinner (owner 2026-10-13). Made on
    /// first use, only that state needs it.
    private var shimmer: ShimmerView?

    override func layoutSubviews() {
        super.layoutSubviews()
        shimmer?.frame = bounds
    }

    func load(_ t: ChatComposerBanner.Thumb?) {
        if case .loading? = t {
            key = "loading"
            image = nil
            if shimmer == nil {
                let v = ShimmerView()
                addSubview(v)
                shimmer = v
            }
            shimmer?.isHidden = false
            setNeedsLayout()
            return
        }
        shimmer?.isHidden = true
        guard let t else { key = ""; image = nil; return }
        switch t {
        case .loading:
            break   // handled above
        case .image(let img):
            key = "image"
            image = img
        case .cached(let url):
            guard key != url else { return }
            key = url
            if let m = DiskImageCache.shared.memoryImage(url) { image = m; return }
            image = nil
            Task { [weak self] in
                let img = await DiskImageCache.shared.image(for: url)
                await MainActor.run {
                    guard let self, self.key == url else { return }
                    self.fadeIn(img)
                }
            }
        case .gif(let url):
            guard key != url else { return }
            key = url
            // Perf audit 2026-11-11 M4: the disk read and every frame's decode ran here, on main,
            // in the frame the banner rose. Now the shared GIF store loads it off main, and the
            // banner's small thumbnail is the GIF's first frame: a still, not a player.
            if let hit = GifStore.cached(url) { image = hit.still; return }
            image = nil
            Task { @MainActor [weak self] in
                let movie = await GifStore.load(url)
                guard let self, self.key == url else { return }
                self.fadeIn(movie?.still)
            }
        }
    }

    /// A picture that arrived AFTER the card was already up: cross-dissolved in over the grey
    /// plate rather than popping (the reference fades async thumbnails in). Memory-cache hits above
    /// are assigned at once and never come through here.
    private func fadeIn(_ img: UIImage?) {
        guard let img, window != nil else { image = img; return }
        UIView.transition(with: self, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction],
                          animations: { self.image = img })
    }
}

/// The quoted voice note's bars in the reply card: `WaveformBars` at progress 0, 72×14. The first
/// bar is "played" (full secondary), the rest at half, which is what progress 0 drew.
final class MiniBarsView: UIView {
    var bars: [Int] = [] { didSet { setNeedsDisplay() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ rect: CGRect) {
        let size = bounds.size
        guard size.width > 0, !bars.isEmpty else { return }
        let maxBars = max(8, Int(size.width / 4))
        let step = max(1, Int((Double(bars.count) / Double(maxBars)).rounded(.up)))
        var drawn: [Int] = []
        var b = 0
        while b < bars.count {
            drawn.append(bars[b..<min(b + step, bars.count)].max() ?? 0)
            b += step
        }
        let count = max(drawn.count, 1)
        let slot = size.width / CGFloat(count)
        let barW = max(2, slot * 0.5)
        for (i, v) in drawn.enumerated() {
            let h = max(2, WaveformBars.display(v) * size.height)
            let x = CGFloat(i) * slot + (slot - barW) / 2
            (i == 0 ? UIColor.secondaryLabel : UIColor.secondaryLabel.withAlphaComponent(0.5)).setFill()
            UIBezierPath(roundedRect: CGRect(x: x, y: (size.height - h) / 2, width: barW, height: h),
                         cornerRadius: barW / 2).fill()
        }
    }
}


/// A skeleton placeholder: a soft grey block with a lighter band sweeping across it, the loading
/// look of large apps' link cards. Animates only while it is in a window and visible.
final class ShimmerView: UIView {
    private let band = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .tertiarySystemFill
        clipsToBounds = true
        isUserInteractionEnabled = false
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        layer.addSublayer(band)
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func updateColors() {
        let shine = UIColor.label.withAlphaComponent(traitCollection.userInterfaceStyle == .dark ? 0.10 : 0.07)
        band.colors = [UIColor.clear.cgColor, shine.cgColor, UIColor.clear.cgColor]
        band.locations = [0, 0.5, 1]
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        updateColors()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The band is as wide as the view and travels from fully left of it to fully right.
        band.frame = CGRect(x: -bounds.width, y: 0, width: bounds.width, height: bounds.height)
        restart()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        restart()
    }

    override var isHidden: Bool { didSet { restart() } }

    private func restart() {
        band.removeAnimation(forKey: "sweep")
        guard window != nil, !isHidden, bounds.width > 0 else { return }
        let a = CABasicAnimation(keyPath: "transform.translation.x")
        a.fromValue = 0
        a.toValue = bounds.width * 2
        a.duration = 1.2
        a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        band.add(a, forKey: "sweep")
    }
}
