import UIKit

// ⛔ STICKER SEARCH — owner 2026-12-01 ("a search bar so users can search any sticker they want,
// as powerful as" the short-video app's; vsticker SPEC 5.3, 7.3).
//
// The search field in the Stickers and Popular tabs opens this tall sheet with the system keyboard
// up, the way the panel's GIF search opens the GIF sheet (owner 2026-10-31): a text field inside the
// panel cannot take keys, since the panel IS the keyboard. Closing the sheet leaves the keys down.
//
// • Empty field: recent searches (8, tap to run, x to forget), category chips (tap runs the search
//   with that group's emoji), then Trending.
// • Typing (2+ letters or one emoji): MY stickers at once ("Yours", the shared normalizer), the server
//   250 ms after the last key ("Popular"), each key cancelling the call before. A repeat query shows
//   the 24 h cache at once and asks again. A network error never clears what is shown.
// • Popular results page by 60, the next page 15 tiles before the end, 3 pages at most.
// • Nothing found: "No stickers found for 'xyz'" and "Make one" (opens the maker).
// • Tap sends into the chat and closes the sheet; long-press = the shared sticker menu.

@MainActor
enum StickerSearchDoor {
    /// `onSend` / `onMake` are the HOST's closures (the composer's), not the panel's, so a send still
    /// lands if the panel was taken down while the sheet was up.
    static func present(onSend: @escaping (Sticker) -> Void, onMake: @escaping () -> Void) {
        guard let top = WebLink.topViewController() else { return }
        let vc = StickerSearchController()
        vc.onSend = { [weak vc] s in
            StickerStore.shared.noteUsed(s)
            onSend(s)
            vc?.dismiss(animated: true)
        }
        vc.onMake = { [weak vc] in
            if let vc { vc.dismiss(animated: true) { onMake() } } else { onMake() }
        }
        vc.modalPresentationStyle = .pageSheet
        if let sp = vc.sheetPresentationController {
            sp.detents = [.large()]
            sp.prefersGrabberVisible = true
        }
        top.present(vc, animated: true)
    }
}

final class StickerSearchController: UIViewController, UITextFieldDelegate,
                                     UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    var onSend: (Sticker) -> Void = { _ in }
    var onMake: () -> Void = {}

    private enum M {
        static let side: CGFloat = 10, spacing: CGFloat = 12, columns: CGFloat = 4
        static let fieldH: CGFloat = 36, chipH: CGFloat = 30, header: CGFloat = 30
    }

    private enum Kind { case recents, categories, trending, yours, popular }
    private struct Section {
        let kind: Kind
        let title: String
        var chips: [String] = []
        var stickers: [Sticker] = []
    }

    /// CLDR emoji groups (SPEC 5.3): a chip runs the search with its emoji.
    private static let categories: [(emoji: String, name: String)] = [
        ("😀", "Smile"), ("❤️", "Love"), ("😢", "Sad"), ("😠", "Angry"),
        ("🎉", "Party"), ("🐱", "Animal"), ("🍕", "Food"), ("👋", "Greeting"),
    ]

    private let field = UISearchTextField()
    private let cancel = UIButton(type: .system)
    private let infoLabel = UILabel()
    private let grid: UICollectionView
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let emptyLabel = UILabel()
    private let emptyButton = UIButton(type: .system)
    private let toast = UILabel()

    private var sections: [Section] = []
    private var query = StickerSearchTerms()
    private var text = ""
    private var local: [Sticker] = []
    private var server: [PublicSticker] = []
    private var nextCursor: String?
    private var pages = 0
    private var correctedTo: String?
    private var offline = false
    private var serverLoading = false
    private var serverTask: Task<Void, Never>?
    private var moreTask: Task<Void, Never>?
    private var trendTask: Task<Void, Never>?

    init() {
        let layout = UICollectionViewFlowLayout()
        layout.minimumLineSpacing = M.spacing
        grid = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        serverTask?.cancel()
        moreTask?.cancel()
        trendTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        field.placeholder = "Search stickers"
        field.returnKeyType = .search
        field.autocorrectionType = .no
        field.delegate = self
        field.addAction(UIAction { [weak self] _ in self?.textChanged() }, for: .editingChanged)
        field.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(field)

        var cc = UIButton.Configuration.plain()
        cc.title = "Cancel"
        cc.baseForegroundColor = .label
        cancel.configuration = cc
        cancel.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchUpInside)
        cancel.translatesAutoresizingMaskIntoConstraints = false
        cancel.setContentHuggingPriority(.required, for: .horizontal)
        cancel.setContentCompressionResistancePriority(.required, for: .horizontal)
        view.addSubview(cancel)

        infoLabel.font = .systemFont(ofSize: 13, weight: .regular)
        infoLabel.textColor = .secondaryLabel
        infoLabel.numberOfLines = 2
        infoLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(infoLabel)

        grid.backgroundColor = .clear
        grid.dataSource = self
        grid.delegate = self
        grid.alwaysBounceVertical = true
        grid.keyboardDismissMode = .onDrag
        grid.register(StickerTileCell.self, forCellWithReuseIdentifier: StickerTileCell.id)
        grid.register(SearchChipCell.self, forCellWithReuseIdentifier: SearchChipCell.id)
        grid.register(SearchHeader.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
                      withReuseIdentifier: SearchHeader.id)
        grid.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(grid)

        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)

        emptyLabel.font = .systemFont(ofSize: 15, weight: .regular)
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.textAlignment = .center
        emptyLabel.numberOfLines = 0
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyLabel)
        var ec = UIButton.Configuration.glass()
        ec.cornerStyle = .capsule
        ec.title = "Make one"
        ec.baseForegroundColor = .label
        emptyButton.configuration = ec
        emptyButton.isHidden = true
        emptyButton.addAction(UIAction { [weak self] _ in self?.onMake() }, for: .touchUpInside)
        emptyButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyButton)

        toast.font = .systemFont(ofSize: 14, weight: .medium)
        toast.textColor = .label
        toast.textAlignment = .center
        toast.numberOfLines = 2
        toast.backgroundColor = .secondarySystemBackground
        toast.layer.cornerRadius = 16
        toast.layer.masksToBounds = true
        toast.alpha = 0
        toast.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(toast)

        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            field.topAnchor.constraint(equalTo: g.topAnchor, constant: 16),
            field.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: M.side),
            field.heightAnchor.constraint(equalToConstant: M.fieldH),
            cancel.leadingAnchor.constraint(equalTo: field.trailingAnchor, constant: 8),
            cancel.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -M.side),
            cancel.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            infoLabel.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 6),
            infoLabel.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: M.side + 4),
            infoLabel.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -M.side),
            grid.topAnchor.constraint(equalTo: infoLabel.bottomAnchor, constant: 6),
            grid.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            grid.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.topAnchor.constraint(equalTo: infoLabel.bottomAnchor, constant: 40),
            emptyLabel.topAnchor.constraint(equalTo: infoLabel.bottomAnchor, constant: 40),
            emptyLabel.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 24),
            emptyLabel.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -24),
            emptyButton.topAnchor.constraint(equalTo: emptyLabel.bottomAnchor, constant: 14),
            emptyButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyButton.heightAnchor.constraint(equalToConstant: 36),
            toast.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            toast.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -16),
            toast.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -48),
            toast.heightAnchor.constraint(greaterThanOrEqualToConstant: 34),
        ])

        loadTrendingIfNeeded()
        rebuild()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if field.text?.isEmpty ?? true { field.becomeFirstResponder() }
    }

    // MARK: Typing

    private func textChanged() {
        text = field.text ?? ""
        let q = StickerSearchText.analyze(text)
        serverTask?.cancel()
        moreTask?.cancel()
        moreTask = nil
        serverLoading = false
        let changed = q != query
        query = q
        guard !q.isEmpty else {
            local = []; server = []; nextCursor = nil; correctedTo = nil; offline = false
            rebuild()
            return
        }
        // At 2+ letters or one emoji (SPEC 5.3 step 2).
        let ready = !q.emojis.isEmpty || q.words.joined().count >= 2
        local = ready ? StickerLocalSearch.search(q) : []
        if changed {
            if let hit = StickerSearchCache.get(q.key) {
                server = hit.items; nextCursor = hit.next; correctedTo = hit.correctedTo; pages = 1
            } else {
                server = []; nextCursor = nil; correctedTo = nil; pages = 0
            }
        }
        guard ready, StickerFeatures.search else { rebuild(); return }
        serverLoading = true
        rebuild()
        let sent = text
        let key = q.key
        serverTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            if Task.isCancelled { return }
            var result: StickerService.SearchResult?
            var reason: String?
            do { result = try await StickerService.search(sent, lang: StickerSearchController.lang) } catch { reason = StickerService.reason(of: error) }
            if Task.isCancelled { return }
            guard let self else { return }
            self.serverLoading = false
            if let result {
                StickerSearchCache.put(key, StickerSearchCache.Entry(items: result.items, next: result.next,
                                                                     correctedTo: result.correctedTo, at: Date()))
                self.server = result.items
                self.nextCursor = result.next
                self.correctedTo = result.correctedTo
                self.pages = 1
                self.offline = false
            } else {
                self.offline = reason == "offline"
            }
            self.rebuild()
        }
    }

    private static var lang: String { Locale.current.language.languageCode?.identifier ?? "en" }

    private func loadMore() {
        guard let cursor = nextCursor, pages < 3, moreTask == nil, serverTask == nil || !serverLoading else { return }
        let sent = text
        let key = query.key
        moreTask = Task { @MainActor [weak self] in
            let r = try? await StickerService.search(sent, lang: StickerSearchController.lang, cursor: cursor)
            guard let self, !Task.isCancelled else { return }
            self.moreTask = nil
            guard let r, self.query.key == key else { return }
            let seen = Set(self.server.map(\.sha))
            self.server += r.items.filter { !seen.contains($0.sha) }
            self.nextCursor = r.next
            self.pages += 1
            self.rebuild()
        }
    }

    private func loadTrendingIfNeeded() {
        guard StickerFeatures.popular, StickerPopularCache.lists[.trend] == nil else { return }
        trendTask = Task { @MainActor [weak self] in
            guard let p = try? await StickerService.popular(.trend, page: 0) else { return }
            var st = StickerPopularCache.ListState()
            st.items = p.items
            st.nextPage = 1
            st.loadedAt = Date()
            st.gen = p.gen
            if StickerPopularCache.lists[.trend] == nil { StickerPopularCache.lists[.trend] = st }
            self?.rebuild()
        }
    }

    // MARK: Sections

    private func rebuild() {
        var s: [Section] = []
        if query.isEmpty {
            let recents = StickerSearchRecents.all
            if !recents.isEmpty { s.append(Section(kind: .recents, title: "Recent", chips: recents)) }
            s.append(Section(kind: .categories, title: "Categories",
                             chips: Self.categories.map { "\($0.emoji) \($0.name)" }))
            let trend = (StickerPopularCache.lists[.trend]?.items ?? [])
                .filter { !StickerTileActions.isDropped($0.sha) }.prefix(60).map(\.sticker)
            if !trend.isEmpty { s.append(Section(kind: .trending, title: "Trending", stickers: Array(trend))) }
        } else {
            if !local.isEmpty { s.append(Section(kind: .yours, title: "Yours", stickers: local)) }
            let mine = Set(local.map(\.id))
            let pub = server.filter { !StickerTileActions.isDropped($0.sha) }.map(\.sticker)
                .filter { !mine.contains($0.id) }
            if !pub.isEmpty { s.append(Section(kind: .popular, title: "Fariin", stickers: pub)) }
        }
        sections = s
        grid.reloadData()

        // The line under the field.
        if !query.isEmpty, offline {
            infoLabel.text = "You're offline. Showing your stickers."
        } else if !query.isEmpty, let c = correctedTo, !c.isEmpty {
            infoLabel.text = "Showing results for \(c)."
        } else {
            infoLabel.text = nil
        }
        let nothing = !query.isEmpty && local.isEmpty && server.isEmpty
        if nothing && serverLoading { spinner.startAnimating() } else { spinner.stopAnimating() }
        let finalEmpty = nothing && !serverLoading && (query.words.joined().count >= 2 || !query.emojis.isEmpty)
        emptyLabel.isHidden = !finalEmpty
        emptyButton.isHidden = !finalEmpty
        if finalEmpty {
            let shown = text.trimmingCharacters(in: .whitespacesAndNewlines)
            emptyLabel.text = "No stickers found for '\(shown)'"
        }
    }

    // MARK: Actions

    private func send(_ s: Sticker) {
        if StickerRemovedWatch.isRemoved(s) { flash("This sticker is not available."); return }
        if !query.isEmpty { StickerSearchRecents.note(text) }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onSend(s)
    }

    private func runSearch(_ t: String) {
        field.text = t
        textChanged()
    }

    private func flash(_ t: String) {
        toast.text = "  \(t)  "
        toast.layer.removeAllAnimations()
        UIView.animate(withDuration: 0.2) { self.toast.alpha = 1 }
        UIView.animate(withDuration: 0.3, delay: 1.8, options: [.allowUserInteraction]) { self.toast.alpha = 0 }
    }

    func textFieldShouldReturn(_ tf: UITextField) -> Bool {
        if !query.isEmpty { StickerSearchRecents.note(text) }
        tf.resignFirstResponder()
        return true
    }

    // MARK: Grid

    private var tileSide: CGFloat {
        let w = grid.bounds.width > 0 ? grid.bounds.width : view.bounds.width
        return floor(max(40, (w - 2 * M.side - (M.columns - 1) * M.spacing) / M.columns))
    }

    private func isChips(_ k: Kind) -> Bool { k == .recents || k == .categories }

    func numberOfSections(in cv: UICollectionView) -> Int { sections.count }

    func collectionView(_ cv: UICollectionView, numberOfItemsInSection s: Int) -> Int {
        isChips(sections[s].kind) ? sections[s].chips.count : sections[s].stickers.count
    }

    func collectionView(_ cv: UICollectionView, layout: UICollectionViewLayout,
                        sizeForItemAt ip: IndexPath) -> CGSize {
        let sec = sections[ip.section]
        if isChips(sec.kind) {
            let t = sec.chips[ip.item]
            let w = SearchChipCell.width(for: t, closable: sec.kind == .recents)
            return CGSize(width: min(w, cv.bounds.width - 2 * M.side), height: M.chipH)
        }
        return CGSize(width: tileSide, height: tileSide)
    }

    func collectionView(_ cv: UICollectionView, layout: UICollectionViewLayout,
                        minimumInteritemSpacingForSectionAt s: Int) -> CGFloat {
        isChips(sections[s].kind) ? 8 : M.spacing
    }

    func collectionView(_ cv: UICollectionView, layout: UICollectionViewLayout,
                        minimumLineSpacingForSectionAt s: Int) -> CGFloat {
        isChips(sections[s].kind) ? 8 : M.spacing
    }

    func collectionView(_ cv: UICollectionView, layout: UICollectionViewLayout,
                        insetForSectionAt s: Int) -> UIEdgeInsets {
        UIEdgeInsets(top: 0, left: M.side, bottom: 16, right: M.side)
    }

    func collectionView(_ cv: UICollectionView, layout: UICollectionViewLayout,
                        referenceSizeForHeaderInSection s: Int) -> CGSize {
        CGSize(width: cv.bounds.width, height: M.header)
    }

    func collectionView(_ cv: UICollectionView, viewForSupplementaryElementOfKind kind: String,
                        at ip: IndexPath) -> UICollectionReusableView {
        let h = cv.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: SearchHeader.id, for: ip) as! SearchHeader
        h.title.text = sections[ip.section].title
        return h
    }

    func collectionView(_ cv: UICollectionView, cellForItemAt ip: IndexPath) -> UICollectionViewCell {
        let sec = sections[ip.section]
        if isChips(sec.kind) {
            let c = cv.dequeueReusableCell(withReuseIdentifier: SearchChipCell.id, for: ip) as! SearchChipCell
            let t = sec.chips[ip.item]
            if sec.kind == .recents {
                c.set(t, onClose: { [weak self] in
                    StickerSearchRecents.remove(t)
                    self?.rebuild()
                })
            } else {
                c.set(t, onClose: nil)
            }
            return c
        }
        let c = cv.dequeueReusableCell(withReuseIdentifier: StickerTileCell.id, for: ip) as! StickerTileCell
        c.show(sec.stickers[ip.item], pixelSize: Int(tileSide * min(UIScreen.main.scale, 2)))
        return c
    }

    func collectionView(_ cv: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt ip: IndexPath) {
        (cell as? StickerTileCell)?.willShow()
        guard sections.indices.contains(ip.section) else { return }
        let sec = sections[ip.section]
        if sec.kind == .popular, ip.item >= sec.stickers.count - 15 { loadMore() }
    }

    func collectionView(_ cv: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt ip: IndexPath) {
        (cell as? StickerTileCell)?.didHide()
    }

    func collectionView(_ cv: UICollectionView, didSelectItemAt ip: IndexPath) {
        cv.deselectItem(at: ip, animated: false)
        let sec = sections[ip.section]
        switch sec.kind {
        case .recents:
            runSearch(sec.chips[ip.item])
        case .categories:
            runSearch(Self.categories[ip.item].emoji)
        case .trending, .yours, .popular:
            send(sec.stickers[ip.item])
        }
    }

    func collectionView(_ cv: UICollectionView, contextMenuConfigurationForItemsAt ips: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard let ip = ips.first, sections.indices.contains(ip.section) else { return nil }
        let sec = sections[ip.section]
        guard !isChips(sec.kind), sec.stickers.indices.contains(ip.item) else { return nil }
        let s = sec.stickers[ip.item]
        return UIContextMenuConfiguration(identifier: nil, previewProvider: {
            MainActor.assumeIsolated { StickerPreviewController(sticker: s) }
        }) { [weak self] _ in
            MainActor.assumeIsolated {
                StickerTileActions.menu(for: s, hooks: StickerMenuHooks(
                    send: { self?.send(s) },
                    changed: { self?.refreshAfterMenu() },
                    flash: { self?.flash($0) }))
            }
        }
    }

    /// Saved, deleted, hidden or reported: my results are read again, the rest re-filtered.
    private func refreshAfterMenu() {
        if !query.isEmpty { local = StickerLocalSearch.search(query) }
        rebuild()
    }

    func scrollViewDidScroll(_ sv: UIScrollView) {
        VideoStickerEngine.shared.noteScroll(sv)
    }

    func scrollViewDidEndDecelerating(_ sv: UIScrollView) {
        VideoStickerEngine.shared.noteScrollEnded()
    }

    func scrollViewDidEndDragging(_ sv: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { VideoStickerEngine.shared.noteScrollEnded() }
    }
}

// MARK: - Cells

private final class SearchChipCell: UICollectionViewCell {
    static let id = "SearchChipCell"
    private static let font = UIFont.systemFont(ofSize: 14, weight: .regular)
    private let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private let label = UILabel()
    private let close = UIButton(type: .system)
    private var onClose: (() -> Void)?

    static func width(for text: String, closable: Bool) -> CGFloat {
        let w = (text as NSString).size(withAttributes: [.font: font]).width
        return ceil(w) + 28 + (closable ? 24 : 0)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        glass.clipsToBounds = true
        glass.isUserInteractionEnabled = false
        contentView.addSubview(glass)
        label.font = Self.font
        label.textColor = .label
        label.lineBreakMode = .byTruncatingTail
        contentView.addSubview(label)
        close.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)),
                       for: .normal)
        close.tintColor = .secondaryLabel
        close.accessibilityLabel = "Remove"
        close.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        contentView.addSubview(close)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(_ text: String, onClose: (() -> Void)?) {
        label.text = text
        self.onClose = onClose
        close.isHidden = onClose == nil
        accessibilityLabel = text
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = contentView.bounds
        glass.frame = b
        glass.layer.cornerRadius = b.height / 2
        let closeW: CGFloat = close.isHidden ? 0 : 24
        label.frame = CGRect(x: 14, y: 0, width: max(0, b.width - 28 - closeW), height: b.height)
        close.frame = CGRect(x: b.width - 14 - closeW + 6, y: 0, width: closeW, height: b.height)
    }
}

private final class SearchHeader: UICollectionReusableView {
    static let id = "SearchHeader"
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
        title.frame = CGRect(x: 14, y: 0, width: bounds.width - 28, height: bounds.height)
    }
}
