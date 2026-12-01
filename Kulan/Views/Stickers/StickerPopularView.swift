import UIKit

// ⛔ THE POPULAR TAB — owner 2026-12-01 ("add a new tab where the user sees the most popular custom
// stickers"; vsticker SPEC 4, 7.3).
//
// Only public stickers that passed review are listed (the server builds the lists). Layout, top down:
// a "Search stickers" field (opens the search sheet), the chips Top | Trending | New (the choice is
// remembered on this phone), then a 4-column grid whose first tile is "Make". 60 per page, the next
// page asked 15 tiles before the end, at most 5 pages (300). Pull down reloads. Offline it keeps the
// pages it had, with "Updated 2 h ago". Hidden makers, stickers I reported and removed ones drop
// out; ones already in my stickers move to the end of their page. Nothing is ever filled in by us:
// an empty list says so and offers the maker.

/// Pages already read, kept while the app runs, so reopening the panel shows them at once.
@MainActor
enum StickerPopularCache {
    struct ListState {
        var items: [PublicSticker] = []
        var nextPage = 0
        var ended = false
        var loadedAt: Date?
        var gen = 0
    }
    static var lists: [StickerService.PopularList: ListState] = [:]
}

final class StickerPopularView: UIView, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    var onSend: (Sticker) -> Void = { _ in }
    var onCreate: () -> Void = {}
    var onSearch: () -> Void = {}
    /// The panel hides its switch on a drag into the grid, as it does for the other tabs.
    var onScrolled: (UIScrollView) -> Void = { _ in }
    var flash: (String) -> Void = { _ in }
    /// Room under the last row for the panel's floating switch.
    var bottomRoom: CGFloat = 60 { didSet { setNeedsLayout() } }
    var scrollView: UIScrollView { grid }

    private enum M {
        static let side: CGFloat = 10, spacing: CGFloat = 12, columns: CGFloat = 4
        static let top: CGFloat = 8, fieldH: CGFloat = 36, chipH: CGFloat = 30, gap: CGFloat = 8
    }

    private let searchField = UIButton(type: .system)
    private var chips: [UIButton] = []
    private let statusLabel = UILabel()
    private let grid: UICollectionView
    private let refresh = UIRefreshControl()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let emptyLabel = UILabel()
    private let emptyButton = UIButton(type: .system)

    private static let listKey = "stickerPopular.list"
    private var list: StickerService.PopularList
    /// The person has picked a list on this phone; the young-catalog switch to New never overrides it.
    private var listChosen: Bool
    private var items: [PublicSticker] = []
    private var loading = false
    private var failed = false
    private var loadTask: Task<Void, Never>?
    private var loaded = false

    override init(frame: CGRect) {
        let layout = UICollectionViewFlowLayout()
        layout.minimumInteritemSpacing = M.spacing
        layout.minimumLineSpacing = M.spacing
        grid = UICollectionView(frame: .zero, collectionViewLayout: layout)
        let saved = UserDefaults.standard.string(forKey: StickerPopularView.listKey)
        list = saved.flatMap(StickerService.PopularList.init(rawValue:)) ?? .top
        listChosen = saved != nil
        super.init(frame: frame)
        backgroundColor = .clear

        var fc = UIButton.Configuration.glass()
        fc.cornerStyle = .fixed
        fc.background.cornerRadius = 10
        fc.image = UIImage(systemName: "magnifyingglass",
                           withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular))
        fc.imagePadding = 8
        fc.title = "Search stickers"
        fc.baseForegroundColor = .secondaryLabel
        fc.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
        fc.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in
            var a = a; a.font = .systemFont(ofSize: 16, weight: .regular); return a
        }
        searchField.configuration = fc
        searchField.contentHorizontalAlignment = .leading
        searchField.accessibilityLabel = "Search stickers"
        searchField.addAction(UIAction { [weak self] _ in self?.onSearch() }, for: .touchUpInside)
        addSubview(searchField)

        for (i, l) in StickerService.PopularList.allCases.enumerated() {
            let b = UIButton(type: .system)
            b.tag = i
            b.addAction(UIAction { [weak self] _ in self?.choose(l) }, for: .touchUpInside)
            addSubview(b)
            chips.append(b)
        }
        styleChips()

        statusLabel.font = .systemFont(ofSize: 12, weight: .regular)
        statusLabel.textColor = .secondaryLabel
        statusLabel.textAlignment = .right
        statusLabel.adjustsFontSizeToFitWidth = true
        statusLabel.minimumScaleFactor = 0.8
        addSubview(statusLabel)

        grid.backgroundColor = .clear
        grid.dataSource = self
        grid.delegate = self
        grid.alwaysBounceVertical = true
        grid.register(StickerTileCell.self, forCellWithReuseIdentifier: StickerTileCell.id)
        refresh.addAction(UIAction { [weak self] _ in self?.load(reset: true) }, for: .valueChanged)
        grid.refreshControl = refresh
        addSubview(grid)

        spinner.hidesWhenStopped = true
        addSubview(spinner)

        emptyLabel.font = .systemFont(ofSize: 15, weight: .regular)
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.textAlignment = .center
        emptyLabel.numberOfLines = 0
        emptyLabel.isHidden = true
        addSubview(emptyLabel)
        var ec = UIButton.Configuration.glass()
        ec.cornerStyle = .capsule
        ec.baseForegroundColor = .label
        emptyButton.configuration = ec
        emptyButton.isHidden = true
        emptyButton.addAction(UIAction { [weak self] _ in self?.emptyTapped() }, for: .touchUpInside)
        addSubview(emptyButton)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { loadTask?.cancel() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width, h = bounds.height
        searchField.frame = CGRect(x: M.side, y: M.top, width: w - 2 * M.side, height: M.fieldH)
        let chipY = searchField.frame.maxY + M.gap
        var x = M.side
        for b in chips {
            let size = b.sizeThatFits(CGSize(width: 200, height: M.chipH))
            let bw = max(64, ceil(size.width))
            b.frame = CGRect(x: x, y: chipY, width: bw, height: M.chipH)
            x += bw + 8
        }
        statusLabel.frame = CGRect(x: x, y: chipY, width: max(0, w - M.side - x), height: M.chipH)
        let gridTop = chipY + M.chipH + M.gap
        grid.frame = CGRect(x: 0, y: gridTop, width: w, height: max(0, h - gridTop))
        grid.contentInset.bottom = bottomRoom
        let side = tileSide
        let msgTop = gridTop + side + 20
        let msgW = w - 2 * 24
        let msgH = emptyLabel.sizeThatFits(CGSize(width: msgW, height: 200)).height
        emptyLabel.frame = CGRect(x: 24, y: msgTop, width: msgW, height: msgH)
        emptyButton.sizeToFit()
        let bw = max(160, emptyButton.bounds.width + 24)
        emptyButton.frame = CGRect(x: (w - bw) / 2, y: emptyLabel.frame.maxY + 12, width: bw, height: 36)
        spinner.center = CGPoint(x: w / 2, y: msgTop + 20)
        if lastWidth != w { lastWidth = w; grid.collectionViewLayout.invalidateLayout() }
    }
    private var lastWidth: CGFloat = 0

    private var tileSide: CGFloat {
        let w = grid.bounds.width > 0 ? grid.bounds.width : bounds.width
        return floor(max(40, (w - 2 * M.side - (M.columns - 1) * M.spacing) / M.columns))
    }

    /// The tab was opened: first fill from the cache, then the network if the cache is old or empty.
    func loadIfNeeded() {
        let cached = StickerPopularCache.lists[list]
        if !loaded || cached == nil { apply() }
        loaded = true
        guard !loading else { return }   // the tab and the panel's arrival both ask; one call
        let stale = cached?.loadedAt.map { Date().timeIntervalSince($0) > 10 * 60 } ?? true
        if cached == nil || cached?.items.isEmpty == true || stale { load(reset: true) }
    }

    /// A choice in the long-press menu changed something (saved, hidden, reported): redraw.
    func refreshShown() { apply() }

    // MARK: Lists

    private func choose(_ l: StickerService.PopularList) {
        guard l != list else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        list = l
        listChosen = true
        UserDefaults.standard.set(l.rawValue, forKey: Self.listKey)
        styleChips()
        loadTask?.cancel()
        loading = false
        failed = false
        grid.setContentOffset(CGPoint(x: 0, y: -grid.adjustedContentInset.top), animated: false)
        apply()
        loadIfNeeded()
    }

    private func styleChips() {
        let names: [StickerService.PopularList: String] = [.top: "Top", .trend: "Trending", .new: "New"]
        for (i, l) in StickerService.PopularList.allCases.enumerated() where chips.indices.contains(i) {
            let on = l == list
            var c = on ? UIButton.Configuration.filled() : UIButton.Configuration.glass()
            c.cornerStyle = .capsule
            c.title = names[l] ?? ""
            if on { c.baseBackgroundColor = UIColor.fariinAction }
            c.baseForegroundColor = on ? UIColor.onFariinAction : UIColor.label
            c.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14)
            c.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in
                var a = a; a.font = .systemFont(ofSize: 14, weight: on ? .semibold : .regular); return a
            }
            chips[i].configuration = c
            chips[i].accessibilityTraits = on ? [.button, .selected] : .button
        }
        setNeedsLayout()
    }

    private func load(reset: Bool) {
        if reset { loadTask?.cancel(); loading = false }
        guard !loading else { return }
        let cur = StickerPopularCache.lists[list] ?? StickerPopularCache.ListState()
        let page = reset ? 0 : cur.nextPage
        guard reset || (!cur.ended && page <= 4) else { refresh.endRefreshing(); return }
        loading = true
        if items.isEmpty { spinner.startAnimating(); emptyLabel.isHidden = true; emptyButton.isHidden = true }
        let l = list
        loadTask = Task { @MainActor [weak self] in
            var result: StickerService.PopularPage?
            do { result = try await StickerService.popular(l, page: page) } catch { result = nil }
            guard let self, !Task.isCancelled else { return }
            self.finish(l, page: page, result)
        }
    }

    private func finish(_ l: StickerService.PopularList, page: Int, _ result: StickerService.PopularPage?) {
        loading = false
        refresh.endRefreshing()
        spinner.stopAnimating()
        guard let result else {
            failed = true   // a network error never clears what is shown
            if l == list { apply() }
            return
        }
        failed = false
        var st = StickerPopularCache.lists[l] ?? StickerPopularCache.ListState()
        if page == 0 { st.items = [] }
        let seen = Set(st.items.map(\.sha))
        st.items += result.items.filter { !seen.contains($0.sha) }
        st.nextPage = page + 1
        st.ended = result.items.isEmpty || page >= 4
        st.loadedAt = Date()
        st.gen = result.gen
        StickerPopularCache.lists[l] = st
        // A young catalog (SPEC 4 cold start): fewer than 60 in Top and no list picked yet: New first.
        if l == .top, page == 0, !listChosen, result.items.count < 60, list == .top {
            listChosen = true
            list = .new
            styleChips()
            apply()
            loadIfNeeded()
            return
        }
        if l == list { apply() }
        if page == 0 {
            StickerMediaCache.shared.prefetch(st.items.prefix(40).map(\.sticker),
                                              pixels: tileSide * min(UIScreen.main.scale, 2))
        }
    }

    /// The list as shown: dropped ones out, ones I already keep moved to the end of the page.
    private func apply() {
        let all = StickerPopularCache.lists[list]?.items ?? []
        let mineIds = Set(StickerStore.shared.favorites.map(\.id))
        var out: [PublicSticker] = []
        var page: [PublicSticker] = []
        func flushPage() {
            out += page.filter { !mineIds.contains($0.sticker.id) } + page.filter { mineIds.contains($0.sticker.id) }
            page = []
        }
        for (i, p) in all.enumerated() {
            if i > 0, i % 60 == 0 { flushPage() }
            if !StickerTileActions.isDropped(p.sha) { page.append(p) }
        }
        flushPage()
        items = out
        grid.reloadData()
        updateChrome()
    }

    private func updateChrome() {
        let st = StickerPopularCache.lists[list]
        if failed, let at = st?.loadedAt, !items.isEmpty {
            statusLabel.text = "Updated " + Self.ago(at)
        } else {
            statusLabel.text = nil
        }
        let empty = items.isEmpty && !loading
        emptyLabel.isHidden = !empty
        emptyButton.isHidden = !empty
        if empty {
            if failed {
                emptyLabel.text = "You're offline. Popular stickers show here when you're back online."
                emptyButton.configuration?.title = "Try again"
            } else {
                emptyLabel.text = "No shared stickers yet. Make one and turn on Share to Popular."
                emptyButton.configuration?.title = "Make a sticker"
            }
        }
        setNeedsLayout()
    }

    private func emptyTapped() {
        if failed { load(reset: true) } else { onCreate() }
    }

    private static func ago(_ d: Date) -> String {
        let s = max(0, Date().timeIntervalSince(d))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(Int(s / 60)) min ago" }
        if s < 86400 { return "\(Int(s / 3600)) h ago" }
        return "\(Int(s / 86400)) d ago"
    }

    private func send(_ s: Sticker) {
        if StickerRemovedWatch.isRemoved(s) {
            flash("This sticker is not available.")
            return
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onSend(s)
    }

    // MARK: Grid

    func numberOfSections(in cv: UICollectionView) -> Int { 1 }

    func collectionView(_ cv: UICollectionView, numberOfItemsInSection s: Int) -> Int { items.count + 1 }

    private func sticker(at ip: IndexPath) -> Sticker? {
        let i = ip.item - 1
        return items.indices.contains(i) ? items[i].sticker : nil
    }

    func collectionView(_ cv: UICollectionView, layout: UICollectionViewLayout,
                        sizeForItemAt ip: IndexPath) -> CGSize {
        CGSize(width: tileSide, height: tileSide)
    }

    func collectionView(_ cv: UICollectionView, layout: UICollectionViewLayout,
                        insetForSectionAt s: Int) -> UIEdgeInsets {
        UIEdgeInsets(top: 0, left: M.side, bottom: 8, right: M.side)
    }

    func collectionView(_ cv: UICollectionView, cellForItemAt ip: IndexPath) -> UICollectionViewCell {
        let c = cv.dequeueReusableCell(withReuseIdentifier: StickerTileCell.id, for: ip) as! StickerTileCell
        if ip.item == 0 {
            c.showMake()
        } else if let s = sticker(at: ip) {
            c.show(s, pixelSize: Int(tileSide * min(UIScreen.main.scale, 2)))
        }
        return c
    }

    func collectionView(_ cv: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt ip: IndexPath) {
        (cell as? StickerTileCell)?.willShow()
        if ip.item >= items.count - 15, !items.isEmpty { load(reset: false) }
    }

    func collectionView(_ cv: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt ip: IndexPath) {
        (cell as? StickerTileCell)?.didHide()
    }

    func collectionView(_ cv: UICollectionView, didSelectItemAt ip: IndexPath) {
        cv.deselectItem(at: ip, animated: false)
        if ip.item == 0 { onCreate(); return }
        if let s = sticker(at: ip) { send(s) }
    }

    func collectionView(_ cv: UICollectionView, contextMenuConfigurationForItemsAt ips: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard let ip = ips.first, let s = sticker(at: ip) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: {
            MainActor.assumeIsolated { StickerPreviewController(sticker: s) }
        }) { [weak self] _ in
            MainActor.assumeIsolated {
                StickerTileActions.menu(for: s, hooks: StickerMenuHooks(
                    send: { self?.send(s) },
                    changed: { self?.refreshShown() },
                    flash: { self?.flash($0) }))
            }
        }
    }

    // MARK: Scrolling (the playback budget holds frames during a fast fling)

    func scrollViewDidScroll(_ sv: UIScrollView) {
        VideoStickerEngine.shared.noteScroll(sv)
        onScrolled(sv)
    }

    func scrollViewDidEndDecelerating(_ sv: UIScrollView) {
        VideoStickerEngine.shared.noteScrollEnded()
    }

    func scrollViewDidEndDragging(_ sv: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { VideoStickerEngine.shared.noteScrollEnded() }
    }
}
