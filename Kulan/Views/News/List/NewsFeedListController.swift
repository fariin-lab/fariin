import UIKit
import SwiftUI
import Observation

/// One row of the news list: a post, or a status row (empty / error / load-more failed).
enum NewsListRow: Hashable {
    case post(NewsPost)
    case status(NewsStatus)

    var id: String {
        switch self {
        case .post(let p): return p.id
        case .status(let s): return "status-\(s)"
        }
    }
}

/// THE NEWS LIST CONTROLLER (newsfeed SPEC 8.5, stage 1). One `UICollectionView` with the exact-height
/// `NewsFeedLayout`. The page's top content (Friends heading + the long-lived stories strip) is ONE
/// hosting view laid directly on the collection view above the feed, never inside a reusable cell,
/// and rebuilt only when the page bumps `topContentID`.
///
/// Stage 1 scope: Added, read-only, compact rows; skeleton + shimmer; status rows; preload at both
/// edges; the custom pull to refresh; the live "New posts" pill from `hasNewer`; search-field fold
/// registration (copied from `ChatListTableController`). Expanded rows, the mode morph, pinch, read
/// mark and the "N new" count are stage 2; For you's own pill, swipes and menus are later stages.
@MainActor final class NewsFeedListController: UIViewController, UICollectionViewDelegate {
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
    private let dropClip = UIView()
    private let drop = NewsPullDropView()
    private let pill = NewsNewPostsPill()
    private let shutter = UIView()
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!

    // MARK: Rows

    private var rows: [String: NewsListRow] = [:]
    private var ids: [String] = []
    private struct Measure { let display: String; let width: CGFloat; let hasThumb: Bool; let lines: Int }
    /// Compact text measurement by post id, valid for its text, width and thumbnail.
    private var measured: [String: Measure] = [:]

    // MARK: State

    private var observeToken = 0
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

    // Segment shutter (SPEC 8.1, ANIMATIONS 1.1-1.3).
    private var shutterToken = 0
    private var shutterTarget: NewsSegment?

    // Pull to refresh (SPEC 8.5, ANIMATIONS 5).
    private enum PullPhase { case idle, loading, retracting }
    private var pullPhase: PullPhase = .idle
    /// The extra top inset that holds the list down while loading. NOT part of the zero point.
    private var hold: CGFloat = 0
    private var pullStartedAt: CFTimeInterval = 0
    /// One refresh per pull: the finger has to lift before another can start.
    private var pullNeedsRelease = false
    private var pullTask: Task<Void, Never>?
    /// Store changes wait while the drop is out, and go in once it has landed (5.12).
    private var holdChanges = false
    private var pendingApply = false
    private var dropTop: CGFloat = 0
    private var dropDiameter: CGFloat = NewsPullMath.dropMinDiameter
    private var dropAlpha: CGFloat = 0
    private var retractLink: CADisplayLink?
    private var retractStart: CFTimeInterval = 0
    private var retractFrom: (hold: CGFloat, top: CGFloat, diameter: CGFloat, alpha: CGFloat) = (0, 0, 0, 0)
    private let pullHaptic = UIImpactFeedbackGenerator(style: .medium)

    // Search fold registration (copied from ChatListTableController).
    private var ownsTopBar = false
    private var barReasserts = 0
    /// The top inset with the search field open, as last seen with the list at its top.
    private var restingTopInset: CGFloat?
    private static let searchDrawerMax: CGFloat = 90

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
        cv.register(NewsStatusCell.self, forCellWithReuseIdentifier: NewsStatusCell.reuse)
        view.addSubview(cv)

        // The top content: one long-lived hosting view on the collection view, above the feed.
        host.safeAreaRegions = []
        host.sizingOptions = [.preferredContentSize]
        host.view.backgroundColor = .clear
        addChild(host)
        cv.addSubview(host.view)
        host.didMove(toParent: self)

        skeleton.isHidden = true
        cv.addSubview(skeleton)

        dropClip.clipsToBounds = true
        dropClip.isUserInteractionEnabled = false
        dropClip.isHidden = true
        dropClip.addSubview(drop)
        view.addSubview(dropClip)

        pill.isHidden = true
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

        if case .feed(.added) = content { lastGeneration = NewsAddedStore.shared.windowGeneration }
        applyRows(animated: false, preserve: false)
        observe()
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
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        if pageController().contentScrollView(for: .top) !== collectionView { registerAsContentScrollView() }
        ownsTopBar = true
        barReasserts = 0
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        startAgeTimer()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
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
            updateTopHeight()
            // Line counts depend on the width: re-measure and redraw the rows already made.
            if let ds = dataSource {
                var snap = ds.snapshot()
                if !snap.itemIdentifiers.isEmpty {
                    snap.reconfigureItems(snap.itemIdentifiers)
                    layout.invalidateLayout()
                    ds.apply(snap, animatingDifferences: false)
                }
            }
        }
        layoutChrome()
    }

    override func preferredContentSizeDidChange(forChildContentContainer container: UIContentContainer) {
        super.preferredContentSizeDidChange(forChildContentContainer: container)
        if container === host { updateTopHeight() }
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
        pullTask?.cancel()
        restoreGraceWork?.cancel()
        restoreGraceWork = nil
        observeToken += 1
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
        if newMode != mode { switchMode(newMode, animated: false) }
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
        detachPull()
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
        } else {
            scrollToTopNow()
        }
        checkEdgesSoon()
    }

    /// A segment just selected: Added revalidates, For you appears (SPEC 8.1). Appearing and coming
    /// back to the foreground are the page's (L3 calls `revalidate()` there), not repeated here.
    private func segmentSelected(_ seg: NewsSegment) {
        switch seg {
        case .added: NewsAddedStore.shared.revalidate()
        case .forYou: NewsForYouStore.shared.appear()
        }
    }

    // MARK: Observation

    /// One-shot tracking, re-armed after each change; a token drops chains from an older content.
    private func observe() {
        observeToken += 1
        let token = observeToken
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
        case .feed(.forYou):
            let f = NewsForYouStore.shared
            _ = f.items
            _ = f.didLoadSnapshot
            _ = f.isRefreshing
            _ = f.firstLoadFailed
            _ = f.loadMoreFailed
        case .search:
            break
        }
    }

    private func sourceChanged() {
        updatePill()
        if holdChanges {
            pendingApply = true
            return
        }
        applyFromSource(slide: false)
    }

    /// Puts the source's rows on screen. A new Added window (first load, jump, reload) repositions to
    /// the top unless the user has scrolled since the last reposition; anything else keeps what is on
    /// screen still. `slide`: the pulled posts go in at the top with the old rows sliding down.
    private func applyFromSource(slide: Bool) {
        pendingApply = false
        if case .feed(.added) = content {
            let s = NewsAddedStore.shared
            let gen = s.windowGeneration
            if gen != lastGeneration {
                lastGeneration = gen
                let reposition = pendingTopAfterJump || s.anchor == .top || !userScrolledSinceReposition
                applyRows(animated: false, preserve: !reposition)
                if reposition, !s.entries.isEmpty || !s.isLoadingInitial {
                    scrollToTopNow()
                    pendingTopAfterJump = false
                }
                return
            }
        }
        if slide {
            UIView.animate(springDuration: 0.5, bounce: 0, options: [.allowUserInteraction]) {
                self.applyRows(animated: true, preserve: false)
            }
        } else {
            applyRows(animated: false, preserve: true)
        }
    }

    private func buildRows() -> [NewsListRow] {
        switch content {
        case .search(let posts):
            return posts.map { .post($0) }
        case .feed(.added):
            let s = NewsAddedStore.shared
            if s.entries.isEmpty {
                // The store owns the empty state (skeleton / error / no posts).
                switch s.emptyStatus {
                case nil, .loadingSkeleton?: return []   // the skeleton (or nothing, see updateSkeleton)
                case let st?: return [.status(st)]
                }
            }
            var r: [NewsListRow] = s.entries.map { .post($0) }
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
            for item in f.items {
                switch item {
                case .post(let p): r.append(.post(p))
                case .status(let st) where st != .loadingSkeleton: r.append(.status(st))
                default: break   // interests block and hidden panels arrive in stage 3
                }
            }
            if r.isEmpty {
                if f.firstLoadFailed { return [.status(.error)] }
                if f.didLoadSnapshot && !f.isRefreshing { return [.status(.emptyForYou)] }
                return []
            }
            if f.loadMoreFailed { r.append(.status(.loadMoreFailed)) }
            return r
        }
    }

    private var postCount: Int {
        ids.reduce(0) { n, id in if case .post? = rows[id] { return n + 1 } else { return n } }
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
        let changed = newIds.filter { id in
            if let old = rows[id], let new = newRows[id] { return old != new }
            return false
        }
        let anchor = preserve ? captureAnchor() : nil

        rows.merge(newRows) { _, new in new }
        ids = newIds
        var snap = NSDiffableDataSourceSnapshot<Int, String>()
        snap.appendSections([0])
        snap.appendItems(newIds, toSection: 0)
        if !changed.isEmpty { snap.reconfigureItems(changed) }
        layout.invalidateLayout()
        dataSource.apply(snap, animatingDifferences: animated)
        rows = newRows
        let live = Set(newIds)
        measured = measured.filter { live.contains($0.key) }

        if let anchor { _ = restore(anchor) }
        updateSkeleton()
        updatePill()
        noteVisibleRows()
        if postCount > oldPosts { checkEdgesSoon() }
    }

    // MARK: Cells and heights

    private func cell(for row: NewsListRow, at ip: IndexPath, in cv: UICollectionView) -> UICollectionViewCell {
        switch row {
        case .post(let p):
            let c = cv.dequeueReusableCell(withReuseIdentifier: NewsCompactCell.reuse, for: ip) as! NewsCompactCell
            let m = measure(p, width: cv.bounds.width)
            c.configure(post: p, lines: m.lines, display: m.display, nowMs: NewsClock.nowMs())
            return c
        case .status(let s):
            let c = cv.dequeueReusableCell(withReuseIdentifier: NewsStatusCell.reuse, for: ip) as! NewsStatusCell
            c.configure(s)
            c.onButton = { [weak self] in self?.statusAction(s) }
            return c
        }
    }

    private func measure(_ p: NewsPost, width: CGFloat) -> Measure {
        let display = NewsCompactText.display(p)
        let hasThumb = !p.media.isEmpty
        if let m = measured[p.id], m.display == display, m.width == width, m.hasThumb == hasThumb { return m }
        let lines = NewsCompactText.lineCount(display, width: NewsRowMetrics.textWidth(width: width, hasThumb: hasThumb))
        let m = Measure(display: display, width: width, hasThumb: hasThumb, lines: lines)
        measured[p.id] = m
        return m
    }

    private func itemHeight(at ip: IndexPath) -> CGFloat {
        guard let id = dataSource?.itemIdentifier(for: ip), let row = rows[id] else { return 0 }
        let w = collectionView.bounds.width
        switch row {
        case .post(let p):
            let m = measure(p, width: w)
            return NewsRowMetrics.compactHeight(lines: m.lines, hasThumb: m.hasThumb)
        case .status(let s):
            return NewsStatusMetrics.height(s, width: w)
        }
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
            NewsForYouStore.shared.loadMore()
        case (.feed(.forYou), .error), (.feed(.forYou), .emptyForYou):
            Task { @MainActor in _ = await NewsForYouStore.shared.refresh(reason: .reload) }
        case (.feed(.forYou), .caughtUp):
            router?.switchSegment(.added)
        default:
            break
        }
    }

    // MARK: Taps

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard shutterTarget == nil, let id = dataSource.itemIdentifier(for: indexPath),
              case .post(let post)? = rows[id], let router else { return }
        NewsOpenRouter.openPost(post, surface: surface, push: router.push)
    }

    func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        guard let id = dataSource.itemIdentifier(for: indexPath), case .post? = rows[id] else { return false }
        return shutterTarget == nil
    }

    // MARK: Top content

    private func updateTopHeight() {
        let w = collectionView.bounds.width
        guard w > 0 else { return }
        let fit = host.sizeThatFits(in: CGSize(width: w, height: CGFloat.greatestFiniteMagnitude))
        let h = fit.height.isFinite ? ceil(max(0, fit.height)) : 0
        host.view.frame = CGRect(x: 0, y: 0, width: w, height: h)
        guard abs(h - layout.topHeight) > 0.5 else { return }
        // Only the feed below moves; keep the first visible feed row where it is when scrolled into it.
        let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let anchor = visibleTop > layout.feedTop + 1 ? captureAnchor() : nil
        layout.topHeight = h
        if let anchor { _ = restore(anchor) }
        layoutChrome()
    }

    // MARK: Positions

    private func captureAnchor() -> Anchor? {
        guard isViewLoaded, !ids.isEmpty else { return nil }
        let cv = collectionView
        let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
        for ip in cv.indexPathsForVisibleItems.sorted() {
            guard ip.item < ids.count, let f = layout.frame(at: ip) else { continue }
            if f.maxY > visibleTop + 1 { return Anchor(id: ids[ip.item], delta: f.minY - visibleTop) }
        }
        return nil
    }

    /// Puts `anchor`'s row back at its distance from the viewport top. False when the row is gone.
    @discardableResult
    private func restore(_ anchor: Anchor) -> Bool {
        let cv = collectionView
        cv.layoutIfNeeded()
        guard let i = ids.firstIndex(of: anchor.id), let f = layout.frame(at: IndexPath(item: i, section: 0)) else {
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
        guard let rest = restingTopInset, rest > base, rest - base <= Self.searchDrawerMax else { return base }
        return rest
    }

    private func noteRestingTop() {
        let cv = collectionView
        guard cv.window != nil, shutterTarget == nil else { return }
        let base = cv.adjustedContentInset.top - hold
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

    /// Stage 1 draws compact rows only; the mode is kept so stage 2's morph starts from it.
    func switchMode(_ newMode: NewsDisplayMode, animated: Bool) {
        mode = newMode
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

        if UIAccessibility.isReduceMotionEnabled {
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
        host.view.frame.size.width = w
        skeleton.frame = CGRect(x: 0, y: layout.feedTop, width: w, height: max(600, cv.bounds.height))
        shutter.frame = view.bounds
        // The search field's bottom edge in this view: the list's top inset without the hold.
        let fieldBottom = cv.frame.minY + cv.adjustedContentInset.top - hold
        dropClip.frame = CGRect(x: 0, y: fieldBottom, width: view.bounds.width, height: 240)
        drop.pose(centerX: dropClip.bounds.midX, top: dropTop, diameter: dropDiameter, iconAlpha: dropAlpha)
        if !pill.isHidden {
            let s = pill.sizeThatFits(view.bounds.size)
            pill.frame = CGRect(x: ((view.bounds.width - s.width) / 2).rounded(), y: fieldBottom + 8,
                                width: s.width, height: s.height)
        }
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

    /// Tells Added which rows are on screen, so its edit/delete recheck looks at those (SPEC 6.2).
    private func noteVisibleRows() {
        guard isViewLoaded, case .feed(.added) = content else { return }
        let onScreen = collectionView.indexPathsForVisibleItems.sorted().compactMap { ip -> String? in
            guard ip.item < ids.count, case .post? = rows[ids[ip.item]] else { return nil }
            return ids[ip.item]
        }
        NewsAddedStore.shared.noteOnScreen(onScreen)
    }

    /// Added: "New posts" while newer posts exist that the window does not hold (stage 1 shows no
    /// count). Hidden during a jump, the shutter and a pull. Shows and hides at once.
    private func updatePill() {
        var show = false
        if case .feed(.added) = content, shutterTarget == nil, pullPhase == .idle, !holdChanges {
            let s = NewsAddedStore.shared
            show = s.hasNewer && !s.isJumping && !s.isLoadingInitial && !ids.isEmpty
        }
        if pill.isHidden == show {
            pill.isHidden = !show
            if show { layoutChrome() }
        }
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
        for case let c as NewsCompactCell in collectionView.visibleCells { c.refreshAge(nowMs: now) }
    }

    // MARK: Scrolling

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        userScrolledSinceReposition = true
        Haptics.prepare(.medium)
        pullHaptic.prepare()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        pullNeedsRelease = false
        if !decelerate { noteVisibleRows() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        noteVisibleRows()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        noteVisibleRows()
    }

    func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
        noteRestingTop()
        layoutChrome()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        noteRestingTop()
        trackPull()
        layoutChrome()
        checkEdges(recheck: false)
    }

    // MARK: Edges (SPEC 8.5: preload 600 pt)

    private static let preload: CGFloat = 600

    private func checkEdgesSoon() {
        DispatchQueue.main.async { [weak self] in self?.checkEdges(recheck: true) }
    }

    /// Fires a load when an edge is ENTERED (or rechecked after the list grew).
    private func checkEdges(recheck: Bool) {
        guard isViewLoaded, case .feed(let seg) = content, shutterTarget == nil, !holdChanges, postCount > 0 else {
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

    // MARK: Pull to refresh (SPEC 8.5 [M49], ANIMATIONS 5)

    /// No pull: search content, no posts, shutter running, field folded or mid-fold.
    private var canPull: Bool {
        guard case .feed = content, shutterTarget == nil, postCount > 0 else { return false }
        return fieldOpen
    }

    private func trackPull() {
        let cv = collectionView
        let base = cv.adjustedContentInset.top - hold
        let g = NewsPullMath.gap(offsetY: cv.contentOffset.y, restingTop: base)
        switch pullPhase {
        case .idle:
            if canPull, g > 0.5 {
                let d = NewsPullMath.diameter(gap: g)
                setDrop(top: NewsPullMath.top(gap: g, diameter: d), diameter: d, alpha: NewsPullMath.iconAlpha(gap: g))
                if cv.isDragging, !pullNeedsRelease, g >= NewsPullMath.threshold { startPull() }
            } else {
                setDrop(top: -NewsPullMath.dropMinDiameter, diameter: NewsPullMath.dropMinDiameter, alpha: 0)
            }
        case .loading:
            // Rests 8 pt under the field inside the 60 pt hold; follows the list when it moves.
            // Continuous with the idle pose at the threshold (top = restTop there), rests at restTop when
            // held at `hold`, and follows the list 1:1 below the hold.
            let top = g >= NewsPullMath.hold
                ? NewsPullMath.restTop + max(0, g - NewsPullMath.threshold) * 0.45
                : NewsPullMath.restTop + (g - NewsPullMath.hold)
            setDrop(top: top, diameter: NewsPullMath.dropDiameter, alpha: 1)
        case .retracting:
            break   // the retract animation poses the drop
        }
    }

    private func setDrop(top: CGFloat, diameter: CGFloat, alpha: CGFloat) {
        dropTop = top
        dropDiameter = diameter
        dropAlpha = alpha
        let visible = alpha > 0.001 || top > -diameter + 0.5
        dropClip.isHidden = !visible
        if visible {
            drop.pose(centerX: dropClip.bounds.midX, top: top, diameter: diameter, iconAlpha: alpha)
        }
    }

    private func startPull() {
        guard case .feed(let seg) = content else { return }
        pullPhase = .loading
        pullNeedsRelease = true
        holdChanges = true
        pullStartedAt = CACurrentMediaTime()
        pullHaptic.impactOccurred(intensity: NewsMotion.pullHapticIntensity)
        setHold(NewsPullMath.hold, keepTop: false)
        drop.setSpinning(true)
        updatePill()
        pullTask?.cancel()
        pullTask = Task { @MainActor [weak self] in
            let outcome: NewsPullOutcome
            switch seg {
            case .added: outcome = await NewsAddedStore.shared.pullRefresh()
            case .forYou: outcome = await NewsForYouStore.shared.refresh(reason: .pull)
            }
            self?.pullFinished(outcome)
        }
    }

    private func pullFinished(_ outcome: NewsPullOutcome) {
        guard pullPhase == .loading else { return }   // detached: already retracting
        let wait = max(0, NewsMotion.minLoading - (CACurrentMediaTime() - pullStartedAt))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.beginRetract() }
    }

    /// Tab, search or segment change while loading: the drop goes back at once, the fetch carries on.
    private func detachPull() {
        if pullPhase == .loading { beginRetract() }
    }

    private func setHold(_ h: CGFloat, keepTop: Bool) {
        let cv = collectionView
        let base = cv.adjustedContentInset.top - hold
        hold = h
        cv.contentInset.top = h
        if keepTop { cv.contentOffset = CGPoint(x: cv.contentOffset.x, y: -(base + h)) }
    }

    private func beginRetract() {
        guard pullPhase == .loading else { return }
        pullPhase = .retracting
        retractFrom = (hold, dropTop, dropDiameter, dropAlpha)
        retractStart = CACurrentMediaTime()
        retractLink?.invalidate()
        let link = CADisplayLink(target: self, selector: #selector(retractTick(_:)))
        link.add(to: .main, forMode: .common)
        retractLink = link
    }

    /// Drop shrinks back up into the field and the hold lets go, both on a 0.3 s smoothstep (5.10, 5.11).
    @objc private func retractTick(_ link: CADisplayLink) {
        let cv = collectionView
        let t = CGFloat((CACurrentMediaTime() - retractStart) / NewsMotion.retract)
        let e = NewsPullMath.smoothstep(t)
        let atHeldTop = !cv.isTracking && cv.contentOffset.y <= -cv.adjustedContentInset.top + 1
        setHold(retractFrom.hold * (1 - e), keepTop: atHeldTop)
        let d = NewsPullMath.mix(retractFrom.diameter, NewsPullMath.dropMinDiameter, e)
        setDrop(top: NewsPullMath.mix(retractFrom.top, -d, e), diameter: d, alpha: retractFrom.alpha * (1 - e))
        if t >= 1 {
            link.invalidate()
            retractLink = nil
            finishRetract()
        }
    }

    private func finishRetract() {
        setHold(0, keepTop: false)
        pullPhase = .idle
        drop.setSpinning(false)
        setDrop(top: -NewsPullMath.dropMinDiameter, diameter: NewsPullMath.dropMinDiameter, alpha: 0)
        // New posts wait until the list has rested at its edge (finger up) 0.38 s, at most 0.9 s.
        DispatchQueue.main.asyncAfter(deadline: .now() + NewsMotion.insertWait) { [weak self] in
            guard let self else { return }
            if self.collectionView.isTracking {
                let rest = NewsMotion.insertFallback - NewsMotion.insertWait
                DispatchQueue.main.asyncAfter(deadline: .now() + rest) { [weak self] in self?.releaseHeld() }
            } else {
                self.releaseHeld()
            }
        }
    }

    private func releaseHeld() {
        guard holdChanges, pullPhase == .idle else { return }
        holdChanges = false
        let cv = collectionView
        let atTop = !cv.isTracking && cv.contentOffset.y <= -cv.adjustedContentInset.top + 1
        if pendingApply {
            applyFromSource(slide: atTop && !UIAccessibility.isReduceMotionEnabled)
        }
        updatePill()
        checkEdgesSoon()
    }
}
