import UIKit
import ImageIO

// ⛔ GIFs INSIDE THE PANEL — owner 2026-10-17: "when I tap the GIFs tab don't open a sheet, show me the
// GIFs". Trending GIFs in the keyboard's own space; a GIF animates only while its cell is on screen,
// through Core Animation (CGAnimateImageDataWithBlock), never a SwiftUI repeat.
// ⛔ GIF SEARCH IN PLACE — owner 2026-10-18 (first built 2026-10-17 in 5775aae8, reverted, asked for
// again): tapping "Search GIFs" grows this same GIF/Sticker sheet to full screen without dropping the
// keyboard or opening another sheet; X shrinks it back to the panel's own height. The search field
// lives here; `StickerKeyboardView` moves the sheet, see `expandForGifSearch`.
// ⛔ RECENT AND FAVORITES — owner 2026-10-18: a small strip under the search bar like the sticker
// side's (his clock and star icons), then Trending. Recent = GIFs I sent (`GifRecents`), Favorites =
// held a GIF and picked Add to Favorites (`GifFavorites`). Both local to this phone and account.

final class PanelGifGrid: UIView, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UITextFieldDelegate {
    var onSend: (GiphyService.Gif) -> Void = { _ in }
    /// Long-press "Add Caption" (2026-11-21): the host opens the caption screen for this GIF.
    var onCaption: (GiphyService.Gif) -> Void = { _ in }
    var onSearch: () -> Void = {}
    var onCancelSearch: () -> Void = {}
    var onSearchFieldEnded: () -> Void = {}
    /// A drag or fling moved the GIFs: the panel decides whether its bars hide, as for stickers.
    var onScrolled: (UIScrollView) -> Void = { _ in }
    /// Scrolled into the GIFs (owner 2026-11-01): the shelves are out of the way, the GIFs take the room.
    var barHidden = false { didSet { if oldValue != barHidden { setNeedsLayout() } } }
    /// Room under the last row for the panel's floating GIFs | Stickers switch (or the keyboard while searching).
    var bottomRoom: CGFloat = 0 { didSet { if oldValue != bottomRoom { setNeedsLayout() } } }

    private enum Shelf: Int {
        case recent, favorites, trending, happy, love, sad, party, thumbsUp
        /// What a mood shelf asks GIPHY for ("" for the three that are not a search).
        var term: String {
            switch self {
            case .recent, .favorites, .trending: return ""
            case .happy: return "happy"
            case .love: return "love"
            case .sad: return "sad"
            case .party: return "party"
            case .thumbsUp: return "thumbs up"
            }
        }
    }
    private var shelf: Shelf = .trending
    // ⛔ NO "Powered by GIPHY" LINE UNDER THE GRID — owner 2026-11-15. GIPHY's attribution lives in
    // the search instead: the field reads "Search GIPHY", and the panel's round search button at
    // rest carries a tiny "GIPHY" mark (StickerKeyboardView). The grid reserves no footer room.
    /// Each mood's GIFs once fetched, for this panel's life.
    private var moodGifs: [Shelf: [GiphyService.Gif]] = [:]
    private var moodTask: Task<Void, Never>?

    /// THE SHELVES ARE A GLASS BAR AT THE FOOT (owner 2026-10-31): the panel's search and the
    /// GIFs | Stickers switch sit on its top row, so this grid keeps no row of its own at rest; its
    /// Recent / Favorites / Trending / moods ride a glass capsule at the foot, the way the sticker
    /// packs do on the other tab.
    var barAtFoot = false {
        didSet { if oldValue != barAtFoot { buildStrip(); setNeedsLayout() } }
    }
    /// Where the foot bar's bottom sits above the panel's edge (the panel's own foot gap).
    var footGap: CGFloat = 8 { didSet { if oldValue != footGap { setNeedsLayout() } } }
    private let stripGlass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private var stripCellSize: CGFloat = 28

    private var gifs: [GiphyService.Gif] = []
    private var trendingGifs: [GiphyService.Gif] = []
    private var loaded = false
    private(set) var searching = false
    private var searchTask: Task<Void, Never>?
    /// True once a typed search has come back, so an empty grid reads "nothing found", not "loading".
    private var searchAnswered = false

    private let search = UIButton(type: .system)
    private let searchPill = UIView()
    private let searchIcon = UIImageView(image: UIImage(systemName: "magnifyingglass"))
    let searchField = UITextField()
    private let cancelButton = OutsetHitButton(type: .system)
    private let strip = UIView()
    private var stripButtons: [UIButton] = []
    private let stripHighlight = UIView()
    private let emptyLabel = UILabel()
    private let grid: UICollectionView
    /// The GIF grid, for the panel's drag-to-grow rule (a grid hands the drag over only at its top).
    var scrollView: UIScrollView { grid }

    // The sticker strip's numbers (StickerKeyboardView.M): 40 pt cells, 4 apart, a 44 pt row.
    private enum M {
        static let barY: CGFloat = 4, barH: CGFloat = 36
        /// The open search field and its X (system size). The resting row stays 36 tall.
        static let searchH: CGFloat = 44
        /// The resting Search pill's share of the row; the shelf icons sit after it (owner 2026-10-18).
        static let restPillShare: CGFloat = 0.36, restPillMin: CGFloat = 120
        static let stripH: CGFloat = 34, stripCell: CGFloat = 28, stripSpacing: CGFloat = 8, side: CGFloat = 10
    }

    override init(frame: CGRect) {
        let layout = UICollectionViewFlowLayout()
        layout.minimumInteritemSpacing = 2
        layout.minimumLineSpacing = 2
        grid = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(frame: frame)
        var cfg = UIButton.Configuration.gray()
        cfg.title = "Search"
        cfg.image = UIImage(systemName: "magnifyingglass")
        cfg.imagePadding = 6
        cfg.cornerStyle = .capsule
        cfg.baseForegroundColor = .secondaryLabel
        search.configuration = cfg
        search.addAction(UIAction { [weak self] _ in self?.onSearch() }, for: .touchUpInside)
        addSubview(search)

        // ⛔ SEARCHING: LIQUID GLASS, APPLE SIZE — owner 2026-10-18 (build 969): the open search field
        // and its X in glass, the system's 44 pt, as the reference app's full-screen GIF search has them.
        searchPill.backgroundColor = .clear
        searchPill.layer.cornerRadius = M.searchH / 2
        searchPill.layer.cornerCurve = .continuous
        searchPill.clipsToBounds = true
        let pillGlass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
        pillGlass.isUserInteractionEnabled = false
        pillGlass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        searchPill.addSubview(pillGlass)
        searchPill.alpha = 0
        searchPill.isUserInteractionEnabled = false
        searchIcon.tintColor = .secondaryLabel
        searchIcon.contentMode = .scaleAspectFit
        searchPill.addSubview(searchIcon)

        searchField.font = .systemFont(ofSize: 16)
        searchField.textColor = .label
        searchField.tintColor = .label
        searchField.attributedPlaceholder = NSAttributedString(
            string: "Search GIPHY",
            attributes: [.foregroundColor: UIColor.secondaryLabel]
        )
        searchField.returnKeyType = .search
        searchField.clearButtonMode = .whileEditing
        searchField.autocorrectionType = .no
        searchField.autocapitalizationType = .none
        searchField.delegate = self
        searchField.addTarget(self, action: #selector(searchTextChanged), for: .editingChanged)
        searchPill.addSubview(searchField)
        addSubview(searchPill)

        var xCfg = UIButton.Configuration.glass()
        xCfg.cornerStyle = .capsule
        xCfg.contentInsets = .zero
        xCfg.image = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold))
        xCfg.baseForegroundColor = .label
        cancelButton.configuration = xCfg
        cancelButton.hitOutset = UIEdgeInsets(top: 8, left: 6, bottom: 8, right: 10)
        cancelButton.accessibilityLabel = "Cancel search"
        cancelButton.alpha = 0
        cancelButton.transform = CGAffineTransform(scaleX: 0.8, y: 0.8)
        cancelButton.addAction(UIAction { [weak self] _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            self?.onCancelSearch()
        }, for: .touchUpInside)
        addSubview(cancelButton)

        stripGlass.clipsToBounds = true
        stripGlass.isUserInteractionEnabled = false
        stripGlass.alpha = 0
        addSubview(stripGlass)
        buildStrip()
        addSubview(strip)

        grid.backgroundColor = .clear
        grid.dataSource = self
        grid.delegate = self
        grid.alwaysBounceVertical = true
        grid.register(GifCell.self, forCellWithReuseIdentifier: GifCell.id)
        addSubview(grid)

        emptyLabel.font = .systemFont(ofSize: 15)
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.textAlignment = .center
        emptyLabel.numberOfLines = 0
        emptyLabel.isHidden = true
        emptyLabel.isUserInteractionEnabled = false
        addSubview(emptyLabel)
    }
    required init?(coder: NSCoder) { fatalError() }

    private var lastGridWidth: CGFloat = 0

    func scrollViewDidScroll(_ sv: UIScrollView) {
        guard sv === grid else { return }
        onScrolled(sv)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let gridTop: CGFloat
        // ⛔ ONE ROW AT REST — owner 2026-10-18, his screenshot: a short "Search" pill on the left and
        // the Recent / Favorites / Trending icons beside it, then the GIFs. Searching, the field and
        // its X take the whole row (glass, 44 pt) and the icons step aside.
        let restPillW = min(w - 20, max(M.restPillMin, (w * M.restPillShare).rounded()))
        let rowY = M.barY
        let rowH = max(M.barH, M.stripH)
        if searching {
            let barY: CGFloat = 8
            let xSize = M.searchH
            let gap: CGFloat = 8
            let pillW = max(0, w - 20 - xSize - gap)
            search.frame = CGRect(x: 10, y: barY, width: pillW, height: M.searchH)
            search.alpha = 0
            searchPill.frame = CGRect(x: 10, y: barY, width: pillW, height: M.searchH)
            searchPill.alpha = 1
            cancelButton.bounds = CGRect(x: 0, y: 0, width: xSize, height: xSize)
            cancelButton.center = CGPoint(x: w - 10 - xSize / 2, y: barY + M.searchH / 2)
            cancelButton.alpha = 1
            cancelButton.transform = .identity
            strip.frame = CGRect(x: 10 + restPillW, y: rowY + (rowH - M.stripH) / 2, width: max(0, w - restPillW - 10), height: M.stripH)
            strip.alpha = 0
            gridTop = barY + M.searchH + 8
        } else if barAtFoot {
            // No top row: the panel's own row above holds search. The shelves float at the foot.
            search.frame = CGRect(x: 10, y: rowY, width: restPillW, height: M.barH)
            search.alpha = 0
            searchPill.frame = search.frame
            searchPill.alpha = 0
            cancelButton.alpha = 0
            let pad: CGFloat = 6
            let n = CGFloat(stripButtons.count)
            let room = w - 2 * M.side - 2 * pad
            stripCellSize = min(M.stripCell, floor((room - (n - 1) * M.stripSpacing) / max(n, 1)))
            let barW = n * stripCellSize + (n - 1) * M.stripSpacing + 2 * pad
            // At the top (owner 2026-10-31); the panel's GIFs | Stickers switch floats at the foot.
            let barTop = barHidden ? -(M.barY + M.stripH) : M.barY
            let bar = CGRect(x: (w - barW) / 2, y: barTop, width: barW, height: M.stripH)
            stripGlass.frame = bar
            stripGlass.layer.cornerRadius = M.stripH / 2
            strip.frame = bar.insetBy(dx: pad, dy: 0)
            strip.alpha = barHidden ? 0 : 1
            gridTop = barHidden ? 0 : M.barY + M.stripH + 6
            // Over the grid, which was added after them.
            bringSubviewToFront(stripGlass)
            bringSubviewToFront(strip)
        } else {
            search.frame = CGRect(x: 10, y: rowY + (rowH - M.barH) / 2, width: restPillW, height: M.barH)
            search.alpha = 1
            searchPill.frame = search.frame
            searchPill.alpha = 0
            cancelButton.bounds = CGRect(x: 0, y: 0, width: M.searchH, height: M.searchH)
            cancelButton.center = CGPoint(x: w - 10 + M.searchH / 2, y: rowY + rowH / 2)
            cancelButton.alpha = 0
            cancelButton.transform = CGAffineTransform(scaleX: 0.8, y: 0.8)
            strip.frame = CGRect(x: 10 + restPillW + 8, y: rowY + (rowH - M.stripH) / 2,
                                 width: max(0, w - restPillW - 28), height: M.stripH)
            strip.alpha = 1
            gridTop = rowY + rowH + 4
        }
        if !barAtFoot || searching { stripCellSize = M.stripCell }
        // No glass behind the top bar (owner 2026-10-31).
        stripGlass.alpha = 0
        strip.isUserInteractionEnabled = !searching
        search.isUserInteractionEnabled = !searching && !barAtFoot
        layoutStrip()
        let ph = searchPill.bounds.height
        // The glass is sized here, not by autoresizing from a zero-size start (the sticker X lesson).
        for case let g as UIVisualEffectView in searchPill.subviews { g.frame = searchPill.bounds }
        searchIcon.frame = CGRect(x: 14, y: (ph - 18) / 2, width: 18, height: 18)
        searchField.frame = CGRect(x: 40, y: 0, width: max(0, searchPill.bounds.width - 48), height: ph)
        grid.frame = CGRect(x: 0, y: gridTop, width: w, height: max(0, bounds.height - gridTop))
        let footInset = barAtFoot && !searching
            ? footGap + bottomRoom
            : max(safeAreaInsets.bottom, 8) + bottomRoom
        grid.contentInset.bottom = footInset
        emptyLabel.frame = CGRect(x: 32, y: gridTop + 28, width: max(0, w - 64), height: 60)
        if lastGridWidth != w {
            lastGridWidth = w
            grid.collectionViewLayout.invalidateLayout()
        }
    }

    // MARK: Recent / Favorites / Trending strip

    private func buildStrip() {
        for b in stripButtons { b.removeFromSuperview() }
        stripButtons = []
        stripHighlight.backgroundColor = UIColor.label.withAlphaComponent(0.1)
        stripHighlight.layer.cornerRadius = 9
        stripHighlight.layer.cornerCurve = .continuous
        stripHighlight.isUserInteractionEnabled = false
        strip.addSubview(stripHighlight)
        let items: [(Shelf, UIImage?, String)] = [
            // His icons (owner 2026-10-18), the same two the sticker strip uses.
            (.recent, UIImage(named: "ic_clock_outline")?.stripIcon(), "Recent GIFs"),
            (.favorites, UIImage(named: "ic_star_outline")?.stripIcon(), "Favorite GIFs"),
            // No asset of his for this one; the flame is what the GIF picker's Trending row already uses.
            (.trending, UIImage(systemName: "flame", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)), "Trending GIFs"),
        ]
        // The moods the GIF sheet's bar already offers (owner 2026-10-31), only on the foot bar.
        let moods: [(Shelf, String, String)] = barAtFoot ? [
            (.happy, "face.smiling", "Happy GIFs"), (.love, "heart", "Love GIFs"), (.sad, "cloud.rain", "Sad GIFs"),
            (.party, "party.popper", "Party GIFs"), (.thumbsUp, "hand.thumbsup", "Thumbs Up GIFs"),
        ] : []
        let moodItems: [(Shelf, UIImage?, String)] = moods.map { m in
            (m.0, UIImage(systemName: m.1, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)), m.2)
        }
        for (s, img, label) in items + moodItems {
            let b = UIButton(type: .system)
            b.tag = s.rawValue
            b.tintColor = .secondaryLabel
            b.setImage(img, for: .normal)
            b.accessibilityLabel = label
            b.layer.cornerRadius = 10
            b.addTarget(self, action: #selector(stripTapped(_:)), for: .touchUpInside)
            strip.addSubview(b)
            stripButtons.append(b)
        }
    }

    private func layoutStrip() {
        var x: CGFloat = 0
        let cell = stripCellSize
        let y = (M.stripH - cell) / 2
        for b in stripButtons {
            b.frame = CGRect(x: x, y: y, width: cell, height: cell)
            x += cell + M.stripSpacing
        }
        if let b = stripButtons.first(where: { $0.tag == shelf.rawValue }) {
            stripHighlight.frame = b.frame
        }
        for b in stripButtons { b.tintColor = b.tag == shelf.rawValue ? .label : .secondaryLabel }
    }

    @objc private func stripTapped(_ b: UIButton) {
        guard let s = Shelf(rawValue: b.tag), s != shelf else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        shelf = s
        setNeedsLayout()   // the GIPHY credit shows or hides with the shelf
        UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.layoutStrip()
        }
        showShelf(animated: true)
        grid.setContentOffset(CGPoint(x: 0, y: -grid.adjustedContentInset.top), animated: false)
    }

    /// The chosen shelf's GIFs into the grid. Not while a typed search is on screen.
    /// `animated` (a shelf tapped in the bar): the grid and the empty line cross-fade, and a mood
    /// shelf not fetched yet keeps the shelf that was showing until its GIFs land, then fades to them,
    /// instead of going blank and filling at once.
    private func showShelf(animated: Bool = false) {
        guard !hasQuery else { return }
        switch shelf {
        case .recent: gifs = GifRecents.all()
        case .favorites: gifs = GifFavorites.all()
        case .trending: gifs = trendingGifs
        default:
            moodTask?.cancel()
            if let cached = moodGifs[shelf] {
                gifs = cached
            } else {
                let s = shelf
                moodTask = Task { @MainActor [weak self] in
                    let list = await GiphyService.shared.search(s.term)
                    guard !Task.isCancelled, let self else { return }
                    self.moodGifs[s] = list
                    guard self.shelf == s, !self.hasQuery, !self.searching else { return }
                    self.gifs = list
                    self.swapGrid(animated: true)
                }
                // Not on screen, or no shelf worth keeping: blank as before.
                if !(animated && window != nil && !gifs.isEmpty) {
                    gifs = []
                    swapGrid(animated: false)
                }
                return
            }
        }
        swapGrid(animated: animated)
    }

    /// Reload the grid and the empty line; with `animated`, as one 0.2 s cross-fade (opacity only,
    /// so the same with Reduce Motion). Never while the panel is off screen.
    private func swapGrid(animated: Bool) {
        guard animated, window != nil else {
            grid.reloadData()
            updateEmpty()
            return
        }
        UIView.transition(with: grid, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.grid.reloadData()
            self.grid.layoutIfNeeded()
        }
        UIView.transition(with: emptyLabel, duration: 0.2, options: [.transitionCrossDissolve]) {
            self.updateEmpty()
        }
    }

    /// The panel came back on screen: a GIF sent or favorited elsewhere since shows now.
    func refreshLocalShelf() {
        guard shelf == .recent || shelf == .favorites, !searching else { return }
        showShelf()
    }

    private var hasQuery: Bool {
        !(searchField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func updateEmpty() {
        let text: String?
        if !gifs.isEmpty { text = nil }
        else if hasQuery { text = searchAnswered ? "Nothing found. Try another word." : nil }
        else if searching { text = nil }   // trending still on its way
        else {
            switch shelf {
            case .recent: text = "GIFs you send will show up here."
            case .favorites: text = "Hold a GIF and tap Add to Favorites to keep it here."
            default: text = nil
            }
        }
        emptyLabel.text = text
        emptyLabel.isHidden = text == nil
    }

    // MARK: Search

    func setSearching(_ on: Bool) {
        guard searching != on else { return }
        searching = on
        searchPill.isUserInteractionEnabled = on
        search.isUserInteractionEnabled = !on
        if on {
            // The search page opens on Trending, whatever shelf the panel showed.
            if !hasQuery { gifs = trendingGifs; grid.reloadData() }
        } else {
            searchTask?.cancel()
            searchTask = nil
            searchAnswered = false
            searchField.text = ""
            showShelf()
        }
        updateEmpty()
        setNeedsLayout()
    }

    func focusSearchField() {
        _ = searchField.becomeFirstResponder()
    }

    @objc private func searchTextChanged() {
        searchTask?.cancel()
        searchAnswered = false
        let q = (searchField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty {
            gifs = trendingGifs
            grid.reloadData()
            updateEmpty()
            return
        }
        updateEmpty()
        searchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let self else { return }
            let cur = (self.searchField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard cur == q else { return }
            let list = await GiphyService.shared.search(q)
            guard !Task.isCancelled else { return }
            let after = (self.searchField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard after == q else { return }
            self.showResults(list)
        }
    }

    private func showResults(_ list: [GiphyService.Gif]) {
        searchAnswered = true
        gifs = list
        grid.reloadData()
        grid.setContentOffset(CGPoint(x: 0, y: -grid.adjustedContentInset.top), animated: false)
        updateEmpty()
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        searchTask?.cancel()
        let q = (textField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        searchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let list = await GiphyService.shared.search(q)
            guard !Task.isCancelled else { return }
            self.showResults(list)
        }
        return true
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        if searching { onSearchFieldEnded() }
    }

    /// First showing: fetch trending once.
    @MainActor func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if trendingGifs.isEmpty, !GifPickerView.trendingCache.isEmpty {
            trendingGifs = GifPickerView.trendingCache
            if shelf == .trending || searching { showTrendingIfIdle() }
        }
        Task { @MainActor [weak self] in
            let list = await GiphyService.shared.search("")
            guard let self, !list.isEmpty else { return }
            self.trendingGifs = list
            GifPickerView.trendingCache = list
            self.showTrendingIfIdle()
        }
    }

    private func showTrendingIfIdle() {
        guard !hasQuery, shelf == .trending || searching else { return }
        gifs = trendingGifs
        grid.reloadData()
        updateEmpty()
    }

    func collectionView(_ cv: UICollectionView, numberOfItemsInSection s: Int) -> Int { gifs.count }

    func collectionView(_ cv: UICollectionView, layout: UICollectionViewLayout, sizeForItemAt ip: IndexPath) -> CGSize {
        let w = floor((cv.bounds.width - 2 * 2) / 3)   // edge to edge, 2pt gaps, as the reference panel
        return CGSize(width: w, height: w)
    }

    func collectionView(_ cv: UICollectionView, layout: UICollectionViewLayout, insetForSectionAt s: Int) -> UIEdgeInsets {
        UIEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
    }

    func collectionView(_ cv: UICollectionView, cellForItemAt ip: IndexPath) -> UICollectionViewCell {
        let c = cv.dequeueReusableCell(withReuseIdentifier: GifCell.id, for: ip) as! GifCell
        c.load(gifs[ip.item].url)
        return c
    }

    func collectionView(_ cv: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt ip: IndexPath) {
        (cell as? GifCell)?.setPlaying(true)
    }

    func collectionView(_ cv: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt ip: IndexPath) {
        (cell as? GifCell)?.setPlaying(false)
    }

    func collectionView(_ cv: UICollectionView, didSelectItemAt ip: IndexPath) {
        guard gifs.indices.contains(ip.item) else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let gif = gifs[ip.item]
        GifRecents.note(gif)
        onSend(gif)
        if searching { onCancelSearch() }
    }

    /// Long press (2026-11-21): the GIF large and playing over the menu, then Send, Add Caption,
    /// Add to / Remove from Favorites, and Remove from Recent on the Recent shelf.
    func collectionView(_ cv: UICollectionView, contextMenuConfigurationForItemsAt ips: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard let ip = ips.first, gifs.indices.contains(ip.item) else { return nil }
        let g = gifs[ip.item]
        let onRecent = shelf == .recent && !hasQuery && !searching
        return UIContextMenuConfiguration(identifier: nil, previewProvider: {
            MainActor.assumeIsolated { GifMenuPreview(g) }
        }) { _ in
            MainActor.assumeIsolated {
                var items: [UIMenuElement] = []
                items.append(UIAction(title: "Send", image: UIImage(systemName: "paperplane")) { [weak self] _ in
                    guard let self else { return }
                    GifRecents.note(g)
                    self.onSend(g)
                    if self.searching { self.onCancelSearch() }
                })
                items.append(UIAction(title: "Add Caption", image: UIImage(systemName: "text.below.photo")) { [weak self] _ in
                    guard let self else { return }
                    self.onCaption(g)
                    if self.searching { self.onCancelSearch() }
                })
                if GifFavorites.contains(g.url) {
                    items.append(UIAction(title: "Remove from Favorites", image: UIImage(systemName: "star.slash")) { [weak self] _ in
                        GifFavorites.remove(g.url); self?.refreshAfterEdit()
                    })
                } else {
                    items.append(UIAction(title: "Add to Favorites", image: UIImage(systemName: "star")) { [weak self] _ in
                        GifFavorites.add(g); self?.refreshAfterEdit()
                    })
                }
                if onRecent {
                    items.append(UIAction(title: "Remove from Recent", image: UIImage(systemName: "clock.badge.xmark"),
                                          attributes: .destructive) { [weak self] _ in
                        GifRecents.forget(g.url); self?.refreshAfterEdit()
                    })
                }
                return UIMenu(children: items)
            }
        }
    }

    /// Redraw only when the list just edited is the one on screen; Trending and results stay put.
    /// The removed GIF fades out and the later tiles slide back one place (a batch delete); Reduce
    /// Motion, or a grid not in step with `gifs`, gets a cross-fade instead.
    private func refreshAfterEdit() {
        guard !hasQuery, !searching, shelf == .recent || shelf == .favorites else { return }
        let old = gifs.map(\.url)
        guard window != nil, !UIAccessibility.isReduceMotionEnabled,
              grid.numberOfSections == 1, grid.numberOfItems(inSection: 0) == old.count
        else { showShelf(animated: window != nil); return }
        gifs = shelf == .recent ? GifRecents.all() : GifFavorites.all()
        let changes = gifs.map(\.url).difference(from: old)
        guard !changes.isEmpty else { return }
        grid.performBatchUpdates {
            for change in changes {
                switch change {
                case .remove(let at, _, _): self.grid.deleteItems(at: [IndexPath(item: at, section: 0)])
                case .insert(let at, _, _): self.grid.insertItems(at: [IndexPath(item: at, section: 0)])
                }
            }
        }
        UIView.transition(with: emptyLabel, duration: 0.2, options: [.transitionCrossDissolve]) {
            self.updateEmpty()
        }
    }
}

extension UIImage {
    /// A top-bar icon at the bars' size: the reference panel's 22 pt in a 28 pt cell, 8 pt apart
    /// (owner 2026-11-01: "like" it, read from its source).
    /// His icon files draw at their own size, so they are redrawn to fit.
    func stripIcon(side: CGFloat = 22) -> UIImage {
        let scale = side / max(size.width, size.height)
        let box = CGSize(width: size.width * scale, height: size.height * scale)
        return UIGraphicsImageRenderer(size: box).image { _ in draw(in: CGRect(origin: .zero, size: box)) }
            .withRenderingMode(.alwaysTemplate)
    }
}

private final class GifCell: UICollectionViewCell {
    static let id = "PanelGifCell"
    private let art = CALayer()
    private var url: String?
    private var data: Data?
    private var playing = false
    private var generation = 0     // playback
    private var loadToken = 0      // which url a finished download belongs to

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = UIColor.secondarySystemFill
        contentView.layer.cornerRadius = 0
        contentView.layer.masksToBounds = true
        art.contentsGravity = .resizeAspectFill
        contentView.layer.addSublayer(art)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        art.frame = contentView.bounds
        CATransaction.commit()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        generation += 1
        loadToken += 1
        playing = false
        url = nil; data = nil
        art.contents = nil
    }

    func load(_ u: String) {
        url = u
        let token = loadToken
        guard let link = URL(string: u) else { return }
        Task { @MainActor [weak self] in
            // URLCache (1 GB disk, set at launch) keeps these between openings.
            guard let (d, _) = try? await URLSession.shared.data(from: link) else { return }
            guard let self, self.loadToken == token else { return }
            self.data = d
            if let src = CGImageSourceCreateWithData(d as CFData, nil),
               let first = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                self.art.contents = first
            }
            if self.playing { self.playing = false; self.setPlaying(true) }
        }
    }

    func setPlaying(_ on: Bool) {
        guard on != playing else { return }
        playing = on
        if !on { generation += 1; return }
        guard let d = data else { return }
        let gen = generation
        CGAnimateImageDataWithBlock(d as CFData, nil) { [weak self] _, image, stop in
            guard let self, self.generation == gen, self.playing else { stop.pointee = true; return }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            self.art.contents = image
            CATransaction.commit()
        }
    }
}
