import UIKit

// ⛔ THE EMOJI TAB (owner 2026-11-28: "In the keyboard add a new tab called Emoji, exactly like the
// reference app. That emoji tab is only custom emoji"). Only for @v (`CustomEmojiAccess`); the
// sticker panel adds the segment and this page only for that account.
//
// The reference app's emoji page, our art: a row of pack icons at the top (recents clock, then one
// icon per pack), the packs below as titled sections of small emoji, 8 to a row, each one moving
// while on screen. A tap puts the emoji in the words at the caret (`onInsert`); the round delete key
// at the foot's right takes one character back, since the keyboard is away while this page is up.
// No search: our custom emoji carry no names to search by, and a field that finds nothing would be
// a fake feature.
final class CustomEmojiPanelGrid: UIView, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    var onInsert: (String) -> Void = { _ in }
    var onDelete: () -> Void = {}
    /// The grid scrolled under a finger: the panel hides or brings back its bars (`barsFollowDrag`).
    var onScrolled: (UIScrollView) -> Void = { _ in }
    /// Room under the last row for the floating switch.
    var bottomRoom: CGFloat = 48 { didSet { setNeedsLayout() } }
    /// The switch's foot gap and height, so the delete key sits on the switch's line.
    var footGap: CGFloat = 8 { didSet { setNeedsLayout() } }
    var switchH: CGFloat = 32 { didSet { setNeedsLayout() } }
    /// The bars are scrolled away: the delete key goes down with the switch. The pack row stays.
    var barHidden = false { didSet { if barHidden != oldValue { setNeedsLayout() } } }

    var scrollView: UIScrollView { grid }

    private struct Pack { let title: String; let icon: String?; let keys: [String] }
    private var packs: [Pack] = []

    private let strip = UIScrollView()
    private var stripButtons: [UIButton] = []
    private let grid: UICollectionView
    private let deleteKey = UIButton(type: .system)
    private var loaded = false

    private enum M {
        static let perRow: CGFloat = 8, side: CGFloat = 10, gap: CGFloat = 4
        static let header: CGFloat = 26, stripH: CGFloat = 34, stripCell: CGFloat = 28, stripGap: CGFloat = 8
    }

    override init(frame: CGRect) {
        let layout = UICollectionViewFlowLayout()
        layout.minimumInteritemSpacing = M.gap
        layout.minimumLineSpacing = M.gap
        grid = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(frame: frame)
        clipsToBounds = true

        strip.showsHorizontalScrollIndicator = false
        strip.alwaysBounceHorizontal = true
        addSubview(strip)

        grid.backgroundColor = .clear
        grid.alwaysBounceVertical = true
        grid.dataSource = self
        grid.delegate = self
        grid.register(EmojiCell.self, forCellWithReuseIdentifier: EmojiCell.id)
        grid.register(EmojiHeader.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
                      withReuseIdentifier: EmojiHeader.id)
        addSubview(grid)

        var c = UIButton.Configuration.glass()
        c.cornerStyle = .capsule
        c.contentInsets = .zero
        c.image = UIImage(systemName: "delete.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        c.baseForegroundColor = .label
        deleteKey.configuration = c
        deleteKey.accessibilityLabel = "Delete"
        deleteKey.addAction(UIAction { [weak self] _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            self?.onDelete()
        }, for: .touchUpInside)
        addSubview(deleteKey)

        // An uploaded emoji can land after its tile asked for it; the tile redraws itself
        // (`CustomReactionView` listens). A changed panel list rebuilds the packs.
        NotificationCenter.default.addObserver(self, selector: #selector(listChanged),
                                               name: UploadedEmoji.landed, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Built the first time the tab shows, and again each time it comes back (recents move).
    @MainActor func loadIfNeeded() {
        rebuild()
        loaded = true
    }

    @objc private func listChanged() {
        guard loaded else { return }
        let before = packs.map(\.keys)
        let fresh = Self.makePacks()
        guard fresh.map(\.keys) != before else { return }
        rebuild()
    }

    @MainActor private func rebuild() {
        packs = Self.makePacks()
        buildStrip()
        grid.reloadData()
    }

    @MainActor private static func makePacks() -> [Pack] {
        let all = CustomReaction.all
        let builtIn = all.filter { $0.hasPrefix("ce_") }
        let uploaded = all.filter { UploadedEmoji.isKey($0) }
        let recents = CustomEmojiRecents.all.filter { all.contains($0) }
        var out: [Pack] = []
        if !recents.isEmpty { out.append(Pack(title: "Recently Used", icon: nil, keys: recents)) }
        if !builtIn.isEmpty { out.append(Pack(title: "Fariin Emoji", icon: builtIn.first, keys: builtIn)) }
        if !uploaded.isEmpty { out.append(Pack(title: "Uploaded", icon: uploaded.first, keys: uploaded)) }
        return out
    }

    // MARK: Pack row

    private func buildStrip() {
        stripButtons.forEach { $0.removeFromSuperview() }
        stripButtons = []
        for (i, p) in packs.enumerated() {
            let b = UIButton(type: .custom)
            b.tag = i
            b.accessibilityLabel = p.title
            if let icon = p.icon {
                let v = CustomReactionView()
                v.frame = CGRect(x: 2, y: 2, width: M.stripCell - 4, height: M.stripCell - 4)
                v.show(icon, motion: .still)
                b.addSubview(v)
            } else {
                b.setImage(UIImage(systemName: "clock", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)), for: .normal)
                b.tintColor = .secondaryLabel
            }
            b.layer.cornerRadius = 8
            b.addTarget(self, action: #selector(stripTapped(_:)), for: .touchUpInside)
            strip.addSubview(b)
            stripButtons.append(b)
        }
        setNeedsLayout()
    }

    @objc private func stripTapped(_ b: UIButton) {
        let sec = b.tag
        guard sec < packs.count, grid.numberOfSections > sec else { return }
        if let attrs = grid.layoutAttributesForSupplementaryElement(ofKind: UICollectionView.elementKindSectionHeader,
                                                                     at: IndexPath(item: 0, section: sec)) {
            let top = -grid.adjustedContentInset.top
            let maxY = max(top, grid.contentSize.height + grid.adjustedContentInset.bottom - grid.bounds.height)
            grid.setContentOffset(CGPoint(x: 0, y: min(maxY, max(top, attrs.frame.minY))), animated: false)
        }
        mark(sec)
    }

    private func mark(_ sec: Int) {
        for (i, b) in stripButtons.enumerated() {
            b.backgroundColor = i == sec ? UIColor.label.withAlphaComponent(0.1) : .clear
        }
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width, h = bounds.height
        let stripW = CGFloat(stripButtons.count) * (M.stripCell + M.stripGap) - M.stripGap
        let barW = min(w - 2 * M.side, max(0, stripW))
        // ⛔ PINNED AT THE TOP, ALWAYS (owner 2026-11-29, build 1273 screenshot: the pack row sat down
        // in the grid beside "Fariin Emoji", over the first emoji). It used to slide up with the
        // panel's bars, and its frame was set while that slide (a transform) was still on it, so
        // when it came back it landed one strip lower, inside the grid. No transform now, and the
        // frame is always set on an untransformed view.
        strip.transform = .identity
        strip.alpha = 1
        strip.frame = CGRect(x: (w - barW) / 2, y: 0, width: barW, height: M.stripH)
        for (i, b) in stripButtons.enumerated() {
            b.frame = CGRect(x: CGFloat(i) * (M.stripCell + M.stripGap), y: (M.stripH - M.stripCell) / 2,
                             width: M.stripCell, height: M.stripCell)
        }
        strip.contentSize = CGSize(width: max(0, stripW), height: M.stripH)
        let gridTop = M.stripH + 6   // the grid always starts under the pinned pack row
        let oldW = grid.bounds.width
        grid.frame = CGRect(x: 0, y: gridTop, width: w, height: max(0, h - gridTop))
        grid.contentInset.bottom = bottomRoom
        if oldW != w { grid.collectionViewLayout.invalidateLayout() }
        let s = switchH + 6
        deleteKey.transform = .identity
        deleteKey.frame = CGRect(x: w - M.side - s, y: h - footGap - switchH / 2 - s / 2, width: s, height: s)
        deleteKey.transform = barHidden ? CGAffineTransform(translationX: 0, y: footGap + s) : .identity
        deleteKey.alpha = barHidden ? 0 : 1
    }

    // MARK: Grid

    func numberOfSections(in collectionView: UICollectionView) -> Int { packs.count }

    func collectionView(_ cv: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        section < packs.count ? packs[section].keys.count : 0
    }

    func collectionView(_ cv: UICollectionView, cellForItemAt ip: IndexPath) -> UICollectionViewCell {
        let cell = cv.dequeueReusableCell(withReuseIdentifier: EmojiCell.id, for: ip) as! EmojiCell
        if ip.section < packs.count, ip.item < packs[ip.section].keys.count {
            cell.show(packs[ip.section].keys[ip.item])
        }
        return cell
    }

    func collectionView(_ cv: UICollectionView, viewForSupplementaryElementOfKind kind: String,
                        at ip: IndexPath) -> UICollectionReusableView {
        let v = cv.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: EmojiHeader.id, for: ip) as! EmojiHeader
        v.title.text = ip.section < packs.count ? packs[ip.section].title : ""
        return v
    }

    func collectionView(_ cv: UICollectionView, layout l: UICollectionViewLayout, sizeForItemAt ip: IndexPath) -> CGSize {
        let room = cv.bounds.width - 2 * M.side - (M.perRow - 1) * M.gap
        let side = max(20, floor(room / M.perRow))
        return CGSize(width: side, height: side)
    }

    func collectionView(_ cv: UICollectionView, layout l: UICollectionViewLayout, insetForSectionAt s: Int) -> UIEdgeInsets {
        UIEdgeInsets(top: 0, left: M.side, bottom: 10, right: M.side)
    }

    func collectionView(_ cv: UICollectionView, layout l: UICollectionViewLayout,
                        referenceSizeForHeaderInSection s: Int) -> CGSize {
        CGSize(width: cv.bounds.width, height: M.header)
    }

    func collectionView(_ cv: UICollectionView, didSelectItemAt ip: IndexPath) {
        guard ip.section < packs.count, ip.item < packs[ip.section].keys.count else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onInsert(packs[ip.section].keys[ip.item])
    }

    func collectionView(_ cv: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt ip: IndexPath) {
        (cell as? EmojiCell)?.emoji.onScreen = true
    }

    func collectionView(_ cv: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt ip: IndexPath) {
        (cell as? EmojiCell)?.emoji.onScreen = false
    }

    func scrollViewDidScroll(_ sv: UIScrollView) {
        guard sv === grid else { return }
        if let top = grid.indexPathsForVisibleItems.min() { mark(top.section) }
        onScrolled(sv)
    }
}

private final class EmojiCell: UICollectionViewCell {
    static let id = "CustomEmojiCell"
    let emoji = CustomReactionView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(emoji)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Half rate: a page of many moving at once (`CustomReactionView.Motion.loop`).
    func show(_ key: String) {
        emoji.show(key, motion: .loop(step: 2))
        isAccessibilityElement = true
        accessibilityLabel = "Custom emoji"
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        emoji.frame = contentView.bounds.insetBy(dx: 2, dy: 2)
    }

    override var isHighlighted: Bool {
        didSet { contentView.alpha = isHighlighted ? 0.5 : 1 }
    }
}

private final class EmojiHeader: UICollectionReusableView {
    static let id = "CustomEmojiHeader"
    let title = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .secondaryLabel
        addSubview(title)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        title.frame = CGRect(x: 12, y: 4, width: bounds.width - 24, height: bounds.height - 6)
    }
}
