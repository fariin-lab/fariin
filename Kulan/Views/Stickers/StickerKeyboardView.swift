import UIKit
import Observation

// ⛔ THE STICKER PANEL — owner 2026-10-17 ("go build"). It takes the KEYBOARD'S PLACE: the composer
// sets it as the field's `inputView` and calls `reloadInputViews`, so the system animates the swap
// and the bar (pinned to keyboardLayoutGuide) rides it for free. Shape and numbers from the
// reference app: a "GIFs | Stickers" switch on top, a strip of pack icons, then one scrolling grid
// with a section per shelf (Recently Used, Favorites, each pack). Only tiles on screen animate.
// ⛔ GIF SEARCH GROWS THIS SHEET — owner 2026-10-18 (5775aae8 restored onto today's panel): every view
// lives in `cardView`. Tapping Search GIFs lifts the card out of the keyboard into an overlay on the
// app window and springs it to full screen; the search field there takes the system keyboard (an
// inputView cannot host its own text field's keys). X lifts the card into a window above the
// keyboard, gives the composer its panel back, and springs the card down onto it at the panel's
// own height before putting it home. See `expandForGifSearch` / `collapseGifSearch`.
// ⛔ STICKER SETS, owner 2026-12-01 ("when long press sticker show new feature add to set; when
// create, that sticker set becomes a tab"; vsticker SETS-SPEC 3.1-3.5). Shelves and strip in this
// order: Recently Used, Saved (the old Favorites), my sets (StickerSets, the person's order), packs.
// A set's strip icon is its cover sticker's still; long-press it for Rename, Choose Cover, Manage
// Sets and Delete Set (Saved: Manage Sets). A set just made plays one entrance on its tab. Edit can
// take stickers out of a set and has "Add to Set" beside Delete. All behind `AppFeatures.stickerSets`.

/// The panel's height: the last real keyboard's, so the swap does not jump; a per-phone default
/// until a keyboard has been seen.
enum StickerPanelHeight {
    private static var lastKeyboard: CGFloat = 0
    /// The keyboard seen while the window was short (a phone on its side), kept apart so a sideways
    /// height never sizes the upright panel and an upright one never sizes the sideways panel.
    private static var lastShortKeyboard: CGFloat = 0
    private static var observer: NSObjectProtocol?

    /// A short window: a phone held sideways. Upright phones and iPads are never this short.
    private static var windowIsShort: Bool { AppWindow.bounds.height < 500 }

    /// Starts listening once; every later call is free.
    static func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillShowNotification,
                                                          object: nil, queue: .main) { n in
            guard let f = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            // A panel's own show also posts this; only a real keyboard (taller than a bar) counts,
            // and our panel reports the same height it was given, so it cannot drift.
            guard f.height > 170 else { return }
            // A floating or split iPad keyboard does not reach the bottom edge and is not the height
            // the panel replaces. A phone keyboard is always docked, so nothing changes there.
            guard f.maxY >= AppWindow.bounds.maxY - 1 else { return }
            if windowIsShort { lastShortKeyboard = f.height } else { lastKeyboard = f.height }
        }
    }

    static var current: CGFloat {
        if windowIsShort {
            // Sideways the panel never takes more than about 45% of the window, so the chat and the
            // composer keep room above it.
            let cap = (AppWindow.bounds.height * 0.45).rounded()
            let seen = lastShortKeyboard > 170 ? lastShortKeyboard : 200
            return min(seen, cap)
        }
        if lastKeyboard > 170 { return lastKeyboard }
        let screen = AppWindow.bounds.size
        let longSide = max(screen.width, screen.height)
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        let homeIndicator = (window?.safeAreaInsets.bottom ?? 0) > 0
        if !homeIndicator { return 260 }          // SE-size, Touch ID phones
        return longSide >= 926 ? 345 : 335        // Max / Plus, then every other notch phone
    }
}

final class StickerKeyboardView: UIInputView, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    var onSend: (Sticker) -> Void = { _ in }
    var onCreate: () -> Void = {}
    /// A GIF tapped in the panel's own GIFs tab.
    var onSendGif: (GiphyService.Gif) -> Void = { _ in }
    /// A GIF's long-press "Add Caption" (2026-11-21): the host opens its caption screen.
    var onCaptionGif: (GiphyService.Gif) -> Void = { _ in }
    /// Search in the GIFs tab hands off to the host's GIF sheet when set.
    var onOpenGifSearch: (() -> Void)?
    /// Host window and focus hand-offs for growing GIF search to full screen in place.
    var hostWindow: () -> UIWindow? = { nil }
    var onTouch: () -> Void = {}
    var onBeginGifSearch: () -> Void = {}
    var onWillCollapseGifSearch: () -> Void = {}
    var onRestorePanelFocus: () -> Void = {}
    var onDidCollapseGifSearch: () -> Void = {}
    /// The Emoji tab (owner 2026-11-28, @v only): a custom emoji tapped, and its delete key.
    var onInsertEmoji: (String) -> Void = { _ in }
    var onDeleteBackward: () -> Void = {}

    /// Everything the panel draws. It sits in the panel at rest and leaves it only for GIF search.
    private let cardView = UIView()
    /// The card's own background while it is out of the keyboard (the panel's is the keyboard's).
    private let backdrop = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
    private let gifGrid = PanelGifGrid()
    /// ⛔ THE EMOJI TAB (owner 2026-11-28): "GIFs | Stickers | Emoji", the third only for @v
    /// (`CustomEmojiAccess`), and only where the switch shows at all (`AppFeatures.stickerPanelGifs`).
    private let emojiGrid = CustomEmojiPanelGrid()
    private let emojiTab: Bool
    /// ⛔ POPULAR IS AN ICON TAB IN THE PACK STRIP (owner 2026-12-01, SPEC 17.5), right after the
    /// Saved icon; NOT a segment in GIFs | Stickers | Emoji. A tap shows the popular stickers (owner-
    /// approved only) in the grid's place; any other strip icon goes back to the grid. Only while
    /// the server's `popular` switch is on (read when the panel opens).
    private let popularShelf: Bool
    private let popularView = StickerPopularView()
    private let popularStripButton = UIButton(type: .system)
    private var showingPopular = false
    private var emojiIndex: Int { emojiTab ? 2 : -1 }
    private var gifsOn: Bool { tabs.selectedSegmentIndex == 0 }
    private var stickersOn: Bool { tabs.selectedSegmentIndex == 1 }
    private var popularOn: Bool { popularShelf && stickersOn && showingPopular }
    private var emojiOn: Bool { emojiTab && tabs.selectedSegmentIndex == emojiIndex }
    /// The tabs that hide the sticker shelves' bar (pack strip + Edit).
    private var shelvesOff: Bool { gifsOn || emojiOn }
    /// ⛔ THE STICKER SEARCH FIELD (owner 2026-12-01): at the top of the Stickers grid, scrolling with
    /// it; a tap opens the search sheet (`StickerSearchDoor`). Shown while search or Popular is on.
    private let stickerSearchPill = UIButton(type: .system)
    private var stickerSearchOn: Bool { StickerFeatures.search || StickerFeatures.popular }
    private static let searchPillRoom: CGFloat = 44
    /// A short line over the panel (the app window's toasts sit under the keyboard).
    private let flashLabel = UILabel()
    private(set) var searchingGifs = false
    private var transitionGen = 0
    private var searchOverlay: PassthroughOverlayView?
    private var collapseWindow: PassthroughWindow?
    /// The home-indicator inset seen while in the keyboard, for laying the card out while it is away.
    private var restSafeBottom: CGFloat = 0

    // ⛔ DRAG TO GROW / SHRINK — owner 2026-10-18 ("it cannot be enlarged or shrunk"). Read off the
    // reference app's source (its input panel container + chat layout): one vertical pan over the
    // panel; from the strip / tab band any time, from a grid only when that grid is at its top and
    // the drag is DOWN on the grown panel (up on a grid always scrolls it). The height follows the
    // finger 1:1 between the keyboard's height and "screen minus status bar minus 10 minus the
    // composer"; release past a quarter of the way commits, else it goes back; 0.4 s on their
    // spring-named cubic either way. The chat above dims to 0.2 black, the composer rides on top of
    // the panel, top corners round to 10. Sending a sticker or GIF shrinks it back, as theirs does.
    // While grown the card lives in a window above the keyboard (the GIF search machinery), since
    // an inputView cannot draw or take touches above the keyboard's own frame.
    /// The composer's bar moves up with the grown panel by this much (0 = at rest).
    var onExpansionLift: (CGFloat) -> Void = { _ in }
    /// The top of the composer's bar container in window space, at rest.
    var composerTopInWindow: () -> CGFloat? = { nil }
    /// The lowest point the grown panel must leave free at the top (the chat's navigation bar foot).
    var expansionCeilingInWindow: () -> CGFloat? = { nil }
    private let expandPan = UIPanGestureRecognizer()
    private let expandPanDelegate = ExpandPanDelegate()
    private let expandDim = UIView()
    private var expandAnimator: UIViewPropertyAnimator?
    /// The card is out in its window for the grow (dragging, grown, or settling).
    private var expansionLive = false
    /// The panel is leaving with the keys and the card is sliding down after it.
    private var slidingAway = false
    private var lift: CGFloat = 0
    /// A grow drag is under a finger (the card's pan or the bar's): the other may not start too.
    private var dragInFlight = false
    private var liftAtStart: CGFloat = 0
    private var liftRange: CGFloat = 0
    private var restCardFrame: CGRect = .zero
    /// The composer's band above the panel (its pad, the bar, the gap), measured when the grow starts.
    private var chromeH: CGFloat = 0

    private enum Shelf: Equatable {
        case recents, favorites, set(StickerSetModel), pack(StickerPack), shared(SharedStickerSet)
        var title: String {
            switch self {
            case .recents: return "Recently Used"
            case .favorites: return "Saved"   // 2026-12-01: Favorites is shown as "Saved" for stickers
            case .set(let st): return st.name
            case .pack(let p): return p.title
            case .shared(let st): return st.title
            }
        }
        /// Only my own shelves can lose stickers; the packs are everyone's. A set loses a sticker
        /// from the set only (2026-12-01).
        var editable: Bool {
            switch self {
            case .recents, .favorites, .set: return true
            case .pack, .shared: return false
            }
        }
        /// One key per shelf: "r", "f", "s:<setId>", "p:<packId>" (the grid diff and the picks).
        var key: String {
            switch self {
            case .recents: return "r"
            case .favorites: return "f"
            case .set(let st): return "s:" + st.id
            case .pack(let p): return "p:" + p.id
            case .shared(let st): return "x:" + st.key
            }
        }
        var setId: String? { if case .set(let st) = self { return st.id }; return nil }
    }
    /// `preview`: a pack not added to this account (owner 2026-10-21) shows two rows and a "+N" tile.
    private struct Section { let shelf: Shelf; let stickers: [Sticker]; var preview = false }

    private let height: CGFloat
    private var sections: [Section] = []
    /// ⛔ ONE OF MY SETS ALONE (owner 2026-12-08: "when I make a new set and add stickers, show only
    /// the stickers I added, not the other ones"). Its strip tab shows that set and nothing under it;
    /// any other tab brings the whole list back. `allSections` is every shelf, the strip's list;
    /// `sections` is what the grid shows.
    private var allSections: [Section] = []
    private var focusKey: String?

    private func shownSections(_ all: [Section]) -> [Section] {
        guard let k = focusKey else { return all }
        let one = all.filter { $0.shelf.key == k }
        if one.isEmpty { focusKey = nil; return all }
        return one
    }

    /// The strip tab of the grid's section `sec`.
    private func stripIndex(_ sec: Int) -> Int {
        guard sections.indices.contains(sec) else { return sec }
        let k = sections[sec].shelf.key
        return allSections.firstIndex { $0.shelf.key == k } ?? sec
    }
    // ⛔ ONE PEN, NOT AN EDIT PER SHELF — owner 2026-10-17: a small pen beside the tabs; tapping it
    // makes every sticker in Recently Used and Favorites selectable at once, then Delete.
    private var editing = false
    /// "<shelf key>|<sticker id>": the same sticker can sit in both shelves and is picked per shelf.
    private var picked: Set<String> = []
    private let editButton = UIButton(type: .system)
    /// The glass under Edit / Done: its own view, sized to the button's slot. The system glass button
    /// style keeps its own minimum height, so squeezed into this 32 pt slot it drew its title twice,
    /// the second copy sliding out to the right (owner 2026-10-18, build 969).
    private let editGlass: UIVisualEffectView = {
        let g = UIGlassEffect(style: .regular)
        g.isInteractive = true
        let v = UIVisualEffectView(effect: g)
        v.isUserInteractionEnabled = false
        v.clipsToBounds = true
        return v
    }()
    private let tabGlass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))

    private let tabs = UISegmentedControl(items: ["GIFs", "Stickers"])
    /// The chosen tab's pill. Our own: clearing the control's track (for the glass under it) also
    /// takes away its selected thumb, so `selectedSegmentTintColor` alone draws nothing (owner 2026-10-18).
    private let tabThumb = UIView()
    /// The switch titles' font and the room each side of a title (owner 2026-12-01: bold, and the bar
    /// only as long as its words, as the reference panel's).
    private static let tabFont = UIFont.systemFont(ofSize: 16, weight: .semibold)
    private static let tabPad: CGFloat = 12
    /// Each segment's width, set by `sizeTabSegments` (title width + `tabPad` a side).
    private var segWidths: [CGFloat] = []
    /// The whole switch: the segments end to end.
    private var switchWidth: CGFloat { segWidths.isEmpty ? 200 : segWidths.reduce(0, +) }

    /// Gives every segment its title's width plus padding. Run after the segments are final
    /// (the Emoji tab is inserted before it).
    private func sizeTabSegments() {
        segWidths = (0..<tabs.numberOfSegments).map { i in
            let title = (tabs.titleForSegment(at: i) ?? "") as NSString
            let w = ceil(title.size(withAttributes: [.font: Self.tabFont]).width) + Self.tabPad * 2
            tabs.setWidth(w, forSegmentAt: i)
            return w
        }
    }
    private let strip = UIScrollView()
    /// ⛔ THE PACK STRIP IS THE BOTTOM BAR — owner 2026-10-19 (his drawing): with the GIF switch gone,
    /// the strip leaves the top and floats at the foot on a glass capsule, where the switch was.
    private let stripGlass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    /// Always now (owner 2026-10-31): the packs and the GIF shelves both ride a glass bar at the foot,
    /// and the top row holds search, the GIFs | Stickers switch and Edit.
    private var stripAtFoot: Bool { true }
    /// The GIFs tab's search, top left of the panel. It opens the GIF sheet (see `onOpenGifSearch`).
    private let searchButton = UIButton(type: .system)
    /// The tab last used, for every chat and across launches (owner 2026-10-31). Stickers the first time.
    private static let tabKey = "stickerPanel.lastTab"
    /// The tab by name (2026-12-01). "popular" from a build that had Popular in the switch opens Stickers.
    private static let tabNameKey = "stickerPanel.lastTabName"

    /// The last tab used, as an index into today's switch. Old builds saved only the index (0 GIFs,
    /// 1 Stickers, 2 Emoji). A tab not in the switch now opens Stickers.
    private static func savedTabIndex(emoji: Bool) -> Int {
        let d = UserDefaults.standard
        var name = d.string(forKey: tabNameKey) ?? "stickers"
        if d.string(forKey: tabNameKey) == nil {
            let old = d.object(forKey: tabKey) as? Int ?? 1
            name = old == 0 ? "gifs" : (old == 2 ? "emoji" : "stickers")
        }
        switch name {
        case "gifs": return 0
        case "emoji": return emoji ? 2 : 1
        default: return 1
        }
    }

    private var tabName: String {
        if gifsOn { return "gifs" }
        if emojiOn { return "emoji" }
        return "stickers"
    }
    private var stripButtons: [UIButton] = []
    private let grid: UICollectionView
    private let deleteBar = UIView()
    private let deleteButton = UIButton(type: .system)
    /// 2026-12-01 sticker sets: "Add to Set" on the Edit bar, left of Delete.
    private let addToSetButton = UIButton(type: .system)
    private var setsOn: Bool { AppFeatures.stickerSets }

    // Reference numbers (owner-approved report, 2026-10-17).
    private enum M {
        static let item: CGFloat = 70, spacing: CGFloat = 12, side: CGFloat = 10, row: CGFloat = 2
        static let header: CGFloat = 24, packGap: CGFloat = 18
        static let stripCell: CGFloat = 28, stripInset: CGFloat = 2, stripSpacing: CGFloat = 8
        static let top: CGFloat = 8, tabsH: CGFloat = 32, stripH: CGFloat = 34   // cell 28, picture 24, gap 8: the reference panel's (2026-11-01)
    }

    init(height: CGFloat) {
        self.height = height
        self.emojiTab = AppFeatures.stickerPanelGifs && CustomEmojiAccess.enabled
        self.popularShelf = StickerFeatures.popular
        let layout = UICollectionViewFlowLayout()
        layout.sectionHeadersPinToVisibleBounds = false
        grid = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(frame: CGRect(x: 0, y: 0, width: AppWindow.bounds.width, height: height),
                   inputViewStyle: .keyboard)
        allowsSelfSizing = true
        // The pack strip slides up out of the panel when the grid scrolls; it leaves at the panel's top
        // edge, as the reference app's does, instead of drawing over the composer (owner 2026-10-18).
        clipsToBounds = true
        autoresizingMask = [.flexibleWidth]

        // The card clips too, so the strip still leaves at its top edge while the card is away.
        // Square at rest (the panel's look); its top corners round only while it is out for search.
        cardView.layer.cornerCurve = .continuous
        cardView.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        cardView.layer.cornerRadius = Self.restRadius
        cardView.clipsToBounds = true
        addSubview(cardView)
        backdrop.contentView.backgroundColor = UIColor.secondarySystemBackground.withAlphaComponent(0.65)
        backdrop.isHidden = true
        cardView.addSubview(backdrop)

        if emojiTab { tabs.insertSegment(withTitle: "Emoji", at: 2, animated: false) }
        tabs.selectedSegmentIndex = AppFeatures.stickerPanelGifs ? Self.savedTabIndex(emoji: emojiTab) : 1
        // ⛔ BOLD, DARK, HUGGING — owner 2026-12-01 with the reference panel's picture: "my bar looks
        // too long ... make the font bold exactly like it". Every title is the same bold weight in the
        // label colour (the reference does not grey the others), and each segment is its title's
        // width plus `tabPad` a side (`sizeTabSegments`), so the glass ends where the words end.
        tabs.setTitleTextAttributes([.font: Self.tabFont, .foregroundColor: UIColor.label], for: .normal)
        tabs.setTitleTextAttributes([.font: Self.tabFont, .foregroundColor: UIColor.label], for: .selected)
        sizeTabSegments()
        tabs.addTarget(self, action: #selector(tabChanged), for: .valueChanged)
        // ⛔ LIQUID GLASS UNDER THE SWITCH — owner 2026-10-17: the flat grey track read as a web control.
        // The system glass capsule is the track; the control's own track is cleared on top of it.
        tabGlass.clipsToBounds = true
        cardView.addSubview(tabGlass)
        tabs.setBackgroundImage(UIImage(), for: .normal, barMetrics: .default)
        tabs.setDividerImage(UIImage(), forLeftSegmentState: .normal, rightSegmentState: .normal, barMetrics: .default)
        tabs.selectedSegmentTintColor = .clear
        tabThumb.backgroundColor = UIColor.label.withAlphaComponent(0.12)
        tabThumb.isUserInteractionEnabled = false
        cardView.addSubview(tabThumb)
        cardView.addSubview(tabs)
        // Stickers only while the GIF tab is off (`AppFeatures.stickerPanelGifs`): no switch at all,
        // and the hit test / grow band below skip a hidden one.
        if !AppFeatures.stickerPanelGifs {
            for v in [tabs, tabGlass, tabThumb] as [UIView] { v.isHidden = true }
        }

        setPen()
        editButton.addTarget(self, action: #selector(editTapped), for: .touchUpInside)
        cardView.addSubview(editButton)

        strip.showsHorizontalScrollIndicator = false
        strip.alwaysBounceHorizontal = true
        cardView.addSubview(strip)

        grid.backgroundColor = .clear
        grid.dataSource = self
        grid.delegate = self
        grid.alwaysBounceVertical = true
        grid.register(StickerCell.self, forCellWithReuseIdentifier: StickerCell.id)
        grid.register(ShelfHeader.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
                      withReuseIdentifier: ShelfHeader.id)
        cardView.addSubview(grid)

        gifGrid.isHidden = true
        gifGrid.onSend = { [weak self] g in
            self?.onSendGif(g)
            self?.collapseExpansion()   // a send shrinks the grown panel, as the reference app's does
        }
        gifGrid.onCaption = { [weak self] g in
            self?.onCaptionGif(g)
            self?.collapseExpansion()
        }
        // ⛔ SEARCH OPENS THE GIF SHEET (owner 2026-10-31): browsing stays in the panel like stickers;
        // Search closes the panel and brings up the tall GIF sheet, and swiping that down just closes
        // it, no keyboard forced back. The grow-in-place search stays for a host that sets no sheet.
        gifGrid.onSearch = { [weak self] in
            guard let self else { return }
            if let open = self.onOpenGifSearch { open() } else { self.expandForGifSearch() }
        }
        gifGrid.onCancelSearch = { [weak self] in self?.collapseGifSearch() }
        gifGrid.onSearchFieldEnded = { [weak self] in
            guard let self, self.searchingGifs else { return }
            self.collapseGifSearch()
        }
        gifGrid.barAtFoot = true
        gifGrid.onScrolled = { [weak self] sv in self?.barsFollowDrag(sv) }
        cardView.addSubview(gifGrid)

        emojiGrid.isHidden = true
        if emojiTab {
            emojiGrid.onInsert = { [weak self] key in self?.onInsertEmoji(key) }
            emojiGrid.onDelete = { [weak self] in self?.onDeleteBackward() }
            emojiGrid.onScrolled = { [weak self] sv in self?.barsFollowDrag(sv) }
            cardView.addSubview(emojiGrid)
        }

        popularView.isHidden = true
        if popularShelf {
            // Our own flame drawing (no system symbol, no other app's art).
            popularStripButton.setImage(UIImage(named: "ic_flame_outline")?.stripIcon(), for: .normal)
            popularStripButton.tintColor = .secondaryLabel
            popularStripButton.accessibilityLabel = "Popular"
            popularStripButton.layer.cornerRadius = 10
            popularStripButton.addTarget(self, action: #selector(popularStripTapped), for: .touchUpInside)
            popularView.onSend = { [weak self] s in self?.send(s) }
            popularView.onCreate = { [weak self] in self?.onCreate() }
            popularView.onSearch = { [weak self] in self?.openStickerSearch() }
            popularView.onScrolled = { [weak self] sv in self?.barsFollowDrag(sv) }
            popularView.flash = { [weak self] t in self?.flash(t) }
            cardView.addSubview(popularView)
        }

        var pc = UIButton.Configuration.glass()
        pc.cornerStyle = .fixed
        pc.background.cornerRadius = 10
        pc.image = UIImage(systemName: "magnifyingglass",
                           withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular))
        pc.imagePadding = 8
        pc.title = "Search stickers"
        pc.baseForegroundColor = .secondaryLabel
        pc.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
        pc.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in
            var a = a; a.font = .systemFont(ofSize: 16, weight: .regular); return a
        }
        stickerSearchPill.configuration = pc
        stickerSearchPill.contentHorizontalAlignment = .leading
        stickerSearchPill.accessibilityLabel = "Search stickers"
        stickerSearchPill.addAction(UIAction { [weak self] _ in
            guard let self, !self.editing else { return }
            self.openStickerSearch()
        }, for: .touchUpInside)
        stickerSearchPill.isHidden = true
        grid.addSubview(stickerSearchPill)

        flashLabel.font = .systemFont(ofSize: 14, weight: .medium)
        flashLabel.textColor = .label
        flashLabel.textAlignment = .center
        flashLabel.numberOfLines = 2
        flashLabel.backgroundColor = .secondarySystemBackground
        flashLabel.layer.cornerRadius = 16
        flashLabel.layer.masksToBounds = true
        flashLabel.alpha = 0
        flashLabel.isUserInteractionEnabled = false

        var sc = UIButton.Configuration.glass()
        sc.cornerStyle = .capsule
        sc.contentInsets = .zero
        sc.image = UIImage(systemName: "magnifyingglass", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        sc.baseForegroundColor = .label
        // ⛔ MAGNIFIER ONLY — owner 2026-12-01 (picture, circled): "search button has text, remove it".
        // The tiny "GIPHY" under the glass is gone; GIPHY's attribution stays in the search field
        // this button opens, which reads "Search GIPHY" (PanelGifGrid).
        searchButton.configuration = sc
        searchButton.accessibilityLabel = "Search GIPHY"
        searchButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            if let open = self.onOpenGifSearch { open() } else { self.expandForGifSearch() }
        }, for: .touchUpInside)
        cardView.addSubview(searchButton)
        // The switch floats over both grids.
        cardView.bringSubviewToFront(tabGlass)
        cardView.bringSubviewToFront(tabThumb)
        cardView.bringSubviewToFront(tabs)
        if stripAtFoot {
            // The strip's bar floats over the grid at the foot, Edit beside it.
            stripGlass.clipsToBounds = true
            stripGlass.isUserInteractionEnabled = false
            cardView.addSubview(stripGlass)
            cardView.bringSubviewToFront(strip)
            cardView.bringSubviewToFront(editButton)
        }

        deleteBar.backgroundColor = .secondarySystemBackground
        deleteBar.isHidden = true
        deleteButton.setTitleColor(.systemRed, for: .normal)
        deleteButton.setTitleColor(.tertiaryLabel, for: .disabled)
        deleteButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        deleteButton.addTarget(self, action: #selector(deleteTapped), for: .touchUpInside)
        deleteBar.addSubview(deleteButton)
        addToSetButton.setTitleColor(.label, for: .normal)
        addToSetButton.setTitleColor(.tertiaryLabel, for: .disabled)
        addToSetButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        addToSetButton.addTarget(self, action: #selector(addToSetTapped), for: .touchUpInside)
        addToSetButton.isHidden = !setsOn
        deleteBar.addSubview(addToSetButton)
        cardView.addSubview(deleteBar)

        expandDim.backgroundColor = UIColor(white: 0, alpha: 0.2)   // their content dim
        expandDim.isUserInteractionEnabled = false
        expandPan.maximumNumberOfTouches = 1
        expandPan.addTarget(self, action: #selector(expandPanned(_:)))
        expandPanDelegate.owner = self
        expandPan.delegate = expandPanDelegate
        cardView.addGestureRecognizer(expandPan)

        reload()
        applyTab()
        // Packs from the admin panel (2026-10-18): a changed catalog redraws the shelves; a server
        // sticker's file landing fills its tile in place (no full reload, so nothing flashes).
        NotificationCenter.default.addObserver(self, selector: #selector(catalogChanged),
                                               name: StickerStore.packsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(artArrived),
                                               name: StickerStore.artArrived, object: nil)
        cardView.addSubview(flashLabel)   // last: over the grids and the bars
        watchLibrary()
        watchStore()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        searchOverlay?.removeFromSuperview()
        collapseWindow?.isHidden = true
    }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: height) }

    override func layoutSubviews() {
        super.layoutSubviews()
        if window != nil { restSafeBottom = safeAreaInsets.bottom }
        // Only while the card is home. Away, its own animation lays it out; a pass from here (the
        // panel re-entering the keyboard mid-shrink) would snap its insides to the end frame.
        guard cardView.superview === self else { return }
        cardView.frame = bounds
        layoutCardSubviews()
    }

    /// The home-indicator inset to lay out with: the panel's own at rest, the remembered one (or the
    /// app window's) while the card is out, where the panel may have no window to ask.
    private var safeBottom: CGFloat {
        if cardView.superview === self, window != nil { return safeAreaInsets.bottom }
        return restSafeBottom > 0 ? restSafeBottom : (hostWindow()?.safeAreaInsets.bottom ?? safeAreaInsets.bottom)
    }

    /// Every frame, in the card's own space, so the same code lays it out in the panel, in the full-
    /// screen overlay, and on the way between.
    private func layoutCardSubviews() {
        let cb = cardView.bounds
        let w = cb.width
        let h = cb.height
        backdrop.frame = cb
        // Frames are only valid on an untransformed view; the hide lift is put back on below.
        for v in [tabs, tabGlass, editButton, strip] as [UIView] { v.transform = .identity }
        // ⛔ THE SWITCH SITS AT THE BOTTOM — owner 2026-10-17, as the reference app has it: the pack
        // strip (with the pen at its end) on top, GIFs | Stickers floating over the grid at the foot.
        // Scrolling into the grid sends the strip up and the switch down; scrolling back brings both.
        let sb = safeBottom
        let bottomInset = max(sb, 8)
        // Inset by the side margin and clipped there (owner 2026-10-18: swiping the packs slid them past
        // the panel's rounded edge). The scroll view clips, so icons leave at the margin, not the corner.
        let editW: CGFloat = 64
        strip.frame = CGRect(x: M.side, y: M.top, width: w - editW - 12 - M.side, height: M.stripH)
        editButton.frame = CGRect(x: w - editW - 8, y: M.top + (M.stripH - M.tabsH) / 2, width: editW, height: M.tabsH)
        if editGlass.superview !== editButton { editButton.insertSubview(editGlass, at: 0) }
        editGlass.frame = editButton.bounds
        editGlass.layer.cornerRadius = editButton.bounds.height / 2
        layoutStrip()
        // As long as its titles (owner 2026-12-01, "too long"); was a fixed 160.
        // Its foot is where the composer's pill rests (owner 2026-10-18, "use the bottom space the
        // composer uses"): 5 pt into the home-indicator strip, or 8 pt on a phone without one.
        let footGap = sb > 0 ? sb - 5 : 8
        tabs.frame = CGRect(x: (w - switchWidth) / 2, y: h - footGap - M.tabsH, width: switchWidth, height: M.tabsH)
        tabGlass.frame = tabs.frame.insetBy(dx: -3, dy: -3)
        tabGlass.layer.cornerRadius = tabGlass.bounds.height / 2
        layoutTabThumb()
        // While GIF search has the card, the strip and the switch are out of the way like a scroll hide.
        let hideBars = headerHidden || searchingGifs
        let up = hideBars ? strip.frame.maxY : 0
        let down = hideBars ? h - tabGlass.frame.minY : 0
        for v in [editButton, strip] as [UIView] { v.transform = CGAffineTransform(translationX: 0, y: -up) }
        for v in [tabs, tabGlass, tabThumb] as [UIView] { v.transform = CGAffineTransform(translationX: 0, y: down) }
        for v in [tabs, tabGlass, tabThumb, editButton, strip] as [UIView] { v.alpha = hideBars ? 0 : 1 }
        if editing { tabs.alpha = 0; tabGlass.alpha = 0; tabThumb.alpha = 0 }   // the Delete bar takes the foot while editing
        if stripAtFoot {
            // The bar is as wide as its icons, centred in the room Edit leaves, never wider than it.
            // Scrolling into the stickers sends it down, as the switch went; the Delete bar takes
            // the foot while editing, so the bar goes and Done rides above the Delete bar.
            // ⛔ EDIT IS SMALL AND ON THE BAR'S RIGHT — owner 2026-10-19 (build at 486b4111 showed it at
            // the top right). The bar stays centred whether Edit shows or not, with Edit's slot kept
            // free on both sides, so a late show/hide of Edit can never leave the two out of step.
            // ⛔ BARS ON TOP, THE SWITCH AT THE FOOT (owner 2026-10-31, his screenshots: "make it
            // exactly like this"). Stickers: the pack bar centred at the top, Edit at its right.
            // GIFs: their shelves bar at the top (drawn by the GIF grid). Both: GIFs | Stickers
            // floating at the foot, and on GIFs a round search as tall as the switch at the foot's right.
            for v in [stripGlass, strip, editButton] as [UIView] { v.transform = .identity }
            let pad: CGFloat = 6
            let smallEditW: CGFloat = 48, smallEditH: CGFloat = 28
            let barsOff = shelvesOff   // the Emoji tab hides the sticker bars like GIFs does
            let editRoom: CGFloat = (editButton.isHidden || barsOff) ? 0 : smallEditW + 8
            let room = w - 2 * M.side - 2 * editRoom
            let barW = min(room, strip.contentSize.width + 2 * pad)
            let barY = M.top
            let bar = CGRect(x: (w - barW) / 2, y: barY, width: barW, height: M.stripH)
            stripGlass.frame = bar
            stripGlass.layer.cornerRadius = M.stripH / 2
            strip.frame = bar.insetBy(dx: pad, dy: 0)
            editButton.frame = CGRect(x: w - M.side - smallEditW, y: barY + (M.stripH - smallEditH) / 2,
                                      width: smallEditW, height: smallEditH)
            editGlass.frame = editButton.bounds
            editGlass.layer.cornerRadius = smallEditH / 2
            // ⛔ SCROLLING INTO THE STICKERS HIDES BOTH BARS (owner 2026-11-01, "exactly like before"):
            // the top row leaves upward, the switch leaves downward, the grid takes the room. Done
            // stays while editing. The GIF tab does the same with its own shelves row.
            let hide = (headerHidden && !editing) || searchingGifs
            for v in [stripGlass, strip] as [UIView] { v.alpha = editing || barsOff || hide ? 0 : 1 }
            // No glass behind the top bar (owner 2026-10-31): the icons sit on the panel itself.
            stripGlass.isHidden = true
            editButton.alpha = hide ? 0 : 1
            let lift = hide ? bar.maxY : 0
            for v in [strip, editButton] as [UIView] { v.transform = CGAffineTransform(translationX: 0, y: -lift) }
            if AppFeatures.stickerPanelGifs {
                let switchW = switchWidth   // hugs its titles (owner 2026-12-01)
                // Back to identity first: a frame set on a shifted view lands shifted the other way,
                // which is how the switch jumped up the panel on scroll.
                for v in [tabs, tabGlass, tabThumb] as [UIView] { v.transform = .identity }
                tabs.frame = CGRect(x: (w - switchW) / 2, y: h - footGap - M.tabsH, width: switchW, height: M.tabsH)
                tabGlass.frame = tabs.frame.insetBy(dx: -3, dy: -3)
                tabGlass.layer.cornerRadius = tabGlass.bounds.height / 2
                layoutTabThumb()
                let drop = hide ? h - tabGlass.frame.minY : 0
                for v in [tabs, tabGlass, tabThumb] as [UIView] {
                    v.transform = CGAffineTransform(translationX: 0, y: drop)
                    v.alpha = editing || hide ? 0 : 1
                }
                let sSize = M.tabsH + 6   // the switch's glass height (owner 2026-11-01)
                searchButton.transform = .identity
                searchButton.frame = CGRect(x: w - M.side - sSize, y: tabs.frame.midY - sSize / 2,
                                            width: sSize, height: sSize)
                searchButton.transform = CGAffineTransform(translationX: 0, y: drop)
                searchButton.alpha = gifsOn && !editing && !hide ? 1 : 0
                searchButton.isUserInteractionEnabled = gifsOn && !editing && !hide
            } else {
                searchButton.alpha = 0
                searchButton.isUserInteractionEnabled = false
            }
            let gridTop = hide ? 0 : barY + M.stripH + 6
            grid.frame = CGRect(x: 0, y: gridTop, width: w, height: max(0, h - gridTop))
            let gifsUp = hide && !searchingGifs
            gifGrid.barHidden = gifsUp
            let gifTop = gifsUp ? 0 : M.top
            gifGrid.frame = CGRect(x: 0, y: gifTop, width: w, height: max(0, h - gifTop))
            gifGrid.footGap = footGap
            gifGrid.bottomRoom = M.tabsH + 16
            gifGrid.layoutIfNeeded()   // inside the hide animation, so its row and grid move with the rest
            if popularShelf {
                // In the grid's place, under the pack strip (it rides the strip's hide like the grid).
                popularView.frame = CGRect(x: 0, y: gridTop, width: w, height: max(0, h - gridTop))
                popularView.bottomRoom = bottomInset + M.tabsH + 16
            }
            layoutStickerSearch(w: w)
            flashLabel.frame = flashFrame(w: w)
            if emojiTab {
                emojiGrid.barHidden = gifsUp
                emojiGrid.frame = CGRect(x: 0, y: gifTop, width: w, height: max(0, h - gifTop))
                emojiGrid.footGap = footGap
                emojiGrid.switchH = M.tabsH
                emojiGrid.bottomRoom = bottomInset + M.tabsH + 16
                emojiGrid.layoutIfNeeded()
            }
            // Room under the last row for the floating switch (and the Delete bar while editing).
            grid.contentInset.bottom = bottomInset + M.tabsH + 16 + (editing ? 44 : 0)
            let barH = 44 + sb
            deleteBar.frame = CGRect(x: 0, y: h - barH, width: w, height: barH)
            layoutEditBar(w)
            if lastGridWidth != w { lastGridWidth = w; gridWidthChanged() }
            return
        }
        let gridTop = headerHidden ? 0 : strip.frame.maxY
        grid.frame = CGRect(x: 0, y: gridTop, width: w, height: max(0, h - gridTop))
        gifGrid.frame = CGRect(x: 0, y: M.top, width: w, height: max(0, h - M.top))
        // Searching, the system keyboard covers the card's foot: room for it under the last row.
        gifGrid.bottomRoom = searchingGifs ? (StickerPanelHeight.current + 8) : (M.tabsH + 16)
        // Room under the last row for the floating switch (and the Delete bar while editing).
        grid.contentInset.bottom = bottomInset + (tabs.isHidden ? 8 : M.tabsH + 16) + (editing ? 44 : 0)
        let barH = 44 + sb
        deleteBar.frame = CGRect(x: 0, y: h - barH, width: w, height: barH)
        layoutEditBar(w)
        if lastGridWidth != w { lastGridWidth = w; gridWidthChanged() }
    }
    private var lastGridWidth: CGFloat = 0

    /// Delete across the bar; with sets on, "Add to Set" on the left half and Delete on the right.
    private func layoutEditBar(_ w: CGFloat) {
        addToSetButton.isHidden = !setsOn
        if setsOn {
            addToSetButton.frame = CGRect(x: 0, y: 0, width: w / 2, height: 44)
            deleteButton.frame = CGRect(x: w / 2, y: 0, width: w / 2, height: 44)
        } else {
            deleteButton.frame = CGRect(x: 0, y: 0, width: w, height: 44)
        }
    }

    /// A new width can change how many stickers a row holds, and so how many a pack's two-row
    /// preview shows (owner 2026-10-21): then the item counts change too, not only the layout.
    private func gridWidthChanged() {
        let cols = columns
        if cols != lastColumns, sections.contains(where: { $0.preview }) {
            lastColumns = cols
            grid.reloadData()
        } else {
            lastColumns = cols
            grid.collectionViewLayout.invalidateLayout()
        }
    }
    private var lastColumns = 0

    /// The search field rides at the top of the Stickers grid, in room the grid's top inset leaves.
    private func layoutStickerSearch(w: CGFloat) {
        let on = stickerSearchOn && stickersOn
        stickerSearchPill.isHidden = !on
        stickerSearchPill.alpha = editing ? 0.4 : 1
        stickerSearchPill.frame = CGRect(x: M.side, y: -Self.searchPillRoom + 4, width: max(0, w - 2 * M.side), height: 36)
        let top: CGFloat = on ? Self.searchPillRoom : 0
        guard grid.contentInset.top != top else { return }
        let wasAtTop = grid.contentOffset.y <= -grid.adjustedContentInset.top + 1
        grid.contentInset.top = top
        if wasAtTop { grid.contentOffset = CGPoint(x: 0, y: -grid.adjustedContentInset.top) }
    }

    /// The search sheet, over the chat. The HOST's send and make are handed over (not this panel's),
    /// so a send still lands if the panel goes down while the sheet is up.
    private func openStickerSearch() {
        guard !editing else { return }
        let send = onSend, make = onCreate
        collapseExpansion()
        StickerSearchDoor.present(onSend: { s in send(s) }, onMake: { make() })
    }

    private func flashFrame(w: CGFloat) -> CGRect {
        let maxW = max(0, w - 48)
        let size = flashLabel.sizeThatFits(CGSize(width: maxW, height: 80))
        let fw = min(maxW, size.width), fh = max(34, size.height + 8)
        return CGRect(x: (w - fw) / 2, y: M.top + M.stripH + 12, width: fw, height: fh)
    }

    private func flash(_ text: String) {
        flashLabel.text = "  \(text)  "
        flashLabel.frame = flashFrame(w: cardView.bounds.width)
        flashLabel.layer.removeAllAnimations()
        cardView.bringSubviewToFront(flashLabel)
        UIView.animate(withDuration: 0.2) { self.flashLabel.alpha = 1 }
        UIView.animate(withDuration: 0.3, delay: 1.8, options: [.allowUserInteraction]) { self.flashLabel.alpha = 0 }
    }

    /// `@Observable` in UIKit: the library's upload / sharing states redraw the tiles' small lines.
    /// One-shot tracking, re-armed on each change.
    private func watchLibrary() {
        withObservationTracking {
            _ = StickerLibrary.shared.records
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.watchLibrary()
                self.refreshNotes()
            }
        }
    }

    /// The small line on each visible tile (upload failed, sharing, removed), no reload.
    private func refreshNotes() {
        for ip in grid.indexPathsForVisibleItems {
            guard sections.indices.contains(ip.section), !isCreate(ip), let s = sticker(at: ip),
                  let c = grid.cellForItem(at: ip) as? StickerCell else { continue }
            c.setNote(StickerTileActions.noteText(for: s))
            c.setUpload(Self.uploadMark(for: s))
        }
    }

    /// ⛔ A NEW STICKER SHOWS AT ONCE (owner 2026-12-03). The panel used to read the store only when
    /// it came back on screen, so a sticker added while it was up (a video still encoding when
    /// Create was tapped, one made on another phone) waited for the next open. A sticker that joins
    /// Saved now redraws the shelves in place. Only Saved is watched: Recently Used keeps its order
    /// while the panel is up (a send must not reshuffle the tiles under the finger).
    private func watchStore() {
        withObservationTracking {
            _ = StickerStore.shared.favorites
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.watchStore()
                guard self.window != nil, !self.editing else { return }
                let shown = Set(self.sections.first(where: { $0.shelf == .favorites })?.stickers.map(\.id) ?? [])
                let now = StickerStore.shared.favoritesShown.map(\.id)
                if now.contains(where: { !shown.contains($0) }) { self.reload(animated: true) }
            }
        }
    }

    /// The ring while a sticker I made is still uploading, the retry mark when its upload failed.
    private static func uploadMark(for s: Sticker) -> StickerCell.UploadMark {
        guard s.isMine, StickerFeatures.library else { return .none }
        switch s.uploadState {
        case .local?, .uploading?: return .uploading
        case .failed?: return .failed
        default: return .none
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        StickerPlayerView.setPanelScrolling(false)   // a panel closed mid-fling must not stay frozen
        VideoStickerEngine.shared.noteScrollEnded()
        // Back on screen: pick up what changed while away (a sticker just sent, one just made).
        if window != nil, !editing { reload() }
        if window != nil { gifGrid.refreshLocalShelf() }
        if window != nil {
            let store = StickerStore.shared
            var held = store.favoritesShown + store.recentsShown
            if setsOn {
                StickerSets.shared.refreshIfStale()   // another phone's changes, at most once a minute
                SharedStickerSets.shared.refresh()     // the sets I added from links, same pace
                held += StickerSets.shared.sets.flatMap { StickerSets.shared.stickers(in: $0) }
            }
            // Stills for the first 40 moving / public tiles, MP4s for the first 15 (SPEC 7.1).
            StickerMediaCache.shared.prefetch(held.filter { $0.isVideo || $0.isPublic })
            StickerRemovedWatch.check(held) { [weak self] in self?.refreshNotes() }
            if popularOn { popularView.loadIfNeeded() }
        }
    }

    // MARK: GIF search: grow to full screen in place, shrink back on X (owner 2026-10-18)

    private func expandForGifSearch() {
        guard !searchingGifs else {
            gifGrid.focusSearchField()
            return
        }
        guard let hostWin = hostWindow() ?? window else { return }
        // Search from the grown panel: the card leaves its grow window from where it is (the branch
        // below), the composer goes back down behind the search page.
        if expansionLive { endExpansionForSearch() }
        transitionGen += 1
        searchingGifs = true
        headerHidden = false

        // Where the card is on screen now, in the app window's space.
        let startFrame: CGRect
        if let cw = collapseWindow, cardView.superview === cw {
            // Tapped Search again while it was still shrinking: grow from where it is.
            startFrame = cardView.layer.presentation()?.frame ?? cardView.frame
            cw.isHidden = true
            collapseWindow = nil
        } else if cardView.window != nil {
            startFrame = hostWin.convert(cardView.bounds, from: cardView)
        } else {
            let panelH = bounds.height > 0 ? bounds.height : height
            startFrame = CGRect(x: 0, y: hostWin.bounds.height - panelH, width: hostWin.bounds.width, height: panelH)
        }

        let ov = PassthroughOverlayView(frame: hostWin.bounds)
        ov.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        ov.targetView = cardView
        ov.onTouch = { [weak self] in self?.onTouch() }
        hostWin.addSubview(ov)
        searchOverlay?.removeFromSuperview()
        searchOverlay = ov

        backdrop.isHidden = false
        UIView.performWithoutAnimation {
            ov.addSubview(cardView)
            cardView.frame = startFrame
            layoutCardSubviews()
            cardView.layoutIfNeeded()
        }

        gifGrid.setSearching(true)
        // The composer arms its resign first, so the field can let go for the search field's keys.
        onBeginGifSearch()
        gifGrid.focusSearchField()

        let topInset = max(hostWin.safeAreaInsets.top, 12)
        let expandedFrame = CGRect(x: 0, y: topInset, width: hostWin.bounds.width, height: hostWin.bounds.height - topInset)
        UIView.animate(withDuration: 0.38, delay: 0, usingSpringWithDamping: 0.92, initialSpringVelocity: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.cardView.frame = expandedFrame
            self.cardView.layer.cornerRadius = 28
            self.layoutCardSubviews()
            self.cardView.layoutIfNeeded()
        }
    }

    func collapseGifSearch() {
        guard searchingGifs else { return }
        transitionGen += 1
        let gen = transitionGen
        searchingGifs = false
        headerHidden = false

        let hostWin = hostWindow() ?? searchOverlay?.window ?? window
        let currentFrame = cardView.layer.presentation()?.frame ?? cardView.frame

        gifGrid.setSearching(false)
        onWillCollapseGifSearch()

        // The card goes into a window above the keyboard's, so the panel coming back under it never
        // shows through and nothing on the way down is cut by the keyboard.
        if let scene = hostWin?.windowScene {
            let maxLevel = scene.windows.map(\.windowLevel.rawValue).max() ?? 10_000_001
            let cw = PassthroughWindow(windowScene: scene)
            cw.frame = hostWin?.bounds ?? scene.screen.bounds
            cw.windowLevel = UIWindow.Level(rawValue: maxLevel + 1)
            cw.backgroundColor = .clear
            cw.overrideUserInterfaceStyle = hostWin?.overrideUserInterfaceStyle ?? .unspecified
            cw.targetView = cardView
            cw.onTouch = { [weak self] in self?.onTouch() }
            cw.isHidden = false
            collapseWindow?.isHidden = true
            collapseWindow = cw

            UIView.performWithoutAnimation {
                cw.addSubview(cardView)
                cardView.frame = currentFrame
                cardView.layoutIfNeeded()
                searchOverlay?.removeFromSuperview()
                searchOverlay = nil
            }
        }

        // The field takes the responder back with this panel as its keys: the panel is up again at
        // once, under the card, so the composer settles on the same height it left.
        onRestorePanelFocus()

        let winBounds = hostWin?.bounds ?? cardView.superview?.bounds ?? .zero
        let targetH = bounds.height > 0 ? bounds.height : height
        let collapsedFrame = CGRect(x: 0, y: winBounds.height - targetH, width: winBounds.width, height: targetH)

        UIView.animate(withDuration: 0.36, delay: 0, usingSpringWithDamping: 0.92, initialSpringVelocity: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.cardView.frame = collapsedFrame
            self.cardView.layer.cornerRadius = Self.restRadius
            self.layoutCardSubviews()
            self.cardView.layoutIfNeeded()
        } completion: { [weak self] _ in
            guard let self, self.transitionGen == gen, !self.searchingGifs else { return }
            self.homeWhenPanelLands(gen: gen, target: collapsedFrame, tries: 0)
        }
    }

    /// ⛔ THE CARD WAITS FOR THE PANEL (owner 2026-10-18, build 973: "it goes small, disappears, and
    /// another one comes up"). Taking the responder back makes iOS raise this panel with its own
    /// keyboard slide, which often outlasts the card's spring. Moving the card home while the panel
    /// was still low dropped it into a view mid-rise: the card vanished and a second panel came up.
    /// So the card stays on top, already where it belongs, until the panel's on-screen frame (read
    /// from the presentation layers, the frame as drawn) sits under it. Then the swap shows nothing.
    /// About a second at most, then home anyway, so nothing can be left floating.
    private func homeWhenPanelLands(gen: Int, target: CGRect, tries: Int) {
        guard transitionGen == gen, !searchingGifs else { return }
        var landed = false
        if let win = window, let pl = layer.presentation() {
            let wl = win.layer.presentation() ?? win.layer
            let f = pl.convert(pl.bounds, to: wl)
            landed = abs(f.minY - target.minY) < 1 && abs(f.height - target.height) < 1
        }
        if landed || tries >= 60 {
            putCardHome()
            onDidCollapseGifSearch()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { [weak self] in
            self?.homeWhenPanelLands(gen: gen, target: target, tries: tries + 1)
        }
    }

    /// ⛔ THE CARD'S TOP CORNERS AT REST FOLLOW THE SYSTEM KEYBOARD'S (owner 2026-11-06: scrolled GIFs
    /// showed square past the panel's rounded top corners). The keyboard behind this panel is rounded on
    /// iOS 26, so the card clips to the same curve; older systems keep the square panel.
    static var restRadius: CGFloat {
        if #available(iOS 26, *) { return 26 }
        return 0
    }

    /// Back in the panel, square, keyboard background, no extra window or overlay left behind.
    private func putCardHome() {
        UIView.performWithoutAnimation {
            backdrop.isHidden = true
            cardView.layer.cornerRadius = Self.restRadius
            if cardView.superview !== self { addSubview(cardView) }
            cardView.frame = bounds
            layoutCardSubviews()
            cardView.layoutIfNeeded()
        }
        searchOverlay?.removeFromSuperview()
        searchOverlay = nil
        collapseWindow?.isHidden = true
        collapseWindow = nil
    }

    /// No animation: the chat is leaving, the panel is going, or the field was resigned from outside.
    /// Also ends a grow at once (no animation).
    func tearDownSearchOverlay() {
        if slidingAway { return }   // the slide-down puts the card home itself when it lands
        transitionGen += 1
        let was = searchingGifs
        let wasGrown = expansionLive
        if wasGrown { dropExpansionState() }
        searchingGifs = false
        gifGrid.setSearching(false)
        if gifGrid.searchField.isFirstResponder {
            _ = gifGrid.searchField.resignFirstResponder()
        }
        guard was || wasGrown || cardView.superview !== self else { return }
        putCardHome()
    }

    // MARK: Drag to grow / shrink (owner 2026-10-18, see the note on `onExpansionLift`)

    /// The pan may start here: vertical, the panel at rest or grown (never mid GIF search or editing);
    /// on a grid only DOWN, only when that grid is at its top, only while grown; elsewhere (strip, tab
    /// band, the GIF search pill) up from rest or down from grown.
    fileprivate func expandShouldBegin(_ pan: UIPanGestureRecognizer) -> Bool {
        guard AppFeatures.stickerPanelGrow, !searchingGifs, !editing, !slidingAway, !dragInFlight else { return false }
        if cardView.superview === self {
            guard window != nil, hostWindow() != nil else { return false }
        } else {
            guard expansionLive else { return false }
        }
        let v = pan.velocity(in: cardView)
        guard abs(v.y) > abs(v.x) else { return false }
        let grown = currentLift() > 0.5
        let p = pan.location(in: cardView)
        // The tab band at the foot is its own row (see `hitTest`), even where the grid runs under it.
        let inBand = !tabs.isHidden && tabs.alpha > 0.01 && tabGlass.frame.insetBy(dx: -10, dy: -10).contains(p)
        var hit = inBand ? nil : cardView.hitTest(p, with: nil)
        while let h = hit, h !== cardView {
            if let s = h as? UIScrollView, s === grid || s === gifGrid.scrollView || s === popularView.scrollView {
                let atTop = s.contentOffset.y <= -s.adjustedContentInset.top + 1
                return grown && atTop && v.y > 0
            }
            hit = h.superview
        }
        return grown ? v.y > 0 : v.y < 0
    }

    // ⛔ THE BAR DRAGS THE PANEL TOO — owner 2026-10-19 (build 979, "does not support resizing"). The
    // reference app's grow pan sits on the container holding BOTH its message bar and the panel, so a
    // drag on the bar (the field, when its text does not scroll) grows / shrinks it. Ours lived only on
    // the card, whose bands hide on scroll, so most drags never reached it. The composer owns a second
    // pan and hands it here: same rules as a drag from the band, same handler.
    /// May a drag on the composer's bar start a grow (up from rest) or a shrink (down from grown)?
    func barPanShouldBegin(_ pan: UIPanGestureRecognizer) -> Bool {
        guard AppFeatures.stickerPanelGrow, !searchingGifs, !editing, !slidingAway, !dragInFlight else { return false }
        if cardView.superview === self {
            guard window != nil, hostWindow() != nil else { return false }
        } else {
            guard expansionLive else { return false }
        }
        let v = pan.velocity(in: nil)
        guard abs(v.y) > abs(v.x) else { return false }
        return currentLift() > 0.5 ? v.y > 0 : v.y < 0
    }

    /// The composer's bar pan, driven exactly like the card's own.
    func barPanned(_ pan: UIPanGestureRecognizer) { expandPanned(pan) }

    /// The grids and the strip wait for this pan to fail, the way theirs makes every pan inside wait.
    fileprivate func expandShouldWait(for other: UIGestureRecognizer) -> Bool {
        guard AppFeatures.stickerPanelGrow, other is UIPanGestureRecognizer,
              let sv = other.view as? UIScrollView else { return false }
        return sv.isDescendant(of: cardView)
    }

    /// The lift as drawn: a settle stopped half way leaves the card's frame where it was.
    private func currentLift() -> CGFloat {
        guard expansionLive, restCardFrame.height > 0 else { return 0 }
        return max(0, cardView.frame.height - restCardFrame.height)
    }

    @objc private func expandPanned(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            dragInFlight = true
            if let a = expandAnimator {
                // Caught mid-settle: stop where it is drawn and carry on from there.
                expandAnimator = nil
                a.stopAnimation(true)
            }
            if cardView.superview === self {
                guard liftCardForExpansion() else { return }
            }
            lift = currentLift()
            liftAtStart = lift
        case .changed:
            guard expansionLive else { return }
            // Screen space: the card changes window on the way out, both windows fill the screen.
            let ty = pan.translation(in: nil).y
            applyLift(min(liftRange, max(0, liftAtStart - ty)))
        case .ended, .cancelled, .failed:
            dragInFlight = false
            guard expansionLive else { return }
            // Their rule: a quarter of the way from where the drag began decides; short of that the
            // panel goes back. Theirs reads a velocity that is always zero; a real flick (600 pt/s)
            // counts here, so a short fast swipe is not lost.
            let moved = lift - liftAtStart
            let vy = pan.velocity(in: nil).y
            let open: Bool
            if abs(moved) > liftRange * 0.25 { open = moved > 0 }
            else if abs(vy) > 600 { open = vy < 0 }
            else { open = liftAtStart >= liftRange * 0.5 }
            settleExpansion(open: open)
        default:
            break
        }
    }

    /// Takes the card out of the keyboard into a window above it, exactly over the panel.
    private func liftCardForExpansion() -> Bool {
        guard let hostWin = hostWindow() ?? window, let scene = hostWin.windowScene else { return false }
        let restH = bounds.height > 0 ? bounds.height : height
        let winB = hostWin.bounds
        restCardFrame = CGRect(x: 0, y: winB.height - restH, width: winB.width, height: restH)
        let composerTop = composerTopInWindow() ?? (restCardFrame.minY - 56)
        chromeH = max(0, restCardFrame.minY - composerTop)
        // Theirs: screen minus max(status bar, safe top) minus 10 minus the composer. Here the chat's
        // navigation bar stays visible (theirs pushes the whole chat back as a sheet), so the bar
        // stops 10 pt under whichever is lower.
        let statusH = scene.statusBarManager?.statusBarFrame.height ?? 0
        let ceiling = max(hostWin.safeAreaInsets.top, statusH, expansionCeilingInWindow() ?? 0)
        liftRange = max(0, composerTop - (ceiling + 10))
        guard liftRange > 40 else { return false }

        let maxLevel = scene.windows.map(\.windowLevel.rawValue).max() ?? 10_000_001
        let cw = PassthroughWindow(windowScene: scene)
        cw.frame = winB
        cw.windowLevel = UIWindow.Level(rawValue: maxLevel + 1)
        cw.backgroundColor = .clear
        cw.overrideUserInterfaceStyle = hostWin.overrideUserInterfaceStyle
        cw.targetView = cardView
        cw.onTouch = { [weak self] in self?.onTouch() }
        expandDim.alpha = 0
        expandDim.frame = CGRect(x: 0, y: 0, width: winB.width, height: max(0, composerTop))
        cw.addSubview(expandDim)
        cw.isHidden = false
        collapseWindow?.isHidden = true
        collapseWindow = cw

        transitionGen += 1
        expansionLive = true
        lift = 0
        backdrop.isHidden = false
        UIView.performWithoutAnimation {
            cw.addSubview(cardView)
            cardView.frame = restCardFrame
            layoutCardSubviews()
            cardView.layoutIfNeeded()
        }
        return true
    }

    /// One height for everything that follows it: the card, its corners, the dim, the composer.
    private func applyLift(_ l: CGFloat) {
        lift = l
        let f = restCardFrame
        let frac = liftRange > 0 ? min(1, l / liftRange) : 0
        cardView.frame = CGRect(x: f.minX, y: f.minY - l, width: f.width, height: f.height + l)
        cardView.layer.cornerRadius = max(Self.restRadius, 10 * frac)
        expandDim.alpha = frac
        expandDim.frame.size.height = max(0, f.minY - chromeH - l)
        layoutCardSubviews()
        onExpansionLift(l)
    }

    private func settleExpansion(open: Bool) {
        let target = open ? liftRange : 0
        let a = UIViewPropertyAnimator(duration: MediaOpen.storyEditorDuration, timingParameters: MediaOpen.storyEditorCurve)
        a.addAnimations {
            self.applyLift(target)
            self.cardView.layoutIfNeeded()
        }
        a.addCompletion { [weak self, weak a] pos in
            guard let self, let a, self.expandAnimator === a else { return }
            self.expandAnimator = nil
            if pos == .end, target == 0 { self.finishExpansionHome() }
        }
        expandAnimator?.stopAnimation(true)
        expandAnimator = a
        a.startAnimation()
    }

    /// Back at the keyboard's height: the card goes home into the panel, which never moved.
    private func finishExpansionHome() {
        guard expansionLive else { return }
        dropExpansionState()
        putCardHome()
    }

    /// The grow's own state, nothing moved: the caller puts the card where it belongs.
    private func dropExpansionState() {
        if let a = expandAnimator {
            expandAnimator = nil
            a.stopAnimation(true)
        }
        expansionLive = false
        lift = 0
        expandDim.removeFromSuperview()
        onExpansionLift(0)
    }

    /// A sticker or GIF was sent from the grown panel: back to the keyboard's height (theirs calls
    /// `collapseInput` in the send's own update).
    func collapseExpansion() {
        guard expansionLive, !slidingAway else { return }
        settleExpansion(open: false)
    }

    /// GIF search starts from the grown panel. The search page covers the composer, which goes
    /// back down behind it; the card itself is moved on by `expandForGifSearch`.
    private func endExpansionForSearch() {
        if let a = expandAnimator {
            expandAnimator = nil
            a.stopAnimation(true)
        }
        expansionLive = false
        lift = 0
        expandDim.removeFromSuperview()
        UIView.animate(withDuration: 0.38, delay: 0, usingSpringWithDamping: 0.92, initialSpringVelocity: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.onExpansionLift(0)
        }
    }

    /// The keys are going (a tap on the chat, the keyboard button) while grown: the card slides down
    /// off the screen with them and the composer comes down with it, instead of snapping. The panel
    /// may already be out of the keyboard by then; the card goes home once it is out of sight.
    func slideExpansionAway() {
        guard expansionLive, !slidingAway else { return }
        if let a = expandAnimator {
            expandAnimator = nil
            a.stopAnimation(true)
        }
        expansionLive = false
        slidingAway = true
        let f = cardView.frame
        let bottom = cardView.superview?.bounds.height ?? (f.maxY + f.height)
        let a = UIViewPropertyAnimator(duration: MediaOpen.storyEditorDuration, timingParameters: MediaOpen.storyEditorCurve)
        a.addAnimations {
            self.cardView.frame = CGRect(x: f.minX, y: bottom, width: f.width, height: f.height)
            self.expandDim.alpha = 0
            self.onExpansionLift(0)
        }
        a.addCompletion { [weak self] _ in
            guard let self else { return }
            self.slidingAway = false
            self.lift = 0
            self.expandDim.removeFromSuperview()
            // Never left floating: home (and the grow window hidden) whatever happened meanwhile.
            guard !self.searchingGifs else { return }
            self.putCardHome()
        }
        a.startAnimation()
    }

    // MARK: Data

    @objc private func catalogChanged() {
        guard !editing else { return }   // the Delete bar's ticks would lose their rows
        reload()
    }

    @objc private func artArrived() {
        for ip in grid.indexPathsForVisibleItems {
            guard !isCreate(ip), let st = sticker(at: ip), let c = grid.cellForItem(at: ip) as? StickerCell else { continue }
            if Self.playsAsVideo(st) { continue }   // its own view fetches its pictures
            let px = Int(itemSide * min(UIScreen.main.scale, 2))
            c.show(url: StickerStore.shared.fileURL(for: st), pixelSize: px)
        }
        buildStrip()
    }

    /// `animated`: a change I made in the panel itself (Favorites add/remove, Delete). The shelves
    /// diff in place, so a sticker fades out and the rest slide over, and a Favorites shelf opens or
    /// closes instead of every pack jumping; the pack strip cross-fades. Catalog changes, first fill
    /// and returning to the panel stay a plain reload.
    @MainActor func reload(animated: Bool = false) {
        let store = StickerStore.shared
        // What the grid shows now, read before `sections` changes (nil = not on screen or not in step).
        let before = animated && grid.window != nil ? syncedGridKeys() : nil
        // The *Shown lists leave out what the admin panel hides (2026-10-19).
        let recents = store.recentsShown, favorites = store.favoritesShown
        var s: [Section] = [Section(shelf: .recents, stickers: recents)]
        if !favorites.isEmpty { s.append(Section(shelf: .favorites, stickers: favorites)) }
        // My sets, each its own shelf and tab after Saved (2026-12-01). An empty one shows a hint line.
        let mySets = setsOn ? StickerSets.shared.sets : []
        for st in mySets { s.append(Section(shelf: .set(st), stickers: StickerSets.shared.stickers(in: st))) }
        // Sets I added from someone's link (owner 2026-12-04), each its own tab after mine.
        for st in (setsOn ? SharedStickerSets.shared.added.filter(\.isLive) : []) {
            s.append(Section(shelf: .shared(st), stickers: st.items.compactMap { StickerSets.shared.sticker(for: $0) }))
        }
        for p in store.packs { s.append(Section(shelf: .pack(p), stickers: p.stickers, preview: !store.isAdded(p.id))) }
        allSections = s
        sections = shownSections(s)
        let anyMine = !recents.isEmpty || !favorites.isEmpty || mySets.contains { !$0.items.isEmpty }
        editButton.isHidden = !anyMine || !stickersOn || !AppFeatures.stickerEdit
        if editing && !anyMine { endEditing() }
        guard let before else {
            grid.reloadData()
            buildStrip()
            if stripAtFoot { layoutCardSubviews() }   // the bar's width follows its icons and Edit
            playSetEntranceIfNeeded()
            return
        }
        if UIAccessibility.isReduceMotionEnabled || !applyGridDiff(from: before) {
            // Reduce Motion (nothing slides), or a change the diff does not cover: one short cross-fade.
            UIView.transition(with: grid, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction],
                              animations: { self.grid.reloadData() })
        }
        UIView.transition(with: strip, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction],
                          animations: { self.buildStrip() })
        if stripAtFoot {
            UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.layoutCardSubviews()
            }
        }
        playSetEntranceIfNeeded()
    }

    /// One key per shelf and one per tile, in the order cellForItemAt draws them: the create tile,
    /// each shown sticker, the "+N" tile. Reads the current `sections`.
    private func gridKeys() -> [(shelf: String, items: [String])] {
        sections.indices.map { i -> (shelf: String, items: [String]) in
            let sec = sections[i]
            var items: [String] = sec.shelf == .recents ? ["+create"] : []
            items += sec.stickers.prefix(shownCount(i)).map(\.id)
            if moreCount(i) > 0 { items.append("+more\(moreCount(i))") }
            if isHintSection(i) { items.append("+hint") }
            return (shelf: sec.shelf.key, items: items)
        }
    }

    /// `gridKeys()`, but only when the grid has already counted exactly these rows (asking it also
    /// makes it load any pending reload first), so a batch update can never start from the wrong count.
    private func syncedGridKeys() -> [(shelf: String, items: [String])]? {
        let keys = gridKeys()
        guard grid.numberOfSections == keys.count,
              keys.indices.allSatisfy({ grid.numberOfItems(inSection: $0) == keys[$0].items.count })
        else { return nil }
        return keys
    }

    /// Applies old → current `sections` as section/item deletes and inserts. False (nothing done) when
    /// the shelves that stay changed order or a key repeats; the caller then reloads.
    private func applyGridDiff(from old: [(shelf: String, items: [String])]) -> Bool {
        let new = gridKeys()
        let oldKeys = old.map(\.shelf), newKeys = new.map(\.shelf)
        guard Set(oldKeys).count == oldKeys.count, Set(newKeys).count == newKeys.count else { return false }
        let kept = Set(oldKeys).intersection(newKeys)
        guard oldKeys.filter(kept.contains) == newKeys.filter(kept.contains) else { return false }
        var deadSections = IndexSet(), bornSections = IndexSet()
        var deadItems: [IndexPath] = [], bornItems: [IndexPath] = []
        for (i, k) in oldKeys.enumerated() where !kept.contains(k) { deadSections.insert(i) }
        for (i, k) in newKeys.enumerated() where !kept.contains(k) { bornSections.insert(i) }
        for (ni, k) in newKeys.enumerated() where kept.contains(k) {
            guard let oi = oldKeys.firstIndex(of: k) else { continue }
            for change in new[ni].items.difference(from: old[oi].items) {
                switch change {
                case .remove(let at, _, _): deadItems.append(IndexPath(item: at, section: oi))
                case .insert(let at, _, _): bornItems.append(IndexPath(item: at, section: ni))
                }
            }
        }
        guard !(deadSections.isEmpty && bornSections.isEmpty && deadItems.isEmpty && bornItems.isEmpty) else { return true }
        grid.performBatchUpdates {
            self.grid.deleteSections(deadSections)
            self.grid.insertSections(bornSections)
            self.grid.deleteItems(at: deadItems)
            self.grid.insertItems(at: bornItems)
        }
        return true
    }

    private func isCreate(_ ip: IndexPath) -> Bool { sections[ip.section].shelf == .recents && ip.item == 0 }

    /// An empty set's shelf: one line, "Hold any sticker and tap Add to Set." (2026-12-01).
    private func isHintSection(_ s: Int) -> Bool {
        sections[s].shelf.setId != nil && sections[s].stickers.isEmpty
    }
    private func isHint(_ ip: IndexPath) -> Bool { isHintSection(ip.section) && ip.item == 0 }

    private func sticker(at ip: IndexPath) -> Sticker? {
        let sec = sections[ip.section]
        let i = sec.shelf == .recents ? ip.item - 1 : ip.item
        guard i >= 0, i < shownCount(ip.section) else { return nil }
        return sec.stickers.indices.contains(i) ? sec.stickers[i] : nil
    }

    // MARK: Pack preview (owner 2026-10-21)

    /// Stickers in one grid row, the way the flow layout fills it: tiles of `itemSide` with at least
    /// `M.spacing` between them, inside the side margins.
    private var columns: Int {
        let w = grid.bounds.width > 0 ? grid.bounds.width : bounds.width
        return max(1, Int((w - 2 * M.side + M.spacing) / (itemSide + M.spacing)))
    }

    /// How many stickers a section draws. A pack not added draws at most two rows; when it has more,
    /// the second row's last place goes to the "+N" tile.
    private func shownCount(_ s: Int) -> Int {
        let sec = sections[s]
        guard sec.preview else { return sec.stickers.count }
        let room = 2 * columns
        return sec.stickers.count <= room ? sec.stickers.count : room - 1
    }

    /// The N on the "+N" tile: the pack's stickers not shown (0 = no tile).
    private func moreCount(_ s: Int) -> Int { sections[s].stickers.count - shownCount(s) }

    private func isMore(_ ip: IndexPath) -> Bool {
        moreCount(ip.section) > 0 && ip.item == shownCount(ip.section)
    }

    private func openPack(_ p: StickerPack) {
        StickerPackSheetDoor.present(p, onSend: { [weak self] s in self?.send(s) },
                                     onAdded: { [weak self] id in
            // The panel comes back with the keys once the sheet is gone; scroll after it has landed.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.scrollToPack(id) }
        })
    }

    /// The pack just added, now in full, at the top of the grid.
    private func scrollToPack(_ id: String) {
        focusKey = nil
        reload()
        grid.layoutIfNeeded()
        guard let sec = sections.firstIndex(where: { if case .pack(let p) = $0.shelf { return p.id == id }; return false })
        else { return }
        scrollToSection(sec)
    }

    /// The panel's one send path: Recently Used, the chat, and a grown panel shrinks back.
    private func send(_ s: Sticker) {
        if StickerRemovedWatch.isRemoved(s) {
            flash("This sticker is not available.")
            return
        }
        // Recents move on the next showing, not under the finger.
        StickerStore.shared.noteUsed(s)
        onSend(s)
        collapseExpansion()   // a send from the grown panel shrinks it back (theirs: `collapseInput`)
    }

    // MARK: Pack strip

    private func buildStrip() {
        stripButtons.forEach { $0.removeFromSuperview() }
        stripButtons = []
        for (i, sec) in allSections.enumerated() {
            let b = UIButton(type: .system)
            b.tag = i
            b.tintColor = .secondaryLabel
            switch sec.shelf {
            case .recents:
                b.setImage(UIImage(named: "ic_clock_outline")?.stripIcon(), for: .normal)   // his icon (owner 2026-10-18)
                b.accessibilityLabel = "Recently Used"
            case .favorites:
                // His icon (owner 2026-10-18), not the system star.
                b.setImage(UIImage(named: "ic_star_outline")?.stripIcon(), for: .normal)
                b.accessibilityLabel = "Saved"
                if setsOn { b.menu = savedStripMenu() }   // long-press: Manage Sets (2026-12-01)
            case .set(let st):
                // The cover sticker's still, like a pack's icon; an empty set its own glyph.
                if let cover = StickerSets.shared.coverSticker(st) {
                    let still = StickerStillView()
                    still.frame = CGRect(x: M.stripInset, y: M.stripInset,
                                         width: M.stripCell - 2 * M.stripInset, height: M.stripCell - 2 * M.stripInset)
                    still.show(cover, side: M.stripCell - 2 * M.stripInset)
                    b.addSubview(still)
                } else {
                    b.setImage(UIImage(named: "ic_set_empty")?.stripIcon(), for: .normal)
                }
                let n = st.items.count
                b.accessibilityLabel = "\(st.name), sticker set, \(n == 1 ? "1 sticker" : "\(n) stickers")"
                b.menu = setStripMenu(st)
            case .shared(let st):
                if let item = st.coverItem, let cover = StickerSets.shared.sticker(for: item) {
                    let still = StickerStillView()
                    still.frame = CGRect(x: M.stripInset, y: M.stripInset,
                                         width: M.stripCell - 2 * M.stripInset, height: M.stripCell - 2 * M.stripInset)
                    still.show(cover, side: M.stripCell - 2 * M.stripInset)
                    b.addSubview(still)
                } else {
                    b.setImage(UIImage(named: "ic_set_empty")?.stripIcon(), for: .normal)
                }
                b.accessibilityLabel = "\(st.title), added sticker set"
                b.menu = UIMenu(children: [
                    UIAction(title: "View Set", image: UIImage(named: "ic_list_reorder")) { _ in
                        DispatchQueue.main.async { SharedStickerSetDoor.present(name: st.name, loaded: st) }
                    },
                    UIAction(title: "Share Link", image: UIImage(named: "ic_share_up_line")) { _ in
                        DispatchQueue.main.async { SharedStickerSetDoor.shareLink(st.url) }
                    },
                    UIAction(title: "Remove", image: UIImage(named: "ic_trash"), attributes: .destructive) { [weak self] _ in
                        Task { @MainActor in
                            try? await SharedStickerSets.shared.setAdded(st, false)
                            self?.flash("Stickers removed")
                        }
                    },
                ])
            case .pack(let p):
                let player = StickerPlayerView()
                player.frame = CGRect(x: M.stripInset, y: M.stripInset,
                                      width: M.stripCell - 2 * M.stripInset, height: M.stripCell - 2 * M.stripInset)
                let px = Int((M.stripCell - 2 * M.stripInset) * min(UIScreen.main.scale, 2))
                player.setSticker(url: p.stickers.first.flatMap { StickerStore.shared.fileURL(for: $0) }, pixelSize: px)
                b.addSubview(player)   // still: the strip never animates
                b.accessibilityLabel = p.title
                // A pack not added yet carries a small "+" at its foot (owner 2026-10-21).
                if !StickerStore.shared.isAdded(p.id) {
                    b.addSubview(Self.addBadge(in: M.stripCell))
                    b.accessibilityLabel = "\(p.title), not added"
                }
            }
            b.layer.cornerRadius = 10
            b.addTarget(self, action: #selector(stripTapped(_:)), for: .touchUpInside)
            strip.addSubview(b)
            stripButtons.append(b)
        }
        if popularShelf, popularStripButton.superview !== strip { strip.addSubview(popularStripButton) }
        layoutStrip()
        markedStrip = -1
        // The tab of the shelf at the top of the grid: a set shown alone keeps its own tab marked.
        if popularOn { markPopular() } else { markStrip(stripIndex(grid.indexPathsForVisibleItems.min()?.section ?? 0)) }
    }

    /// The 16 pt grey circle with a white ring and a white plus, at a strip icon's bottom right.
    private static func addBadge(in cell: CGFloat) -> UIView {
        let d: CGFloat = 13
        let v = UIView(frame: CGRect(x: cell - d - 1, y: cell - d - 1, width: d, height: d))
        v.backgroundColor = .systemGray
        v.layer.cornerRadius = d / 2
        v.layer.borderWidth = 1.5
        v.layer.borderColor = UIColor.white.cgColor
        v.isUserInteractionEnabled = false
        let plus = UIImageView(image: UIImage(systemName: "plus",
                                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 7, weight: .heavy)))
        plus.tintColor = .white
        plus.contentMode = .center
        plus.frame = v.bounds
        v.addSubview(plus)
        return v
    }

    /// The strip's icons in order: the shelves, with Popular right after Saved (after Recently Used
    /// when Saved is not shown, first when neither is).
    private var stripOrder: [UIButton] {
        guard popularShelf else { return stripButtons }
        var at = 0
        // The strip's own list (a set shown alone has no Recent/Saved in `sections`).
        if let f = allSections.firstIndex(where: { $0.shelf == .favorites }) {
            at = f + 1
        } else if let r = allSections.firstIndex(where: { $0.shelf == .recents }) {
            at = r + 1
        }
        var out = stripButtons
        out.insert(popularStripButton, at: min(at, out.count))
        return out
    }

    private func layoutStrip() {
        var x: CGFloat = 0
        let y = (M.stripH - M.stripCell) / 2
        for b in stripOrder {
            b.frame = CGRect(x: x, y: y, width: M.stripCell, height: M.stripCell)
            x += M.stripCell + M.stripSpacing
        }
        if popularOn {
            stripHighlight.frame = popularStripButton.frame
        } else if stripButtons.indices.contains(markedStrip) {
            stripHighlight.frame = stripButtons[markedStrip].frame
        }
        strip.contentSize = CGSize(width: x - M.stripSpacing, height: M.stripH)
    }

    private var markedStrip = -1
    /// One small highlight that slides between packs (owner 2026-10-17: the full-cell one looked big).
    private let stripHighlight: UIView = {
        let v = UIView()
        v.backgroundColor = UIColor.label.withAlphaComponent(0.1)
        v.layer.cornerRadius = 9
        v.layer.cornerCurve = .continuous
        v.isUserInteractionEnabled = false
        return v
    }()
    private func markStrip(_ i: Int) {
        guard !popularOn else { return }   // the grid under Popular is hidden; its scroll marks nothing
        guard i != markedStrip else { return }
        let first = markedStrip < 0
        markedStrip = i
        if stripHighlight.superview !== strip { strip.insertSubview(stripHighlight, at: 0) }
        if stripButtons.indices.contains(i) {
            let to = stripButtons[i].frame
            if first { stripHighlight.frame = to }
            else { UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState]) { self.stripHighlight.frame = to } }
        }
        if stripButtons.indices.contains(i) {
            strip.scrollRectToVisible(stripButtons[i].frame.insetBy(dx: -M.side, dy: 0), animated: true)
        }
    }

    @objc private func stripTapped(_ b: UIButton) {
        if showingPopular {
            // Back from Popular to the grid, at the shelf tapped.
            setShowingPopular(false)
            markedStrip = -1
        }
        guard allSections.indices.contains(b.tag) else { return }
        let shelf = allSections[b.tag].shelf
        let focus: String? = shelf.setId != nil ? shelf.key : nil
        if focus != focusKey {
            focusKey = focus
            sections = shownSections(allSections)
            grid.reloadData()
            grid.layoutIfNeeded()
        }
        scrollToSection(sections.firstIndex { $0.shelf.key == shelf.key } ?? 0)
    }

    /// The Popular icon in the strip (SPEC 17.5): the popular stickers in the grid's place.
    @objc private func popularStripTapped() {
        guard popularShelf, stickersOn, !showingPopular else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        if editing { endEditing() }
        setShowingPopular(true)
    }

    private func setShowingPopular(_ on: Bool) {
        showingPopular = on
        lastY = (on ? popularView.scrollView : grid).contentOffset.y
        UIView.transition(with: cardView, duration: 0.18, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.applyTab()
            self.layoutCardSubviews()
        }
        if on { markPopular() }
    }

    /// The strip's highlight on the Popular icon.
    private func markPopular() {
        markedStrip = -1
        if stripHighlight.superview !== strip { strip.insertSubview(stripHighlight, at: 0) }
        let to = popularStripButton.frame
        UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState]) { self.stripHighlight.frame = to }
        strip.scrollRectToVisible(to.insetBy(dx: -M.side, dy: 0), animated: true)
    }

    // MARK: Sticker sets (owner 2026-12-01, vsticker SETS-SPEC 3.4)

    /// Long-press a set's strip icon: Rename, Choose Cover, Manage Sets, Delete Set (red).
    private func setStripMenu(_ st: StickerSetModel) -> UIMenu {
        let id = st.id
        return UIMenu(children: [
            UIAction(title: "Rename", image: UIImage(named: "ic_pen")) { _ in
                guard let cur = StickerSets.shared.set(id) else { return }
                DispatchQueue.main.async { StickerSetActions.rename(cur) }
            },
            UIAction(title: "Choose Cover", image: UIImage(named: "ic_image"),
                     attributes: st.items.isEmpty ? .disabled : []) { [weak self] _ in
                DispatchQueue.main.async {
                    StickerSetPageDoor.present(setId: id, chooseCover: true,
                                               onSend: { s in self?.send(s) },
                                               flash: { self?.flash($0) })
                }
            },
            UIAction(title: "Manage Sets", image: UIImage(named: "ic_list_reorder")) { [weak self] _ in
                DispatchQueue.main.async { StickerSetsManagerDoor.present(flash: { self?.flash($0) }) }
            },
            UIAction(title: "Delete Set", image: UIImage(named: "ic_trash"), attributes: .destructive) { [weak self] _ in
                guard let cur = StickerSets.shared.set(id) else { return }
                DispatchQueue.main.async {
                    StickerSetActions.confirmDelete(cur) { text in
                        self?.reload(animated: true)
                        if let text { self?.flash(text) }
                    }
                }
            },
        ])
    }

    /// Long-press the Saved icon: Manage Sets only (Saved cannot be renamed or deleted).
    private func savedStripMenu() -> UIMenu {
        UIMenu(children: [
            UIAction(title: "Manage Sets", image: UIImage(named: "ic_list_reorder")) { [weak self] _ in
                DispatchQueue.main.async { StickerSetsManagerDoor.present(flash: { self?.flash($0) }) }
            },
        ])
    }

    /// A set just made (StickerSets.freshSetId): its tab grows in (0.6 to 1 with a fade, spring
    /// 0.35 / 0.8), the strip and the grid scroll to it, and one soft ring pulses round it. Reduce
    /// Motion: a fade only. Once; only while the panel is on screen on the Stickers tab.
    private func playSetEntranceIfNeeded() {
        let sets = StickerSets.shared
        guard let id = sets.freshSetId, window != nil, stickersOn,
              let tab = allSections.firstIndex(where: { $0.shelf.setId == id }),
              stripButtons.indices.contains(tab) else { return }
        sets.freshSetId = nil
        let b = stripButtons[tab]
        strip.layoutIfNeeded()
        // A new set opens alone (owner 2026-12-08), as a tap on its tab does.
        focusKey = allSections[tab].shelf.key
        sections = shownSections(allSections)
        grid.reloadData()
        grid.layoutIfNeeded()
        scrollToSection(sections.firstIndex { $0.shelf.setId == id } ?? 0)
        b.alpha = 0
        if UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.25) { b.alpha = 1 }
            return
        }
        b.transform = CGAffineTransform(scaleX: 0.6, y: 0.6)
        UIView.animate(withDuration: 0.35, delay: 0.05, usingSpringWithDamping: 0.8, initialSpringVelocity: 0,
                       options: [.allowUserInteraction]) {
            b.alpha = 1
            b.transform = .identity
        }
        let ring = UIView(frame: b.frame.insetBy(dx: -2, dy: -2))
        ring.isUserInteractionEnabled = false
        ring.layer.cornerRadius = 11
        ring.layer.cornerCurve = .continuous
        ring.layer.borderWidth = 2
        ring.layer.borderColor = UIColor.fariinAction.withAlphaComponent(0.55).cgColor
        ring.alpha = 0
        strip.addSubview(ring)
        UIView.animateKeyframes(withDuration: 0.6, delay: 0.25, options: []) {
            UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: 0.35) { ring.alpha = 1 }
            UIView.addKeyframe(withRelativeStartTime: 0.35, relativeDuration: 0.65) {
                ring.alpha = 0
                ring.transform = CGAffineTransform(scaleX: 1.25, y: 1.25)
            }
        } completion: { _ in ring.removeFromSuperview() }
    }

    /// Edit > Add to Set: every picked sticker, once each, into the sheet's multi mode ("Add 3").
    @objc @MainActor private func addToSetTapped() {
        guard editing, !picked.isEmpty else { return }
        var seen: Set<String> = []
        var list: [Sticker] = []
        for sec in sections {
            for st in sec.stickers where picked.contains("\(sec.shelf.key)|\(st.id)") && !seen.contains(st.id) {
                seen.insert(st.id)
                list.append(st)
            }
        }
        endEditing()
        AddToSetDoor.present(list, flash: { [weak self] in self?.flash($0) })
    }

    private func scrollToSection(_ sec: Int) {
        guard sections.indices.contains(sec) else { return }
        let ip = IndexPath(item: 0, section: sec)
        if let a = grid.layoutAttributesForSupplementaryElement(ofKind: UICollectionView.elementKindSectionHeader, at: ip),
           a.frame.height > 0 {
            let maxY = max(0, grid.contentSize.height - grid.bounds.height + grid.contentInset.bottom)
            // The first shelf brings the search field back into view with it (2026-12-01).
            let y = sec == 0 ? -grid.adjustedContentInset.top : a.frame.minY
            grid.setContentOffset(CGPoint(x: 0, y: min(y, maxY)), animated: false)
        } else if grid.numberOfItems(inSection: sec) > 0 {
            grid.scrollToItem(at: ip, at: .top, animated: false)
        }
        markStrip(stripIndex(sec))
    }

    func scrollViewDidScroll(_ sv: UIScrollView) {
        guard sv === grid else { return }
        VideoStickerEngine.shared.noteScroll(sv)   // a fast fling holds video frames (2026-12-01)
        let top = grid.indexPathsForVisibleItems.min()
        if let s = top?.section { markStrip(stripIndex(s)) }
        // ⛔ THE TABS AND THE PACK STRIP GET OUT OF THE WAY — owner 2026-10-17: scrolling into the
        // stickers hides them, scrolling back shows them. Only a drag moves them, so a layout pass or
        // the strip's own jump never flickers them.
        guard sv.isTracking || sv.isDecelerating else { lastY = sv.contentOffset.y; return }
        // Animated (.tgs) tiles show stills while the grid moves (owner 2026-10-21, scroll lag).
        StickerPlayerView.setPanelScrolling(true)
        barsFollowDrag(sv)
    }

    /// Down into the content hides the bars, back up or at the top brings them. Both grids.
    private func barsFollowDrag(_ sv: UIScrollView) {
        guard sv.isTracking || sv.isDecelerating else { lastY = sv.contentOffset.y; return }
        // Measured from where the scroll last turned, not frame by frame: a slow drag moves under
        // 6 pt a frame and used to hide nothing (owner 2026-11-01).
        let y = sv.contentOffset.y
        // ⛔ THE END OF THE LIST MOVES NOTHING (owner 2026-11-01: at the last sticker it shook and left
        // the finger). The bars change the grid's height, so a bar moved at the end changes where
        // the end is: the rubber band's way back read as a scroll up, the bars came, the end moved,
        // and it fought the finger in a loop. Past the end nothing is decided, and bars are not
        // hidden so close to it that the taller grid would put the list beyond its end.
        let end = sv.contentSize.height + sv.adjustedContentInset.bottom - sv.bounds.height
        if y >= end - 1, y > 0 { lastY = y; return }
        lastY = headerHidden ? max(lastY, y) : min(lastY, y)
        if y <= 0 { setHeaderHidden(false) }
        else if !headerHidden, y - lastY > 6, y + M.top + M.stripH + 6 < end { setHeaderHidden(true); lastY = y }
        else if headerHidden, lastY - y > 6 { setHeaderHidden(false); lastY = y }
    }

    // The grid has stopped: the stickers on screen start moving.
    func scrollViewDidEndDecelerating(_ sv: UIScrollView) {
        guard sv === grid else { return }
        StickerPlayerView.setPanelScrolling(false)
        VideoStickerEngine.shared.noteScrollEnded()
    }

    func scrollViewDidEndDragging(_ sv: UIScrollView, willDecelerate decelerate: Bool) {
        guard sv === grid, !decelerate else { return }
        StickerPlayerView.setPanelScrolling(false)
        VideoStickerEngine.shared.noteScrollEnded()
    }

    func scrollViewDidEndScrollingAnimation(_ sv: UIScrollView) {
        guard sv === grid else { return }
        StickerPlayerView.setPanelScrolling(false)
    }

    private var lastY: CGFloat = 0
    private var headerHidden = false

    private func setHeaderHidden(_ hide: Bool) {
        guard hide != headerHidden else { return }
        headerHidden = hide
        UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.layoutCardSubviews()
        }
    }

    // MARK: Tabs

    /// GIFs show in the panel itself now (owner 2026-10-17), search included (2026-10-18).
    /// ⛔ THE SWITCH'S WHOLE ROW IS ITS OWN — owner 2026-10-18: reaching for GIFs / Stickers sent the
    /// sticker under his finger. The reference app's panel keeps its bottom tab band out of the grid:
    /// a touch anywhere across that band, edge to edge, belongs to the band. Here the band is the
    /// switch's glass grown 10 pt on top and down to the foot; inside it a touch goes to the switch
    /// (with some room around it) or nowhere, never through to a sticker.
    /// Only while the card is home: its frames are then the panel's own coordinates. While it is out
    /// for GIF search the panel is empty and the card's window takes the touches.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // The switch sits on the top row now (owner 2026-10-31): a touch near it switches; anything
        // else on that row (search, Edit) or below it goes on as usual.
        if cardView.superview === self, !searchingGifs, !editing, !tabs.isHidden, tabs.alpha > 0.01,
           tabs.frame.insetBy(dx: -12, dy: -8).contains(point) {
            let p = CGPoint(x: min(max(point.x, tabs.frame.minX + 1), tabs.frame.maxX - 1), y: tabs.frame.midY)
            return tabs.hitTest(convert(p, to: tabs), with: event) ?? tabs
        }
        return super.hitTest(point, with: event)
    }

    /// The pill on the chosen half of the switch, set while the transform is identity (bounds-based).
    private func layoutTabThumb() {
        // Segments are their titles' widths (2026-12-01), so the pill takes the chosen one's own
        // width and starts after the ones before it. Equal shares only if the widths are not set yet.
        let i = max(0, tabs.selectedSegmentIndex)
        let even = tabs.bounds.width / CGFloat(max(1, tabs.numberOfSegments))
        let sized = segWidths.count == tabs.numberOfSegments && i < segWidths.count
        let seg = sized ? segWidths[i] : even
        let before = sized ? segWidths.prefix(i).reduce(0, +) : CGFloat(i) * even
        let x = tabs.center.x - tabs.bounds.width / 2 + before
        tabThumb.bounds = CGRect(x: 0, y: 0, width: seg, height: tabs.bounds.height).insetBy(dx: 1, dy: 1)
        tabThumb.center = CGPoint(x: x + seg / 2, y: tabs.center.y)
        tabThumb.layer.cornerRadius = tabThumb.bounds.height / 2
    }

    @objc private func tabChanged() {
        UISelectionFeedbackGenerator().selectionChanged()
        UserDefaults.standard.set(tabName, forKey: Self.tabNameKey)
        // Old builds read the index: theirs had GIFs 0, Stickers 1, Emoji 2.
        UserDefaults.standard.set(gifsOn ? 0 : (emojiOn ? 2 : 1), forKey: Self.tabKey)
        UIView.animate(withDuration: 0.25, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState]) { self.layoutTabThumb() }
        if !stickersOn, editing { endEditing() }
        // The grids scroll apart: the next drag measures from the one now showing.
        lastY = (gifsOn ? gifGrid.scrollView : (emojiOn ? emojiGrid.scrollView : (popularOn ? popularView.scrollView : grid))).contentOffset.y
        UIView.transition(with: cardView, duration: 0.18, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.applyTab()
            self.layoutCardSubviews()
        }
    }

    /// Shows the chosen tab's grid and bars, without animating (the panel opening on the last tab).
    private func applyTab() {
        if gifsOn { gifGrid.loadIfNeeded() }
        if emojiOn { emojiGrid.loadIfNeeded() }
        if popularOn { popularView.loadIfNeeded() }
        gifGrid.isHidden = !gifsOn
        emojiGrid.isHidden = !emojiOn
        popularView.isHidden = !popularOn
        grid.isHidden = shelvesOff || popularOn
        strip.isHidden = shelvesOff
        stripGlass.isHidden = shelvesOff
        editButton.isHidden = shelvesOff || (StickerStore.shared.recentsShown.isEmpty && StickerStore.shared.favoritesShown.isEmpty
            && !(setsOn && StickerSets.shared.sets.contains { !$0.items.isEmpty }))
            || !AppFeatures.stickerEdit
        setNeedsLayout()
    }

    // MARK: Editing

    @objc private func editTapped() {
        if editing { endEditing() } else { beginEditing() }
    }

    /// "Edit" / "Done" in a small Liquid Glass capsule (owner 2026-10-18: words, not the pen).
    private func setPen() {
        var c = UIButton.Configuration.plain()
        c.title = editing ? "Done" : "Edit"
        c.baseForegroundColor = .label
        c.contentInsets = .zero
        c.titleLineBreakMode = .byClipping
        // 13 at the foot beside the pack bar (owner 2026-10-19 "make small"), 15 in the old top row.
        let size: CGFloat = stripAtFoot ? 13 : 15
        c.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in
            var a = a; a.font = .systemFont(ofSize: size, weight: .semibold); return a
        }
        // No cross-fade between the two words: one title, swapped in place.
        UIView.performWithoutAnimation {
            editButton.configuration = c
            editButton.layoutIfNeeded()
        }
        editButton.accessibilityLabel = editing ? "Done" : "Edit stickers"
        if editGlass.superview !== editButton { editButton.insertSubview(editGlass, at: 0) }
    }

    private func beginEditing() {
        if showingPopular { setShowingPopular(false) }   // Edit works on my shelves, not on Popular
        editing = true
        picked = []
        setPen()
        updateDeleteButton()
        animateEditChrome()
    }

    private func endEditing() {
        editing = false
        picked = []
        setPen()
        animateEditChrome()
    }

    /// Edit / Done: the pack strip and the switch fade out as the Delete bar fades in (and back), on the
    /// scroll hide's own 0.25 s curve, and the visible ticks fade with them. Only opacity changes here,
    /// so Reduce Motion needs nothing different. The bar keeps `isHidden` at rest (touches, VoiceOver).
    private func animateEditChrome() {
        if editing, deleteBar.isHidden { deleteBar.alpha = 0; deleteBar.isHidden = false }
        UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.layoutCardSubviews()
            self.deleteBar.alpha = self.editing ? 1 : 0
        } completion: { _ in
            // Edit tapped again mid-fade: the bar stays.
            if !self.editing { self.deleteBar.isHidden = true; self.deleteBar.alpha = 1 }
        }
        refreshChecks(animated: true)
    }

    /// The pen only turns the tick circles on or off. A full reload re-decoded every sticker on screen,
    /// which read as a flash (owner 2026-10-18); cells scrolled in later get the state in cellForItemAt.
    private func refreshChecks(animated: Bool = false) {
        for ip in grid.indexPathsForVisibleItems {
            guard !isCreate(ip), let s = sticker(at: ip), let c = grid.cellForItem(at: ip) as? StickerCell else { continue }
            let shelf = sections[ip.section].shelf
            c.setChecking(editing && shelf.editable, on: picked.contains("\(shelf.key)|\(s.id)"), animated: animated)
        }
    }

    private func updateDeleteButton() {
        deleteButton.setTitle(picked.isEmpty ? "Delete" : "Delete (\(picked.count))", for: .normal)
        deleteButton.isEnabled = !picked.isEmpty
        let n = Set(picked.compactMap { $0.split(separator: "|", maxSplits: 1).last.map(String.init) }).count
        addToSetButton.setTitle(n > 1 ? "Add \(n) to Set" : "Add to Set", for: .normal)
        addToSetButton.isEnabled = !picked.isEmpty
    }

    /// Recents lose the sticker from Recents only; Favorites lose it (and its file, for one I made).
    /// A set loses it from that set only; a made sticker left in no list goes to Saved (2026-12-01).
    @objc @MainActor private func deleteTapped() {
        guard editing, !picked.isEmpty else { return }
        var byShelf: [String: Set<String>] = [:]
        for k in picked {
            let parts = k.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            byShelf[parts[0], default: []].insert(parts[1])
        }
        let recents = byShelf[Shelf.recents.key] ?? [], favorites = byShelf[Shelf.favorites.key] ?? []
        if !recents.isEmpty { StickerStore.shared.removeFromRecents(recents) }
        if !favorites.isEmpty { StickerStore.shared.removeFavorites(favorites) }
        var kept = false
        for sec in sections {
            guard let setId = sec.shelf.setId, let ids = byShelf[sec.shelf.key] else { continue }
            for st in sec.stickers where ids.contains(st.id) {
                guard let ref = StickerRef.ref(for: st) else { continue }
                if StickerSets.shared.remove(ref, from: setId) { kept = true }
            }
        }
        endEditing()
        reload(animated: true)
        if kept { flash("Kept in Saved") }
    }

    // MARK: Grid

    func numberOfSections(in cv: UICollectionView) -> Int { sections.count }

    func collectionView(_ cv: UICollectionView, numberOfItemsInSection s: Int) -> Int {
        shownCount(s) + (sections[s].shelf == .recents ? 1 : 0) + (moreCount(s) > 0 ? 1 : 0)
            + (isHintSection(s) ? 1 : 0)
    }

    private var itemSide: CGFloat {
        let w = grid.bounds.width > 0 ? grid.bounds.width : bounds.width
        let cols = max(5, Int((w + M.spacing) / (M.item + M.spacing)))
        let side = (w - 2 * M.side - CGFloat(cols - 1) * M.spacing) / CGFloat(cols)
        return floor(min(M.item, max(1, side)))
    }

    func collectionView(_ cv: UICollectionView, layout: UICollectionViewLayout,
                        sizeForItemAt ip: IndexPath) -> CGSize {
        if isHint(ip) { return CGSize(width: max(1, cv.bounds.width - 2 * M.side), height: 32) }
        return CGSize(width: itemSide, height: itemSide)
    }

    func collectionView(_ cv: UICollectionView, layout: UICollectionViewLayout,
                        minimumInteritemSpacingForSectionAt s: Int) -> CGFloat { M.spacing }

    func collectionView(_ cv: UICollectionView, layout: UICollectionViewLayout,
                        minimumLineSpacingForSectionAt s: Int) -> CGFloat { M.row }

    func collectionView(_ cv: UICollectionView, layout: UICollectionViewLayout,
                        insetForSectionAt s: Int) -> UIEdgeInsets {
        UIEdgeInsets(top: 0, left: M.side, bottom: s == sections.count - 1 ? 8 : M.packGap, right: M.side)
    }

    func collectionView(_ cv: UICollectionView, layout: UICollectionViewLayout,
                        referenceSizeForHeaderInSection s: Int) -> CGSize {
        // Recently Used with nothing in it keeps only its Create tile, no title.
        if sections[s].shelf == .recents && sections[s].stickers.isEmpty { return .zero }
        return CGSize(width: cv.bounds.width, height: M.header)
    }

    func collectionView(_ cv: UICollectionView, viewForSupplementaryElementOfKind kind: String,
                        at ip: IndexPath) -> UICollectionReusableView {
        let h = cv.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: ShelfHeader.id, for: ip) as! ShelfHeader
        let shelf = sections[ip.section].shelf
        h.title.text = shelf.title
        h.edit.isHidden = true   // the one pen beside the tabs edits every shelf (2026-10-17)
        h.onTitleTap = nil
        if case .pack(let p) = shelf, StickerStore.shared.isAdded(p.id) {
            h.title.text = shelf.title + " ›"
            h.onTitleTap = { [weak self] in self?.openPack(p) }
        }
        if case .shared(let st) = shelf {
            h.title.text = shelf.title + " ›"
            h.onTitleTap = { SharedStickerSetDoor.present(name: st.name, loaded: st) }
        }
        // A set's name opens its own page (2026-12-01, SETS-SPEC 3.5).
        if let setId = shelf.setId {
            h.title.text = shelf.title + " ›"
            h.onTitleTap = { [weak self] in
                StickerSetPageDoor.present(setId: setId, onSend: { s in self?.send(s) },
                                           flash: { self?.flash($0) })
            }
        }
        return h
    }

    func collectionView(_ cv: UICollectionView, cellForItemAt ip: IndexPath) -> UICollectionViewCell {
        let c = cv.dequeueReusableCell(withReuseIdentifier: StickerCell.id, for: ip) as! StickerCell
        if isCreate(ip) {
            c.showCreate()
            return c
        }
        if isMore(ip) {
            c.showMore(moreCount(ip.section))
            return c
        }
        if isHint(ip) {
            c.showHint("Hold any sticker and tap Add to Set.")
            return c
        }
        guard let s = sticker(at: ip) else { return c }
        if Self.playsAsVideo(s) {
            c.showVideo(s)
        } else {
            let px = Int(itemSide * min(UIScreen.main.scale, 2))
            c.show(url: StickerStore.shared.fileURL(for: s), pixelSize: px)
        }
        c.setNote(StickerTileActions.noteText(for: s))
        c.setUpload(Self.uploadMark(for: s))
        let shelf = sections[ip.section].shelf
        c.setChecking(editing && shelf.editable, on: picked.contains("\(shelf.key)|\(s.id)"))
        c.accessibilityLabel = VideoStickerView.voiceLabel(emoji: s.emoji, moving: s.isVideo)
        return c
    }

    /// A video sticker, or a public one (its pictures come from the sticker host), draws through
    /// `VideoStickerView` and the shared playback budget (2026-12-01). Packs and my PNGs as before.
    static func playsAsVideo(_ s: Sticker) -> Bool { s.isVideo || s.isPublic }

    /// Long press (owner 2026-10-17): Add to / Remove from Favorites on a pack sticker; Delete only on one
    /// I made — the packs are everyone's and cannot be deleted. Since 2026-12-01 the one shared sticker
    /// menu (`StickerTileActions`): Send first; on a public sticker Save, Report and Hide maker; on mine
    /// Don't show in Popular and Try upload again. The card above it plays.
    func collectionView(_ cv: UICollectionView, contextMenuConfigurationForItemsAt ips: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard !editing, let ip = ips.first, !isCreate(ip), !isHint(ip), let s = sticker(at: ip) else { return nil }
        // Where the tile sits (2026-12-01 sticker sets): its set ("Remove from <set>"), its pack
        // ("View Pack"), Recently Used ("Remove from Recents").
        let shelf = sections[ip.section].shelf
        var inSet: StickerSetModel?
        if case .set(let st) = shelf { inSet = StickerSets.shared.set(st.id) ?? st }
        let pack = (!s.isMine && !s.isPublic) ? StickerStore.shared.packs.first(where: { $0.id == s.packId }) : nil
        let inRecents = shelf == .recents
        return UIContextMenuConfiguration(identifier: nil, previewProvider: {
            MainActor.assumeIsolated { StickerPreviewController(sticker: s) }
        }) { [weak self] _ in
            MainActor.assumeIsolated {
                StickerTileActions.menu(for: s, hooks: StickerMenuHooks(
                    send: { self?.send(s) },
                    changed: { self?.reload(animated: true) },
                    flash: { self?.flash($0) },
                    inSet: inSet,
                    viewPack: pack == nil ? nil : { if let p = pack { self?.openPack(p) } },
                    removeFromRecents: inRecents ? {
                        StickerStore.shared.removeFromRecents([s.id])
                        self?.reload(animated: true)
                    } : nil))
            }
        }
    }

    func collectionView(_ cv: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt ip: IndexPath) {
        (cell as? StickerCell)?.player.play()
    }

    func collectionView(_ cv: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt ip: IndexPath) {
        (cell as? StickerCell)?.player.stop()
    }

    @MainActor func collectionView(_ cv: UICollectionView, didSelectItemAt ip: IndexPath) {
        cv.deselectItem(at: ip, animated: false)
        if isCreate(ip) {
            if !editing { onCreate() }
            return
        }
        if isMore(ip) {
            if !editing, case .pack(let p) = sections[ip.section].shelf { openPack(p) }
            return
        }
        guard let s = sticker(at: ip) else { return }
        if editing {
            let shelf = sections[ip.section].shelf
            guard shelf.editable else { return }
            let k = "\(shelf.key)|\(s.id)"
            if picked.contains(k) { picked.remove(k) } else { picked.insert(k) }
            (cv.cellForItem(at: ip) as? StickerCell)?.setChecking(true, on: picked.contains(k))
            updateDeleteButton()
            return
        }
        // A sticker I made whose upload failed: a tap tries it again (owner 2026-12-03); Send and
        // Delete stay on the long press.
        if Self.uploadMark(for: s) == .failed {
            StickerLibrary.shared.retry(s)
            refreshNotes()
            return
        }
        send(s)
    }
}

// MARK: - Cells

private final class StickerCell: UICollectionViewCell {
    static let id = "StickerCell"
    let player = StickerPlayerView()
    /// A video or public sticker (2026-12-01): mini, still, then the moving picture when the engine
    /// allows it. Only one of `player` / `video` shows at a time.
    private let video = VideoStickerView(role: .grid)
    /// Upload failed / Sharing... / Sticker removed, on the tile's foot.
    private let note = UILabel()
    private let plus = UIImageView(image: UIImage(systemName: "plus",
                                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 24, weight: .medium)))
    private let check = UIImageView()
    /// The tile's word under the + (owner 2026-10-19: "this + add text said Create").
    private let plusGlyph = UIImageView(image: UIImage(systemName: "plus",
                                                       withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .medium)))
    private let createLabel = UILabel()
    /// The "+N" tile closing a pack's two-row preview (owner 2026-10-21).
    private let moreLabel = UILabel()
    /// An empty set's one line (2026-12-01).
    private let hintLabel = UILabel()

    /// A sticker I made: still uploading (a small turning ring) or failed (a retry mark; a tap retries).
    enum UploadMark { case none, uploading, failed }
    private let markBack = UIView()
    private let ring = CAShapeLayer()
    private let retryGlyph = UIImageView(image: UIImage(systemName: "arrow.clockwise",
                                                        withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .bold)))
    private var mark: UploadMark = .none

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(player)
        video.isHidden = true
        contentView.addSubview(video)
        markBack.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        markBack.isUserInteractionEnabled = false
        markBack.isHidden = true
        ring.fillColor = UIColor.clear.cgColor
        ring.strokeColor = UIColor.white.cgColor
        ring.lineWidth = 2
        ring.lineCap = .round
        ring.strokeStart = 0
        ring.strokeEnd = 0.7
        markBack.layer.addSublayer(ring)
        retryGlyph.tintColor = .white
        retryGlyph.contentMode = .center
        markBack.addSubview(retryGlyph)
        note.font = .systemFont(ofSize: 9, weight: .semibold)
        note.textColor = .secondaryLabel
        note.textAlignment = .center
        note.adjustsFontSizeToFitWidth = true
        note.minimumScaleFactor = 0.7
        note.backgroundColor = UIColor.secondarySystemBackground.withAlphaComponent(0.92)
        note.layer.cornerRadius = 5
        note.clipsToBounds = true
        note.isHidden = true
        contentView.addSubview(note)
        moreLabel.font = .systemFont(ofSize: 18, weight: .bold)   // owner 2026-10-22: "make small, not too much"
        moreLabel.textColor = .secondaryLabel
        moreLabel.textAlignment = .center
        moreLabel.adjustsFontSizeToFitWidth = true
        moreLabel.minimumScaleFactor = 0.6
        moreLabel.backgroundColor = .systemGray5
        moreLabel.clipsToBounds = true
        moreLabel.isHidden = true
        contentView.addSubview(moreLabel)
        hintLabel.font = .systemFont(ofSize: 13)
        hintLabel.textColor = .secondaryLabel
        hintLabel.textAlignment = .left
        hintLabel.isHidden = true
        contentView.addSubview(hintLabel)
        plus.tintColor = .secondaryLabel
        plus.contentMode = .center
        // The tile is `plus`'s own background; the glyph and the word sit on it.
        plus.image = nil
        plusGlyph.tintColor = .secondaryLabel
        plusGlyph.contentMode = .center
        plus.addSubview(plusGlyph)
        createLabel.text = "Create"
        createLabel.font = .systemFont(ofSize: 12, weight: .medium)
        createLabel.textColor = .secondaryLabel
        createLabel.textAlignment = .center
        plus.addSubview(createLabel)
        contentView.addSubview(plus)
        check.contentMode = .scaleAspectFit
        contentView.addSubview(check)
        contentView.addSubview(markBack)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        player.frame = contentView.bounds.insetBy(dx: 2, dy: 2)
        video.frame = contentView.bounds.insetBy(dx: 2, dy: 2)
        note.frame = CGRect(x: 2, y: contentView.bounds.height - 16, width: contentView.bounds.width - 4, height: 14)
        plus.frame = contentView.bounds.insetBy(dx: 4, dy: 4)
        let pb = plus.bounds
        plusGlyph.frame = CGRect(x: 0, y: pb.midY - 22, width: pb.width, height: 26)
        createLabel.frame = CGRect(x: 2, y: pb.midY + 6, width: pb.width - 4, height: 16)
        check.frame = CGRect(x: contentView.bounds.width - 22, y: contentView.bounds.height - 22, width: 20, height: 20)
        let side = (min(contentView.bounds.width, contentView.bounds.height) * 0.72).rounded()   // was the tile less 4pt
        moreLabel.frame = CGRect(x: (contentView.bounds.width - side) / 2, y: (contentView.bounds.height - side) / 2, width: side, height: side)
        moreLabel.layer.cornerRadius = moreLabel.bounds.width / 2
        hintLabel.frame = contentView.bounds.insetBy(dx: 4, dy: 0)
        let m: CGFloat = 20
        markBack.frame = CGRect(x: contentView.bounds.width - m - 3, y: 3, width: m, height: m)
        markBack.layer.cornerRadius = m / 2
        ring.frame = markBack.bounds
        ring.path = UIBezierPath(ovalIn: markBack.bounds.insetBy(dx: 4, dy: 4)).cgPath
        retryGlyph.frame = markBack.bounds
    }

    func setUpload(_ m: UploadMark) {
        mark = m
        markBack.isHidden = m == .none
        ring.isHidden = m != .uploading
        retryGlyph.isHidden = m != .failed
        if m == .uploading { spinRing() } else { ring.removeAnimation(forKey: "spin") }
        accessibilityHint = m == .failed ? "Upload failed. Double tap to try again." : nil
    }

    /// The ring turns while on screen; Reduce Motion keeps it still.
    private func spinRing() {
        guard mark == .uploading, window != nil, !UIAccessibility.isReduceMotionEnabled,
              ring.animation(forKey: "spin") == nil else { return }
        let a = CABasicAnimation(keyPath: "transform.rotation.z")
        a.fromValue = 0
        a.toValue = CGFloat.pi * 2
        a.duration = 0.9
        a.repeatCount = .infinity
        a.isRemovedOnCompletion = false
        ring.add(a, forKey: "spin")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        spinRing()
    }

    func showHint(_ text: String) {
        player.setSticker(url: nil, pixelSize: 0)
        player.isHidden = true
        hideVideo()
        plus.isHidden = true
        moreLabel.isHidden = true
        check.isHidden = true
        hintLabel.text = text
        hintLabel.isHidden = false
        accessibilityLabel = text
        isAccessibilityElement = true
    }

    func showMore(_ n: Int) {
        hintLabel.isHidden = true
        player.setSticker(url: nil, pixelSize: 0)
        player.isHidden = true
        hideVideo()
        plus.isHidden = true
        check.isHidden = true
        moreLabel.isHidden = false
        moreLabel.text = "+\(n)"
        accessibilityLabel = "\(n) more stickers"
        isAccessibilityElement = true
    }

    func showCreate() {
        hintLabel.isHidden = true
        player.setSticker(url: nil, pixelSize: 0)
        player.isHidden = true
        hideVideo()
        moreLabel.isHidden = true
        plus.isHidden = false
        plus.backgroundColor = UIColor.label.withAlphaComponent(0.06)
        plus.layer.cornerRadius = 14
        plus.layer.cornerCurve = .continuous
        plus.clipsToBounds = true
        check.isHidden = true
        accessibilityLabel = "Create Sticker"
        isAccessibilityElement = true
    }

    func show(url: URL?, pixelSize: Int) {
        hintLabel.isHidden = true
        hideVideo()
        player.isHidden = false
        plus.isHidden = true
        moreLabel.isHidden = true
        player.setSticker(url: url, pixelSize: pixelSize)
        isAccessibilityElement = true
    }

    /// A video or public sticker through the shared engine (see `VideoStickerView`).
    func showVideo(_ s: Sticker) {
        hintLabel.isHidden = true
        player.setSticker(url: nil, pixelSize: 0)
        player.isHidden = true
        plus.isHidden = true
        moreLabel.isHidden = true
        video.isHidden = false
        video.show(sticker: s)
        isAccessibilityElement = true
    }

    private func hideVideo() {
        video.clear()
        video.isHidden = true
        note.isHidden = true
    }

    func setNote(_ text: String?) {
        note.text = text
        note.isHidden = text == nil
    }

    /// `animated` only when Edit / Done flips the circle on or off (0.2 s fade); a tick inside edit
    /// mode and every cellForItemAt stay instant.
    func setChecking(_ on: Bool, on picked: Bool, animated: Bool = false) {
        check.image = UIImage(systemName: picked ? "checkmark.circle.fill" : "circle")
        check.tintColor = picked ? .fariinAction : .white
        check.backgroundColor = picked ? .white : UIColor.black.withAlphaComponent(0.25)
        check.layer.cornerRadius = 10
        check.clipsToBounds = true
        let dim: CGFloat = on && !picked ? 0.75 : 1
        guard animated, check.isHidden == on else {
            check.layer.removeAllAnimations()
            check.isHidden = !on
            check.alpha = 1
            player.alpha = dim
            video.alpha = dim
            return
        }
        if on { check.alpha = 0; check.isHidden = false }
        UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.check.alpha = on ? 1 : 0
            self.player.alpha = dim
            self.video.alpha = dim
        } completion: { _ in
            // Still fading out (not turned back on, not reused): hide it for real.
            if !on, self.check.alpha == 0 { self.check.isHidden = true; self.check.alpha = 1 }
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        player.stop()
        check.layer.removeAllAnimations()
        check.isHidden = true
        check.alpha = 1
        player.alpha = 1
        video.alpha = 1
        video.clear()
        note.isHidden = true
        setUpload(.none)
    }
}

private final class ShelfHeader: UICollectionReusableView {
    static let id = "ShelfHeader"
    let title = UILabel()
    let edit = UIButton(type: .system)
    var onEdit: () -> Void = {}
    /// owner 2026-10-27 ("after add I can't remove"): an added pack's name opens its sheet, where
    /// "Remove from my stickers" lives. Nil on every other shelf.
    var onTitleTap: (() -> Void)? {
        didSet { title.isUserInteractionEnabled = onTitleTap != nil }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .secondaryLabel
        title.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(titleTapped)))
        addSubview(title)
        edit.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        edit.addTarget(self, action: #selector(editTapped), for: .touchUpInside)
        addSubview(edit)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        title.frame = CGRect(x: 14, y: 0, width: bounds.width - 100, height: bounds.height)
        edit.frame = CGRect(x: bounds.width - 70, y: 0, width: 60, height: bounds.height)
        edit.contentHorizontalAlignment = .right
    }

    @objc private func editTapped() { onEdit() }
    @objc private func titleTapped() { onTitleTap?() }
}

/// The app-window layer the card grows in during GIF search: touches on the card only, the rest of
/// the screen behind it stays the chat's.
private final class PassthroughOverlayView: UIView {
    weak var targetView: UIView?
    var onTouch: () -> Void = {}
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let target = targetView else { return nil }
        let p = convert(point, to: target)
        guard target.bounds.contains(p) else { return nil }
        onTouch()
        return super.hitTest(point, with: event)
    }
}

/// The drag-to-grow pan's rules live on the panel; this only forwards. A separate object because
/// `gestureRecognizerShouldBegin(_:)` is also a UIView method, which the panel must not override.
@MainActor private final class ExpandPanDelegate: NSObject, UIGestureRecognizerDelegate {
    weak var owner: StickerKeyboardView?
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let pan = g as? UIPanGestureRecognizer, let owner else { return false }
        return owner.expandShouldBegin(pan)
    }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        owner?.expandShouldWait(for: other) ?? false
    }
}

/// The window above the keyboard the card shrinks back down in; same pass-through rule.
private final class PassthroughWindow: UIWindow {
    weak var targetView: UIView?
    var onTouch: () -> Void = {}
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let target = targetView else { return nil }
        let p = convert(point, to: target)
        guard target.bounds.contains(p) else { return nil }
        onTouch()
        return super.hitTest(point, with: event)
    }
}
