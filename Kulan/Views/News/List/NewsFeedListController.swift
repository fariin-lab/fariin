import UIKit
import SwiftUI
import Observation

/// One row of the news list: a post (with Added's unread state), the "You stopped here" divider, or a
/// status row (empty / error / load-more failed).
enum NewsListRow: Hashable {
    case post(NewsPost, unread: Bool)
    case divider
    case status(NewsStatus)
    /// Stage 3, For you only: the interests block (only while `NewsInterestsStore.showsBlock`).
    case interests
    /// Stage 3, For you only: the "Post hidden" panel in a post's place. Its id is the store's
    /// "hidden-<post id>", the same id `NewsForYouStore.leavingIds` uses for a leaving panel.
    case hidden(NewsHiddenState)

    static let dividerId = "divider-stopped"

    var id: String {
        switch self {
        case .post(let p, _): return p.id
        case .divider: return Self.dividerId
        case .status(let s): return "status-\(s)"
        case .interests: return NewsItem.interests.id
        case .hidden(let h): return NewsItem.hidden(h).id
        }
    }

    var post: NewsPost? {
        if case .post(let p, _) = self { return p }
        return nil
    }
}

/// THE NEWS LIST CONTROLLER (newsfeed SPEC 8.5, stage 1). One `UICollectionView` with the exact-height
/// `NewsFeedLayout`. The page's top content (Friends heading + the long-lived stories strip) is ONE
/// hosting view laid directly on the collection view above the feed, never inside a reusable cell,
/// and rebuilt only when the page bumps `topContentID`.
///
/// Stage 1: Added, read-only, compact rows; skeleton + shimmer; status rows; preload at both edges; the
/// custom pull to refresh; the live "New posts" pill from `hasNewer`; search-field fold registration
/// (copied from `ChatListTableController`).
/// Stage 2: the views line; the read mark (rows wholly on screen go to `markRead`), opening where the
/// reader stopped, unread dots and the "You stopped here" divider; the "N new posts" pill with the
/// newest channels' avatars; Expanded rows (gallery, cards, Show more, one floating avatar per run);
/// the mode change as a crossfade with the anchor rule on the 0.5 s system spring; pinch with the
/// rubber band; copy protection; VoiceOver actions. Stage 5: the full mode flight (`NewsMorphFlight`).
/// Stages 3 + 4: For you (its "New posts" pill, caught-up buttons, the interests block, the hidden
/// panel with leaving fades and the Undo return, the store's toast), the long-press menus (For you:
/// vote row + Share; Added and search: Share), the For you swipes (`NewsSwipeController` per cell),
/// search results as `.search` content, and the read/event hooks.
@MainActor final class NewsFeedListController: UIViewController, UICollectionViewDelegate,
                                               UIGestureRecognizerDelegate {
    // MARK: Inputs

    private(set) var content: NewsListContent
    private(set) var mode: NewsDisplayMode
    private var topContentID: Int
    private var onModeChange: (NewsDisplayMode) -> Void
    private var router: NewsListRouter?

    // MARK: Views

    let layout: NewsFeedLayout
    let collectionView: UICollectionView
    private let host: UIHostingController<AnyView>
    private let skeleton = NewsSkeletonView()
    private let pill = NewsNewPostsPill()
    /// The pull-to-refresh drop (ANIMATIONS 5): an overlay on the page, clipped at the search field.
    private let dropClip = UIView()
    private let drop = NewsPullDropView()
    private let shutter = UIView()
    /// The floating avatars of Expanded (one per run of same-channel posts), above the rows.
    private let avatarLayer = UIView()
    /// ⛔ THE TOP BAR'S BLUR IS OURS, FROM THE FIRST POINT OF SCROLL (owner 2026-12-03, build 1303:
    /// "first second when story is going up, not using blur, and when list posts reach up, after
    /// that starting blur"). The system top edge effect draws only where it finds UIKit elements
    /// under the bar: the post cells have them, the Friends heading and story strip are one SwiftUI
    /// hosting view on the list (`host`), so they ran sharp under the bar until the first post
    /// arrived and the band then switched on. The chat list hit the same wall and draws its own band
    /// (`ChatListTableController.headerBand`); this is that band, same edge and strength, over the
    /// whole list (strip, search header, rows, skeleton), shown as soon as anything passes under the
    /// bar. The system top edge stays off so the two never stack.
    private let headerBand: HeaderBlurBandView = {
        let v = HeaderBlurBandView()
        v.edgeSize = ChatListTableController.headerBandEdge
        v.plainAlpha = 0.62   // the chat list's strength (owner 2026-12-01)
        return v
    }()
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!

    // MARK: Rows

    private var rows: [String: NewsListRow] = [:]
    private var ids: [String] = []
    /// True from `viewWillDisappear` to `viewDidAppear`: a pushed screen covers the list (a timed open
    /// ends when it is back, `NewsTimedOpen`).
    private var coveredByPush = false
    /// The chat's body size the rows were last measured at. Expanded text and the quote parts use
    /// the chat's fonts, which a chat screen also sets; back on the list a changed size re-measures.
    private var chatFontSize: CGFloat = 0
    /// The last visible item and row count the thumbnails ahead were warmed for (`prefetchAhead`).
    private var prefetchedItem = -1
    private var prefetchedCount = -1
    /// Rows past the last visible one whose thumbnails are warmed while scrolling (SPEC 6.9).
    private static let prefetchRows = 8
    private struct Measure {
        let display: String; let width: CGFloat; let hasThumb: Bool; let lines: Int
        /// The quoted post's box under the text (2026-12-03), measured for `quote`.
        var quote: NewsQuote? = nil
        var strip: NewsQuoteCardPlan? = nil
        /// The chat's quote name size it was measured at (the chat's text size moves it).
        var quoteFont: CGFloat = 0
    }
    /// Compact text measurement by post id, valid for its text, width and thumbnail.
    private var measured: [String: Measure] = [:]
    private struct ExpandedMeasure {
        let post: NewsPost; let width: CGFloat; let open: Bool; let fontSize: CGFloat
        let shape: NewsExpandedLayout; let text: NSAttributedString?
        /// The quoted post's card and the reply box (2026-12-03), nil for none.
        var quote: NewsQuoteCardPlan? = nil
        var reply: NewsStripPlan? = nil
    }
    /// Expanded measurement by post id, valid for its body, width, Show more state and text size.
    private var expandedMeasured: [String: ExpandedMeasure] = [:]
    /// Show more state by pk, kept across reuse and mode changes (SPEC 8.3 [m16]).
    private var expandedPks = Set<String>()
    /// Added: post id -> its index in the store's entries (the read mark and the pill count by it).
    private var entryIndex: [String: Int] = [:]
    /// Runs of consecutive same-channel posts, as row index ranges (the floating avatars).
    private var runs: [ClosedRange<Int>] = []

    // MARK: State

    private var observeToken = 0
    /// The live read mark has its own chain: it moves on every row read, and only the pill counts by
    /// it (the rows draw from the frozen window mark), so it never rebuilds the rows.
    private var markObserveToken = 0
    private var lastGeneration: Int?
    private var lastWidth: CGFloat = 0
    /// The user moved the list since the last programmatic reposition (SPEC 6.2 opening position).
    private var userScrolledSinceReposition = false
    /// The next window replacement (jump, reload) puts the list at its top.
    private var pendingTopAfterJump = false
    private var atBottomEdge = false
    private var atTopEdge = false
    /// Where each content left off, as (first visible row id, its distance from the viewport top).
    private struct Anchor { let id: String; let delta: CGFloat }
    private var savedAnchors: [String: Anchor] = [:]
    private var ageTimer: Timer?
    private var skeletonWanted = false
    /// Added before its disk copy is read: nothing for the first 150 ms (a cached open just shows its
    /// rows, ANIMATIONS 8.5), the skeleton after that.
    private var restoreGraceOver = false
    private var restoreGraceWork: DispatchWorkItem?

    // Read mark and opening position (SPEC 6.2, stage 2).
    /// The list waits for its first layout with rows to open where the reader stopped.
    private var needsOpening = false
    /// The last row handed to `markRead`, so a scroll does not hand it again every frame.
    private var lastReadPk: String?
    /// What the pill last showed (first visible entry, read mark, newer): skips recounting per frame.
    private var pillKey = ""

    // Floating avatars (SPEC 8.3).
    private var avatarViews: [String: UIImageView] = [:]
    private var avatarRefs: [String: String] = [:]
    private var avatarPool: [UIImageView] = []

    // Mode change (SPEC 8.5: crossfade + anchor on the system spring; the full flight is stage 5).
    private var morphing = false
    private var morphToken = 0
    private var morphOverlay: UIView?
    /// The pinch scale the crossfade's picture was taken at: the picture follows the fingers from it.
    private var morphSnapScale: CGFloat = 1
    /// Stage 5: the full flight while it runs (nil for the Reduce Motion crossfade).
    private var flight: NewsMorphFlight?
    /// Floating avatars a flying avatar stands in for, and where that flyer lands (ANIMATIONS 2.8, 2.9).
    private var flightAvatars: [String: CGPoint] = [:]
    /// An animated mode change asked for while one is still running: played when that one lands
    /// (owner 2026-12-03, a second tap mid-morph left both layouts drawn).
    private var pendingMode: NewsDisplayMode?
    /// Set once a live cell of the other mode is seen: one full reload puts every row right.
    private var modeReloadQueued = false
    private let modeHaptic = UIImpactFeedbackGenerator(style: .medium)

    // Pinch (SPEC 8.5 [M50], ANIMATIONS 3).
    private lazy var pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
    /// A tap on a row's channel avatar or name opens the channel's profile, not the post (owner
    /// 2026-12-03). It only takes touches that land there (`channelPost(at:)`), and when it fires the
    /// row's own select is cancelled.
    private lazy var channelTap = UITapGestureRecognizer(target: self, action: #selector(channelTapped(_:)))
    private var pinchArmed = true
    private var pinchFolded = false
    /// Where the pinch's fold left the list: the field comes back only if the list still rests there.
    private var pinchFoldY: CGFloat?
    private var pinchScale: CGFloat = 1
    /// The fingers' ratio at the last mode switch of this pinch: the feedback is measured from it.
    private var pinchBase: CGFloat = 1
    private var pinchLink: CADisplayLink?
    private var pinchReleaseStart: CFTimeInterval = 0
    private var pinchReleaseFrom: CGFloat = 1
    /// The smallest top inset seen (the search field folded): how far a pinch scrolls to fold it.
    private var foldedTopInset: CGFloat?
    private static let searchFoldFallback: CGFloat = 52

    // Segment shutter (SPEC 8.1, ANIMATIONS 1.1-1.3).
    private var shutterToken = 0
    private var shutterTarget: NewsSegment?

    // Pull to refresh (SPEC 8.5, ANIMATIONS 5): our drop, an overlay on the page.
    // ⛔ NO JUMP (owner 2026-12-03, "when I pull to refresh the page jumps down, not smooth"). The first
    // drop wrote `contentInset.top` UNDER THE FINGER at the threshold (the rubber band re-based on the
    // new inset and the list leapt ~30 pt), and its let-go wrote inset and offset every frame while
    // UIKit's own bounce was still running (the two fought). Now:
    // - while the finger is down nothing touches the list's inset or offset: the drop only reads them;
    // - the 60 pt hold goes on when the finger lifts (`applyHoldAtLift`): the offset is not touched,
    //   UIKit's own bounce carries the list from where the finger left it down to the held top;
    // - the hold lets go (0.3 s smoothstep) only on frames where nothing else moves the list: at rest
    //   the offset is moved with the inset in the same frame, so the list glides up glued to it; a
    //   finger or a fling inside the held zone pauses the release (`releaseTick`).
    private enum PullPhase { case idle, loading, retracting }
    private var pullPhase: PullPhase = .idle
    /// The extra top inset that holds the list down while loading. NOT part of the zero point.
    private var hold: CGFloat = 0
    private var pullStartedAt: CFTimeInterval = 0
    /// One refresh per touch: the finger has to lift before another can start (`NewsPullGate`).
    private var pullGate = NewsPullGate()
    private var pullTask: Task<Void, Never>?
    /// Each pull's number: a fetch or a deadline from an older pull never ends the one out now.
    private var pullToken = 0
    /// The loading drop gives up after `NewsPullGate.deadline` and says "Couldn't refresh".
    private var pullDeadlineWork: DispatchWorkItem?
    /// 5.12: the wait before the held posts go in (from the hold reaching 0; a lift restarts it).
    private var insertWait: NewsInsertWait?
    private var insertCheckWork: DispatchWorkItem?
    /// Store changes wait while the drop is out, and go in once it has gone (5.12).
    private var holdChanges = false
    /// The Added top row the last at-rest newer load started from (`loadNewerAtRest`).
    private var autoNewerTop: String?
    private var pendingApply = false
    private let pullHaptic = UIImpactFeedbackGenerator(style: .medium)
    /// The last pull's answer, read when its posts go in (a fresh block only when posts came).
    private var pullOutcome: NewsPullOutcome?
    private var dropTop: CGFloat = 0
    private var dropDiameter: CGFloat = NewsPullMath.dropMinDiameter
    private var dropAlpha: CGFloat = 0
    private var dropProgress: CGFloat = 0
    private var dropRotation: CGFloat = 0
    /// Loading (5.6-5.8): the drop moves to its place, bobs and wobbles on time. `loadingFromTop` =
    /// its pull pose when loading began.
    private var loadingLink: CADisplayLink?
    private var loadingFromTop: CGFloat = 0
    /// The retract (5.10) runs on its own clock; the hold release (5.11) advances only on free frames.
    private var retractLink: CADisplayLink?
    private var retractStart: CFTimeInterval = 0
    private var retractFrom: (top: CGFloat, diameter: CGFloat, alpha: CGFloat) = (0, 0, 0)
    private var releaseFrom: CGFloat = 0
    private var releaseDone: CGFloat = 0
    private var releaseLast: CFTimeInterval = 0

    // Stage 5: fresh block after a pull (ANIMATIONS 7) and the loaded-rows cascade (9.5).
    private var freshBlock: NewsFreshBlockView?
    /// The block's first and last item on the list now (recomputed when the rows change).
    private var freshItems: ClosedRange<Int>?
    private var freshEndWork: DispatchWorkItem?
    /// Fresh rows whose lens-in has played (once per reveal).
    private var freshLensPlayed = Set<String>()
    /// When the skeleton's rows arrived (cascade allowed for 0.6 s), and the first loaded row's item.
    private var cascadeAt: CFTimeInterval?
    private var cascadeFirst = 0
    private var cascadePlayed = Set<String>()

    // Search fold registration (copied from ChatListTableController).
    private var ownsTopBar = false
    private var barReasserts = 0
    /// The top inset with the search field open, as last seen with the list at its top.
    private var restingTopInset: CGFloat?
    private static let searchDrawerMax: CGFloat = 90

    // Search opening and closing keeps the list where it is under the bar (owner 2026-12-03).
    /// The search controller's state at the last scroll or inset callback.
    private var lastSearchLive = false
    /// The list's place under the bar (offset + top inset), last seen outside a search change.
    private var topRel: CGFloat = 0
    /// While search opens or closes: the place to hold, until when.
    private var searchLock: (rel: CGFloat, until: CFTimeInterval)?
    private var pinningPlace = false
    private static let searchLockTime: CFTimeInterval = 0.8

    // For you touch (stage 3/4: hidden panel, leaving rows, Undo return, toast, long-press card).
    /// Panels whose lens-in has played (once per panel, not on every reuse).
    private var lensPlayed = Set<String>()
    /// Rows already fading out as `leavingIds` asked (so a store tick does not restart the fade).
    private var fadingIds = Set<String>()
    /// Posts coming back from their panel (Undo): they rise in as their cell is made.
    private var returningIds = Set<String>()
    /// Posts back from Undo whose floating avatar (Expanded) still has to rise in with them.
    private var avatarReturnIds = Set<String>()
    /// The store toast already on screen.
    private var shownToastId: UUID?
    /// The long-press card on screen and since when (it counts as a `whole` read, SPEC 6.7 [m24]).
    private var previewShown: (post: NewsPost, surface: NewsSurface, at: CFTimeInterval)?

    // MARK: Init

    init(content: NewsListContent, mode: NewsDisplayMode, topContent: AnyView, topContentID: Int,
         router: NewsListRouter, onModeChange: @escaping (NewsDisplayMode) -> Void) {
        self.content = content
        self.mode = mode
        self.topContentID = topContentID
        self.onModeChange = onModeChange
        self.router = router
        let l = NewsFeedLayout()
        self.layout = l
        self.collectionView = UICollectionView(frame: .zero, collectionViewLayout: l)
        self.host = UIHostingController(rootView: topContent)
        super.init(nibName: nil, bundle: nil)
        wire(router)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let cv = collectionView
        cv.frame = view.bounds
        cv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cv.backgroundColor = .systemBackground
        cv.alwaysBounceVertical = true
        cv.contentInsetAdjustmentBehavior = .automatic
        cv.delegate = self
        cv.register(NewsCompactCell.self, forCellWithReuseIdentifier: NewsCompactCell.reuse)
        cv.register(NewsExpandedCell.self, forCellWithReuseIdentifier: NewsExpandedCell.reuse)
        cv.register(NewsDividerCell.self, forCellWithReuseIdentifier: NewsDividerCell.reuse)
        cv.register(NewsStatusCell.self, forCellWithReuseIdentifier: NewsStatusCell.reuse)
        cv.register(NewsInterestsCell.self, forCellWithReuseIdentifier: NewsInterestsCell.reuseId)
        cv.register(NewsHiddenCell.self, forCellWithReuseIdentifier: NewsHiddenCell.reuse)
        view.addSubview(cv)
        // Over the list, under the drop, the pill and the shutter (added after it); no touches.
        cv.topEdgeEffect.isHidden = true
        view.addSubview(headerBand)

        // The top content: one long-lived hosting view on the collection view, above the feed.
        host.safeAreaRegions = []
        host.sizingOptions = [.preferredContentSize]
        host.view.backgroundColor = .clear
        addChild(host)
        cv.addSubview(host.view)
        host.didMove(toParent: self)

        skeleton.isHidden = true
        cv.addSubview(skeleton)

        // Above every row (cells are added under it as they appear), never touched: taps reach the
        // row, and a tap on an avatar is found by `channelTap` from the avatar's frame.
        avatarLayer.isUserInteractionEnabled = false
        avatarLayer.accessibilityElementsHidden = true
        avatarLayer.layer.zPosition = 10
        avatarLayer.isHidden = true
        cv.addSubview(avatarLayer)

        pinch.delegate = self
        cv.addGestureRecognizer(pinch)
        channelTap.delegate = self
        cv.addGestureRecognizer(channelTap)

        // The pull drop: over the list, under the pill and the shutter; it never takes a touch.
        dropClip.clipsToBounds = true
        dropClip.isUserInteractionEnabled = false
        dropClip.isHidden = true
        dropClip.addSubview(drop)
        view.addSubview(dropClip)
        // The drop is hidden from VoiceOver and a pull needs a drag: "Refresh" runs the same refresh.
        cv.accessibilityCustomActions = [refreshAccessibilityAction()]

        pill.isHidden = true
        // Added: to the top of Added (a jump when newer posts wait); For you: scroll to row 0.
        pill.onTap = { [weak self] in self?.goToTopOfAdded() }
        view.addSubview(pill)

        shutter.backgroundColor = .systemBackground
        shutter.alpha = 0
        shutter.isHidden = true
        view.addSubview(shutter)

        dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: cv) { [weak self] cv, ip, id in
            guard let self, let row = self.rows[id] else {
                return cv.dequeueReusableCell(withReuseIdentifier: NewsStatusCell.reuse, for: ip)
            }
            return self.cell(for: row, at: ip, in: cv)
        }
        layout.heightForItem = { [weak self] ip in self?.itemHeight(at: ip) ?? 0 }
        // The chat's fonts follow the phone's text size; until a chat opened they sat at the default.
        BubbleMetrics.contentSizeCategory = UIApplication.shared.preferredContentSizeCategory
        chatFontSize = BubbleMetrics.bodyFont.pointSize

        if case .feed(.added) = content {
            lastGeneration = NewsAddedStore.shared.windowGeneration
            needsOpening = true
        }
        applyRows(animated: false, preserve: false)
        observe()
        // A text size change re-measures the rows whose height follows Dynamic Type (the hidden
        // panel's choices clipped until the list re-measured).
        NotificationCenter.default.addObserver(self, selector: #selector(contentSizeChanged),
                                               name: UIContentSizeCategory.didChangeNotification, object: nil)
        // A mode change running when the app leaves lands at once: animations stop in the background
        // and a half-drawn morph must never be what the app comes back to.
        NotificationCenter.default.addObserver(self, selector: #selector(appLeftForeground),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appLeftForeground),
                                               name: UIApplication.willResignActiveNotification, object: nil)
    }

    @objc private func appLeftForeground() {
        if morphing || flight != nil || morphOverlay != nil { finishMorph() }
    }

    @objc private func contentSizeChanged() {
        // The bar's height follows the text size: the open-field top is learnt again.
        restingTopInset = nil
        BubbleMetrics.contentSizeCategory = UIApplication.shared.preferredContentSizeCategory
        chatFontSize = BubbleMetrics.bodyFont.pointSize
        guard let ds = dataSource else { return }
        var snap = ds.snapshot()
        guard !snap.itemIdentifiers.isEmpty else { return }
        if morphing || flight != nil || morphOverlay != nil { finishMorph() }
        snap.reconfigureItems(snap.itemIdentifiers)
        layout.invalidateLayout()
        ds.apply(snap, animatingDifferences: false)
        sweepMorphLeftovers()
    }

    // ⛔ SEARCH FOLD: THE BAR WATCHES THIS COLLECTION VIEW (SPEC 8.5 [M60]). Copied from
    // `ChatListTableController`: register with the page directly beneath the navigation controller
    // (and on this controller), at both moments the parent chain can complete; re-register when
    // appearing only if the page does not already know this list; let go when something is pushed
    // over the list; re-tie a few times per appearance if SwiftUI's page writes its own answer.
    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        registerAsContentScrollView()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if collectionView.window == nil { registerAsContentScrollView() }
        // A chat opened from here may have moved the chat's fonts: the heights must match the cells.
        if BubbleMetrics.bodyFont.pointSize != chatFontSize { contentSizeChanged() }
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        if pageController().contentScrollView(for: .top) !== collectionView { registerAsContentScrollView() }
        ownsTopBar = true
        barReasserts = 0
        // Coming on screen is not search opening: only a change from here on holds the place.
        lastSearchLive = searchLiveNow
        searchLock = nil
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        coveredByPush = false
        // The page coming on screen (a tab tap, back from a post) is input for the read metrics.
        NewsReadMetrics.shared.noteInput()
        startAgeTimer()
        showStoreToast()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        coveredByPush = true
        NewsSwipeController.openController?.close(animated: false)
        // Leaving (another tab, a post opened) detaches a pull: the drop goes, its clocks stop; the
        // fetch carries on and its posts go in on their own (ANIMATIONS 5.10 "Detach").
        detachPullForLeaving()
        // Leaving the screen lands a running mode change (it must not come back half drawn).
        if morphing || flight != nil || morphOverlay != nil { finishMorph() }
        // The read mark goes out at once when News leaves the screen (SPEC 6.2).
        if case .feed(.added) = content { NewsAddedStore.shared.flushMark() }
        guard !isMovingFromParent, !isBeingDismissed else { return }
        ownsTopBar = false
        releaseContentScrollView()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        ageTimer?.invalidate()
        ageTimer = nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        keepBarOnList()
        let w = collectionView.bounds.width
        if abs(w - lastWidth) > 0.5 {
            lastWidth = w
            // The open-field top is learnt again for this width (an iPad window resize can make it
            // smaller; the remembered larger one would keep the pull off).
            restingTopInset = nil
            updateTopHeight()
            // Line counts depend on the width: re-measure and redraw the rows already made.
            if let ds = dataSource {
                var snap = ds.snapshot()
                if !snap.itemIdentifiers.isEmpty {
                    if morphing || flight != nil || morphOverlay != nil { finishMorph() }
                    snap.reconfigureItems(snap.itemIdentifiers)
                    layout.invalidateLayout()
                    ds.apply(snap, animatingDifferences: false)
                    sweepMorphLeftovers()
                }
            }
        }
        layoutChrome()
        if needsOpening, collectionView.bounds.height > 0, postCount > 0 {
            needsOpening = false
            if !applyOpeningPosition() { scrollToTopNow() }
            updatePill()
            reportReadSoon()
        }
        updateFloatingAvatars()
    }

    override func preferredContentSizeDidChange(forChildContentContainer container: UIContentContainer) {
        super.preferredContentSizeDidChange(forChildContentContainer: container)
        if container === host { updateTopHeight() }
    }

    /// The page's search field is open (focused, even with no text yet): no pill, no pinch (SPEC 6.3,
    /// 8.5; ANIMATIONS 2.3). The page's `.searchable` sits on the controller beneath the navigation
    /// controller, the same one the bar consults for this list.
    private var searchFieldActive: Bool {
        pageController().navigationItem.searchController?.isActive == true
    }

    /// The page the navigation controller consults: the controller directly beneath it.
    private func pageController() -> UIViewController {
        var page: UIViewController = self
        while let up = page.parent, !(up is UINavigationController), !(up is UITabBarController) {
            page = up
        }
        return page
    }

    private func registerAsContentScrollView() {
        setContentScrollView(collectionView, for: .all)
        let page = pageController()
        if page !== self { page.setContentScrollView(collectionView, for: .all) }
    }

    private func releaseContentScrollView() {
        if contentScrollView(for: .top) === collectionView { setContentScrollView(nil, for: .all) }
        let page = pageController()
        if page !== self, page.contentScrollView(for: .top) === collectionView {
            page.setContentScrollView(nil, for: .all)
        }
    }

    /// SwiftUI's hosting page writes its own content scroll view during its update passes; while
    /// this list is on top, tie the bar back to it, a few times per appearance at most.
    private func keepBarOnList() {
        guard ownsTopBar, collectionView.window != nil, barReasserts < 6 else { return }
        let page = pageController()
        guard page.contentScrollView(for: .top) !== collectionView else { return }
        barReasserts += 1
        registerAsContentScrollView()
        navigationController?.navigationBar.setNeedsLayout()
    }

    /// Called by the representable when SwiftUI takes the list down.
    func teardown() {
        releaseContentScrollView()
        ageTimer?.invalidate()
        ageTimer = nil
        retractLink?.invalidate()
        retractLink = nil
        loadingLink?.invalidate()
        loadingLink = nil
        endFreshBlock()
        pullTask?.cancel()
        pullDeadlineWork?.cancel()
        pullDeadlineWork = nil
        cancelInsertWait()
        restoreGraceWork?.cancel()
        restoreGraceWork = nil
        pinchLink?.invalidate()
        pinchLink = nil
        pendingMode = nil
        finishMorph()
        if case .feed(.added) = content { NewsAddedStore.shared.flushMark() }
        observeToken += 1
        markObserveToken += 1
    }

    // MARK: Inputs from the page

    func update(content newContent: NewsListContent, mode newMode: NewsDisplayMode, topContent: AnyView,
                topContentID newID: Int, router newRouter: NewsListRouter,
                onModeChange newOnModeChange: @escaping (NewsDisplayMode) -> Void) {
        onModeChange = newOnModeChange
        if newRouter !== router {
            router = newRouter
            wire(newRouter)
        }
        if newID != topContentID {
            topContentID = newID
            host.rootView = topContent
            updateTopHeight()
        }
        // A change the page makes while the list is on screen animates (button, menu); one read from
        // settings or made off screen switches at once (ANIMATIONS 2.2).
        if newMode != mode { switchMode(newMode, animated: collectionView.window != nil) }
        // The search field may have opened or closed (the page re-renders): the pill follows at once.
        updatePill()
        guard newContent != content else { return }
        // A segment change the shutter is already carrying out swaps under the shutter, not here.
        if case .feed(let seg) = newContent, let target = shutterTarget, target == seg { return }
        setContent(newContent)
    }

    private func wire(_ r: NewsListRouter) {
        r.scrollToTop = { [weak self] in self?.scrollToTop(animated: true) }
        r.goToTopOfAdded = { [weak self] in self?.goToTopOfAdded() }
        r.reloadCurrent = { [weak self] in self?.reloadCurrent() }
        r.switchMode = { [weak self] m, animated in self?.switchMode(m, animated: animated) }
        r.switchSegment = { [weak self] s in self?.switchSegment(s) }
        r.selectTopic = { [weak self] k in self?.selectTopic(k) }
        r.refilterForYou = { [weak self] in self?.refilterForYou() }
        r.showToast = { [weak self] text in
            guard let self, self.isViewLoaded, self.view.window != nil else { return }
            NewsUndoToast.show(in: self.view, text: text)
        }
    }

    /// Where All's place is kept while a topic chip is shown (the segment swap keeps "forYou").
    private static let allTopicAnchorKey = "forYou.all"

    /// TOPIC CHIP TAPPED (owner 2026-12-03). Like a segment swap without the shutter: a running mode
    /// change lands (its pictures belong to the rows leaving), the pull drop goes back at once, an open
    /// swipe closes; All's place is written down; the store puts All aside and the chip's feed starts
    /// under the skeleton at the top. Back to All puts its rows and its place back.
    func selectTopic(_ key: NewsTopicKey?) {
        let store = NewsForYouStore.shared
        guard key != store.topic else { return }
        // Not on For you (the rollout closed while Added or a search is up): only the store moves.
        guard isViewLoaded, case .feed(.forYou) = content, shutterTarget == nil else {
            store.selectTopic(key)
            return
        }
        finishMorph()
        detachPull(instant: true)
        // The pull's held answer belongs to the feed that is leaving.
        holdChanges = false
        pendingApply = false
        cancelInsertWait()
        pullOutcome = nil
        searchLock = nil
        endFreshBlock()
        cascadeAt = nil
        NewsSwipeController.openController?.close(animated: false)
        fadingIds.removeAll()
        returningIds.removeAll()
        avatarReturnIds.removeAll()
        if store.topic == nil { savedAnchors[Self.allTopicAnchorKey] = captureAnchor() }
        store.selectTopic(key)
        guard store.topic == key else { return }
        applyRows(animated: false, preserve: false)
        if key == nil, let a = savedAnchors[Self.allTopicAnchorKey], restore(a) {
            // All, back where it was.
        } else {
            scrollToTopNow()
        }
        if key == nil { savedAnchors[Self.allTopicAnchorKey] = nil }
        updateFloatingAvatars()
        updatePill()
        checkEdgesSoon()
        reportReadSoon()
    }

    /// TOPICS TURNED OFF CHANGED (Filter Topics with many, owner 2026-12-03), the server has the new
    /// list. The same landing as a topic switch (`selectTopic`), then For you starts over under its
    /// skeleton at the top (`NewsForYouStore.topicsExcludedChanged`), without the topics now off.
    func refilterForYou() {
        let store = NewsForYouStore.shared
        // For you's kept places point at rows that are going.
        savedAnchors[Self.key(.feed(.forYou))] = nil
        savedAnchors[Self.allTopicAnchorKey] = nil
        // Not on For you (Added or a search is up): only the store moves; For you loads when shown.
        guard isViewLoaded, case .feed(.forYou) = content, shutterTarget == nil else {
            store.topicsExcludedChanged()
            return
        }
        finishMorph()
        detachPull(instant: true)
        holdChanges = false
        pendingApply = false
        cancelInsertWait()
        pullOutcome = nil
        searchLock = nil
        endFreshBlock()
        cascadeAt = nil
        NewsSwipeController.openController?.close(animated: false)
        fadingIds.removeAll()
        returningIds.removeAll()
        avatarReturnIds.removeAll()
        store.topicsExcludedChanged()
        applyRows(animated: false, preserve: false)
        scrollToTopNow()
        updateFloatingAvatars()
        updatePill()
        checkEdgesSoon()
        reportReadSoon()
    }

    // MARK: Content

    private var surface: NewsSurface {
        switch content {
        case .feed(.added): return .added
        case .feed(.forYou): return .feed
        case .search: return .search
        }
    }

    private static func key(_ c: NewsListContent) -> String {
        switch c {
        case .feed(.added): return "added"
        case .feed(.forYou): return "forYou"
        case .search: return "search"
        }
    }

    /// Swaps what the list shows: the outgoing content's place is written down, the incoming one's
    /// put back (the feed comes back where it was after search; a new search starts at the top).
    private func setContent(_ newContent: NewsListContent) {
        // The swap places the list itself: a search change in progress stops holding its place, and
        // the swap's own scroll is not read as one.
        searchLock = nil
        lastSearchLive = searchLiveNow
        detachPull(instant: true)
        // The pull's held answer belongs to the content that is leaving (as `selectTopic`): the new
        // content's changes and edge loads do not wait for the old drop.
        holdChanges = false
        pendingApply = false
        cancelInsertWait()
        endFreshBlock()
        cascadeAt = nil
        pullOutcome = nil
        // Selecting a segment or searching closes an open swipe at once (SPEC 8.1).
        NewsSwipeController.openController?.close(animated: false)
        fadingIds.removeAll()
        returningIds.removeAll()
        avatarReturnIds.removeAll()
        if case .feed(.added) = content, newContent != content { NewsAddedStore.shared.flushMark() }
        if let a = captureAnchor() { savedAnchors[Self.key(content)] = a } else { savedAnchors[Self.key(content)] = nil }
        let wasSearch: Bool = { if case .search = content { return true } else { return false } }()
        content = newContent
        atTopEdge = false
        atBottomEdge = false
        if case .feed(.added) = newContent { lastGeneration = NewsAddedStore.shared.windowGeneration }
        observe()
        applyRows(animated: false, preserve: false)
        let restored: Anchor? = {
            if case .search = newContent { return nil }
            return savedAnchors[Self.key(newContent)]
        }()
        if let restored, restore(restored) {
            // Back where it was.
        } else if case .search = newContent, wasSearch {
            // New results for the same search: keep the list at its top.
            scrollToTopNow()
        } else if !applyOpeningPosition() {
            scrollToTopNow()
        }
        updateFloatingAvatars()
        updatePill()
        checkEdgesSoon()
        reportReadSoon()
    }

    /// A segment just selected: Added revalidates, For you appears (SPEC 8.1). Appearing and coming
    /// back to the foreground are the page's (L3 calls `revalidate()` there), not repeated here.
    private func segmentSelected(_ seg: NewsSegment) {
        switch seg {
        case .added:
            // For you's foreground refresh runs only while it is shown (D3 integration item 1).
            NewsForYouStore.shared.disappear()
            NewsAddedStore.shared.revalidate()
        case .forYou:
            NewsForYouStore.shared.appear()
        }
    }

    /// The list picked a segment itself (caught up's "Open Added"): the shutter starts first (so
    /// `shutterTarget` is set), then the page stores the segment; the page's next update then finds
    /// the list already on its way there and changes nothing.
    private func selectSegment(_ seg: NewsSegment) {
        switchSegment(seg)
        router?.segmentChanged(seg)
    }

    // MARK: Observation

    /// One-shot tracking, re-armed after each change; a token drops chains from an older content.
    private func observe() {
        observeToken += 1
        let token = observeToken
        observeMark()
        withObservationTracking {
            touchSources()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.observeToken == token else { return }
                self.sourceChanged()
                self.observeAgain(token)
            }
        }
    }

    private func observeAgain(_ token: Int) {
        guard observeToken == token else { return }
        observe()
    }

    /// Re-armed by every `observe()`, so exactly one chain is live and it follows the current content.
    private func observeMark() {
        markObserveToken += 1
        let token = markObserveToken
        guard case .feed(.added) = content else { return }
        withObservationTracking {
            _ = NewsAddedStore.shared.readMark
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.markObserveToken == token else { return }
                self.updatePill()
                self.observeMark()
            }
        }
    }

    private func touchSources() {
        switch content {
        case .feed(.added):
            let s = NewsAddedStore.shared
            _ = s.entries
            _ = s.hasNewer
            _ = s.hasOlder
            _ = s.hasError
            _ = s.isLoadingInitial
            _ = s.isLoadingNewer
            _ = s.isLoadingOlder
            _ = s.isJumping
            _ = s.didLoadSnapshot
            _ = s.loadOlderFailed
            _ = s.loadNewerFailed
            _ = s.emptyStatus
            _ = s.windowGeneration
            _ = s.anchor
            _ = s.windowReadMark
            _ = s.newestKnown
        case .feed(.forYou):
            let f = NewsForYouStore.shared
            _ = f.items
            _ = f.didLoadSnapshot
            _ = f.isRefreshing
            _ = f.firstLoadFailed
            _ = f.loadMoreFailed
            _ = f.lastRefreshAt
            _ = f.isFillingFallback
            // Stage 3: leaving rows fade, the toast shows, the pill follows the fresh posts.
            _ = f.leavingIds
            _ = f.toast
            _ = f.freshKeys
            _ = f.seenFresh
            _ = f.topic
            let i = NewsInterestsStore.shared
            _ = i.categories
            _ = i.selected
            _ = i.ready
        case .search:
            break
        }
    }

    private func sourceChanged() {
        updatePill()
        showStoreToast()
        if holdChanges {
            pendingApply = true
            runLeavingFades()
            return
        }
        applyFromSource(slide: false)
        runLeavingFades()
        refreshInterestsCells()
        loadNewerAtRest()
    }

    /// Puts the source's rows on screen. A new Added window (first load, jump, reload) repositions to
    /// the top unless the user has scrolled since the last reposition; anything else keeps what is on
    /// screen still. `slide`: the pulled posts go in at the top with the old rows sliding down.
    private func applyFromSource(slide: Bool) {
        pendingApply = false
        if case .feed(.added) = content {
            let s = NewsAddedStore.shared
            let gen = s.windowGeneration
            // A new window, or the first rows of this one (a disk copy that just arrived).
            let firstRows = postCount == 0 && !s.entries.isEmpty
            if gen != lastGeneration || firstRows {
                if gen != lastGeneration { lastReadPk = nil }
                lastGeneration = gen
                let toTop = pendingTopAfterJump || s.anchor == .top
                let reposition = toTop || !userScrolledSinceReposition
                // The newest window over this one (the "New posts" pill, a reload) while the list
                // already rests at the top and keeps some of its rows: the new posts slide in on
                // top instead of the whole list being swapped in one frame.
                if toTop, let fresh = restingHeadInsertion() {
                    needsOpening = false
                    pendingTopAfterJump = false
                    userScrolledSinceReposition = false
                    slideInAtTop(fresh)
                    updatePill()
                    reportReadSoon()
                    return
                }
                applyRows(animated: false, preserve: !reposition)
                if reposition, !s.entries.isEmpty || !s.isLoadingInitial {
                    if collectionView.bounds.height <= 0 {
                        // Not laid out yet: the first layout opens it.
                        needsOpening = !s.entries.isEmpty
                    } else {
                        needsOpening = false
                        if toTop || !applyOpeningPosition() { scrollToTopNow() }
                    }
                    pendingTopAfterJump = false
                }
                updateFloatingAvatars()
                updatePill()
                reportReadSoon()
                return
            }
        }
        if slide {
            UIView.animate(springDuration: 0.5, bounce: 0, options: [.allowUserInteraction]) {
                self.applyRows(animated: true, preserve: false)
            }
        } else if case .feed(.forYou) = content, isViewLoaded, collectionView.window != nil,
                  let returning = Self.localMotion(old: ids, new: buildRows().map(\.id)) {
            // A row swapped for its panel, a panel or a hidden channel's row leaving, a post back
            // from Undo: rows enter and leave on the 0.4 s no-bounce spring (SPEC 6.4 step 6).
            // Reduce Motion: no slide, the rows simply take their places.
            returningIds.formUnion(returning)
            // A post back from Undo may be hidden again: its next panel gets its own lens-in.
            lensPlayed.subtract(returning)
            avatarReturnIds.formUnion(returning)
            if NewsMotion.reduceMotion {
                applyRows(animated: false, preserve: true)
            } else {
                UIView.animate(springDuration: 0.4, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                    self.applyRows(animated: true, preserve: true)
                }
            }
        } else if let fresh = restingHeadInsertion() {
            // New posts while the list rests at the top (a followed channel posted, a For you batch):
            // they slide in from the top. Scrolled down, the last branch keeps the rows on screen
            // still and the pill says what came.
            slideInAtTop(fresh)
        } else {
            applyRows(animated: false, preserve: true)
        }
        reportReadSoon()
    }

    /// ⛔ NEW POSTS POPPED IN (owner 2026-12-03): rows that came while the list sat at the top went
    /// in with no animation (and the newest window swapped the whole list in one frame). Now, at
    /// rest at the top, the rows already there move down on a 0.38 s no-bounce spring while each new
    /// row fades in and rises 12 pt into its place; the floating avatars ride the same spring
    /// (`updateFloatingAvatars` runs inside it). Reduce Motion: a plain crossfade, nothing moves.
    private func slideInAtTop(_ fresh: Set<String>) {
        guard !fresh.isEmpty else { return }
        if NewsMotion.reduceMotion {
            UIView.transition(with: collectionView, duration: 0.25,
                              options: [.transitionCrossDissolve, .allowUserInteraction],
                              animations: { self.applyRows(animated: false, preserve: false) }, completion: nil)
            return
        }
        layout.insertRise = NewsMotion.cascadeRise
        UIView.animate(springDuration: 0.38, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.applyRows(animated: true, preserve: false)
        }
        layout.insertRise = 0
    }

    /// The new rows at the head of the list when it rests at the top (no finger, no fling, no pull,
    /// no morph) and keeps at least one of its rows. nil = not a slide (scrolled down: the place is
    /// kept and the pill shows).
    private func restingHeadInsertion() -> Set<String>? {
        guard case .feed = content, !ids.isEmpty, restingAtTop else { return nil }
        let built = buildRows()
        let postIds = Set(built.compactMap { $0.post != nil ? $0.id : nil })
        return Self.headInsertion(old: ids, new: built.map(\.id), posts: postIds)
    }

    /// On screen at the top of the feed with nothing moving it: no finger, fling, pull, shutter or morph.
    private var restingAtTop: Bool {
        guard isViewLoaded, collectionView.window != nil, pullPhase == .idle, hold == 0, !holdChanges,
              shutterTarget == nil, !morphing, flight == nil else { return false }
        let cv = collectionView
        return !cv.isTracking && !cv.isDecelerating && cv.contentOffset.y <= -cv.adjustedContentInset.top + 1
    }

    /// A followed channel posted while Added rests at the top: its post is fetched now so it slides
    /// in, instead of waiting under a "New posts" pill for a tap (which swapped the whole list).
    /// Scrolled down, nothing is fetched here: the pill shows and the place is kept.
    private func loadNewerAtRest() {
        guard case .feed(.added) = content, !needsOpening, restingAtTop else { return }
        let s = NewsAddedStore.shared
        guard s.hasNewer, !s.isLoadingNewer, !s.loadNewerFailed, !s.isLoadingInitial, !s.isJumping,
              let top = s.entries.first?.pk else { return }
        // Once per top row: a read that brought nothing (filtered rows behind a cap) is not repeated
        // on every store tick; the next one waits for the top row to change (or a scroll's edge).
        guard top != autoNewerTop else { return }
        autoNewerTop = top
        s.loadNewer(force: false)
    }

    /// The rows above the first row the list already had, when at least one post is among them and
    /// some old row is still there. nil for anything else (a new list, nothing new at the head).
    nonisolated static func headInsertion(old: [String], new: [String], posts: Set<String>) -> Set<String>? {
        guard !old.isEmpty else { return nil }
        let had = Set(old)
        var fresh = Set<String>()
        for id in new {
            if had.contains(id) {
                return fresh.contains(where: { posts.contains($0) }) ? fresh : nil
            }
            fresh.insert(id)
        }
        return nil
    }

    /// For you rows that changed only on this phone (no batch arrived): every new row was already
    /// there, or is a post's panel ("hidden-<id>"), or a post back from its panel. nil for anything
    /// else (a refresh, a load more) and for no change. The answer = the posts back from a panel.
    nonisolated static func localMotion(old: [String], new: [String]) -> Set<String>? {
        guard old != new, !old.isEmpty else { return nil }
        let had = Set(old)
        let panel = "hidden-"
        var returning = Set<String>()
        for id in new where !had.contains(id) {
            if id.hasPrefix(panel), had.contains(String(id.dropFirst(panel.count))) { continue }
            if had.contains(panel + id) {
                returning.insert(id)
                continue
            }
            return nil
        }
        return returning
    }

    private func buildRows() -> [NewsListRow] {
        switch content {
        case .search(let posts):
            return posts.map { .post($0, unread: false) }
        case .feed(.added):
            let s = NewsAddedStore.shared
            if s.entries.isEmpty {
                // The store owns the empty state (skeleton / error / no posts).
                switch s.emptyStatus {
                case nil, .loadingSkeleton?: return []   // the skeleton (or nothing, see updateSkeleton)
                case let st?: return [.status(st)]
                }
            }
            // Unread = newer than where the reader stopped when this window opened (the frozen window
            // mark, SPEC 6.2), so the dots and the divider stay put while the rows are read.
            let unread = NewsReadMath.unreadPrefix(s.entries, mark: s.windowReadMark)
            var r: [NewsListRow] = []
            r.reserveCapacity(s.entries.count + 2)
            for (i, p) in s.entries.enumerated() {
                r.append(.post(p, unread: i < unread))
                if i == unread - 1, unread < s.entries.count { r.append(.divider) }
            }
            if s.loadOlderFailed && !s.isLoadingOlder {
                // A later page failed: Retry = loadOlder().
                r.append(.status(.loadMoreFailed))
            } else if s.hasError && !s.isLoadingInitial && !s.isLoadingOlder && !s.isLoadingNewer && !s.isJumping {
                // The first window failed over cached rows: the same row, Retry = reload().
                r.append(.status(.loadMoreFailed))
            }
            return r
        case .feed(.forYou):
            let f = NewsForYouStore.shared
            var r: [NewsListRow] = []
            let interestsOK = NewsInterestsStore.shared.showsBlock
            for item in f.items {
                switch item {
                case .post(let p): r.append(.post(p, unread: false))
                // Only once the categories are in and `ready` (SPEC 6.4 [M17]).
                case .interests: if interestsOK { r.append(.interests) }
                case .hidden(let h): r.append(.hidden(h))
                case .status(let st) where st != .loadingSkeleton: r.append(.status(st))
                default: break
                }
            }
            if r.isEmpty {
                // ONE STATE AT A TIME (owner 2026-12-03: the skeleton and "No posts for you yet" on
                // top of each other). The skeleton belongs to the first load only, and to the phone's
                // own pick while it is fetched. The empty row only after a load has FINISHED with
                // nothing, and it then stays put through a later refresh instead of flipping back to
                // the skeleton (that flip, between the snapshot read and the refresh starting, was the
                // overlap: one fading out while the other came in).
                if f.isFillingFallback { return [] }
                if f.firstLoadFailed { return [.status(.error)] }
                // A topic chip with nothing in it says so and offers All (2026-12-03).
                if f.lastRefreshAt != nil { return [.status(f.topic == nil ? .emptyForYou : .emptyTopic)] }
                return []
            }
            if f.loadMoreFailed { r.append(.status(.loadMoreFailed)) }
            return r
        }
    }

    private var postCount: Int {
        ids.reduce(0) { n, id in rows[id]?.post != nil ? n + 1 : n }
    }

    private func isPostRow(_ item: Int) -> Bool {
        item >= 0 && item < ids.count && rows[ids[item]]?.post != nil
    }

    /// Diffs the new rows in. Edited posts are reconfigured in place; heights are exact, so keeping
    /// the first visible row at the same distance from the top keeps everything on screen still.
    private func applyRows(animated: Bool, preserve: Bool) {
        guard isViewLoaded, dataSource != nil else { return }
        let built = buildRows()
        var newIds: [String] = []
        var newRows: [String: NewsListRow] = [:]
        newIds.reserveCapacity(built.count)
        for r in built {
            let id = r.id
            if newRows[id] != nil { continue }
            newRows[id] = r
            newIds.append(id)
        }
        let oldPosts = postCount
        var changed = newIds.filter { id in
            if let old = rows[id], let new = newRows[id] { return old != new }
            return false
        }
        // Nothing moved and nothing changed (a read-mark move, a store tick): leave the list alone.
        if newIds == ids, changed.isEmpty, dataSource.snapshot().numberOfItems == newIds.count {
            updateSkeleton()
            updatePill()
            return
        }
        // Expanded separators run full width above a non-post row: a row whose neighbour below
        // changed kind is drawn again.
        let oldBelow = Dictionary(uniqueKeysWithValues: ids.indices.map { (ids[$0], followedByPost($0, in: ids, rows)) })
        for (i, id) in newIds.enumerated() where newRows[id]?.post != nil {
            if let was = oldBelow[id], was != followedByPost(i, in: newIds, newRows), !changed.contains(id) {
                changed.append(id)
            }
        }
        // A data change lands a running mode change first (the flight or the crossfade): its pictures
        // belong to the rows being replaced.
        if morphing || flight != nil || morphOverlay != nil { finishMorph() }
        let anchor = preserve ? captureAnchor() : nil
        // Stage 5 (ANIMATIONS 9.5): the skeleton's first rows cascade in. Only a skeleton that was on
        // screen (a network load, a reload, a jump); a cached open just shows its rows (8.5).
        if case .feed = content, skeletonWanted, !skeleton.isHidden, ids.isEmpty, collectionView.window != nil,
           let first = newIds.firstIndex(where: { newRows[$0]?.post != nil }) {
            cascadeAt = CACurrentMediaTime()
            cascadeFirst = first
            cascadePlayed.removeAll()
        }

        rows.merge(newRows) { _, new in new }
        ids = newIds
        var snap = NSDiffableDataSourceSnapshot<Int, String>()
        snap.appendSections([0])
        snap.appendItems(newIds, toSection: 0)
        if !changed.isEmpty { snap.reconfigureItems(changed) }
        layout.invalidateLayout()
        // A lone status row coming or going swaps with the skeleton at once: an animated fade here
        // left the row on screen over the skeleton (owner 2026-12-03).
        let statusSwap = oldPosts == 0 && !newIds.contains(where: { newRows[$0]?.post != nil })
        dataSource.apply(snap, animatingDifferences: animated && !statusSwap)
        rows = newRows
        let live = Set(newIds)
        measured = measured.filter { live.contains($0.key) }
        expandedMeasured = expandedMeasured.filter { live.contains($0.key) }
        rebuildIndexes()

        if let anchor { _ = restore(anchor) }
        updateSkeleton()
        updateFloatingAvatars()
        updatePill()
        noteVisibleRows()
        refreshFreshItems()
        if postCount > oldPosts { checkEdgesSoon() }
        sweepMorphLeftovers()
    }

    private func followedByPost(_ i: Int, in list: [String], _ map: [String: NewsListRow]) -> Bool {
        i + 1 < list.count && map[list[i + 1]]?.post != nil
    }

    /// Entry indexes (Added) and the runs of same-channel posts (floating avatars).
    private func rebuildIndexes() {
        entryIndex.removeAll(keepingCapacity: true)
        if case .feed(.added) = content {
            for (i, p) in NewsAddedStore.shared.entries.enumerated() { entryIndex[p.id] = i }
        }
        // ⛔ ONE RUN PER POST (owner 2026-12-03, Added: "Sahra x3, the avatar only on the first row,
        // the next rows have none" = confusing). Same-channel posts in a row are no longer grouped
        // under one floating avatar: every post row carries its own channel picture.
        var out: [ClosedRange<Int>] = []
        for (i, id) in ids.enumerated() where rows[id]?.post != nil {
            out.append(i...i)
        }
        runs = out
    }

    // MARK: Cells and heights

    private func cell(for row: NewsListRow, at ip: IndexPath, in cv: UICollectionView) -> UICollectionViewCell {
        switch row {
        case .post(let p, let unread):
            let protected = NewsRestrictions.lookup(cid: p.channel.cid).noScreenshots
            if mode == .expanded {
                let c = cv.dequeueReusableCell(withReuseIdentifier: NewsExpandedCell.reuse, for: ip) as! NewsExpandedCell
                let m = expandedMeasure(p, width: cv.bounds.width)
                c.configure(post: p, shape: m.shape, text: m.text, nowMs: NewsClock.nowMs(), unread: unread,
                            separatorFull: !followedByPost(ip.item, in: ids, rows), protected: protected,
                            quote: m.quote, reply: m.reply)
                wireExpanded(c, post: p)
                c.accessibilityCustomActions = accessibilityActions(for: p, cell: c, cut: m.shape.isCut)
                let plain = entranceAllowed(row.id)
                wireTouch(c, id: row.id)
                playEntrance(c.motionView, id: row.id, item: ip.item, protected: protected, allowed: plain)
                return c
            }
            let c = cv.dequeueReusableCell(withReuseIdentifier: NewsCompactCell.reuse, for: ip) as! NewsCompactCell
            let m = measure(p, width: cv.bounds.width)
            c.configure(post: p, lines: m.lines, display: m.display, nowMs: NewsClock.nowMs(), unread: unread,
                        reaction: NewsReactionPick.forViewsLine(p.topReaction), protected: protected,
                        quote: m.strip)
            c.onQuote = { [weak self] in self?.openQuote(p) }
            c.accessibilityCustomActions = accessibilityActions(for: p, cell: c, cut: false)
            let plain = entranceAllowed(row.id)
            wireTouch(c, id: row.id)
            playEntrance(c.motionView, id: row.id, item: ip.item, protected: protected, allowed: plain)
            return c
        case .divider:
            let c = cv.dequeueReusableCell(withReuseIdentifier: NewsDividerCell.reuse, for: ip)
            // A row a flight slid and the list reused at once starts home.
            if c.contentView.transform != .identity { c.contentView.transform = .identity }
            return c
        case .status(let s):
            let c = cv.dequeueReusableCell(withReuseIdentifier: NewsStatusCell.reuse, for: ip) as! NewsStatusCell
            if c.contentView.transform != .identity { c.contentView.transform = .identity }
            c.configure(s)
            c.onButton = { [weak self] in self?.statusAction(s) }
            c.onSecondButton = { [weak self] in self?.statusSecondAction(s) }
            return c
        case .interests:
            let c = cv.dequeueReusableCell(withReuseIdentifier: NewsInterestsCell.reuseId, for: ip) as! NewsInterestsCell
            c.configure()
            return c
        case .hidden(let h):
            let c = cv.dequeueReusableCell(withReuseIdentifier: NewsHiddenCell.reuse, for: ip) as! NewsHiddenCell
            let made = c.show(h)
            // The lens-in plays once per panel, when it first takes the row's place (ANIMATIONS 12.4).
            if made, lensPlayed.insert(h.post.id).inserted, h.phase == .asking { c.panel?.playLensIn() }
            if NewsForYouStore.shared.leavingIds.contains(row.id) { c.panel?.alpha = 0 } else { c.panel?.alpha = 1 }
            return c
        }
    }

    /// The For you swipe (stage 4) and the leaving / Undo motion (stage 3) on a post cell. The swipe is
    /// made once per cell and asks for the cell's CURRENT post on every use, so reuse needs nothing
    /// but its `reset()` (in the cell's prepareForReuse). Added and search rows never swipe.
    private func wireTouch<C: UICollectionViewCell & NewsSwipeRow>(_ c: C, id: String) {
        if c.swipe == nil {
            let sw = NewsSwipeController(
                host: c, content: c.swipeContent, separator: c.separatorView,
                onInteresting: { [weak c] in
                    guard let p = c?.post else { return }
                    let store = NewsForYouStore.shared
                    // The swipe only ever ADDS the like; taking it back is the menu's checked row.
                    if store.voteState(p) != .liked { store.vote(p, like: true) }
                },
                onNotInterested: { [weak c] in
                    guard let p = c?.post else { return }
                    NewsForYouStore.shared.notInterested(p)
                },
                canBegin: { [weak self, weak c] point in
                    guard let self, let c, let p = c.post, !self.morphing, self.shutterTarget == nil,
                          case .feed(.forYou) = self.content, !NewsForYouStore.shared.isLeaving(p.id) else { return false }
                    if let e = c as? NewsExpandedCell, e.galleryCanScroll(at: point) { return false }
                    return true
                })
            // The floating avatar rides the row's offset (SPEC 8.3 [M55]).
            sw.offsetChanged = { [weak self, weak c] x in
                if abs(x) > 0.5 { c?.endPressHighlight() }
                self?.updateFloatingAvatars()
            }
            c.swipe = sw
        }
        c.swipe?.isEnabled = surface == .feed
        // A reused cell starts whole; a row still leaving stays faded; a post back from Undo rises in.
        let v = c.motionView
        if surface == .feed, NewsForYouStore.shared.isLeaving(id) {
            v.alpha = 0
        } else if returningIds.remove(id) != nil {
            NewsHiddenMotion.undoReturn(v, delay: NewsHiddenMotion.returnGap)
            // VoiceOver lands on the post that came back (review fix).
            if UIAccessibility.isVoiceOverRunning {
                Task { @MainActor [weak c] in
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    guard let c, c.window != nil else { return }
                    UIAccessibility.post(notification: .layoutChanged, argument: c)
                }
            }
        } else if !fadingIds.contains(id) {
            v.alpha = 1
        }
    }

    // MARK: Row entrances (stage 5, ANIMATIONS 7.6, 9.5)

    /// A row with its own motion (leaving, fading, back from Undo) gets no entrance. Read before
    /// `wireTouch`, which takes the Undo mark.
    private func entranceAllowed(_ id: String) -> Bool {
        if returningIds.contains(id) || fadingIds.contains(id) { return false }
        if surface == .feed, NewsForYouStore.shared.isLeaving(id) { return false }
        return true
    }

    /// A fresh row made within 0.3 s of its reveal lenses in on the reveal's timeline; a row made
    /// within 0.6 s of the skeleton's rows arriving cascades in. Each row once.
    private func playEntrance(_ root: UIView, id: String, item: Int, protected: Bool, allowed: Bool) {
        // A reused cell drops a blurred copy left from another post's lens-in.
        if let cover = root.viewWithTag(NewsRowEntrance.lensCoverTag), cover.accessibilityIdentifier != id {
            cover.removeFromSuperview()
        }
        guard allowed, collectionView.window != nil, flight == nil else { return }
        let now = CACurrentMediaTime()
        if let block = freshBlock, let i = block.ids.firstIndex(of: id) {
            let since = now - block.revealAt
            guard since <= NewsFreshMath.lensWindow, freshLensPlayed.insert(id).inserted else { return }
            NewsRowEntrance.lensIn(root, delay: NewsFreshMath.lensDelay(index: i) - since, protected: protected)
            root.viewWithTag(NewsRowEntrance.lensCoverTag)?.accessibilityIdentifier = id
            return
        }
        if let at = cascadeAt {
            let since = now - at
            guard since <= NewsMotion.cascadeWindow else {
                cascadeAt = nil
                return
            }
            guard cascadePlayed.insert(id).inserted else { return }
            NewsRowEntrance.cascadeIn(root, delay: NewsMotion.cascadeDelay(position: max(0, item - cascadeFirst)) - since)
        }
    }

    // MARK: Fresh block (stage 5, ANIMATIONS 7)

    /// Before a pull's posts go in: the new post rows at the top (above the first row already on the
    /// list) become the block, revealed now. Nothing when the whole list is new (a new window).
    private func prepareFreshBlock(oldIds: [String]) {
        endFreshBlock()
        guard !oldIds.isEmpty, collectionView.window != nil else { return }
        let had = Set(oldIds)
        let built = buildRows()
        var fresh: [String] = []
        for r in built {
            guard r.post != nil, !had.contains(r.id) else { break }
            fresh.append(r.id)
        }
        guard !fresh.isEmpty, built.contains(where: { had.contains($0.id) }) else { return }
        let accent = UIColor.fariinAction.resolvedColor(with: traitCollection)
        let b = NewsFreshBlockView(ids: fresh, revealAt: CACurrentMediaTime(), accent: accent)
        freshBlock = b
        freshLensPlayed.removeAll()
        collectionView.addSubview(b.fill)
        collectionView.addSubview(b.glow)
        // VoiceOver: the glow is not seen, so the pull's result is said.
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement,
                                 argument: fresh.count == 1 ? "1 new post" : "\(fresh.count) new posts")
        }
        let work = DispatchWorkItem { [weak self] in self?.endFreshBlock() }
        freshEndWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NewsFreshMath.marksDropped, execute: work)
    }

    /// The marks drop (5.9 s), or the content / mode changed.
    private func endFreshBlock() {
        freshEndWork?.cancel()
        freshEndWork = nil
        freshBlock?.remove()
        freshBlock = nil
        freshItems = nil
        freshLensPlayed.removeAll()
    }

    /// The block's first and last row on the list now; the block ends when none is left.
    private func refreshFreshItems() {
        guard let b = freshBlock else { return }
        var at: [String: Int] = [:]
        for (i, id) in ids.enumerated() where at[id] == nil { at[id] = i }
        let present = b.ids.compactMap { at[$0] }
        guard let lo = present.min(), let hi = present.max() else {
            endFreshBlock()
            return
        }
        freshItems = lo...hi
        layoutFreshBlock()
    }

    private func layoutFreshBlock() {
        guard let b = freshBlock, let r = freshItems,
              let top = layout.frame(atItem: r.lowerBound), let bottom = layout.frame(atItem: r.upperBound) else { return }
        b.pose(rows: top.union(bottom))
    }

    private func measure(_ p: NewsPost, width: CGFloat) -> Measure {
        let display = NewsCompactText.display(p)
        let hasThumb = !p.media.isEmpty
        if let m = measured[p.id], m.display == display, m.width == width, m.hasThumb == hasThumb,
           m.quote == p.quote, p.quote == nil || m.quoteFont == BubbleMetrics.quoteNameFont.pointSize { return m }
        let col = NewsRowMetrics.textWidth(width: width, hasThumb: hasThumb)
        let lines = NewsCompactText.lineCount(display, width: col)
        var m = Measure(display: display, width: width, hasThumb: hasThumb, lines: lines)
        if let q = p.quote {
            m.quote = q
            m.strip = NewsQuoteParts.cardPlan(q, width: col, maxLines: 1, allowPicture: false)
            m.quoteFont = BubbleMetrics.quoteNameFont.pointSize
        }
        measured[p.id] = m
        return m
    }

    private func itemHeight(at ip: IndexPath) -> CGFloat {
        guard let id = dataSource?.itemIdentifier(for: ip), let row = rows[id] else { return 0 }
        let w = collectionView.bounds.width
        switch row {
        case .post(let p, _):
            if mode == .expanded { return expandedMeasure(p, width: w).shape.height }
            let m = measure(p, width: w)
            return NewsRowMetrics.compactHeight(lines: m.lines, hasThumb: m.hasThumb, quote: m.strip?.size.height ?? 0)
        case .divider:
            return NewsDividerMetrics.height
        case .status(let s):
            return NewsStatusMetrics.height(s, width: w)
        case .interests:
            return NewsInterestsView.height(categories: NewsInterestsStore.shared.categories, width: w)
        case .hidden:
            return NewsHiddenPanelView.height(width: w)
        }
    }

    /// The expanded row's shape: the body measured at the chat's text size (SPEC 8.3), cut at 10 lines
    /// unless Show more was used. A post with no text, media or card shows its summary line.
    private func expandedMeasure(_ p: NewsPost, width: CGFloat) -> ExpandedMeasure {
        let font = BubbleMetrics.bodyFont
        let open = expandedPks.contains(p.pk)
        if let m = expandedMeasured[p.id], m.width == width, m.open == open, m.fontSize == font.pointSize,
           Self.sameBody(m.post, p) {
            return m
        }
        let m = computeExpanded(p, width: width, open: open)
        expandedMeasured[p.id] = m
        return m
    }

    /// The expanded shape without the cache (the long-press card is measured at its own width).
    private func computeExpanded(_ p: NewsPost, width: CGFloat, open: Bool) -> ExpandedMeasure {
        let font = BubbleMetrics.bodyFont
        let pitch = NewsExpandedMetrics.pitch(for: font)
        let col = NewsExpandedMetrics.columnWidth(width)
        let body = NewsExpandedText.trimmedEnd(p.text)
        var text: NSAttributedString?
        var lines = 0
        var summary = false
        if !body.isEmpty {
            let a = NewsExpandedText.body(body, links: p.links, font: font, pitch: pitch, color: .label)
            text = a
            lines = NewsExpandedText.lineCount(a, width: col, pitch: pitch)
        } else if p.media.isEmpty, p.card == nil, p.quote == nil, p.sticker == nil {
            let s = NewsCompactText.flatten(p.summary)
            if !s.isEmpty {
                summary = true
                lines = 1
                text = NSAttributedString(string: s, attributes: NewsExpandedText.attributes(
                    font: NewsExpandedMetrics.summaryFont, pitch: NewsExpandedMetrics.summaryPitch,
                    rtl: NewsCompactText.isRightToLeft(s), color: .secondaryLabel))
            }
        }
        let media = p.media.prefix(10).map { CGSize(width: CGFloat($0.w), height: CGFloat($0.h)) }
        // The quoted post's card (News's own, `NewsQuoteCardPlan`) and the reply box (2026-12-03).
        let quote = p.quote.map { NewsQuoteParts.cardPlan($0, width: col) }
        let reply = p.replyText.map { NewsQuoteParts.replyStrip(author: p.channel.title, text: $0, width: col,
                                                                cid: p.channel.cid) }
        let shape = NewsExpandedMetrics.layout(width: width, forwarded: !(p.forwardedFrom ?? "").isEmpty,
                                               textLines: lines, summary: summary, expanded: open, pitch: pitch,
                                               media: Array(media), hasCard: p.card != nil,
                                               reply: reply?.size.height ?? 0, quote: quote?.size.height ?? 0,
                                               card: p.card.map { NewsExpandedMetrics.cardBoxHeight($0, width: col) },
                                               sticker: p.sticker == nil ? 0 : NewsExpandedMetrics.stickerSide)
        return ExpandedMeasure(post: p, width: width, open: open, fontSize: font.pointSize, shape: shape, text: text,
                               quote: quote, reply: reply)
    }

    private static func sameBody(_ a: NewsPost, _ b: NewsPost) -> Bool {
        a.text == b.text && a.links == b.links && a.media == b.media && a.card == b.card
            && a.forwardedFrom == b.forwardedFrom && a.summary == b.summary
            && a.quote == b.quote && a.replyText == b.replyText && a.channel.title == b.channel.title
            && a.sticker == b.sticker
    }

    private func wireExpanded(_ c: NewsExpandedCell, post p: NewsPost) {
        let id = p.id
        c.onShowMore = { [weak self] in
            NewsReadMetrics.shared.noteInput()
            self?.showMore(postId: id)
        }
        c.onLink = { [weak self] url in
            guard let self, !self.morphing, self.touchAllowed(p), let r = self.router else { return }
            r.openLink(url, p, self.surface)
        }
        c.onMedia = { [weak self] i, v in
            guard let self, !self.morphing, self.touchAllowed(p) else { return }
            self.openMedia(p, index: i, from: v)
        }
        c.onCard = { [weak self, weak c] in self?.cardTapped(p, from: c) }
        c.onQuote = { [weak self] in self?.openQuote(p) }
        c.onForward = p.forwardRef == nil ? nil : { [weak self] in self?.openForwardSource(p) }
        c.onRowTap = { [weak self] in self?.openPost(p) }
        c.onGalleryScroll = { [weak self] in self?.updateFloatingAvatars() }
    }

    /// Poll / file / voice open the post; an article opens the reader (SPEC 8.3).
    private func cardTapped(_ p: NewsPost, from v: UIView?) {
        guard !morphing, shutterTarget == nil, touchAllowed(p) else { return }
        if case .article? = p.card, (p.forwardedFrom ?? "").isEmpty {
            startTimedOpen(.open_article, p, kind: nil)
            ArticleOpener.open(cid: p.channel.cid, aid: p.pos.mid, from: v, card: nil)
        } else {
            openPost(p)
        }
    }

    /// The quoted post's card (2026-12-03): opens the quoted post where a post opens.
    private func openQuote(_ p: NewsPost) {
        guard !morphing, shutterTarget == nil, touchAllowed(p), let q = p.quote, let router else { return }
        let target = NewsQuoteParts.target(cid: q.cid, mid: q.mid, title: q.title, photo: q.photo, verified: q.verified)
        NewsOpenRouter.openPost(target, surface: surface, push: router.push)
    }

    /// "Forwarded from X" (2026-12-03): opens the post it was forwarded from, when the row knows it.
    private func openForwardSource(_ p: NewsPost) {
        guard !morphing, shutterTarget == nil, touchAllowed(p), let f = p.forwardRef, let router else { return }
        let target = NewsQuoteParts.target(cid: f.cid, mid: f.mid, title: p.forwardedFrom ?? "Channel", photo: nil,
                                           verified: false)
        NewsOpenRouter.openPost(target, surface: surface, push: router.push)
    }

    /// A tap on the row opens the post (`open_post`).
    private func openPost(_ p: NewsPost, action: NewsEventAction = .open_post) {
        guard !morphing, shutterTarget == nil, touchAllowed(p), let router else { return }
        NewsOpenRouter.openPost(p, surface: surface, action: action, push: router.push)
    }

    /// The row's channel avatar or name, or VoiceOver's "Open channel" (owner 2026-12-03): the
    /// channel's profile (`open_channel`), with the row tap's guards.
    private func openChannel(_ p: NewsPost) {
        guard !morphing, shutterTarget == nil, touchAllowed(p), let router else { return }
        NewsOpenRouter.openChannel(p, surface: surface, push: router.push)
    }

    @objc private func channelTapped(_ g: UITapGestureRecognizer) {
        guard g.state == .ended, let p = channelPost(at: g.location(in: collectionView)) else { return }
        openChannel(p)
    }

    /// The post whose channel avatar or name is under `point` (collection view coordinates), nil
    /// anywhere else and while a mode change or the shutter runs. Full: the floating avatars first
    /// (drawn over the rows), then each row's name; Compact: each row's avatar + name.
    private func channelPost(at point: CGPoint) -> NewsPost? {
        guard shutterTarget == nil, !morphing, flightAvatars.isEmpty else { return nil }
        let cv = collectionView
        if mode == .expanded, !avatarLayer.isHidden {
            for (key, v) in avatarViews where !v.isHidden && v.alpha > 0.01 {
                guard avatarLayer.convert(v.frame, to: cv).insetBy(dx: -4, dy: -4).contains(point) else { continue }
                if let p = rows[key]?.post { return p }
            }
        }
        for cell in cv.visibleCells where !cell.isHidden {
            guard let row = cell as? NewsSwipeRow, let p = row.post, let ip = cv.indexPath(for: cell) else { continue }
            // The empty gap at the foot of the row above is free to reach into; anything else is not.
            let above = ip.item > 0 && cv.cellForItem(at: IndexPath(item: ip.item - 1, section: ip.section)) is NewsSwipeRow
            let hit: CGRect?
            if let c = cell as? NewsExpandedCell {
                hit = c.channelHitRect(reachAbove: above ? NewsExpandedMetrics.bottomInset - 2 : 0)
            } else if let c = cell as? NewsCompactCell {
                hit = c.channelHitRect(reachAbove: above ? NewsRowMetrics.bottomInset - 1 : 0)
            } else {
                hit = nil
            }
            guard let r = hit, cell.convert(r, to: cv).contains(point) else { continue }
            if let id = dataSource.itemIdentifier(for: ip), isLeavingRow(id) { return nil }
            return p
        }
        return nil
    }

    /// SPEC 8.7 tap order: a leaving row ignores taps [M53]; with a row swiped open, a tap anywhere
    /// only closes it (a tap ON its revealed button is the swipe's own recognizer).
    private func touchAllowed(_ p: NewsPost) -> Bool {
        if let open = NewsSwipeController.openController, open.isOpen {
            open.close(animated: true)
            return false
        }
        if case .feed(.forYou) = content, NewsForYouStore.shared.isLeaving(p.id) { return false }
        return true
    }

    /// A gallery item (SPEC 8.3): `open_media` with its kind, then the post itself, where the chat's
    /// own viewer opens it (the News list has no media viewer of its own in v1). `open_media` is
    /// timed: it goes out when the list is back (`startTimedOpen`).
    private func openMedia(_ p: NewsPost, index: Int, from v: UIView) {
        guard shutterTarget == nil, let router else { return }
        let kind = index >= 0 && index < p.media.count ? p.media[index].kind.rawValue : nil
        startTimedOpen(.open_media, p, kind: kind)
        NewsOpenRouter.openPost(p, surface: surface, push: router.push)
    }

    /// Times a media or article open the way a link is timed (SPEC 6.7): from the tap until the list
    /// is on top again. Covered = a pushed screen (the post's chat), the list out of the window, or a
    /// screen presented over the one on top at the tap (the article reader sheet).
    private func startTimedOpen(_ action: NewsEventAction, _ p: NewsPost, kind: String?) {
        let base = NewsPostShare.presenter(for: view)
        NewsTimedOpen.start(action, post: p, kind: kind, surface: surface) { [weak self] in
            guard let self, self.isViewLoaded else { return nil }
            if self.coveredByPush || self.view.window == nil { return true }
            return NewsPostShare.presenter(for: self.view) !== base
        }
    }

    private func report(_ action: NewsEventAction, _ p: NewsPost) {
        NewsEvents.shared.report(NewsEvent(cid: p.channel.cid, mid: p.pos.mid, action: action, surface: surface,
                                           recId: p.rec?.recId, rank: p.rec?.rank,
                                           t: Int64(Date().timeIntervalSince1970 * 1000),
                                           rid: UUID().uuidString))
    }

    /// Show more (SPEC 8.3, ANIMATIONS 13): the row grows on the 0.5 s system spring, the rows below
    /// riding the same pass; the cut's last lines crossfade in 0.2 s. Kept by pk.
    private func showMore(postId: String) {
        guard !morphing, let p = rows[postId]?.post, !expandedPks.contains(p.pk) else { return }
        expandedPks.insert(p.pk)
        report(.expand, p)
        guard mode == .expanded, isViewLoaded, let i = ids.firstIndex(of: postId) else { return }
        let cv = collectionView
        let m = expandedMeasure(p, width: cv.bounds.width)
        let cell = cv.cellForItem(at: IndexPath(item: i, section: 0)) as? NewsExpandedCell
        cell?.reveal(shape: m.shape)
        cell?.accessibilityCustomActions = cell.map { accessibilityActions(for: p, cell: $0, cut: false) }
        layout.invalidateLayout()
        // Reduce Motion (stage 5 pass, fade only): the grown row and the rows below it take their
        // places under a 0.2 s crossfade instead of sliding on the spring.
        if NewsMotion.reduceMotion {
            UIView.transition(with: cv, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction],
                              animations: { [weak self] in self?.showMorePass(cell) },
                              completion: { _ in cell?.revealEnded() })
            UIAccessibility.post(notification: .layoutChanged, argument: cell)
            return
        }
        UIView.animate(withDuration: NewsMotion.systemSpringDuration, delay: 0,
                       options: [NewsMotion.systemSpringOptions, .allowUserInteraction, .beginFromCurrentState],
                       animations: { [weak self] in self?.showMorePass(cell) },
                       completion: { _ in cell?.revealEnded() })
        UIAccessibility.post(notification: .layoutChanged, argument: cell)
    }

    /// One layout pass: the grown row and every row below it take their new frames (inside the
    /// spring when animated).
    private func showMorePass(_ cell: NewsExpandedCell?) {
        collectionView.layoutIfNeeded()
        cell?.layoutIfNeeded()
        updateFloatingAvatars()
    }

    // MARK: Accessibility (SPEC 8.11)

    /// Each row is one element; what a swipe or a tap on a part would do is a custom action.
    private func accessibilityActions(for p: NewsPost, cell: UIView, cut: Bool) -> [UIAccessibilityCustomAction] {
        var out: [UIAccessibilityCustomAction] = []
        if surface == .feed {
            // Named from the state now, and checked again when run: a second "Interesting" (or a
            // stale name) never silently takes a like away (vote(like:) toggles a liked post off).
            let likedNow = NewsForYouStore.shared.voteState(p) == .liked
            out.append(UIAccessibilityCustomAction(name: likedNow ? "Remove Interesting" : "Interesting") { _ in
                let store = NewsForYouStore.shared
                guard (store.voteState(p) == .liked) == likedNow else { return false }
                store.vote(p, like: true)
                // The swipe's button is not seen: say what changed.
                UIAccessibility.post(notification: .announcement,
                                     argument: likedNow ? "Removed from Interesting" : "Marked Interesting")
                return true
            })
            out.append(UIAccessibilityCustomAction(name: "Not Interested") { _ in
                NewsForYouStore.shared.notInterested(p)
                return true
            })
        }
        if cut {
            let id = p.id
            out.append(UIAccessibilityCustomAction(name: "Show more") { [weak self] _ in
                self?.showMore(postId: id)
                return true
            })
        }
        if mode == .expanded {
            for l in p.links.prefix(5) {
                guard let url = NewsExpandedCell.url(l.url) else { continue }
                let name = "Open link " + (url.host ?? l.url)
                out.append(UIAccessibilityCustomAction(name: name) { [weak self] _ in
                    guard let self, let r = self.router else { return false }
                    r.openLink(url, p, self.surface)
                    return true
                })
            }
            if !p.media.isEmpty {
                out.append(UIAccessibilityCustomAction(name: p.media.count > 1 ? "Open photos" : "Open media") {
                    [weak self, weak cell] _ in
                    guard let self, let cell else { return false }
                    self.openMedia(p, index: 0, from: cell)
                    return true
                })
            }
        }
        if !NewsRestrictions.lookup(cid: p.channel.cid).noForwarding {
            let surface = self.surface
            out.append(UIAccessibilityCustomAction(name: "Share") { [weak cell] _ in
                guard let cell else { return false }
                NewsOpenRouter.share(p, surface: surface, from: cell)
                return true
            })
        }
        out.append(UIAccessibilityCustomAction(name: "Open channel") { [weak self] _ in
            self?.openChannel(p)
            return true
        })
        if case .feed = content { out.append(refreshAccessibilityAction()) }
        return out
    }

    private func statusAction(_ s: NewsStatus) {
        switch (content, s) {
        case (.feed(.added), .error):
            pendingTopAfterJump = true
            NewsAddedStore.shared.reload()
        case (.feed(.added), .loadMoreFailed):
            let store = NewsAddedStore.shared
            if store.loadOlderFailed {
                store.loadOlder()
            } else if store.hasError {
                store.reload()
            } else if store.hasOlder {
                store.loadOlder()
            } else {
                store.loadNewer(force: true)
            }
        case (.feed(.forYou), .loadMoreFailed):
            NewsForYouStore.shared.retry()
        case (.feed(.forYou), .error), (.feed(.forYou), .emptyForYou):
            Task { @MainActor in _ = await NewsForYouStore.shared.refresh(reason: .reload) }
        case (.feed(.forYou), .caughtUp):
            // "Open Added": the page's segment follows (SPEC 6.4 [M13]).
            selectSegment(.added)
        case (.feed(.forYou), .emptyTopic):
            // "Show All": the topic pill follows the store.
            selectTopic(nil)
        default:
            break
        }
    }

    /// The second button of a status row: caught up's "Find channels" (today's channel directory).
    private func statusSecondAction(_ s: NewsStatus) {
        guard s == .caughtUp, shutterTarget == nil else { return }
        router?.openFindChannels()
    }

    // MARK: Taps

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard let id = dataSource.itemIdentifier(for: indexPath), let post = rows[id]?.post else { return }
        openPost(post)
    }

    /// A row in the middle of a mode change ignores touches, and so does a For you row on its way out
    /// [M53]. (Highlight stays allowed in Expanded because a refused highlight also refuses the tap;
    /// the expanded cell simply draws no press plate, SPEC 8.3.)
    func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        guard let id = dataSource.itemIdentifier(for: indexPath), rows[id]?.post != nil else { return false }
        return shutterTarget == nil && !morphing && !isLeavingRow(id)
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        guard let id = dataSource.itemIdentifier(for: indexPath), rows[id]?.post != nil else { return false }
        return shutterTarget == nil && !morphing && !isLeavingRow(id)
    }

    private func isLeavingRow(_ id: String) -> Bool {
        guard case .feed(.forYou) = content else { return false }
        return NewsForYouStore.shared.isLeaving(id)
    }

    // MARK: Long press (SPEC 8.7, ANIMATIONS 10)

    /// For you: the vote row (Interesting | Not Interested, with the post's vote checked) and Share;
    /// Added and search: Share only. None on a link (its own menu wins), on a leaving row, mid-morph,
    /// mid-shutter or while a row is swiped open.
    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard indexPaths.count == 1, let ip = indexPaths.first, ip.item < ids.count, !morphing,
              shutterTarget == nil, pinch.state != .changed, pinch.state != .began else { return nil }
        let id = ids[ip.item]
        guard let p = rows[id]?.post, !isLeavingRow(id) else { return nil }
        if let open = NewsSwipeController.openController, open.isOpen { return nil }
        let cell = collectionView.cellForItem(at: ip)
        if let e = cell as? NewsExpandedCell, e.link(at: collectionView.convert(point, to: e)) != nil { return nil }
        let surface = self.surface
        let vote = NewsForYouStore.shared.voteState(p)
        let win = view.window
        let screenW = win?.bounds.width ?? collectionView.bounds.width
        let width = NewsPostPreviewController.previewWidth(screenWidth: screenW)
        let maxH = NewsPostPreviewController.maxHeight(windowHeight: win?.bounds.height ?? view.bounds.height,
                                                       safeTop: win?.safeAreaInsets.top ?? 0,
                                                       safeBottom: win?.safeAreaInsets.bottom ?? 0,
                                                       forYou: surface == .feed)
        return NewsPostMenu.configuration(
            for: p, surface: surface, mode: mode, restrictions: NewsRestrictions.lookup(cid: p.channel.cid),
            liked: vote == .liked, disliked: vote == .disliked,
            previewProvider: { [weak self] in self?.previewCard(for: p, surface: surface, width: width, maxHeight: maxH) },
            onVote: { like in
                let store = NewsForYouStore.shared
                if like { store.vote(p, like: true) } else { store.notInterested(p) }
            },
            onShare: { [weak self] in
                guard let self else { return }
                let from: UIView = self.visibleCell(id: id) ?? self.collectionView
                NewsOpenRouter.share(p, surface: surface, from: from)
            },
            onShowInChat: { [weak self] in
                guard let self, let router = self.router else { return }
                NewsOpenRouter.openPost(p, surface: surface, push: router.push)
            })
    }

    /// Long press lifts the row, but a Full row's avatar lives in `avatarLayer` above the rows, so the
    /// lifted row had an empty hole where the avatar is (owner 2026-12-03, said twice). The lift is a
    /// snapshot of the row with a copy of its run's avatar put back at the row's avatar spot.
    func collectionView(_ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
                        highlightPreviewForItemAt indexPath: IndexPath) -> UITargetedPreview? {
        rowLiftPreview(at: indexPath)
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
                        dismissalPreviewForItemAt indexPath: IndexPath) -> UITargetedPreview? {
        // The menu's indexPath is from when it opened; rows may have moved or be leaving since. Find
        // the post again by its id; gone or leaving = nil (the system fades the card out).
        guard let ns = configuration.identifier as? NSString, let i = ids.firstIndex(of: ns as String),
              !isLeavingRow(ns as String) else { return nil }
        return rowLiftPreview(at: IndexPath(item: i, section: 0))
    }

    private func rowLiftPreview(at ip: IndexPath) -> UITargetedPreview? {
        guard let cell = collectionView.cellForItem(at: ip) else { return nil }
        let params = UIPreviewParameters()
        params.visiblePath = UIBezierPath(roundedRect: cell.bounds, cornerRadius: 24)
        // The channel's face lifts with the row (it floats outside the cells, so it has to be
        // copied in). Owner 2026-12-03 late: on some rows the lifted card had no avatar.
        let m = NewsExpandedMetrics.self
        var faceCopy: UIView?
        var faceX: CGFloat = 0
        if cell is NewsExpandedCell, let head = runHead(of: ip.item), let face = avatarViews[head] {
            faceX = collectionView.convert(face.center, from: face.superview).x - cell.frame.minX - m.avatar / 2
            if let image = face.image {
                let copy = UIImageView(image: image)
                NewsChannelFace.shape(copy, side: m.avatar)
                faceCopy = copy
            } else {
                // Not loaded yet: the face as drawn now (its placeholder).
                // (A face hidden by the lift is drawn showing, as the row below.)
                let faceAlpha = face.alpha
                face.alpha = 1
                faceCopy = face.snapshotView(afterScreenUpdates: faceAlpha < 0.01)
                face.alpha = faceAlpha
            }
            faceCopy?.frame = CGRect(x: faceX, y: m.avatarY, width: m.avatar, height: m.avatar)
        }
        // A No Screenshots row is never drawn outside its secure canvas: the plain cell lifts, and
        // the face (not protected) rides inside it until the menu goes.
        if ip.item < ids.count, let p = rows[ids[ip.item]]?.post,
           NewsRestrictions.lookup(cid: p.channel.cid).noScreenshots {
            if let faceCopy {
                cell.viewWithTag(Self.liftFaceTag)?.removeFromSuperview()
                faceCopy.tag = Self.liftFaceTag
                cell.addSubview(faceCopy)
            }
            return UITargetedPreview(view: cell, parameters: params)
        }
        // Snapshot with the real row showing (it is hidden while the menu is up, see below).
        // ⛔ OWNER 2026-12-08 (screen recording: "when long press then remove my finger the post
        // disappears for seconds"). The menu's DISMISSAL asks for this preview again while the row
        // is still hidden from the lift; a snapshot without screen updates copies the last drawn
        // frame, which is the HIDDEN row, so the card flew back empty (face only) and the real row
        // stayed hidden until that flight ended. A hidden row is redrawn first.
        let wasHidden = cell.alpha
        cell.alpha = 1
        let snapView = cell.snapshotView(afterScreenUpdates: wasHidden < 0.01)
        cell.alpha = wasHidden
        guard let faceCopy, let snap = snapView else {
            return UITargetedPreview(view: cell, parameters: params)
        }
        // The lift is a COPY, so UIKit leaves the real row where it was: the owner saw the post twice
        // (2026-12-04). Hide the row and its floating face until the menu is down (dropLiftFaces).
        cell.alpha = 0
        liftHidden.append(cell)
        if let head = runHead(of: ip.item), let face = avatarViews[head] {
            face.alpha = 0
            liftHidden.append(face)
        }
        let box = UIView(frame: cell.bounds)
        box.backgroundColor = .clear
        snap.frame = box.bounds
        box.addSubview(snap)
        box.addSubview(faceCopy)
        let target = UIPreviewTarget(container: collectionView, center: cell.center)
        return UITargetedPreview(view: box, parameters: params, target: target)
    }

    /// The face copied into a protected row for its lift; taken out when the menu ends.
    private static let liftFaceTag = 0x4E46_4143

    /// The real row and face hidden under a copied lift; shown again when the menu ends.
    private var liftHidden: [UIView] = []

    private func dropLiftFaces() {
        for c in collectionView.visibleCells { c.viewWithTag(Self.liftFaceTag)?.removeFromSuperview() }
        for v in liftHidden { v.alpha = 1 }
        liftHidden.removeAll()
    }

    /// A tap on the card opens the post the ordinary way, once the menu is down.
    func collectionView(_ collectionView: UICollectionView,
                        willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
                        animator: UIContextMenuInteractionCommitAnimating) {
        guard let ns = configuration.identifier as? NSString, let p = rows[ns as String]?.post,
              let router else { return }
        NewsPostMenu.commitPreview(animator, post: p, surface: surface, push: router.push)
    }

    /// The card was up: it counts as a `whole` read of its post (SPEC 6.7 [m24]).
    func collectionView(_ collectionView: UICollectionView,
                        willEndContextMenuInteraction configuration: UIContextMenuConfiguration,
                        animator: UIContextMenuInteractionAnimating?) {
        if let animator {
            animator.addCompletion { [weak self] in self?.dropLiftFaces() }
        } else {
            dropLiftFaces()
        }
        guard let shown = previewShown else { return }
        previewShown = nil
        let ms = Int(((CACurrentMediaTime() - shown.at) * 1000).rounded())
        NewsReadMetrics.shared.cardRead(shown.post, surface: shown.surface, durationMs: ms)
    }

    /// The long-press card: the post's Expanded row at the card's width and exact height, read-only.
    private func previewCard(for p: NewsPost, surface: NewsSurface, width: CGFloat, maxHeight: CGFloat) -> UIViewController? {
        guard width > 0 else { return nil }
        // The whole post (no "Show more" cut): the card scrolls inside when it is taller than the room.
        let m = computeExpanded(p, width: width, open: true)
        let h = max(1, m.shape.height)
        let card = NewsExpandedCell(frame: CGRect(x: 0, y: 0, width: width, height: h))
        card.configure(post: p, shape: m.shape, text: m.text, nowMs: NewsClock.nowMs(), unread: false,
                       separatorFull: true, protected: NewsRestrictions.lookup(cid: p.channel.cid).noScreenshots,
                       quote: m.quote, reply: m.reply)
        card.separatorView.isHidden = true
        card.isUserInteractionEnabled = false
        card.isAccessibilityElement = false
        card.layoutIfNeeded()
        // The Full row's face floats outside the cells (the run's avatar layer), so a card built
        // alone had none (owner 2026-12-04, "long press cant see avatar"). Its own face goes in its
        // slot; a face still loading shows the placeholder and fills in.
        let mx = NewsExpandedMetrics.self
        let face = UIImageView(frame: CGRect(x: mx.avatarX, y: mx.avatarY, width: mx.avatar, height: mx.avatar))
        NewsChannelFace.shape(face, side: mx.avatar)
        face.isAccessibilityElement = false
        card.contentView.addSubview(face)
        _ = NewsChannelFace.show(p.channel, in: face, side: mx.avatar, still: { [weak face] in face?.window != nil })
        previewShown = (p, surface, CACurrentMediaTime())
        NewsReadMetrics.shared.noteInput()
        return NewsPostPreviewController(content: card, contentHeight: h, width: width, maxHeight: maxHeight)
    }

    private func visibleCell(id: String) -> UICollectionViewCell? {
        guard let i = ids.firstIndex(of: id) else { return nil }
        return collectionView.cellForItem(at: IndexPath(item: i, section: 0))
    }

    // MARK: For you motion (SPEC 6.4, ANIMATIONS 12)

    /// Rows the store marks as leaving fade out (0.16 s): a Not Interested row before its panel takes
    /// its place, a hidden channel's other rows one by one, a panel on its way out. The store removes
    /// them itself afterwards; the rows then close up on the 0.4 s spring (`applyFromSource`).
    private func runLeavingFades() {
        guard isViewLoaded, case .feed(.forYou) = content else {
            fadingIds.removeAll()
            return
        }
        let leaving = NewsForYouStore.shared.leavingIds
        fadingIds.formIntersection(leaving)
        guard !leaving.isEmpty else { return }
        for cell in collectionView.visibleCells {
            guard let ip = collectionView.indexPath(for: cell), ip.item < ids.count else { continue }
            let id = ids[ip.item]
            guard leaving.contains(id), fadingIds.insert(id).inserted else { continue }
            if let c = cell as? NewsHiddenCell {
                // VoiceOver re-reads the screen once the panel has gone (its focus went with it).
                c.panel?.playLeave {
                    guard UIAccessibility.isVoiceOverRunning else { return }
                    UIAccessibility.post(notification: .layoutChanged, argument: nil)
                }
            } else if let c = cell as? NewsCompactCell {
                NewsHiddenMotion.fadeOut(c.motionView, blurID: fadeBlurID(id))
            } else if let c = cell as? NewsExpandedCell {
                NewsHiddenMotion.fadeOut(c.motionView, blurID: fadeBlurID(id))
                fadeAvatarIfRunLeaves(item: ip.item, leaving: leaving)
            }
        }
    }

    /// A leaving row blurs as it fades (ANIMATIONS 12.2), except a No Screenshots channel's post,
    /// which is never drawn outside its secure canvas.
    private func fadeBlurID(_ id: String) -> String? {
        guard let p = rows[id]?.post, !NewsRestrictions.lookup(cid: p.channel.cid).noScreenshots else { return nil }
        return id
    }

    /// Expanded: a run's floating avatar fades with its rows when every row of the run is leaving
    /// (a lone Not Interested post, or all of a hidden channel's posts), instead of staying solid
    /// over a fading row and vanishing in one frame when the panel takes the slot.
    private func fadeAvatarIfRunLeaves(item: Int, leaving: Set<String>) {
        guard mode == .expanded, let run = runs.first(where: { $0.contains(item) }),
              run.upperBound < ids.count, run.allSatisfy({ leaving.contains(ids[$0]) }),
              let v = avatarViews[ids[run.lowerBound]] else { return }
        NewsHiddenMotion.fadeOut(v)
    }

    /// The interests block follows the store (chips, selection); a new chip count can change its height.
    private var interestsKey = ""
    private func refreshInterestsCells() {
        guard isViewLoaded, case .feed(.forYou) = content else { return }
        let store = NewsInterestsStore.shared
        let key = store.categories.map { "\($0.id)" }.joined(separator: ",")
        if key != interestsKey {
            interestsKey = key
            if ids.contains(NewsItem.interests.id) { layout.invalidateLayout() }
        }
        for case let c as NewsInterestsCell in collectionView.visibleCells { c.configure() }
    }

    /// The store's toast (SPEC 6.4: "No new posts right now"; "<channel> hidden" with Undo for 5 s), drawn
    /// once each, as the glass toast above the tab bar. Undo goes back to the store.
    private func showStoreToast() {
        guard isViewLoaded, collectionView.window != nil, case .feed(.forYou) = content else { return }
        let store = NewsForYouStore.shared
        guard let t = store.toast, t.id != shownToastId else { return }
        // "No new posts right now" waits until the drop has gone back (`finishRetract` shows it).
        if pullPhase != .idle, t.actionTitle == nil { return }
        shownToastId = t.id
        let undo: (() -> Void)? = t.actionTitle == nil ? nil : { NewsForYouStore.shared.performToastAction(t) }
        NewsUndoToast.show(in: view, text: t.text, symbol: t.actionTitle == nil ? nil : "eye.slash",
                           duration: t.duration, onUndo: undo,
                           onExpire: {
                               let s = NewsForYouStore.shared
                               if s.toast?.id == t.id { s.dismissToast() }
                           })
    }

    // MARK: Top content

    private func updateTopHeight() {
        let w = collectionView.bounds.width
        guard w > 0 else { return }
        let fit = host.sizeThatFits(in: CGSize(width: w, height: CGFloat.greatestFiniteMagnitude))
        let h = fit.height.isFinite ? ceil(max(0, fit.height)) : 0
        setHostFrame(CGRect(x: 0, y: 0, width: w, height: h))
        guard abs(h - layout.topHeight) > 0.5 else { return }
        // Only the feed below moves; keep the first visible feed row where it is when scrolled into it.
        let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let anchor = visibleTop > layout.feedTop + 1 ? captureAnchor() : nil
        layout.topHeight = h
        if let anchor { _ = restore(anchor) }
        layoutChrome()
    }

    /// The top content's frame, set through bounds and centre so a pinch's counter-scale (a transform
    /// on it) is never disturbed.
    private func setHostFrame(_ r: CGRect) {
        let v = host.view!
        let b = CGRect(origin: .zero, size: r.size)
        if v.bounds != b { v.bounds = b }
        let c = CGPoint(x: r.midX, y: r.midY)
        if v.center != c { v.center = c }
    }

    // MARK: Positions

    private func captureAnchor() -> Anchor? {
        guard isViewLoaded, !ids.isEmpty else { return nil }
        let cv = collectionView
        let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
        for ip in cv.indexPathsForVisibleItems.sorted() {
            guard ip.item < ids.count, let f = layout.frame(atItem: ip.item) else { continue }
            if f.maxY > visibleTop + 1 { return Anchor(id: ids[ip.item], delta: f.minY - visibleTop) }
        }
        return nil
    }

    /// Added's opening place (SPEC 6.2): with a read mark and unread rows, the oldest unread row (or
    /// the "You stopped here" divider under it) has its bottom on the viewport's bottom. False when
    /// there is nothing to open at (no mark, nothing unread, a jump to the newest, not Added).
    @discardableResult
    private func applyOpeningPosition() -> Bool {
        guard isViewLoaded, case .feed(.added) = content else { return false }
        let s = NewsAddedStore.shared
        guard s.anchor == .readMark else { return false }
        let n = NewsReadMath.unreadPrefix(s.entries, mark: s.windowReadMark)
        guard n > 0, n <= s.entries.count else { return false }
        let target = ids.contains(NewsListRow.dividerId) ? NewsListRow.dividerId : s.entries[n - 1].id
        let cv = collectionView
        cv.layoutIfNeeded()
        guard cv.bounds.height > 0, let i = ids.firstIndex(of: target), let f = layout.frame(atItem: i) else { return false }
        let viewport = cv.bounds.height - cv.adjustedContentInset.top - cv.adjustedContentInset.bottom
        stopMomentum()
        guard restore(Anchor(id: target, delta: NewsReadMath.openingDelta(viewportHeight: viewport, rowHeight: f.height)))
        else { return false }
        userScrolledSinceReposition = false
        return true
    }

    /// Puts `anchor`'s row back at its distance from the viewport top. False when the row is gone.
    @discardableResult
    private func restore(_ anchor: Anchor) -> Bool {
        let cv = collectionView
        cv.layoutIfNeeded()
        guard let i = ids.firstIndex(of: anchor.id), let f = layout.frame(atItem: i) else {
            return false
        }
        let top = cv.adjustedContentInset.top
        let maxY = max(-top, cv.contentSize.height + cv.adjustedContentInset.bottom - cv.bounds.height)
        let y = min(max(f.minY - anchor.delta - top, -top), maxY)
        if abs(cv.contentOffset.y - y) > 0.25 { cv.contentOffset = CGPoint(x: cv.contentOffset.x, y: y) }
        return true
    }

    /// The top inset with the search field open, when the remembered one is believable.
    private func restingTop() -> CGFloat {
        let base = collectionView.adjustedContentInset.top - hold
        // While search is up the bar is pinned (its top row gone, the field in its place) and cannot
        // fold: the list's top is the bar's bottom now. The remembered open-field inset is the
        // folding bar's and put the results a field's height below (or under) the bar.
        if searchLiveNow { return base }
        guard let rest = restingTopInset, rest > base, rest - base <= Self.searchDrawerMax else { return base }
        return rest
    }

    private func noteRestingTop() {
        let cv = collectionView
        // The pull's hold is not the search field: nothing is noted while a pull is out.
        guard cv.window != nil, shutterTarget == nil, pullPhase == .idle, hold == 0 else { return }
        let base = cv.adjustedContentInset.top - hold
        foldedTopInset = min(foldedTopInset ?? base, base)
        guard abs(cv.contentOffset.y + cv.adjustedContentInset.top) < 1 else { return }
        restingTopInset = max(restingTopInset ?? base, base)
    }

    /// True when the search field is fully open (not folded, not mid-fold).
    private var fieldOpen: Bool {
        abs(restingTop() - (collectionView.adjustedContentInset.top - hold)) < 0.5
    }

    private func stopMomentum() {
        let cv = collectionView
        if cv.isDecelerating { cv.setContentOffset(cv.contentOffset, animated: false) }
    }

    private func scrollToTopNow() {
        let cv = collectionView
        stopMomentum()
        cv.contentOffset = CGPoint(x: cv.contentOffset.x, y: -(restingTop() + hold))
        userScrolledSinceReposition = false
    }

    /// Scroll to the first row on the system spring (ANIMATIONS 4.1). A drag takes over.
    func scrollToTop(animated: Bool) {
        guard isViewLoaded else { return }
        let cv = collectionView
        stopMomentum()
        let target = CGPoint(x: cv.contentOffset.x, y: -(restingTop() + hold))
        userScrolledSinceReposition = false
        guard animated, abs(cv.contentOffset.y - target.y) > 0.5 else {
            cv.contentOffset = target
            return
        }
        // The scroll view's own animation (as TabReselect does): it moves the offset frame by frame,
        // so cells are laid out along the way and the search bar follows the travel. Animating
        // contentOffset in a UIView block jumped the layout to the end and flashed blank rows.
        cv.setContentOffset(target, animated: true)
    }

    /// Added's way to the top: newer posts not loaded -> jump to the newest window; else scroll.
    func goToTopOfAdded() {
        guard case .feed(.added) = content else {
            scrollToTop(animated: true)
            return
        }
        let s = NewsAddedStore.shared
        if s.hasNewer {
            guard !s.isJumping else { return }   // a jump in progress: taps do nothing (ANIMATIONS 6.6)
            pendingTopAfterJump = true
            // Feedback while the newest window loads: travel to the top of what is here now.
            scrollToTop(animated: true)
            s.jumpToNewest()
            updatePill()
        } else {
            scrollToTop(animated: true)
        }
    }

    /// Menu "Reload Feed" (stage 2 shows the menu): top at once, then a fresh window.
    func reloadCurrent() {
        detachPull()
        scrollToTopNow()
        pendingTopAfterJump = true
        switch content {
        case .feed(.added):
            NewsAddedStore.shared.reload()
        case .feed(.forYou):
            Task { @MainActor in _ = await NewsForYouStore.shared.refresh(reason: .reload) }
        case .search:
            break
        }
    }

    // MARK: Mode change (SPEC 8.5, ANIMATIONS 2)

    /// Compact <-> Expanded. Stage 2: the rows are rebuilt in the new mode in one pass, the place is
    /// kept by the anchor rule (at the top the first row stays; else the row crossing the viewport
    /// centre keeps its centre, from exact heights), and the old picture fades out over the new on the
    /// 0.5 s system spring (Reduce Motion: a 0.2 s crossfade). Rows ignore touches until it lands;
    /// open swipes close in the same pass; a medium haptic marks every animated change.
    /// Stage 5: instead of the crossfade, the full flight (`startFlight`, `NewsMorphFlight`): rows
    /// travel from their old places, the avatar flies into the floating one (and back), name / time /
    /// views restyle and travel, the text scales into the bubble, the thumbnail becomes gallery photo 1
    /// (and back), leaving parts fade and blur out, arriving parts fade and blur in.
    func switchMode(_ newMode: NewsDisplayMode, animated: Bool) {
        // ⛔ ONE MODE CHANGE AT A TIME (owner 2026-12-03, second report): a second tap while the
        // morph still runs waits for it to land, then plays (the last one asked wins; asking for the
        // mode already showing drops the wait). A change that does not animate lands the morph now.
        if morphing, animated, isViewLoaded {
            pendingMode = newMode == mode ? nil : newMode
            return
        }
        pendingMode = nil
        guard newMode != mode else { return }
        guard isViewLoaded, dataSource != nil else {
            mode = newMode
            return
        }
        let cv = collectionView
        finishMorph()
        // The rows change shape: a fresh block and a cascade end here.
        endFreshBlock()
        cascadeAt = nil
        let canAnimate = animated && cv.window != nil && !ids.isEmpty
        // Stage 5: the full flight (ANIMATIONS 2.5-2.21); Reduce Motion keeps the 0.2 s crossfade.
        let useFlight = canAnimate && !NewsMotion.reduceMotion
        // The old rows are read before an open swipe closes: its content flies back from its offset.
        let before = useFlight ? captureMorphBefore() : nil
        // The flight closes an open swipe at once (2.21: surface and button gone in the same commit).
        NewsSwipeController.openController?.close(animated: useFlight ? false : animated)

        let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
        let visibleHeight = cv.bounds.height - cv.adjustedContentInset.top - cv.adjustedContentInset.bottom
        let atTop = cv.contentOffset.y <= -cv.adjustedContentInset.top + 1
        let frames: [(id: String, frame: CGRect)] = cv.indexPathsForVisibleItems.sorted().compactMap { ip in
            guard ip.item < ids.count, let f = layout.frame(atItem: ip.item) else { return nil }
            return (ids[ip.item], f)
        }
        let centre = atTop ? nil : NewsMorphMath.centreAnchor(frames, visibleTop: visibleTop, visibleHeight: visibleHeight)
        let topOffset = cv.contentOffset

        var overlay: UIView?
        if canAnimate, !useFlight, let snap = cv.snapshotView(afterScreenUpdates: false) {
            snap.frame = cv.frame
            snap.tag = NewsMorphRender.overlayTag
            snap.isUserInteractionEnabled = false
            view.insertSubview(snap, aboveSubview: cv)
            // The picture holds the rows under the bar: the band stays over it.
            view.insertSubview(headerBand, aboveSubview: snap)
            overlay = snap
            // Taken at the pinch's current scale (it is in the picture): `setPinchScale` scales it on
            // from there about the same centre, so it does not freeze while the live rows move.
            morphSnapScale = pinchScale > 0 ? pinchScale : 1
        }

        mode = newMode
        // ⛔ ONE LAYOUT ON SCREEN (owner 2026-12-03, "when I make the post full": the Compact rows
        // stayed drawn under the Expanded ones, two whole lists on top of each other). The rows
        // change CLASS here. A `reloadItems` batch hands the old cells to UIKit as disappearing
        // views, and one that lands while another update of this list is still animating (rows
        // closing up, a load, a pull's insert) left those old-mode cells on screen for good. A
        // reload of the whole data drops every old cell at once, whatever else is running.
        layout.invalidateLayout()
        dataSource.applySnapshotUsingReloadData(dataSource.snapshot())
        cv.layoutIfNeeded()
        hideOtherModeCells()
        if let centre, let i = ids.firstIndex(of: centre.id), let f = layout.frame(atItem: i) {
            _ = restore(Anchor(id: centre.id, delta: NewsMorphMath.topDelta(mid: centre.mid, newHeight: f.height)))
        } else if atTop {
            cv.contentOffset = topOffset
        }
        if useFlight { cv.layoutIfNeeded() }
        updateFloatingAvatars()
        updatePill()
        noteVisibleRows()
        reportReadSoon()

        if let before {
            modeHaptic.impactOccurred()
            morphing = true
            morphToken += 1
            startFlight(before, token: morphToken)
            armMorphWatchdog(morphToken)
            return
        }
        guard canAnimate, let overlay else { return }
        modeHaptic.impactOccurred()
        morphing = true
        morphToken += 1
        let token = morphToken
        morphOverlay = overlay
        armMorphWatchdog(token)
        let reduce = NewsMotion.reduceMotion
        UIView.animate(withDuration: reduce ? 0.2 : NewsMotion.systemSpringDuration, delay: 0,
                       options: reduce ? [.curveEaseInOut, .allowUserInteraction]
                                       : [NewsMotion.systemSpringOptions, .allowUserInteraction],
                       animations: { overlay.alpha = 0 },
                       completion: { [weak self, weak overlay] _ in
                           overlay?.removeFromSuperview()
                           self?.morphLanded(token)
                       })
    }

    private func morphLanded(_ token: Int) {
        guard morphToken == token else { return }
        morphing = false
        if let o = morphOverlay {
            o.layer.removeAllAnimations()
            o.removeFromSuperview()
        }
        morphOverlay = nil
        if let f = flight {
            flight = nil
            f.finish()
            landFlightAvatars(catchUp: true)
            // The raised margin ends 0.1 s after the pass (2.7): the edges are checked again then.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.flight == nil else { return }
                self.checkEdges(recheck: true)
            }
        }
        sweepMorphLeftovers()
        playPendingMode(animated: true)
    }

    /// A mode change still running: end it at once (a new change, a data update, a drag, the app or
    /// the screen leaving, teardown). Safe to call any number of times, with or without a change.
    private func finishMorph() {
        if let o = morphOverlay {
            o.layer.removeAllAnimations()
            o.removeFromSuperview()
        }
        morphOverlay = nil
        if let f = flight {
            flight = nil
            f.finish()
            landFlightAvatars(catchUp: false)
        }
        let wasMorphing = morphing
        morphing = false
        morphToken += 1
        sweepMorphLeftovers()
        // A change asked for during the cut-short one comes next, without animating (its caller may
        // be in the middle of its own update: it plays on the next turn of the run loop).
        if wasMorphing, pendingMode != nil {
            DispatchQueue.main.async { [weak self] in self?.playPendingMode(animated: false) }
        }
    }

    private func playPendingMode(animated: Bool) {
        guard let p = pendingMode, !morphing else { return }
        pendingMode = nil
        guard p != mode else { return }
        switchMode(p, animated: animated && isViewLoaded && collectionView.window != nil)
    }

    /// A mode change that has not landed well after its pass is landed by force (its completion
    /// never came: the list left the window, the animation was dropped).
    private func armMorphWatchdog(_ token: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + NewsMotion.systemSpringDuration + 0.6) { [weak self] in
            guard let self, self.morphToken == token, self.morphing else { return }
            self.finishMorph()
        }
    }

    /// Only the current mode's rows are ever drawn: a post cell of the other mode still sitting in the
    /// list (not one of its visible cells) is hidden, as UIKit hides a cell waiting for reuse. UIKit
    /// shows a cell again from its layout attributes when it hands it out, so nothing is lost. A
    /// VISIBLE cell of the other mode means the list's cells no longer match its data: one full
    /// reload rebuilds them.
    private func hideOtherModeCells() {
        guard isViewLoaded else { return }
        let cv = collectionView
        let live = Set(cv.visibleCells.map { ObjectIdentifier($0) })
        var liveWrong = false
        for case let c as UICollectionViewCell in cv.subviews {
            let otherMode = mode == .expanded ? c is NewsCompactCell : c is NewsExpandedCell
            guard otherMode else { continue }
            if live.contains(ObjectIdentifier(c)) {
                liveWrong = true
            } else if !c.isHidden {
                c.isHidden = true
            }
        }
        if liveWrong, !modeReloadQueued {
            modeReloadQueued = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.modeReloadQueued = false
                guard !self.morphing, let ds = self.dataSource else { return }
                self.layout.invalidateLayout()
                ds.applySnapshotUsingReloadData(ds.snapshot())
                self.collectionView.layoutIfNeeded()
                self.sweepMorphLeftovers()
                self.updateFloatingAvatars()
            }
        }
    }

    /// Belt and braces after every mode change and every data apply (owner 2026-12-03, a Compact
    /// row's pieces stayed half drawn over the Full rows): with no change running, nothing a change
    /// adds may be left: no tagged picture or overlay over the list, no row of the other mode
    /// showing, no piece of a row still faded, masked or covered by the flight.
    private func sweepMorphLeftovers() {
        guard isViewLoaded else { return }
        hideOtherModeCells()
        guard !morphing, flight == nil else { return }
        let cv = collectionView
        for v in cv.subviews where v.tag == NewsMorphRender.overlayTag { v.removeFromSuperview() }
        if morphOverlay == nil {
            for v in view.subviews where v.tag == NewsMorphRender.overlayTag { v.removeFromSuperview() }
        }
        for c in cv.visibleCells {
            guard let row = c as? NewsMorphRow else {
                // Dividers, status rows, panels: only the flight's slide moves their content (a post
                // row's content is the swipe's, never touched here).
                if c.contentView.transform != .identity { c.contentView.transform = .identity }
                continue
            }
            row.endMorph()
        }
    }

    /// The floating avatars come back once their flyers are gone. `catchUp`: one that a scroll moved
    /// while its flyer travelled closes the gap on the 0.3 s curve (ANIMATIONS 2.9).
    private func landFlightAvatars(catchUp: Bool) {
        let landed = flightAvatars
        flightAvatars.removeAll()
        guard !landed.isEmpty else { return }
        updateFloatingAvatars()
        for (key, point) in landed {
            guard let v = avatarViews[key] else { continue }
            v.alpha = 1
            let dx = point.x - v.center.x
            let dy = point.y - v.center.y
            guard catchUp, abs(dx) > 0.5 || abs(dy) > 0.5 else { continue }
            v.transform = CGAffineTransform(translationX: dx, y: dy)
            NewsMotion.curveAnimator(0.3) { v.transform = .identity }.startAnimation()
        }
    }

    // MARK: The flight (stage 5, ANIMATIONS 2.5-2.21)

    /// The list before a mode change.
    private struct MorphBefore {
        let offsetY: CGFloat
        /// Every row's frame in the old layout.
        let frames: [String: CGRect]
        /// The post rows on screen, as pictures (No Screenshots rows and rows on their way out left out).
        let rows: [String: NewsMorphOldRow]
        /// Expanded: the floating avatars on screen by run head, and each post's run head.
        let avatars: [String: (frame: CGRect, image: UIImage?)]
        let runHead: [String: String]
    }

    private func captureMorphBefore() -> MorphBefore {
        let cv = collectionView
        var frames: [String: CGRect] = [:]
        frames.reserveCapacity(ids.count)
        for (i, id) in ids.enumerated() {
            if let f = layout.frame(atItem: i) { frames[id] = f }
        }
        var old: [String: NewsMorphOldRow] = [:]
        for ip in cv.indexPathsForVisibleItems where ip.section == 0 && ip.item < ids.count {
            let id = ids[ip.item]
            guard let cell = cv.cellForItem(at: ip), let row = cell as? NewsMorphRow, let p = row.post,
                  !NewsRestrictions.lookup(cid: p.channel.cid).noScreenshots, !isLeavingRow(id) else { continue }
            old[id] = NewsMorphCapture.old(row, cell: cell)
        }
        var avatars: [String: (frame: CGRect, image: UIImage?)] = [:]
        var heads: [String: String] = [:]
        if mode == .expanded {
            for (key, v) in avatarViews where !v.isHidden && v.alpha > 0.01 {
                avatars[key] = (frame: v.frame, image: v.image)
            }
            for run in runs where run.upperBound < ids.count {
                let head = ids[run.lowerBound]
                for i in run { heads[ids[i]] = head }
            }
        }
        return MorphBefore(offsetY: cv.contentOffset.y, frames: frames, rows: old, avatars: avatars, runHead: heads)
    }

    /// A stand-in for a row the change takes off screen while it still travels across it (the raised
    /// preload margin, ANIMATIONS 2.7), configured as `cell(for:)` configures a real one.
    private func morphGhost(_ p: NewsPost, unread: Bool, item: Int, width: CGFloat) -> UICollectionViewCell? {
        guard !NewsRestrictions.lookup(cid: p.channel.cid).noScreenshots else { return nil }
        if mode == .expanded {
            let c = NewsExpandedCell(frame: .zero)
            let m = expandedMeasure(p, width: width)
            c.configure(post: p, shape: m.shape, text: m.text, nowMs: NewsClock.nowMs(), unread: unread,
                        separatorFull: !followedByPost(item, in: ids, rows), protected: false,
                        quote: m.quote, reply: m.reply)
            return c
        }
        let c = NewsCompactCell(frame: .zero)
        let m = measure(p, width: width)
        c.configure(post: p, lines: m.lines, display: m.display, nowMs: NewsClock.nowMs(), unread: unread,
                    reaction: NewsReactionPick.forViewsLine(p.topReaction), protected: false, quote: m.strip)
        return c
    }

    /// Builds and plays the flight from the old rows to the rows now in place (the list already
    /// switched and kept its anchor).
    private func startFlight(_ before: MorphBefore, token: Int) {
        let cv = collectionView
        let toExpanded = mode == .expanded
        // Old content coordinates -> new: the screen position is what stays.
        let shift = cv.contentOffset.y - before.offsetY
        let f = NewsMorphFlight(in: cv)
        flight = f
        flightAvatars.removeAll()

        var targets: [(item: Int, id: String, cell: UICollectionViewCell)] = []
        var onScreen = Set<String>()
        for ip in cv.indexPathsForVisibleItems where ip.section == 0 && ip.item < ids.count {
            guard let c = cv.cellForItem(at: ip) else { continue }
            targets.append((item: ip.item, id: ids[ip.item], cell: c))
            onScreen.insert(ids[ip.item])
        }
        // Rows that were on screen and land off it keep a stand-in for the pass (2.7).
        let width = cv.bounds.width
        for id in before.rows.keys where !onScreen.contains(id) {
            guard let i = ids.firstIndex(of: id), let nf = layout.frame(atItem: i),
                  case .post(let p, let unread)? = rows[id],
                  let g = morphGhost(p, unread: unread, item: i, width: width) else { continue }
            f.addGhost(g, frame: nf)
            targets.append((item: i, id: id, cell: g))
        }
        targets.sort { $0.item < $1.item }

        let mx = NewsExpandedMetrics.self
        let k = BubbleMetrics.bodyFont.pointSize / NewsRowMetrics.textFont.pointSize
        var usedHeads = Set<String>()
        for t in targets {
            let oldFrame = before.frames[t.id]?.offsetBy(dx: 0, dy: shift)
            guard let row = t.cell as? NewsMorphRow, let p = row.post else {
                // Dividers, status rows, the interests block, hidden panels: they only travel.
                if let o = oldFrame { f.slide(t.cell.contentView, dy: o.minY - t.cell.frame.minY) }
                continue
            }
            let leavingRow = isLeavingRow(t.id)
            let home = NewsMorphRender.frame(of: row.motionView, in: t.cell)
            guard let old = before.rows[t.id]?.shifted(shift) else {
                // Not on screen before, No Screenshots, or on its way out: it travels and fades (the
                // crossfade fallback); a No Screenshots row is never drawn outside its secure canvas.
                let protected = NewsRestrictions.lookup(cid: p.channel.cid).noScreenshots
                f.arrive(row, cell: t.cell, from: oldFrame ?? home, fade: !leavingRow,
                         cover: !leavingRow && !protected)
                continue
            }
            let d = CGVector(dx: home.minX - old.root.minX, dy: home.minY - old.root.minY)
            var pieces = old.pieces
            var hide: [UIView] = []

            // Name, time, views: the same views restyled at once, their frames travel (2.11).
            for part in [NewsMorphPart.name, .age, .views] {
                let views = row.morphViews(part).filter { !$0.isHidden && $0.bounds.width >= 1 }
                guard let o = pieces[part], !views.isEmpty else { continue }
                let frames = views.map { NewsMorphRender.frame(of: $0, in: t.cell) }
                let u = NewsMorphRender.union(frames)
                let dx = o.frame.minX - u.minX
                let dy = o.frame.midY - u.midY
                for (v, nf) in zip(views, frames) {
                    f.fly(NewsMorphRender.image(of: v), from: nf.offsetBy(dx: dx, dy: dy), to: nf)
                }
                hide.append(contentsOf: views)
                pieces[part] = nil
            }

            // Text (2.12): Compact text into the bubble, scaled by bubble font / 15 about its top-left
            // corner, fading on the pass and blurring out; back to Compact the reverse.
            let newText = row.morphViews(.text).first(where: { !$0.isHidden && $0.bounds.width >= 1 })
            let newTextFrame = newText.map { NewsMorphRender.frame(of: $0, in: t.cell) }
            if toExpanded {
                if let o = pieces[.text], let img = o.images.first?.image {
                    let origin = newTextFrame?.origin ?? CGPoint(x: o.frame.minX + d.dx, y: o.frame.minY + d.dy)
                    let to = CGRect(x: origin.x, y: origin.y, width: o.frame.width * k, height: o.frame.height * k)
                    f.fly(img, from: o.frame, to: to, alpha: (from: 1, to: 0), blur: .out)
                    pieces[.text] = nil
                }
            } else if let v = newText, let nf = newTextFrame {
                let origin = pieces[.text]?.frame.origin ?? CGPoint(x: nf.minX - d.dx, y: nf.minY - d.dy)
                let from = CGRect(x: origin.x, y: origin.y, width: nf.width * k, height: nf.height * k)
                if f.fly(NewsMorphRender.image(of: v), from: from, to: nf, alpha: (from: 0, to: 1),
                         blur: .into) != nil {
                    hide.append(v)
                }
            }

            // The avatar (2.8, 2.10): into the run's floating one and back. The first post of a run on
            // screen carries it; a later post's own avatar fades out into it (or in from it).
            if toExpanded {
                if let o = pieces[.avatar], let img = old.avatarImage, let head = runHead(of: t.item),
                   let to = floatingFrame(head: head) {
                    let first = usedHeads.insert(head).inserted
                    // The Compact face is drawn for 16 pt: grown to 44 pt it is blurry for the whole
                    // pass (owner video, build 1304). Fly the Full-size face; when it is not in memory
                    // yet, the small one flies and the sharp one takes its place as it lands.
                    let big = NewsChannelFace.cachedFace(p.channel, side: mx.avatar)
                    // The face on screen is the squircle drawn at 0.94 of its box (AvatarShape), so the
                    // flight runs between those visible sizes: filling the whole box it read as a size
                    // up (owner, build 20: "46 then in seconds 44").
                    let fromV = Self.squircleVisible(o.frame), toV = Self.squircleVisible(to)
                    let box = f.fly(big ?? img, from: fromV, to: toV, fill: true, alpha: (from: 1, to: first ? 1 : 0),
                                    corner: (from: fromV.width * 0.3, to: toV.width * 0.3))   // ~ the channel squircle
                    if big == nil, let flyer = box?.subviews.first as? UIImageView {
                        let ch = p.channel, side = mx.avatar
                        Task { @MainActor [weak flyer] in
                            let sharp = await NewsChannelFace.loadFace(ch, side: side)
                            guard let flyer, flyer.window != nil, let sharp else { return }
                            flyer.image = sharp
                        }
                    }
                    if first { flightAvatars[head] = CGPoint(x: to.midX, y: to.midY) }
                    pieces[.avatar] = nil
                }
            } else if let av = row.morphViews(.avatar).first as? UIImageView, !av.isHidden,
                      let head = before.runHead[t.id], let a = before.avatars[head] {
                let from = a.frame.offsetBy(dx: 0, dy: shift)
                let to = NewsMorphRender.frame(of: av, in: t.cell)
                let first = usedHeads.insert(head).inserted
                let fromV = Self.squircleVisible(from), toV = Self.squircleVisible(to)
                if f.fly(a.image ?? av.image, from: fromV, to: toV, fill: true, alpha: (from: first ? 1 : 0, to: 1),
                         corner: (from: fromV.width * 0.3, to: toV.width * 0.3)) != nil {   // ~ the channel squircle
                    hide.append(av)
                }
            }

            // The first picture (2.15-2.18): the thumbnail becomes gallery photo 1 and back, the video
            // label riding its corner. Fallback (no picture yet, a panorama wider than 4:1, the gallery
            // scrolled off photo 1, no gallery): both fade in place.
            let wholeShape = p.media.first.map { Double($0.w) <= 4 * Double(max(1, $0.h)) } ?? false
            if wholeShape, let o = pieces[.picture], let img = old.pictureImage, old.galleryAtRest,
               let np = row.morphViews(.picture).first {
                let to = NewsMorphRender.frame(of: np, in: t.cell)
                let fromCorner = toExpanded ? NewsRowMetrics.thumbCorner : mx.galleryCorner
                let toCorner = toExpanded ? mx.galleryCorner : NewsRowMetrics.thumbCorner
                if toExpanded {
                    // The photo travels beneath; the thumbnail over it goes after 55 % of the pass.
                    f.fly(row.morphPictureImage ?? img, from: o.frame, to: to, fill: true,
                          corner: (from: fromCorner, to: toCorner))
                    let top = f.fly(img, from: o.frame, to: to, fill: true, corner: (from: fromCorner, to: toCorner))
                    f.keyframes(top, values: [1, 1, 0], times: [0, 0.55, 1])
                } else {
                    // The photo's pixels stand in as the thumbnail, opaque, and travel home.
                    f.fly(img, from: o.frame, to: to, fill: true, corner: (from: fromCorner, to: toCorner))
                }
                hide.append(np)
                pieces[.picture] = nil
                if let ov = pieces[.video], let vimg = ov.images.first?.image,
                   let nv = row.morphViews(.video).first {
                    let label = f.fly(vimg, from: ov.frame, to: NewsMorphRender.frame(of: nv, in: t.cell))
                    f.keyframes(label, values: [1, 1, 0], times: [0, 0.97, 1])
                    pieces[.video] = nil
                }
            }

            // Pieces only the old row had travel with it and fade (and blur) out.
            for (part, o) in pieces {
                for im in o.images {
                    let to = im.frame.offsetBy(dx: d.dx, dy: d.dy)
                    switch part {
                    case .avatar:
                        let r = im.frame.width / 2
                        f.fly(old.avatarImage, from: im.frame, to: to, fill: true, alpha: (from: 1, to: 0),
                              corner: (from: r, to: r))
                    case .picture:
                        let r = toExpanded ? NewsRowMetrics.thumbCorner : mx.galleryCorner
                        f.fly(old.pictureImage, from: im.frame, to: to, fill: true, alpha: (from: 1, to: 0),
                              corner: (from: r, to: r))
                    default:
                        f.fly(im.image, from: im.frame, to: to, alpha: (from: 1, to: 0), blur: .out)
                    }
                }
            }

            f.leave(old, by: d)
            f.hide(hide)
            let fromRoot = CGRect(x: old.root.minX, y: old.root.minY, width: old.root.width,
                                  height: oldFrame?.height ?? old.root.height)
            f.arrive(row, cell: t.cell, from: fromRoot, fade: !leavingRow, cover: !leavingRow)
        }
        // Floating avatars a flyer stands in for stay hidden until it lands.
        updateFloatingAvatars()
        f.run { [weak self] in self?.morphLanded(token) }
    }

    /// The run head of row `item` (Expanded floats one avatar per run).
    private func runHead(of item: Int) -> String? {
        guard let r = runs.first(where: { $0.contains(item) }), r.lowerBound < ids.count else { return nil }
        return ids[r.lowerBound]
    }

    /// The part of an avatar box the channel squircle covers (`SquircleShape.scale` of it, centred).
    static func squircleVisible(_ r: CGRect) -> CGRect {
        let k = (1 - SquircleShape.scale) / 2
        return r.insetBy(dx: r.width * k, dy: r.height * k)
    }

    /// Where the list places a run's floating avatar now (content coordinates).
    private func floatingFrame(head: String) -> CGRect? {
        let m = NewsExpandedMetrics.self
        if let v = avatarViews[head] {
            return CGRect(x: v.center.x - m.avatar / 2, y: v.center.y - m.avatar / 2, width: m.avatar, height: m.avatar)
        }
        guard let i = ids.firstIndex(of: head), let r = runs.first(where: { $0.lowerBound == i }),
              r.upperBound < ids.count,
              let top = layout.frame(atItem: r.lowerBound)?.minY,
              let bottom = layout.frame(atItem: r.upperBound)?.maxY else { return nil }
        let cv = collectionView
        let y = NewsFloatMath.avatarY(runTop: top, runBottom: bottom,
                                      visibleTop: cv.contentOffset.y + cv.adjustedContentInset.top)
        return CGRect(x: m.avatarX, y: y, width: m.avatar, height: m.avatar)
    }

    // MARK: Pinch (SPEC 8.5 [M50], ANIMATIONS 3)

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === channelTap { return channelPost(at: g.location(in: collectionView)) != nil }
        guard g === pinch else { return true }
        // No pinch over search results, during the shutter, or with nothing to scale.
        guard case .feed = content, shutterTarget == nil, postCount > 0, !searchFieldActive else { return false }
        return true
    }

    /// The channel tap only takes a touch that starts on a channel avatar or name.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard g === channelTap else { return true }
        return channelPost(at: touch.location(in: collectionView)) != nil
    }

    /// A floating avatar drawn over a row's gallery: its tap wins over the gallery item's under it.
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard g === channelTap, other is UITapGestureRecognizer, let v = other.view,
              v !== collectionView else { return false }
        return v.isDescendant(of: collectionView)
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            pinchArmed = true
            modeHaptic.prepare()
            stopPinchRelease()
            NewsSwipeController.openController?.close(animated: true)
            detachPull()
            cancelLongPresses()
            pinchFolded = false
            pinchFoldY = nil
            pinchBase = 1
            foldSearchForPinch()
        case .changed:
            let p = NewsPinchMath.progress(ratio: g.scale)
            if pinchArmed, let target = NewsPinchMath.target(progress: p) {
                // One switch per crossing; it re-arms once the fingers come back inside half way.
                pinchArmed = false
                if target != mode {
                    pinchBase = g.scale   // the new mode starts at its own size
                    switchMode(target, animated: true)
                    onModeChange(target)
                }
            } else if !pinchArmed, abs(p) < NewsPinchMath.rearm {
                pinchArmed = true
            }
            if !NewsMotion.reduceMotion {
                // Eases toward the new base rather than jumping to it.
                let want = NewsPinchMath.feedback(ratio: g.scale / max(0.0001, pinchBase))
                setPinchScale(pinchScale + (want - pinchScale) * 0.35)
            }
        case .ended, .cancelled, .failed:
            releasePinch()
        default:
            break
        }
    }

    /// Only the feed scales: the whole list scales about the visible centre and the top content (the
    /// Friends heading and the stories strip) gets the inverse, so it stays as it is.
    private func setPinchScale(_ s: CGFloat) {
        pinchScale = s
        let cv = collectionView
        cv.layer.sublayerTransform = abs(s - 1) < 0.0001 ? CATransform3DIdentity : CATransform3DMakeScale(s, s, 1)
        counterScaleTop()
        if let o = morphOverlay {
            let r = s / max(0.0001, morphSnapScale)
            o.transform = abs(r - 1) < 0.0001 ? .identity : CGAffineTransform(scaleX: r, y: r)
        }
    }

    private func counterScaleTop() {
        let s = pinchScale
        guard abs(s - 1) >= 0.0001, s > 0 else {
            if host.view.transform != .identity { host.view.transform = .identity }
            return
        }
        let b = collectionView.bounds
        let vc = CGPoint(x: b.midX, y: b.midY)
        let hc = host.view.center
        host.view.transform = CGAffineTransform(a: 1 / s, b: 0, c: 0, d: 1 / s,
                                                tx: (hc.x - vc.x) / s - (hc.x - vc.x),
                                                ty: (hc.y - vc.y) / s - (hc.y - vc.y))
    }

    /// Fingers up: back to 1 on the system spring 0.5, then the search field comes back if the pinch
    /// folded it.
    private func releasePinch() {
        stopPinchRelease()
        guard abs(pinchScale - 1) >= 0.0001 else {
            pinchReleased()
            return
        }
        pinchReleaseFrom = pinchScale
        pinchReleaseStart = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(pinchReleaseTick(_:)))
        link.add(to: .main, forMode: .common)
        pinchLink = link
    }

    @objc private func pinchReleaseTick(_ link: CADisplayLink) {
        let t = CACurrentMediaTime() - pinchReleaseStart
        let r = NewsPinchMath.springRemaining(t)
        setPinchScale(1 + (pinchReleaseFrom - 1) * r)
        if r <= 0 {
            stopPinchRelease()
            setPinchScale(1)
            pinchReleased()
        }
    }

    private func stopPinchRelease() {
        pinchLink?.invalidate()
        pinchLink = nil
    }

    private func pinchReleased() {
        guard pinchFolded else { return }
        let cv = collectionView
        // Fingers still down or momentum running: tried again when the list rests (`retryPinchReturn`).
        if cv.isTracking || cv.isDecelerating {
            // A finger resting without a drag ends with no scroll callback: look again shortly.
            if !cv.isDragging, !cv.isDecelerating {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.retryPinchReturn() }
            }
            return
        }
        pinchFolded = false
        // Only if the list still rests where the fold left it (the reader did not scroll on).
        guard let y = pinchFoldY, abs(cv.contentOffset.y - y) < 2 else {
            pinchFoldY = nil
            return
        }
        pinchFoldY = nil
        let target = CGPoint(x: cv.contentOffset.x, y: -(restingTop() + hold))
        // Reduce Motion: the field is simply back (no scroll).
        if NewsMotion.reduceMotion {
            cv.contentOffset = target
            noteVisibleRows()
            return
        }
        UIView.animate(withDuration: NewsMotion.systemSpringDuration, delay: 0,
                       options: [NewsMotion.systemSpringOptions, .allowUserInteraction, .beginFromCurrentState],
                       animations: { cv.contentOffset = target },
                       completion: { [weak self] _ in self?.noteVisibleRows() })
    }

    /// The list came to rest: a field the pinch folded comes back now if the pinch is over.
    private func retryPinchReturn() {
        guard pinchFolded, pinchLink == nil else { return }
        switch pinch.state {
        case .began, .changed: return
        default: pinchReleased()
        }
    }

    /// With the list resting at its top and the field open, the field folds under the top row first
    /// (one short scroll), so the pinch does not fight the search bar.
    private func foldSearchForPinch() {
        let cv = collectionView
        guard fieldOpen, abs(cv.contentOffset.y + cv.adjustedContentInset.top) < 1 else { return }
        let base = cv.adjustedContentInset.top - hold
        var distance = restingTop() - (foldedTopInset ?? base)
        if distance < 0.5 || distance > Self.searchDrawerMax { distance = Self.searchFoldFallback }
        let maxY = cv.contentSize.height + cv.adjustedContentInset.bottom - cv.bounds.height
        let y = min(cv.contentOffset.y + distance, max(cv.contentOffset.y, maxY))
        guard y > cv.contentOffset.y + 0.5 else { return }
        pinchFolded = true
        pinchFoldY = y
        let target = CGPoint(x: cv.contentOffset.x, y: y)
        if NewsMotion.reduceMotion {
            cv.contentOffset = target
            noteVisibleRows()
            return
        }
        UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseInOut, .allowUserInteraction, .beginFromCurrentState],
                       animations: { cv.contentOffset = target },
                       completion: { [weak self] _ in self?.noteVisibleRows() })
    }

    /// A pinch cancels a long press in progress.
    private func cancelLongPresses() {
        collectionView.contextMenuInteraction?.dismissMenu()
        for g in collectionView.gestureRecognizers ?? [] where g is UILongPressGestureRecognizer && g.isEnabled {
            g.isEnabled = false
            g.isEnabled = true
        }
    }

    // MARK: Segment shutter (SPEC 8.1, ANIMATIONS 1.1-1.3, 1.7)

    func switchSegment(_ seg: NewsSegment) {
        guard isViewLoaded, case .feed(let current) = content else { return }
        if let target = shutterTarget {
            if target == seg { return }        // already on its way there
        } else if current == seg {
            // Tapping the selected segment = to the top (Added: jump to newest when newer posts wait).
            if seg == .added { goToTopOfAdded() } else { scrollToTop(animated: true) }
            return
        }
        shutterToken += 1
        let token = shutterToken
        shutterTarget = seg
        router?.setTransitioning(true)
        detachPull()
        updatePill()

        if NewsMotion.reduceMotion {
            // Reduce Motion: one plain 0.2 s crossfade of the list, no shutter (SPEC 8.1).
            shutter.layer.removeAllAnimations()
            shutter.alpha = 0
            shutter.isHidden = true
            UIView.transition(with: collectionView, duration: 0.2,
                              options: [.transitionCrossDissolve, .allowUserInteraction]) {
                self.setContent(.feed(seg))
            } completion: { _ in
                guard self.shutterToken == token else { return }
                self.shutterTarget = nil
                self.router?.setTransitioning(false)
                self.updatePill()
            }
            segmentSelected(seg)
            return
        }
        let fadeIn: TimeInterval = 0.14
        let fadeOut: TimeInterval = 0.3
        let outDelay: TimeInterval = 0.03   // out starts at 0.17 s after the tap
        let presented = CGFloat(shutter.layer.presentation()?.opacity ?? Float(shutter.alpha))
        shutter.layer.removeAllAnimations()
        shutter.alpha = presented
        shutter.isHidden = false
        view.bringSubviewToFront(shutter)
        UIView.animate(withDuration: fadeIn, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            self.shutter.alpha = 1
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + fadeIn) { [weak self] in
            guard let self, self.shutterToken == token else { return }
            self.setContent(.feed(seg))
            self.segmentSelected(seg)
            UIView.animate(withDuration: fadeOut, delay: outDelay, options: [.curveEaseOut, .beginFromCurrentState]) {
                self.shutter.alpha = 0
            } completion: { _ in
                guard self.shutterToken == token else { return }
                self.shutter.isHidden = true
                self.shutterTarget = nil
                self.router?.setTransitioning(false)
                self.updatePill()
            }
        }
    }

    // MARK: Chrome

    private func layoutChrome() {
        guard isViewLoaded else { return }
        let cv = collectionView
        let w = cv.bounds.width
        setHostFrame(CGRect(x: 0, y: 0, width: w, height: host.view.bounds.height))
        skeleton.frame = CGRect(x: 0, y: layout.feedTop, width: w, height: max(600, cv.bounds.height))
        shutter.frame = view.bounds
        layoutFreshBlock()
        layoutPill()
        layoutDrop()
        updateHeaderBand()
    }

    /// How far below the bar the band reaches (the chat list's `headerBandTail`).
    private static let headerBandTail: CGFloat = 36

    /// The band from the top of the screen to `headerBandTail` under the bar's bottom (the search
    /// field's, folded or open; a pull's hold is not the bar), shown the moment the list's top passes
    /// under that edge, whatever is there: strip, search header, skeleton or a post. At rest at the
    /// top and while a pull is out it is clear. Called with the rest of the chrome on every scroll,
    /// inset change and layout; it writes the frame only when it changed and fades only on a crossing.
    private func updateHeaderBand() {
        let cv = collectionView
        // The page can switch the system edge back on when it re-ties its bar; never two at once.
        if !cv.topEdgeEffect.isHidden { cv.topEdgeEffect.isHidden = true }
        let barBottom = cv.frame.minY + cv.adjustedContentInset.top - hold
        let frame = CGRect(x: 0, y: 0, width: view.bounds.width,
                           height: max(0, barBottom + Self.headerBandTail).rounded())
        if headerBand.frame != frame { headerBand.frame = frame }
        let underBar = cv.contentOffset.y + cv.adjustedContentInset.top - hold > 0.5
        headerBand.setShown(underBar, animated: cv.window != nil)
    }

    /// 8 pt under the header's current bottom edge, every frame (it rides the folding search field,
    /// ANIMATIONS 6.2).
    private func layoutPill() {
        guard isViewLoaded, !pill.isHidden else { return }
        let cv = collectionView
        let fieldBottom = cv.frame.minY + cv.adjustedContentInset.top - hold
        let s = pill.sizeThatFits(view.bounds.size)
        pill.frame = CGRect(x: ((view.bounds.width - s.width) / 2).rounded(), y: fieldBottom + 8,
                            width: s.width, height: s.height)
    }

    private func updateSkeleton() {
        let want: Bool = {
            guard case .feed(let seg) = content, ids.isEmpty else { return false }
            if seg == .added, !NewsAddedStore.shared.didLoadSnapshot, !restoreGraceOver {
                startRestoreGrace()
                return false
            }
            return true
        }()
        guard want != skeletonWanted else { return }
        skeletonWanted = want
        if want {
            skeleton.layer.removeAllAnimations()
            skeleton.alpha = 1
            skeleton.isHidden = false
        } else {
            UIView.animate(withDuration: NewsMotion.skeletonFadeOut, delay: 0, options: [.curveEaseOut]) {
                self.skeleton.alpha = 0
            } completion: { _ in
                if !self.skeletonWanted { self.skeleton.isHidden = true }
            }
        }
    }

    private func startRestoreGrace() {
        guard restoreGraceWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.restoreGraceOver = true
            self.updateSkeleton()
        }
        restoreGraceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// Tells Added which rows are on screen, so its edit/delete recheck looks at those (SPEC 6.2), and
    /// hands the visible rows to the read metrics (a no-op until stage 3).
    private func noteVisibleRows() {
        guard isViewLoaded else { return }
        let cv = collectionView
        let visible = cv.indexPathsForVisibleItems.sorted().filter { isPostRow($0.item) }
        if case .feed(.added) = content {
            NewsAddedStore.shared.noteOnScreen(visible.map { ids[$0.item] })
        }
        guard cv.window != nil, shutterTarget == nil else { return }
        var seen: [NewsVisibleRow] = []
        for ip in visible {
            guard let p = rows[ids[ip.item]]?.post, let f = layout.frame(atItem: ip.item) else { continue }
            let role: String
            if mode == .compact {
                role = "card"
            } else {
                role = (expandedMeasured[p.id]?.shape.isCut ?? false) ? "cut" : "whole"
            }
            seen.append(NewsVisibleRow(post: p, frame: f, role: role))
        }
        let top = cv.contentOffset.y + cv.adjustedContentInset.top
        let viewport = CGRect(x: 0, y: top, width: cv.bounds.width,
                              height: max(0, cv.bounds.height - cv.adjustedContentInset.top - cv.adjustedContentInset.bottom))
        NewsReadMetrics.shared.visible(rows: seen, viewport: viewport, surface: surface, mode: mode)
        if case .feed(.forYou) = content {
            // The "seen" rule for fresh posts (SPEC 6.4): the pill goes once they have been on screen.
            NewsForYouStore.shared.noteVisible(rows: seen.map { (pk: $0.post.pk, frame: $0.frame) }, viewport: viewport)
            updatePill()
        }
    }

    // MARK: Read mark (SPEC 6.2)

    private func reportReadSoon() {
        DispatchQueue.main.async { [weak self] in self?.reportRead() }
    }

    /// The newest row whose WHOLE frame is inside the viewport (feed bounds minus the bars) goes to
    /// `markRead`. Only while the list is on screen with Added shown, the search closed and no
    /// shutter or opening still to come. The store keeps the mark forward-only and writes it later.
    private func reportRead() {
        guard isViewLoaded, case .feed(.added) = content, collectionView.window != nil, shutterTarget == nil,
              !needsOpening, !ids.isEmpty else { return }
        let cv = collectionView
        let top = cv.contentOffset.y + cv.adjustedContentInset.top
        let bottom = cv.contentOffset.y + cv.bounds.height - cv.adjustedContentInset.bottom
        var candidates: [(index: Int, frame: CGRect)] = []
        for ip in cv.indexPathsForVisibleItems {
            guard isPostRow(ip.item), entryIndex[ids[ip.item]] != nil, let f = layout.frame(atItem: ip.item) else { continue }
            candidates.append((ip.item, f))
        }
        guard let i = NewsReadMath.newestFullyVisible(candidates, top: top, bottom: bottom),
              let p = rows[ids[i]]?.post else { return }
        if p.pk == lastReadPk { return }
        if let mark = NewsAddedStore.shared.readMark, p.pos <= mark { return }
        lastReadPk = p.pk
        NewsAddedStore.shared.markRead(upTo: p.pos)
    }

    // MARK: New posts pill (SPEC 6.3)

    /// The entry index of the first row on screen (the first whose bottom is under the viewport top).
    private func firstVisibleEntryIndex() -> Int? {
        let cv = collectionView
        let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
        for ip in cv.indexPathsForVisibleItems.sorted() {
            guard ip.item < ids.count, let f = layout.frame(atItem: ip.item), f.maxY > visibleTop + 1 else { continue }
            var j = ip.item
            while j < ids.count {
                if let e = entryIndex[ids[j]] { return e }
                j += 1
            }
            return nil
        }
        return nil
    }

    /// The id of the first post row on screen (For you's pill counts fresh posts above it).
    private func firstVisiblePostId() -> String? {
        let cv = collectionView
        let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
        for ip in cv.indexPathsForVisibleItems.sorted() {
            guard ip.item < ids.count, let f = layout.frame(atItem: ip.item), f.maxY > visibleTop + 1 else { continue }
            var j = ip.item
            while j < ids.count {
                if rows[ids[j]]?.post != nil { return ids[j] }
                j += 1
            }
            return nil
        }
        return nil
    }

    /// Added: "New posts" while newer posts exist that the window does not hold; else "N new posts"
    /// for the unread rows above the first visible one, counting down as they are read (L1 counts).
    /// Up to three avatars of the newest channels lead it. Hidden during a jump, the shutter, a pull
    /// and search. Shows, hides and changes at once (ANIMATIONS 6.1, 6.3).
    private func updatePill() {
        guard isViewLoaded else { return }
        var text: String?
        var spoken = ""
        var avatars: [NewsChannelRef] = []
        var key = "none"
        if case .feed(.added) = content, shutterTarget == nil, pullPhase == .idle, !holdChanges, !needsOpening,
           !searchFieldActive {
            let s = NewsAddedStore.shared
            if !s.isJumping, !s.isLoadingInitial, !ids.isEmpty {
                if s.hasNewer {
                    key = "newer|\(s.newestKnown?.pk ?? "")"
                    if key == pillKey, !pill.isHidden { return }
                    text = NewsPillText.label(count: 0, hasNewer: true)
                    spoken = NewsPillText.spoken(count: 0, hasNewer: true)
                    if let cid = s.newestKnown?.cid, let ch = s.entries.first(where: { $0.channel.cid == cid })?.channel {
                        avatars = [ch]
                    }
                } else if let first = firstVisibleEntryIndex(), first > 0 {
                    key = "count|\(first)|\(s.readMark?.pk ?? "")|\(s.entries.count)"
                    if key == pillKey { return }
                    let n = s.unreadAbove(index: first)
                    if let l = NewsPillText.label(count: n, hasNewer: false) {
                        text = l
                        spoken = NewsPillText.spoken(count: n, hasNewer: false)
                        var seenCids = Set<String>()
                        for p in s.entries.prefix(first) {
                            if let mark = s.readMark, p.pos <= mark { break }
                            if seenCids.insert(p.channel.cid).inserted { avatars.append(p.channel) }
                            if avatars.count == NewsNewPostsPill.maxAvatars { break }
                        }
                    }
                }
            }
        } else if case .feed(.forYou) = content, shutterTarget == nil, pullPhase == .idle, !holdChanges,
                  !searchFieldActive, !ids.isEmpty {
            // For you (SPEC 6.3): "New posts", no count, while unseen fresh posts lie above the first
            // visible row. A tap scrolls to the first row.
            if NewsForYouStore.shared.freshPillVisible(above: firstVisiblePostId()) {
                key = "fresh"
                if key == pillKey, !pill.isHidden { return }
                text = NewsPillText.label(count: 0, hasNewer: true)
                spoken = NewsPillText.spoken(count: 0, hasNewer: true)
            }
        }
        if key == pillKey, key == "none" { return }
        pillKey = key
        if let text {
            pill.setText(text, spoken: spoken)
            pill.setAvatars(avatars)
            pill.isHidden = false
            layoutPill()
        } else if !pill.isHidden {
            pill.isHidden = true
        }
    }

    // MARK: Floating avatars (SPEC 8.3, ANIMATIONS 14)

    /// Expanded: one round 46 pt avatar per run of same-channel posts, in its slot, stuck to the top of the
    /// visible feed while the run is on screen, parked at the run's end; pushed left by a gallery
    /// scrolled under it. Never touched (taps go to the row under it).
    private func updateFloatingAvatars() {
        guard isViewLoaded else { return }
        guard mode == .expanded, !runs.isEmpty else {
            avatarReturnIds.removeAll()
            if !avatarLayer.isHidden {
                avatarLayer.isHidden = true
                for key in Array(avatarViews.keys) { recycleAvatar(key) }
            }
            return
        }
        let cv = collectionView
        avatarLayer.isHidden = false
        avatarLayer.frame = CGRect(x: 0, y: 0, width: cv.bounds.width, height: 1)
        let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
        let visibleBottom = cv.contentOffset.y + cv.bounds.height
        let m = NewsExpandedMetrics.self
        var used = Set<String>()
        for run in runs {
            guard let top = layout.frame(atItem: run.lowerBound)?.minY,
                  let bottom = layout.frame(atItem: run.upperBound)?.maxY else { continue }
            if bottom < visibleTop - m.avatar || top > visibleBottom { continue }
            let key = ids[run.lowerBound]
            guard let p = rows[key]?.post else { continue }
            let y = NewsFloatMath.avatarY(runTop: top, runBottom: bottom, visibleTop: visibleTop)
            var dx: CGFloat = 0
            for i in run {
                guard let f = layout.frame(atItem: i), f.maxY > y else { continue }
                if let c = cv.cellForItem(at: IndexPath(item: i, section: 0)) as? NewsExpandedCell {
                    // Pushed by the gallery under it, and carried by that row's swipe (SPEC 8.3 [M55]).
                    dx = c.avatarPush(avatarTop: y - f.minY) + c.swipeContent.transform.tx
                }
                break
            }
            let isNew = avatarViews[key] == nil
            let v = avatarView(for: key, channel: p.channel)
            // Bounds and center, not frame: the Undo rise animates this view's transform.
            let center = CGPoint(x: m.avatarX + dx + m.avatar / 2, y: y + m.avatar / 2)
            if isNew, UIView.inheritedAnimationDuration > 0 {
                // Made inside the rows' slide (new posts at the top, a pull): it starts in its row's
                // place, risen like the row, and fades in with it. Set plainly it flew in from the
                // corner of the list (a fresh view) or from another row (a pooled one).
                UIView.performWithoutAnimation {
                    v.bounds = CGRect(x: 0, y: 0, width: m.avatar, height: m.avatar)
                    v.center = CGPoint(x: center.x, y: center.y + layout.insertRise)
                    v.alpha = 0
                }
                v.center = center
                if flightAvatars[key] == nil { v.alpha = 1 }
            } else {
                v.bounds = CGRect(x: 0, y: 0, width: m.avatar, height: m.avatar)
                v.center = center
            }
            if flightAvatars[key] != nil {
                // A flying avatar stands in for it until the morph lands (ANIMATIONS 2.8).
                v.alpha = 0
                used.insert(key)
                continue
            }
            if !avatarReturnIds.isEmpty, run.upperBound < ids.count {
                let back = run.filter { avatarReturnIds.contains(ids[$0]) }
                if !back.isEmpty {
                    for i in back { avatarReturnIds.remove(ids[i]) }
                    // The run's only row came back: its avatar rises in with it (12.13).
                    if back.count == run.count { NewsHiddenMotion.undoReturn(v, delay: NewsHiddenMotion.returnGap) }
                }
            }
            // A fade that was taken back (Undo while the row was still fading): whole again.
            if v.alpha < 1, v.layer.animationKeys() == nil, run.upperBound < ids.count,
               !run.contains(where: { NewsForYouStore.shared.isLeaving(ids[$0]) }) {
                v.alpha = 1
            }
            used.insert(key)
        }
        for key in Array(avatarViews.keys) where !used.contains(key) { recycleAvatar(key) }
    }

    private func avatarView(for key: String, channel ch: NewsChannelRef) -> UIImageView {
        let v: UIImageView
        if let have = avatarViews[key] {
            v = have
        } else {
            v = avatarPool.popLast() ?? {
                let n = UIImageView()
                // The channel squircle (owner 2026-12-03, build 1304); the face is `NewsChannelFace`'s.
                NewsChannelFace.shape(n, side: NewsExpandedMetrics.avatar)
                n.isAccessibilityElement = false
                return n
            }()
            v.isHidden = false
            avatarLayer.addSubview(v)
            avatarViews[key] = v
        }
        // The row's own photo, else the chat list's copy of the channel; no photo = the channel
        // placeholder (grey squircle, megaphone).
        let face = NewsChannelFace.key(ch)
        guard avatarRefs[key] != face else { return v }
        avatarRefs[key] = face
        NewsChannelFace.show(ch, in: v, side: NewsExpandedMetrics.avatar, still: { [weak self, weak v] in
            guard let self, let v else { return false }
            return self.avatarViews[key] === v && self.avatarRefs[key] == face
        })
        return v
    }

    private func recycleAvatar(_ key: String) {
        guard let v = avatarViews.removeValue(forKey: key) else { return }
        avatarRefs[key] = nil
        v.removeFromSuperview()
        v.image = nil
        v.layer.removeAllAnimations()
        v.alpha = 1
        v.transform = .identity
        if avatarPool.count < 12 { avatarPool.append(v) }
    }

    // MARK: Ages

    private func startAgeTimer() {
        ageTimer?.invalidate()
        // Every 0.5 s (ANIMATIONS 20.1), so an "Ns" age never lags a full second.
        let t = Timer(timeInterval: 0.5, target: self, selector: #selector(ageTick), userInfo: nil, repeats: true)
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        ageTimer = t
    }

    @objc private func ageTick() {
        let now = NewsClock.nowMs()
        for c in collectionView.visibleCells {
            if let c = c as? NewsCompactCell {
                c.refreshAge(nowMs: now)
            } else if let c = c as? NewsExpandedCell {
                c.refreshAge(nowMs: now)
            }
        }
    }

    // MARK: Scrolling

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        NewsReadMetrics.shared.noteInput()
        // A scroll closes a row left swiped open (ANIMATIONS 11).
        NewsSwipeController.openController?.close(animated: true)
        userScrolledSinceReposition = true
        if case .feed(.added) = content { NewsAddedStore.shared.noteUserScrolled() }
        needsOpening = false
        // A drag lands a running mode change at once: rows scrolled off mid-flight are reused for
        // other posts while the flight's pictures still stand for the old ones.
        if morphing || flight != nil || morphOverlay != nil { finishMorph() }
        Haptics.prepare(.medium)
        pullHaptic.prepare()
        // One refresh per touch: a touch that begins while a pull is still out cannot start the next.
        pullGate.dragBegan(pullOut: pullPhase != .idle || holdChanges)
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        applyHoldAtLift(target: targetContentOffset)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        applyHoldAtLift()
        pullGate.lifted()
        // 5.12: a lift starts the insert wait's rest again.
        restartInsertRest()
        if !decelerate {
            noteVisibleRows()
            retryPinchReturn()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        restartInsertRest()
        noteVisibleRows()
        retryPinchReturn()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        noteVisibleRows()
        reportRead()
    }

    func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
        keepPlaceThroughSearch()
        noteRestingTop()
        layoutChrome()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // Only the current mode's rows are drawn, whatever UIKit still holds (cheap: the list's own
        // subviews, no drawing).
        if !morphing { hideOtherModeCells() }
        keepPlaceThroughSearch()
        noteRestingTop()
        layoutChrome()
        if pinchScale != 1 { counterScaleTop() }
        trackPull()
        updateFloatingAvatars()
        updatePill()
        reportRead()
        checkEdges(recheck: false)
        // A finger on the list or its fling is input for the read metrics; a scroll the code made is not.
        if scrollView.isTracking || scrollView.isDecelerating { NewsReadMetrics.shared.noteInput() }
        prefetchAhead()
    }

    /// Warms the thumbnails of the next rows below the screen (SPEC 6.9, `NewsMediaLoader.prefetch`),
    /// once per new last visible row. Compact rows only: their thumbnail has one known size; an
    /// Expanded gallery tile takes its size from its cell.
    private func prefetchAhead() {
        guard mode == .compact, !ids.isEmpty,
              let last = collectionView.indexPathsForVisibleItems.map(\.item).max() else { return }
        guard last != prefetchedItem || ids.count != prefetchedCount else { return }
        prefetchedItem = last
        prefetchedCount = ids.count
        let upper = min(ids.count, last + 1 + Self.prefetchRows)
        guard last + 1 < upper else { return }
        let posts = (last + 1 ..< upper).compactMap { rows[ids[$0]]?.post }.filter { !$0.media.isEmpty }
        guard !posts.isEmpty else { return }
        let side = NewsRowMetrics.thumb
        NewsMediaLoader.shared.prefetch(posts, size: CGSize(width: side, height: side))
    }

    // MARK: Search opening and closing (owner 2026-12-03)

    /// The search controller is active or its field has the keyboard, read live from UIKit (active
    /// from the first frame of the bar's change; SwiftUI's `isSearching` comes one update later).
    private var searchLiveNow: Bool {
        guard let sc = pageController().navigationItem.searchController else { return false }
        return sc.isActive || sc.searchBar.searchTextField.isFirstResponder
    }

    /// ⛔ TAP SEARCH -> THE STORY ROW JUMPED UNDER THE FIELD (owner 2026-12-03, screen recording):
    /// as search opens the bar drops its top row and the field moves up, and UIKit moved this list
    /// by more than the bar did, so the Friends heading and the strip went under the field, then
    /// settled. The list now keeps its place UNDER THE BAR (offset + top inset) through the change,
    /// in both directions: everything moves with the field, in the bar's own animation, nothing
    /// overlaps. Held for the bar's change only; a finger, a pull or a content swap ends it.
    private func keepPlaceThroughSearch() {
        guard !pinningPlace, isViewLoaded, collectionView.window != nil else { return }
        let cv = collectionView
        let live = searchLiveNow
        if live != lastSearchLive {
            lastSearchLive = live
            // Search opening detaches a pull at once, hold included (ANIMATIONS 5.10), and the place
            // is then kept from where the list is without the hold. The hold's own inset and offset
            // writes are not read as the bar's change (`pinningPlace`).
            if live, pullPhase != .idle {
                let before = cv.contentOffset.y + cv.adjustedContentInset.top
                pinningPlace = true
                // Never the inset under a finger: with one on the list the hold lets go on free frames.
                detachPull(instant: !cv.isTracking)
                pinningPlace = false
                topRel += cv.contentOffset.y + cv.adjustedContentInset.top - before
            }
            searchLock = (rel: topRel, until: CACurrentMediaTime() + Self.searchLockTime)
        }
        if let lock = searchLock {
            // A drop going back writes nothing to the list; only a hold still on ends the lock.
            if cv.isTracking || hold > 0 || CACurrentMediaTime() > lock.until {
                searchLock = nil
            } else {
                let y = lock.rel - cv.adjustedContentInset.top
                if abs(cv.contentOffset.y - y) > 0.25 {
                    pinningPlace = true
                    cv.contentOffset = CGPoint(x: cv.contentOffset.x, y: y)
                    pinningPlace = false
                }
                return
            }
        }
        topRel = cv.contentOffset.y + cv.adjustedContentInset.top
    }

    // MARK: Edges (SPEC 8.5: preload 600 pt)

    private static let preload: CGFloat = 600

    private func checkEdgesSoon() {
        DispatchQueue.main.async { [weak self] in self?.checkEdges(recheck: true) }
    }

    /// Fires a load when an edge is ENTERED (or rechecked after the list grew).
    private func checkEdges(recheck: Bool) {
        // A morph's rows keep still for its pass (ANIMATIONS 2.7): the edges are checked when it lands.
        guard isViewLoaded, case .feed(let seg) = content, shutterTarget == nil, !holdChanges, postCount > 0,
              flight == nil else {
            atTopEdge = false
            atBottomEdge = false
            return
        }
        let cv = collectionView
        let off = cv.contentOffset.y
        let bottomGap = cv.contentSize.height + cv.adjustedContentInset.bottom - (off + cv.bounds.height)
        let nearBottom = bottomGap < Self.preload
        if nearBottom && (!atBottomEdge || recheck) {
            switch seg {
            case .added:
                let s = NewsAddedStore.shared
                if s.hasOlder && !s.isLoadingOlder && !s.isLoadingInitial && !s.isJumping { s.loadOlder() }
            case .forYou:
                NewsForYouStore.shared.loadMore()
            }
        }
        atBottomEdge = nearBottom

        guard seg == .added else { atTopEdge = false; return }
        let visibleTop = off + cv.adjustedContentInset.top
        let nearTop = visibleTop - layout.feedTop < Self.preload
        if nearTop && (!atTopEdge || recheck) {
            let s = NewsAddedStore.shared
            if s.hasNewer && !s.isLoadingNewer && !s.isLoadingInitial && !s.isJumping { s.loadNewer(force: false) }
        }
        atTopEdge = nearTop
    }

    // MARK: Pull to refresh (SPEC 8.5 [M49], ANIMATIONS 5; see the note at `PullPhase`)

    /// No pull: search content or the search field in use (SPEC 8.5), no posts, shutter running,
    /// field folded or mid-fold.
    private var canPull: Bool {
        guard case .feed = content else { return false }
        return NewsPullGate.allowed(isFeed: true, shutterRunning: shutterTarget != nil, postCount: postCount,
                                    fieldOpen: fieldOpen, searchLive: searchLiveNow)
    }

    /// The drop's clip starts at the search field's bottom edge (the list's top without the hold), so
    /// the drop grows out from under the field; it follows the field as it folds.
    private func layoutDrop() {
        guard isViewLoaded else { return }
        let cv = collectionView
        let fieldBottom = cv.frame.minY + cv.adjustedContentInset.top - hold
        let f = CGRect(x: 0, y: fieldBottom, width: view.bounds.width, height: 240)
        guard dropClip.frame != f else { return }
        dropClip.frame = f
        if !dropClip.isHidden { poseDrop() }
    }

    /// Reads the pull from the list and poses the drop. Never writes the list's inset or offset.
    private func trackPull() {
        let cv = collectionView
        let g = NewsPullMath.gap(offsetY: cv.contentOffset.y, restingTop: cv.adjustedContentInset.top - hold)
        switch pullPhase {
        case .idle:
            if canPull, g > 0.5 {
                // 5.1-5.3 (and 5.15: a fling's bounce shows the same pose, it just never starts a pull).
                let d = NewsPullMath.diameter(gap: g)
                setDrop(top: NewsPullMath.top(gap: g, diameter: d), diameter: d,
                        alpha: NewsPullMath.iconAlpha(gap: g), progress: NewsPullMath.iconProgress(gap: g))
                // 5.5: finger down, past 76 pt, one refresh per touch, no reveal still pending.
                if pullGate.mayStart(fingerDown: cv.isTracking && cv.isDragging, gap: g, revealPending: holdChanges) {
                    startPull()
                }
            } else if !dropClip.isHidden {
                setDrop(top: -NewsPullMath.dropMinDiameter, diameter: NewsPullMath.dropMinDiameter, alpha: 0, progress: 0)
            }
        case .loading:
            poseLoadingDrop(gap: g)
        case .retracting:
            break   // the retract clock poses the drop
        }
    }

    /// Loading (5.6-5.8): the place is 8 pt under the field, centred in the 60 pt hold, and follows the
    /// list when it moves (equal to the pull pose at the threshold, 1:1 below the hold). The drop
    /// travels there from its pull pose over 0.3 s inOutCubic, then bobs 1.5 pt on 1.6 s while the
    /// icon wobbles 4 deg on 1.5 s.
    private func poseLoadingDrop(gap g: CGFloat) {
        let place = g >= NewsPullMath.hold
            ? NewsPullMath.restTop + max(0, g - NewsPullMath.threshold) * 0.45
            : NewsPullMath.restTop + (g - NewsPullMath.hold)
        let t = CGFloat(CACurrentMediaTime() - pullStartedAt)
        // Reduce Motion: no bob and no wobble; the drop rests in its place while it loads.
        let still = NewsMotion.reduceMotion
        let top = NewsPullMath.mix(loadingFromTop, place, NewsPullMath.centreProgress(t)) + (still ? 0 : NewsPullMath.bob(t))
        dropRotation = still ? 0 : NewsPullMath.wobble(t)
        setDrop(top: top, diameter: NewsPullMath.dropDiameter, alpha: 1, progress: 1)
    }

    @objc private func loadingTick(_ link: CADisplayLink) {
        guard pullPhase == .loading else {
            link.invalidate()
            if loadingLink === link { loadingLink = nil }
            return
        }
        let cv = collectionView
        poseLoadingDrop(gap: NewsPullMath.gap(offsetY: cv.contentOffset.y, restingTop: cv.adjustedContentInset.top - hold))
    }

    private func setDrop(top: CGFloat, diameter: CGFloat, alpha: CGFloat, progress: CGFloat) {
        dropTop = top
        dropDiameter = diameter
        dropAlpha = alpha
        dropProgress = progress
        let visible = alpha > 0.001 || top > -diameter + 0.5
        dropClip.isHidden = !visible
        if visible { poseDrop() }
    }

    private func poseDrop() {
        drop.pose(centerX: dropClip.bounds.midX, top: dropTop, diameter: dropDiameter, iconAlpha: dropAlpha,
                  iconProgress: dropProgress, rotation: dropRotation)
    }

    private func startPull() {
        guard case .feed(let seg) = content else { return }
        pullPhase = .loading
        pullGate.started()
        holdChanges = true
        cancelInsertWait()
        pullToken += 1
        let token = pullToken
        pullStartedAt = CACurrentMediaTime()
        loadingFromTop = dropTop
        pullOutcome = nil
        searchLock = nil
        pullHaptic.impactOccurred(intensity: NewsMotion.pullHapticIntensity)
        // The finger is down: the list is NOT held here (see `applyHoldAtLift`).
        drop.setSpinning(true)
        loadingLink?.invalidate()
        let link = CADisplayLink(target: self, selector: #selector(loadingTick(_:)))
        link.add(to: .main, forMode: .common)
        loadingLink = link
        updatePill()
        // A slow or lost network: the drop stops at 12 s and says so; a late answer still goes in.
        pullDeadlineWork?.cancel()
        let deadline = DispatchWorkItem { [weak self] in self?.pullFinished(.failed, token: token) }
        pullDeadlineWork = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + NewsPullGate.deadline, execute: deadline)
        pullTask?.cancel()
        pullTask = Task { @MainActor [weak self] in
            let outcome: NewsPullOutcome
            switch seg {
            case .added: outcome = await NewsAddedStore.shared.pullRefresh()
            case .forYou: outcome = await NewsForYouStore.shared.refresh(reason: .pull)
            }
            self?.pullFinished(outcome, token: token)
        }
    }

    private func refreshAccessibilityAction() -> UIAccessibilityCustomAction {
        UIAccessibilityCustomAction(name: "Refresh") { [weak self] _ in self?.refreshForAccessibility() ?? false }
    }

    /// VoiceOver's "Refresh": the pull's own path (same fetch, haptic, hold of changes, fresh block,
    /// toasts) without a drag. The drop starts and stays tucked under the field's edge (its loading
    /// place with no pull), so nothing jumps; the result is said by the fresh block or the toast.
    private func refreshForAccessibility() -> Bool {
        guard isViewLoaded, case .feed = content, shutterTarget == nil, postCount > 0, !searchLiveNow,
              pullPhase == .idle, !holdChanges else { return false }
        dropTop = NewsPullMath.restTop - NewsPullMath.hold
        startPull()
        // No finger started it: the next real pull must not wait for a lift that never comes.
        if !collectionView.isTracking { pullGate.lifted() }
        return true
    }

    /// The finger lifts while loading: the 60 pt hold goes on. Only the inset is written, never the
    /// offset, and the finger no longer maps to the offset, so nothing moves this frame: UIKit's own
    /// bounce then carries the list from where the finger left it to the held top (pulled further
    /// than 60 pt) or the list simply stays where it is (less than 60 pt, inside the held zone).
    private func applyHoldAtLift(target: UnsafeMutablePointer<CGPoint>? = nil) {
        guard isViewLoaded, pullPhase == .loading, hold == 0 else { return }
        let cv = collectionView
        let base = cv.adjustedContentInset.top
        let g = NewsPullMath.gap(offsetY: cv.contentOffset.y, restingTop: base)
        // 60 pt, or the pull left when less: the list's place under the bar stays the same, so the
        // bar never reads the lift as a scroll into the list (no fold of the search field). Not
        // pulled at all: no hold (a later lift may still put it on).
        let h = NewsPullMath.holdAtLift(gap: g)
        guard h > 0 else { return }
        hold = h
        cv.contentInset.top = h
        // UIKit worked out where the list ends before this call, against the old top: its own edge
        // when the list is pulled down. That edge is now the held top: the list settles there.
        if let target, target.pointee.y < -base + 1 {
            target.pointee.y = -(base + h)
        }
    }

    private func pullFinished(_ outcome: NewsPullOutcome, token: Int) {
        // An older pull's answer, or detached (already retracting), or the deadline already ended it.
        guard token == pullToken, pullPhase == .loading else { return }
        pullDeadlineWork?.cancel()
        pullDeadlineWork = nil
        pullOutcome = outcome
        let wait = max(0, NewsMotion.minLoading - (CACurrentMediaTime() - pullStartedAt))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.beginRetract() }
    }

    /// Tab, search or segment change while loading: the drop goes back at once, the fetch carries on.
    /// `instant`: the list's content is swapped this frame anyway, so the hold goes at once too.
    private func detachPull(instant: Bool = false) {
        if pullPhase == .loading { beginRetract() }
        guard instant, pullPhase == .retracting, hold > 0 else { return }
        let cv = collectionView
        let g = NewsPullMath.gap(offsetY: cv.contentOffset.y, restingTop: cv.adjustedContentInset.top - hold)
        setHold(0, glide: g > 0 && !cv.isTracking)
        releaseFrom = 0
    }

    /// Writes the hold. `glide`: the list keeps its place under the field's edge, moved in the SAME
    /// frame as the inset (only when nothing else moves the list).
    private func setHold(_ h: CGFloat, glide: Bool) {
        let cv = collectionView
        let base = cv.adjustedContentInset.top - hold
        hold = h
        cv.contentInset.top = h
        if glide { cv.contentOffset = CGPoint(x: cv.contentOffset.x, y: -(base + h)) }
        // 5.12: the insert wait starts when the hold has let go.
        if h == 0, pullPhase == .retracting { startInsertWait() }
    }

    private func beginRetract() {
        guard pullPhase == .loading else { return }
        pullPhase = .retracting
        loadingLink?.invalidate()
        loadingLink = nil
        pullDeadlineWork?.cancel()
        pullDeadlineWork = nil
        // No hold on (the finger never lifted, or VoiceOver's refresh): the insert wait starts now.
        if hold == 0 { startInsertWait() }
        let now = CACurrentMediaTime()
        retractFrom = (dropTop, dropDiameter, dropAlpha)
        retractStart = now
        releaseFrom = hold
        releaseDone = 0
        releaseLast = now
        retractLink?.invalidate()
        let link = CADisplayLink(target: self, selector: #selector(retractTick(_:)))
        link.add(to: .main, forMode: .common)
        retractLink = link
    }

    /// The drop shrinks back up into the field (5.10, its own 0.3 s smoothstep clock) and the hold
    /// lets go (5.11, `releaseTick`). Idle once both are done.
    @objc private func retractTick(_ link: CADisplayLink) {
        guard pullPhase == .retracting else {
            link.invalidate()
            if retractLink === link { retractLink = nil }
            return
        }
        let now = CACurrentMediaTime()
        let e = NewsPullMath.retractProgress(CGFloat(now - retractStart))
        let d = NewsPullMath.mix(retractFrom.diameter, NewsPullMath.dropMinDiameter, e)
        setDrop(top: NewsPullMath.mix(retractFrom.top, -d, e), diameter: d, alpha: retractFrom.alpha * (1 - e),
                progress: 1)
        releaseTick(now: now)
        if e >= 1, hold == 0 {
            link.invalidate()
            retractLink = nil
            finishRetract()
        }
    }

    /// The hold's release: hold = from * (1 - smoothstep(progress)), 0.3 s of progress. Progress moves
    /// only on FREE frames: the list at rest (it is then moved with the inset, glued, if the shrinking
    /// hold reaches it), or the list out of the held zone (the inset change is not seen). A finger or
    /// a fling inside the held zone pauses it: an inset change under the finger re-bases the rubber
    /// band (the first drop's jump), and one during UIKit's bounce fights it.
    private func releaseTick(now: CFTimeInterval) {
        let dt = max(0, now - releaseLast)
        releaseLast = now
        guard hold > 0 else { return }
        let cv = collectionView
        let g = NewsPullMath.gap(offsetY: cv.contentOffset.y, restingTop: cv.adjustedContentInset.top - hold)
        let atRest = !cv.isTracking && !cv.isDecelerating
        // Never under a finger, even scrolled into the list: the bar reads the inset change as a
        // scroll and can fold the field under the finger. It goes on the next free frame.
        guard atRest || (g <= 0.5 && !cv.isTracking) else { return }
        releaseDone = min(1, releaseDone + CGFloat(dt / NewsMotion.retract))
        let h = releaseDone >= 1 ? 0 : releaseFrom * (1 - NewsPullMath.smoothstep(releaseDone))
        setHold(h, glide: atRest && g > h)
    }

    private func finishRetract() {
        guard pullPhase == .retracting else { return }
        pullPhase = .idle
        drop.setSpinning(false)
        dropRotation = 0
        setDrop(top: -NewsPullMath.dropMinDiameter, diameter: NewsPullMath.dropMinDiameter, alpha: 0, progress: 0)
        // The drop has gone back: a pull that could not refresh says so, and the store's "No new
        // posts right now" (held back while the drop was out) shows now. Not while leaving the page.
        if collectionView.window != nil, !coveredByPush {
            if pullOutcome == .failed {
                NewsUndoToast.show(in: view, text: "Couldn't refresh. Check your connection.")
                // One toast: a plain store toast that raced the 12 s deadline is not shown on top.
                if let t = NewsForYouStore.shared.toast, t.actionTitle == nil { shownToastId = t.id }
            }
            showStoreToast()
        }
        // New posts wait until the list has rested at its edge 0.38 s, at most 0.9 s (5.12). The
        // wait began when the hold let go; it may already be over.
        startInsertWait()
        checkInsertWait()
    }

    /// News leaves the screen while a pull is out: the drop and the hold go at once and the display
    /// links stop; the fetch carries on and its posts go in after the insert wait (5.10 "Detach").
    private func detachPullForLeaving() {
        guard pullPhase != .idle else { return }
        detachPull(instant: true)
        if hold > 0 { setHold(0, glide: false) }
        retractLink?.invalidate()
        retractLink = nil
        finishRetract()
    }

    // MARK: Insert wait (5.12)

    private func startInsertWait() {
        guard holdChanges, insertWait == nil else { return }
        insertWait = NewsInsertWait(now: CACurrentMediaTime())
        scheduleInsertCheck()
    }

    /// A finger lifted or a fling stopped: the 0.38 s of rest count again from now.
    private func restartInsertRest() {
        guard insertWait != nil else { return }
        insertWait?.cameToRest(now: CACurrentMediaTime())
        scheduleInsertCheck()
    }

    private func scheduleInsertCheck() {
        insertCheckWork?.cancel()
        guard let w = insertWait else { return }
        let work = DispatchWorkItem { [weak self] in self?.checkInsertWait() }
        insertCheckWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + w.nextCheck(now: CACurrentMediaTime()), execute: work)
    }

    private func checkInsertWait() {
        guard let w = insertWait else { return }
        guard holdChanges else {
            cancelInsertWait()
            return
        }
        let cv = collectionView
        guard w.ready(now: CACurrentMediaTime(), atRest: !cv.isTracking && !cv.isDecelerating) else {
            scheduleInsertCheck()
            return
        }
        // The drop still going back: `finishRetract` looks again when it is done.
        guard pullPhase == .idle else { return }
        releaseHeld()
    }

    private func cancelInsertWait() {
        insertWait = nil
        insertCheckWork?.cancel()
        insertCheckWork = nil
    }

    private func releaseHeld() {
        guard holdChanges, pullPhase == .idle else { return }
        cancelInsertWait()
        holdChanges = false
        let cv = collectionView
        let atTop = !cv.isTracking && cv.contentOffset.y <= -cv.adjustedContentInset.top + 1
        let outcome = pullOutcome
        pullOutcome = nil
        if pendingApply {
            let oldIds = ids
            let pulled: Bool = { if case .posts(_)? = outcome { return true } else { return false } }()
            // Stage 5 (ANIMATIONS 7): a pull that brought posts reveals them as a fresh block.
            if pulled, case .feed = content { prepareFreshBlock(oldIds: oldIds) }
            applyFromSource(slide: atTop && !NewsMotion.reduceMotion && cv.window != nil)
            // Scrolled away from the top: the pulled posts went in above, out of sight; they count
            // as fresh, so For you's "New posts" pill shows until they are seen.
            if pulled, !atTop, case .feed(.forYou) = content { markPulledFresh(oldIds: oldIds) }
        }
        updatePill()
        checkEdgesSoon()
    }

    /// The new post rows at the top (above the first row the list had) become For you's fresh keys.
    private func markPulledFresh(oldIds: [String]) {
        let had = Set(oldIds)
        guard !had.isEmpty else { return }
        var pks: [String] = []
        for id in ids {
            if had.contains(id) { break }
            if let pk = rows[id]?.post?.pk { pks.append(pk) }
        }
        NewsForYouStore.shared.markPulledFresh(pks)
    }
}
