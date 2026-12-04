import UIKit
import SwiftUI
import Photos
import FirebaseFirestore

// THE ARTICLE READER (SPEC.md 4.2, owner override 11.1).
//
// A UIKit controller over one collection view. Rows: the hero (cover fading into its own colour,
// channel eyebrow, title, subtitle), the lead paragraph, the byline, every block keyed by its id,
// then the end card. Every height is known before a row is drawn: blocks are measured off the main
// thread by `ArticleReaderLayout` (the shared `ArticleLayout` plus the lead paragraph), cached per
// aid@rev + width + look, and the first screen is measured on the spot so the article paints at
// once. A flow layout with those exact sizes means no self-sizing pass and no jumps.
//
// What it watches: the card post (`messages/{aid}`, one listener while open) for a delete, a removal
// or a newer revision; never the body (one `getDocument`, Firestore's cache is the only body cache).
// Decision order when the body cannot be read is the card first (4.2.7, R29).

enum ArticleReaderPhase: Equatable {
    case loading, ready
    case offline, noAccess, missing, tooNew     // the header from the card + a line
    case deleted, removed, suspended            // a whole-screen line
}

enum ArticleReaderItem: Hashable {
    case hero, byline, block(String), cutOff, shimmer, state, end
}

final class ArticleReaderController: UIViewController {
    let cid: String
    let aid: String
    private let actions: ArticleReaderActions

    // MARK: Data

    private var card: ArticleCard?
    private var post: ArticlePostState
    private var postMessage: Message?
    private var conversation: Conversation?
    private var doc: ArticleDoc?
    private var openRev = 0
    private var bodyStale = false
    private var phase: ArticleReaderPhase = .loading
    private var followState: String?
    private var moreFromChannel: [ArticleListItem] = []
    private var moreLoaded = false

    // MARK: Layout

    private var theme: ArticleTheme
    private var accent: UIColor = ArticleColor.fariinAccent
    private var laid: [ArticleLaidBlock] = []
    private var itemKeys: [String] = []                 // per laid index; nil-free, unique
    private var keyIndex: [String: Int] = [:]
    private var blockKey: [String: String] = [:]        // block id -> first item key
    private var wordsBefore: [Int] = []
    private var totalWords = 0
    private var docWords: [Int]?
    private var listLabels: [String: String] = [:]
    private var hasLead = false
    private var heroModel: ArticleHeroModel?
    private var heroMetrics: ArticleHeroModel.Metrics?
    private var stateModel: ArticleStateModel?
    private var endModel: ArticleEndModel?
    private var endHeight: CGFloat = 0
    private var layoutGeneration = 0
    private var lastWidth: CGFloat = 0

    // MARK: Reading

    private var lastScrollY: CGFloat = 0
    private var downTravel: CGFloat = 0
    private var upTravel: CGFloat = 0
    private var lastSaveAt = Date.distantPast
    private var restoredPosition = false
    private var finished = false
    private var closing = false
    private var deleteOpId: String?
    private var idleTimerWas: Bool?
    private var statusLight = true
    /// The quoted words this reader should open at (SPEC 11.7), until the full body is laid out.
    private var quoteTarget: String?
    private var appeared = false
    /// A quote flash waiting for the open transition to end, so it is seen from its start.
    private var pendingFlash: (() -> Void)?

    // MARK: Views and plumbing

    private let flow = UICollectionViewFlowLayout()
    private lazy var collectionView = UICollectionView(frame: .zero, collectionViewLayout: flow)
    private var dataSource: UICollectionViewDiffableDataSource<Int, ArticleReaderItem>!
    private let chrome = ArticleReaderChrome()
    private var listener: ListenerRegistration?
    private var bodyTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    /// Block id -> the photo viewer's page id for that picture (`viewerPageIds`).
    private var viewerPages: [String: String] = [:]
    /// Held strongly: a presented controller keeps its transitioning delegate weakly.
    private let viewerTransition = ArticleViewerTransition()

    // MARK: Protection (bughunt-1203 H1, M1)

    /// The public preview's Disable Sharing fields, when the channel's own document cannot be read
    /// (a visitor of a public channel). nil = not asked or not answered.
    private var previewProtection: ArticleReaderProtection?
    /// Owns the secure canvas: the canvas is only secure while its field exists.
    private let captureField = UITextField()
    private var captureCanvas: UIView?
    private var captureOn = false
    /// Shown in place of the article while the screen is recorded or mirrored.
    private let capturedNote = UILabel()

    /// The system's swipe-to-close only at the very top of the article.
    var allowsInteractiveClose: Bool {
        guard isViewLoaded else { return true }
        return collectionView.contentOffset.y <= 1
    }

    // MARK: Life

    /// - coverRef / coverBlurhash: the cover the opening card already drew (its photo url and
    ///   blurhash), so the hero shows that picture on its first frame instead of a flat colour
    ///   while the body loads. The post's own fields replace them once the post is read.
    init(cid: String, aid: String, card: ArticleCard?, post: Message?, conversation: Conversation?,
         actions: ArticleReaderActions, quoted: String? = nil, coverRef: String? = nil, coverBlurhash: String? = nil) {
        self.cid = cid
        self.aid = aid
        self.actions = actions
        self.card = post?.article ?? card
        var state = post.map { ArticlePostState(message: $0) } ?? ArticlePostState()
        if state.imageUrl == nil, let r = coverRef, !r.isEmpty { state.imageUrl = r }
        if state.blurhash == nil, let bh = coverBlurhash, !bh.isEmpty { state.blurhash = bh }
        self.post = state
        self.postMessage = post
        self.conversation = conversation
        self.theme = ArticleTheme(page: .paper, accent: nil)
        let q = quoted?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.quoteTarget = q.isEmpty ? nil : q
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        listener?.remove()
        bodyTask?.cancel()
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { statusLight ? .lightContent : .darkContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        accent = Self.accent(for: conversation)
        theme = ArticleReaderPrefs.shared.theme(accent: accent, traits: traitCollection)
        setUpCollection()
        // The reader is a sheet (ArticleOpener). The sheet's swipe-down follows this scroll view: a
        // drag mid-article scrolls the article, and only a pull down from the very top moves the
        // sheet. Named here so the sheet never guesses another view (a text view in a block).
        setContentScrollView(collectionView, for: .top)
        chrome.delegate = self
        chrome.frame = view.bounds
        chrome.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(chrome)
        setUpCapture()
        applyColours()
        updateChannelChrome()

        if conversation?.fariinLocked == true {
            phase = .suspended
        } else if post.deleted {
            phase = post.removedByFariin ? .removed : .deleted
        }
        rebuildHero()
        rebuildState()
        applySnapshot()

        startListening()
        if conversation == nil { loadConversation() }
        if phase == .loading, let card { loadBody(card) }

        // Edge swipe back (4.2.1): from the leading edge, the trailing one in a right-to-left layout.
        let edge = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(edgeSwiped(_:)))
        edge.edges = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? .right : .left
        view.addGestureRecognizer(edge)

        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) {
            (vc: ArticleReaderController, _: UITraitCollection) in
            vc.lookChanged()
        }
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.savePositionSoon() }
        })
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        appeared = true
        if let flash = pendingFlash {
            pendingFlash = nil
            flash()
        }
        if ArticleReaderPrefs.shared.keepAwake, idleTimerWas == nil {
            idleTimerWas = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        savePosition()
        if let was = idleTimerWas {
            UIApplication.shared.isIdleTimerDisabled = was
            idleTimerWas = nil
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil {
            listener?.remove()
            listener = nil
            bodyTask?.cancel()
            ArticleOpener.readerClosed(self)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let w = collectionView.bounds.width
        guard w > 0, abs(w - lastWidth) > 0.5 else { return }
        lastWidth = w
        rebuildHero()
        rebuildEnd()
        applySnapshot()
        if doc != nil, phase == .ready { relayout(keepAnchor: true) }
        scrolled()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        // The column and the hero depend on the safe area too: measure again on the next layout.
        lastWidth = 0
        view.setNeedsLayout()
    }

    private func setUpCollection() {
        flow.minimumLineSpacing = 0
        flow.minimumInteritemSpacing = 0
        flow.sectionInset = .zero
        collectionView.frame = view.bounds
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.alwaysBounceVertical = true
        collectionView.showsVerticalScrollIndicator = true
        collectionView.delegate = self
        collectionView.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "blank")
        collectionView.register(ArticleHeroCell.self, forCellWithReuseIdentifier: ArticleHeroCell.reuse)
        collectionView.register(ArticleBylineCell.self, forCellWithReuseIdentifier: ArticleBylineCell.reuse)
        collectionView.register(ArticleTextBlockCell.self, forCellWithReuseIdentifier: ArticleTextBlockCell.reuse)
        collectionView.register(ArticleCodeBlockCell.self, forCellWithReuseIdentifier: ArticleCodeBlockCell.reuse)
        collectionView.register(ArticleImageBlockCell.self, forCellWithReuseIdentifier: ArticleImageBlockCell.reuse)
        collectionView.register(ArticleDividerCell.self, forCellWithReuseIdentifier: ArticleDividerCell.reuse)
        collectionView.register(ArticleNoticeRowCell.self, forCellWithReuseIdentifier: ArticleNoticeRowCell.reuse)
        collectionView.register(ArticleShimmerCell.self, forCellWithReuseIdentifier: ArticleShimmerCell.reuse)
        collectionView.register(ArticleStateCell.self, forCellWithReuseIdentifier: ArticleStateCell.reuse)
        collectionView.register(ArticleEndCell.self, forCellWithReuseIdentifier: ArticleEndCell.reuse)
        view.addSubview(collectionView)
        dataSource = UICollectionViewDiffableDataSource<Int, ArticleReaderItem>(collectionView: collectionView) {
            [weak self] cv, ip, item in
            guard let self else { return cv.dequeueReusableCell(withReuseIdentifier: "blank", for: ip) }
            return self.cell(for: item, at: ip, in: cv)
        }
    }

    // MARK: Geometry

    private var column: CGFloat {
        ArticleTheme.columnWidth(for: collectionView.bounds.width, safeInsets: view.safeAreaInsets)
    }

    private var columnX: CGFloat {
        let s = view.safeAreaInsets
        let inner = collectionView.bounds.width - s.left - s.right
        return (s.left + (inner - column) / 2).rounded()
    }

    private var scale: CGFloat { max(1, traitCollection.displayScale) }

    private var heroHeight: CGFloat { (phase == .deleted || phase == .removed || phase == .suspended) ? 0 : (heroMetrics?.height ?? 0) }

    private func gap(_ i: Int) -> CGFloat {
        if i == 0 { return hasLead ? 24 : 28 }
        if i == 1, hasLead { return 28 }
        return laid[i].gapAbove
    }

    private func height(for item: ArticleReaderItem) -> CGFloat {
        switch item {
        case .hero:
            return heroMetrics?.height ?? 0
        case .byline:
            return ArticleBylineModel.height
        case .block(let key):
            guard let i = keyIndex[key], i < laid.count else { return 0 }
            return gap(i) + laid[i].layout.height
        case .cutOff:
            return 28 + ArticleMetrics.unknownRowHeight
        case .shimmer:
            return ArticleShimmerCell.height(column: column)
        case .state:
            guard let m = stateModel else { return 0 }
            return ArticleStateCell.height(m, column: column, available: collectionView.bounds.height - heroHeight)
        case .end:
            return endHeight
        }
    }

    // MARK: Snapshot

    private func items() -> [ArticleReaderItem] {
        switch phase {
        case .deleted, .removed, .suspended:
            return [.state]
        case .loading:
            return (heroModel != nil ? [.hero] : []) + [.shimmer]
        case .offline, .noAccess, .missing, .tooNew:
            return (heroModel != nil ? [.hero] : []) + [.state]
        case .ready:
            var out: [ArticleReaderItem] = heroModel != nil ? [.hero] : []
            for i in laid.indices where !laid[i].collapsed {
                if i == 0, hasLead {
                    out.append(.block(itemKeys[i]))
                    out.append(.byline)
                    continue
                }
                if i == 0 { out.append(.byline) }
                out.append(.block(itemKeys[i]))
            }
            if laid.isEmpty { out.append(.byline) }
            if doc?.cutOff == true { out.append(.cutOff) }
            out.append(.end)
            return out
        }
    }

    private func applySnapshot(reconfigure: Bool = false) {
        guard dataSource != nil else { return }
        var s = NSDiffableDataSourceSnapshot<Int, ArticleReaderItem>()
        s.appendSections([0])
        let list = items()
        s.appendItems(list)
        if reconfigure {
            let old = Set(dataSource.snapshot().itemIdentifiers)
            s.reconfigureItems(list.filter { old.contains($0) })
        }
        flow.invalidateLayout()
        dataSource.apply(s, animatingDifferences: false)
    }

    /// Redraws only these rows (their heights may have changed); other rows keep their cells,
    /// so a selection in the text is not lost when, say, a reaction count arrives.
    private func reconfigure(_ only: [ArticleReaderItem]) {
        guard dataSource != nil else { return }
        var s = dataSource.snapshot()
        let present = only.filter { s.indexOfItem($0) != nil }
        guard !present.isEmpty else { return }
        s.reconfigureItems(present)
        flow.invalidateLayout()
        dataSource.apply(s, animatingDifferences: false)
    }

    // MARK: Cells

    private func cell(for item: ArticleReaderItem, at ip: IndexPath, in cv: UICollectionView) -> UICollectionViewCell {
        switch item {
        case .hero:
            let c = cv.dequeueReusableCell(withReuseIdentifier: ArticleHeroCell.reuse, for: ip) as! ArticleHeroCell
            c.host = self
            if let m = heroModel, let met = heroMetrics { c.configure(m, metrics: met, scale: heroScale) }
            c.applyScroll(collectionView.contentOffset.y)
            return c
        case .byline:
            let c = cv.dequeueReusableCell(withReuseIdentifier: ArticleBylineCell.reuse, for: ip) as! ArticleBylineCell
            c.host = self
            c.configure(bylineModel(), columnX: columnX, column: column, theme: theme, rtl: isRTL)
            return c
        case .block(let key):
            guard let i = keyIndex[key], i < laid.count else {
                return cv.dequeueReusableCell(withReuseIdentifier: "blank", for: ip)
            }
            return blockCell(i, at: ip, in: cv)
        case .cutOff:
            let c = cv.dequeueReusableCell(withReuseIdentifier: ArticleNoticeRowCell.reuse, for: ip) as! ArticleNoticeRowCell
            c.host = self
            c.configure(text: ArticleDecor.cutOffText, showsUpdate: false,
                        rect: CGRect(x: columnX, y: 28, width: column, height: ArticleMetrics.unknownRowHeight), theme: theme)
            return c
        case .shimmer:
            let c = cv.dequeueReusableCell(withReuseIdentifier: ArticleShimmerCell.reuse, for: ip) as! ArticleShimmerCell
            c.configure(columnX: columnX, column: column, theme: theme)
            return c
        case .state:
            let c = cv.dequeueReusableCell(withReuseIdentifier: ArticleStateCell.reuse, for: ip) as! ArticleStateCell
            c.host = self
            if let m = stateModel { c.configure(m, columnX: columnX, column: column, theme: theme) }
            return c
        case .end:
            let c = cv.dequeueReusableCell(withReuseIdentifier: ArticleEndCell.reuse, for: ip) as! ArticleEndCell
            if let m = endModel { c.configure(m, actions: endActions(), columnX: columnX, column: column) }
            return c
        }
    }

    private func blockCell(_ i: Int, at ip: IndexPath, in cv: UICollectionView) -> UICollectionViewCell {
        let lb = laid[i]
        let ctx = ArticleBlockCellContext(laid: lb, gapAbove: gap(i), columnX: columnX, theme: theme)
        switch lb.block.kind {
        case .image:
            let c = cv.dequeueReusableCell(withReuseIdentifier: ArticleImageBlockCell.reuse, for: ip) as! ArticleImageBlockCell
            c.host = self
            c.configure(ctx, scale: scale)
            c.flightKey = viewerPages[lb.block.id].map { MediaOpenRects.key(.gallery, $0) } ?? ""
            return c
        case .code:
            let c = cv.dequeueReusableCell(withReuseIdentifier: ArticleCodeBlockCell.reuse, for: ip) as! ArticleCodeBlockCell
            c.host = self
            c.configure(ctx)
            return c
        case .divider:
            let c = cv.dequeueReusableCell(withReuseIdentifier: ArticleDividerCell.reuse, for: ip) as! ArticleDividerCell
            c.configure(ctx)
            return c
        case .unknown:
            let c = cv.dequeueReusableCell(withReuseIdentifier: ArticleNoticeRowCell.reuse, for: ip) as! ArticleNoticeRowCell
            c.host = self
            c.configure(text: ArticleDecor.unknownText, showsUpdate: true,
                        rect: CGRect(x: columnX, y: ctx.gapAbove, width: column, height: ArticleMetrics.unknownRowHeight),
                        theme: theme)
            return c
        default:
            let c = cv.dequeueReusableCell(withReuseIdentifier: ArticleTextBlockCell.reuse, for: ip) as! ArticleTextBlockCell
            c.host = self
            c.configure(ctx, listLabel: listLabels[lb.block.id])
            return c
        }
    }

    // MARK: Models

    private static func accent(for conv: Conversation?) -> UIColor {
        guard let conv, let c = AvatarPalette.gradient(for: conv.title).first else { return ArticleColor.fariinAccent }
        return UIColor(c)
    }

    private var channelName: String {
        let t = conversation?.title ?? ""
        return t.isEmpty ? "Channel" : t
    }

    private var isRTL: Bool { (doc?.dir ?? card?.dir) == .rtl }

    private var heroScale: CGFloat { min(theme.scale, 1.3) }

    private func rebuildHero() {
        guard let title = doc?.title ?? card?.title else {
            heroModel = nil
            heroMetrics = nil
            return
        }
        let hasCover = doc.map { $0.cover != nil } ?? (card?.hasCover ?? false)
        let ref = hasCover ? (doc?.cover?.k ?? post.imageUrl) : nil
        let subtitle: String? = {
            if let d = doc { return d.sumAuto || d.sum.isEmpty ? nil : d.sum }
            let s = card?.sum ?? ""
            return s.isEmpty ? nil : s
        }()
        let tint = ArticleColor.hex(doc?.cover?.tint ?? card?.coverTint)
        let heroColor: UIColor = (ref != nil) ? (tint ?? theme.palette.page) : accent
        let focus = doc?.cover?.focus
            ?? CGPoint(x: card?.coverFocusX ?? 0.5, y: card?.coverFocusY ?? 0.5)
        let size = doc?.cover.map { CGSize(width: $0.w, height: $0.h) } ?? CGSize(width: 1, height: 1)
        let m = ArticleHeroModel(eyebrow: channelName, title: title, subtitle: subtitle, rtl: isRTL, coverRef: ref,
                                 coverBlurhash: doc?.cover?.bh ?? post.blurhash, coverSize: size, focus: focus,
                                 heroColor: heroColor)
        heroModel = m
        let w = collectionView.bounds.width > 0 ? collectionView.bounds.width : view.bounds.width
        heroMetrics = m.metrics(width: w, screen: view.bounds.height, safeTop: view.safeAreaInsets.top, scale: heroScale)
    }

    private func rebuildState() {
        let name = channelName
        switch phase {
        case .loading, .ready:
            stateModel = nil
        case .offline:
            stateModel = ArticleStateModel(text: "Connect to the internet to read this article.", button: "Try again",
                                           action: .retry, fullScreen: false)
        case .noAccess:
            if followState == "requested" {
                stateModel = ArticleStateModel(text: "Your request to follow \(name) was sent.", button: nil,
                                               action: .none, fullScreen: false)
            } else {
                stateModel = ArticleStateModel(text: "Follow \(name) to read this article.", button: "Follow",
                                               action: .follow, fullScreen: false)
            }
        case .missing:
            stateModel = ArticleStateModel(text: "This article couldn't be opened.",
                                           button: actions.report != nil ? "Report" : nil, action: .report, fullScreen: false)
        case .tooNew:
            stateModel = ArticleStateModel(text: "Update Fariin to read this article.", button: "Update",
                                           action: .update, fullScreen: false)
        case .deleted:
            stateModel = ArticleStateModel(text: "This article was deleted.", button: "Back", action: .back, fullScreen: true)
        case .removed:
            stateModel = ArticleStateModel(text: "This article is no longer available.", button: "Back", action: .back,
                                           fullScreen: true)
        case .suspended:
            stateModel = ArticleStateModel(text: "This channel can't be viewed right now.", button: "Back", action: .back,
                                           fullScreen: true)
        }
    }

    private var me: String { AuthService.shared.uid ?? "" }

    /// Any follow, a News-only one included (newsfeed SPEC 6.8): a light follower reads and reacts as
    /// a follower, not as a guest. `follows` means "in Chats" and would drop them while News is on.
    private var iFollow: Bool {
        ChannelFollows.shared.entry(cid) != nil || (conversation?.users.contains(me) ?? false)
    }

    private var iRunIt: Bool {
        guard let c = conversation else { return false }
        return c.isOwner(me) || c.isAdmin(me)
    }

    private var isAuthor: Bool { !me.isEmpty && (post.authorId == me || doc?.by == me) }

    private var canEdit: Bool {
        guard actions.edit != nil, ArticleFeature.editsOn, let c = conversation, c.users.contains(me) else { return false }
        return isAuthor || c.isOwner(me)
    }

    private var canDelete: Bool {
        guard let c = conversation, c.users.contains(me) else { return false }
        return isAuthor || c.adminCan(me, .deleteMessages)
    }

    private var repliesShown: Bool {
        guard actions.openComments != nil else { return false }
        return !(post.repliesOff ?? (conversation?.repliesOff ?? false))
    }

    private func bylineModel() -> ArticleBylineModel {
        var parts: [String] = []
        if let d = doc?.publishedAt ?? post.createdAt {
            let sameYear = Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year)
            parts.append(sameYear ? d.formatted(.dateTime.day().month(.abbreviated))
                                  : d.formatted(.dateTime.day().month(.abbreviated).year()))
        }
        let mins = doc?.stats?.mins ?? card?.mins ?? 1
        parts.append("\(mins) min read")
        if doc?.editedAt != nil || card?.editedAt != nil || post.edited { parts.append("Edited") }
        if bodyStale { parts.append("Offline") }
        return ArticleBylineModel(name: channelName, photoUrl: conversation?.avatarUrl,
                                  verified: conversation?.groupVerified == true,
                                  meta: parts.joined(separator: " \u{00B7} "),
                                  showsFollow: !iFollow && conversation?.isChannel != false,
                                  followLabel: followState == "requested" ? "Requested" : "Follow")
    }

    private func rebuildEnd() {
        guard phase == .ready, collectionView.bounds.width > 0 else {
            endModel = nil
            endHeight = 0
            return
        }
        let dark = theme.page.isDark
        let page = theme.palette.page
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        page.getRed(&r, green: &g, blue: &b, alpha: &a)
        let panel = dark ? page : UIColor(red: r * 0.96, green: g * 0.96, blue: b * 0.96, alpha: 1)
        let conv = conversation
        let reactionsOn = conv.map { $0.isChannel && $0.reactMode != "off" } ?? false
        let canReact = reactionsOn && (iFollow || conv?.isPublic == true)
        let offer: [String] = {
            guard let conv else { return [] }
            if conv.reactMode == "some" { return conv.reactList.filter { !CustomReaction.isCustom($0) } }
            return ReactionRecents.quickBar(count: 6)
        }()
        let m = ArticleEndModel(cid: cid, aid: aid, page: page, text: theme.palette.text, secondary: theme.palette.secondary,
                                accent: theme.accent, panel: panel, panelBorder: dark, dark: dark,
                                channelName: channelName, photoUrl: conv?.avatarUrl, followers: conv?.followerCount ?? 0,
                                showsFollow: !iFollow, followLabel: followState == "requested" ? "Requested" : "Follow",
                                reactionsOn: reactionsOn, canReact: canReact, postCounts: post.reactionCounts, offer: offer,
                                comments: repliesShown ? post.replyCount : nil, protected: readerProtected,
                                more: moreFromChannel, showsReport: actions.report != nil && !iRunIt,
                                bottomInset: ArticleReaderChrome.bottomClearance(safeBottom: view.safeAreaInsets.bottom))
        guard m != endModel else { return }
        endModel = m
        endHeight = ArticleEndCell.height(m, column: column)
    }

    private func endActions() -> ArticleEndActions {
        ArticleEndActions(
            follow: { [weak self] in self?.follow() },
            react: { [weak self] e in self?.react(e) },
            comments: { [weak self] in self?.openComments() },
            share: { [weak self] in self?.share() },
            copyLink: { [weak self] in self?.copyLink() },
            openMore: { [weak self] item in self?.openOther(item) },
            report: { [weak self] in self?.report() },
            openChannel: { [weak self] in self?.readerOpenChannel() })
    }

    // MARK: Loading

    private func startListening() {
        let ref = FirestoreHub.db.collection("conversations").document(cid).collection("messages").document(aid)
        listener = ref.addSnapshotListener { [weak self] snap, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let error {
                    self.cardFailed(error)
                    return
                }
                guard let snap else { return }
                // A cached "missing" before the server has answered says nothing yet.
                if !snap.exists, snap.metadata.isFromCache { return }
                var s = snap.exists ? ArticlePostState(data: snap.data() ?? [:]) : ArticlePostState()
                s.exists = snap.exists
                self.postChanged(s)
            }
        }
    }

    private func cardFailed(_ error: Error) {
        let ns = error as NSError
        guard ns.domain == FirestoreErrorDomain, ns.code == FirestoreErrorCode.permissionDenied.rawValue else { return }
        // Not allowed to see the post (a private channel's forward): the body is not allowed either.
        if phase == .loading, card == nil {
            phase = .noAccess
            refresh()
        }
    }

    private func postChanged(_ s: ArticlePostState) {
        let before = post
        post = s
        if !s.exists || s.deleted {
            showGone(removed: s.removedByFariin)
            return
        }
        if let c = s.card {
            let first = card == nil
            card = c
            if first {
                rebuildHero()
                if phase == .loading, bodyTask == nil { loadBody(c) }
                refresh()
            }
            if phase == .ready, c.rev > openRev { chrome.setUpdateShown(true) }
        }
        // The cover arrived (or changed) with the post: the hero was drawn from the card's seed or
        // as a flat colour, so draw it again with the post's own picture.
        if s.imageUrl != before.imageUrl || s.blurhash != before.blurhash {
            rebuildHero()
            reconfigure([.hero])
        }
        if s.reactionCounts != before.reactionCounts || s.replyCount != before.replyCount
            || s.repliesOff != before.repliesOff {
            rebuildEnd()
            reconfigure([.end])
        }
        if s.edited != before.edited { reconfigure([.byline]) }
    }

    private func showGone(removed: Bool) {
        bodyTask?.cancel()
        bodyTask = nil
        doc = nil
        laid = []
        phase = removed ? .removed : .deleted
        chrome.setUpdateShown(false)
        chrome.hideMinutes()
        DiagLog.add("ARTICLE# reader gone cid=\(cid.suffix(5)) aid=\(aid.suffix(5)) removed=\(removed)")
        refresh()
        collectionView.setContentOffset(.zero, animated: false)
    }

    private func loadConversation() {
        Task { [weak self] in
            guard let self else { return }
            let ref = FirestoreHub.db.collection("conversations").document(self.cid)
            let snap: DocumentSnapshot
            do {
                snap = try await ref.getDocument()
            } catch {
                // Not readable by a visitor of a public channel (not a member, not a follower): the
                // public preview carries the same switches. Offline or anything else: nothing is
                // known, and the reader stays protected until it is (bughunt-1203 M1).
                let ns = error as NSError
                if ns.domain == FirestoreErrorDomain, ns.code == FirestoreErrorCode.permissionDenied.rawValue {
                    await self.loadPreviewProtection()
                }
                return
            }
            guard snap.exists, let data = snap.data() else { return }
            let conv = Conversation(id: snap.documentID, data: data)
            guard self.conversation == nil else { return }
            self.conversation = conv
            self.applyCaptureProtection()
            self.accent = Self.accent(for: conv)
            if conv.fariinLocked, self.phase != .deleted, self.phase != .removed {
                self.bodyTask?.cancel()
                self.phase = .suspended
            }
            self.lookChanged()
            self.updateChannelChrome()
        }
    }

    private func loadBody(_ card: ArticleCard) {
        bodyTask?.cancel()
        let cid = cid, aid = aid
        bodyTask = Task { [weak self] in
            do {
                let r = try await ArticleService.fetchBody(cid: cid, aid: aid, card: card)
                guard let self, !Task.isCancelled else { return }
                self.bodyLoaded(r, card: card)
            } catch {
                guard let self, !Task.isCancelled else { return }
                await self.bodyFailed(ArticleError(error))
            }
        }
    }

    private func bodyLoaded(_ r: ArticleBodyResult, card: ArticleCard) {
        bodyTask = nil
        guard !post.deleted, phase != .suspended else { return }
        if r.doc.needsNewerApp || card.isNewerContract && r.doc.blocks.isEmpty {
            phase = .tooNew
            refresh()
            return
        }
        let keepAnchor = phase == .ready
        doc = r.doc
        docWords = nil
        openRev = r.doc.rev ?? card.rev
        bodyStale = r.stale
        phase = .ready
        listLabels = ArticleNumbering.labels(r.doc.blocks)
        rebuildHero()
        chrome.setTitle(r.doc.title)
        chrome.setContentsAvailable(headings().count >= 3)
        chrome.setUpdateShown((self.card?.rev ?? card.rev) > openRev)
        relayout(keepAnchor: keepAnchor)
        loadMore()
    }

    private func bodyFailed(_ e: ArticleError) async {
        bodyTask = nil
        if post.deleted || phase == .deleted || phase == .removed {
            showGone(removed: post.removedByFariin)
            return
        }
        if e.offline {
            phase = .offline
        } else if e.reason == .noAccess {
            phase = .noAccess
        } else if e.reason == .gone {
            // The body is missing: the card decides (deleted, removed, or a real fault).
            let ref = FirestoreHub.db.collection("conversations").document(cid).collection("messages").document(aid)
            if let snap = try? await ref.getDocument(source: .server) {
                if !snap.exists {
                    showGone(removed: false)
                    return
                }
                let s = ArticlePostState(data: snap.data() ?? [:])
                if s.deleted {
                    showGone(removed: s.removedByFariin)
                    return
                }
            }
            phase = .missing
            DiagLog.add("ARTICLE# body missing cid=\(cid.suffix(5)) aid=\(aid.suffix(5)) rev=\(card?.rev ?? 0)")
        } else {
            phase = .missing
            DiagLog.add("ARTICLE# body failed cid=\(cid.suffix(5)) aid=\(aid.suffix(5)) \(e.reasonCode ?? "-")")
        }
        refresh()
    }

    private func loadMore() {
        guard !moreLoaded else { return }
        moreLoaded = true
        Task { [weak self] in
            guard let self else { return }
            let list = (try? await ArticleService.list(cid: self.cid, limit: 4)) ?? []
            self.moreFromChannel = Array(list.filter { $0.aid != self.aid }.prefix(3))
            guard !self.moreFromChannel.isEmpty else { return }
            self.rebuildEnd()
            self.reconfigure([.end])
        }
    }

    /// Everything that depends on the phase, again.
    private func refresh() {
        rebuildHero()
        rebuildState()
        rebuildEnd()
        applySnapshot(reconfigure: true)
        scrolled()
    }

    // MARK: Layout of the body

    private func relayout(keepAnchor: Bool) {
        guard let doc, collectionView.bounds.width > 0 else {
            if doc != nil { applySnapshot() }
            return
        }
        let width = collectionView.bounds.width
        let column = self.column
        let theme = self.theme
        let scale = self.scale
        let anchor = keepAnchor ? currentAnchor() : nil
        layoutGeneration += 1
        let generation = layoutGeneration
        let key = "reader|" + ArticleLayoutCache.key(aid: aid, rev: doc.rev ?? 0, column: column, page: width, theme: theme)
        if let cached = ArticleLayoutCache.shared.get(key), cached.count == doc.blocks.count {
            install(cached, anchor: anchor, partial: false)
            return
        }
        // The first screen now, the rest off the main thread.
        if laid.isEmpty {
            let first = ArticleReaderLayout.build(doc, prefix: 10, column: column, page: width, theme: theme, scale: scale)
            install(first, anchor: nil, partial: first.count < doc.blocks.count)
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let full = ArticleReaderLayout.build(doc, prefix: nil, column: column, page: width, theme: theme, scale: scale)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // Only the newest build is kept: a late one must not overwrite a newer layout.
                    guard let self, generation == self.layoutGeneration, self.doc == doc else { return }
                    ArticleLayoutCache.shared.put(key, full)
                    self.install(full, anchor: anchor, partial: false)
                }
            }
        }
    }

    private func install(_ new: [ArticleLaidBlock], anchor: (key: ArticleReaderItem, offset: CGFloat)?, partial: Bool) {
        laid = new
        hasLead = new.first.map { ArticleReaderLayout.isLead($0.block) } ?? false
        var keys: [String] = []
        var index: [String: Int] = [:]
        var firstKey: [String: String] = [:]
        keys.reserveCapacity(new.count)
        for (i, lb) in new.enumerated() {
            // A body is checked for unique ids on write; a broken one still must not crash the list.
            var k = lb.block.id
            if index[k] != nil { k = "\(lb.block.id)#\(i)" }
            keys.append(k)
            index[k] = i
            if firstKey[lb.block.id] == nil { firstKey[lb.block.id] = k }
        }
        itemKeys = keys
        keyIndex = index
        blockKey = firstKey
        viewerPages = doc.map { Self.viewerPageIds($0, aid: aid) } ?? [:]
        if let doc {
            if docWords == nil { docWords = ArticleReaderLayout.words(doc.blocks) }
            var before: [Int] = []
            before.reserveCapacity(new.count)
            var sum = 0
            for i in new.indices {
                before.append(sum)
                sum += (docWords?.indices.contains(i) == true) ? docWords![i] : 0
            }
            wordsBefore = before
            totalWords = (docWords ?? []).reduce(0, +)
        }
        rebuildEnd()
        rebuildState()
        applySnapshot(reconfigure: true)
        collectionView.layoutIfNeeded()
        if let anchor {
            restore(anchor)
        } else if !partial, quoteTarget != nil {
            // Opened on a quote: the quoted part, not the saved place.
            restoredPosition = true
            landOnQuote()
        } else if !partial, !restoredPosition {
            restorePosition()
        }
        scrolled()
    }

    // MARK: The quoted part (SPEC 11.7, quote flow step 12)

    /// Opens this reader at `quote` (an open reader asked again for the same article from a quote).
    func land(on quote: String) {
        let q = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        quoteTarget = q
        // Already laid out in full: land now. Otherwise the full layout lands on it.
        if phase == .ready, let doc, laid.count == doc.blocks.count { landOnQuote() }
    }

    /// Scrolls the quoted words to a third of the way down the screen, paints them in the hero
    /// colour at 22% for 2 s and shows "Quoted part · N min left". Not found (the article was
    /// edited, or the quote held only the sender's words): the saved place, as any other open.
    private func landOnQuote() {
        guard let quote = quoteTarget else { return }
        quoteTarget = nil
        let texts = laid.map { $0.collapsed ? "" : ($0.layout.text?.string ?? "") }
        guard let hit = ArticleQuoteFinder.find(quote, in: texts), hit.index < itemKeys.count,
              let ip = dataSource.indexPath(for: .block(itemKeys[hit.index])),
              let f = collectionView.layoutAttributesForItem(at: ip)?.frame else {
            DiagLog.add("ARTICLE# quote not found aid=\(aid.suffix(5))")
            restorePosition()
            return
        }
        let maxY = max(0, collectionView.contentSize.height - collectionView.bounds.height)
        let lead = (collectionView.bounds.height * 0.32).rounded()
        let go: (CGFloat) -> Void = { [weak self] y in
            guard let self else { return }
            self.collectionView.setContentOffset(CGPoint(x: 0, y: min(max(0, y), maxY)), animated: false)
            self.collectionView.layoutIfNeeded()
        }
        go(f.minY + gap(hit.index) - lead)
        let tint = (heroModel?.heroColor ?? accent).withAlphaComponent(0.22)
        let cell = collectionView.cellForItem(at: ip) as? ArticleTextBlockCell
        if let cell, let first = cell.quoteRects(hit.range).first {
            go(cell.convert(first, to: collectionView).minY - lead)
        }
        scrolled()
        DiagLog.add("ARTICLE# quote landed aid=\(aid.suffix(5)) block=\(hit.index)")
        let flash: () -> Void = { [weak self, weak cell] in
            guard let self else { return }
            // The row may have been redrawn into another cell while the transition ran.
            let live = (self.collectionView.cellForItem(at: ip) as? ArticleTextBlockCell) ?? cell
            live?.flashQuote(hit.range, color: tint)
            let mins = self.minutesText()
            let text = (mins == nil || mins == "Finished") ? "Quoted part" : "Quoted part \u{00B7} \(mins!)"
            self.chrome.showHeld(text, seconds: 2.5)
        }
        if appeared { flash() } else { pendingFlash = flash }
    }

    // MARK: Look

    private func lookChanged() {
        let anchor = currentAnchor()
        theme = ArticleReaderPrefs.shared.theme(accent: accent, traits: traitCollection)
        applyColours()
        updateChannelChrome()
        rebuildHero()
        rebuildState()
        if doc != nil, phase == .ready {
            relayout(keepAnchor: true)
        } else {
            rebuildEnd()
            applySnapshot(reconfigure: true)
            if let anchor { restore(anchor) }
        }
    }

    private func applyColours() {
        let page = theme.palette.page
        view.backgroundColor = page
        collectionView.backgroundColor = page
        let style: UIUserInterfaceStyle = theme.page.isDark ? .dark : .light
        collectionView.overrideUserInterfaceStyle = style
        chrome.overrideUserInterfaceStyle = style
        chrome.ring.trackColor = theme.palette.hairline
        chrome.smallRing.trackColor = theme.palette.hairline
    }

    private func updateChannelChrome() {
        chrome.setChannel(name: channelName, accent: theme.accent)
        if let t = doc?.title ?? card?.title { chrome.setTitle(t) }
        let url = conversation?.avatarUrl
        chrome.setAvatar(ProfilePhotoLoader.shared.cachedAvatar(url))
        if let url, !url.isEmpty, ProfilePhotoLoader.shared.cachedAvatar(url) == nil {
            Task { [weak self] in
                let img = await ProfilePhotoLoader.shared.avatar(url)
                self?.chrome.setAvatar(img)
            }
        }
    }

    // MARK: Scroll: chrome, ring, minutes, position

    private func scrolled(userDriven: Bool = false) {
        let y = collectionView.contentOffset.y
        if let hero = collectionView.visibleCells.compactMap({ $0 as? ArticleHeroCell }).first { hero.applyScroll(y) }

        let safeTop = view.safeAreaInsets.top
        let capsuleBottom = ArticleReaderChrome.barBottom(safeTop: safeTop)
        let heroH = heroHeight
        let reveal: CGFloat
        if phase == .ready || phase == .loading {
            reveal = heroH > 0 ? (y - (heroH - capsuleBottom - 80)) / 80 : (y > 4 ? 1 : 0)
        } else {
            reveal = 0
        }
        chrome.setReveal(reveal, titleProgress: (y - heroH) / 120)

        // Slides away reading down (24 pt), back on a small scroll up (12 pt) or at the end.
        let dy = y - lastScrollY
        lastScrollY = y
        let maxY = max(0, collectionView.contentSize.height - collectionView.bounds.height)
        if reveal < 1 || y >= maxY - 4 {
            downTravel = 0
            upTravel = 0
            chrome.setTucked(false)
        } else if userDriven {
            if dy > 0 {
                downTravel += dy
                upTravel = 0
                if downTravel > 24 { chrome.setTucked(true) }
            } else if dy < 0 {
                upTravel -= dy
                downTravel = 0
                if upTravel > 12 { chrome.setTucked(false) }
            }
        }

        // Progress, and one soft tap at 100%.
        let p = progress()
        chrome.setProgress(p)
        if p >= 0.999, phase == .ready, !finished {
            finished = true
            Haptics.impact(.soft)
        }

        if userDriven, phase == .ready, y > heroH * 0.5, let text = minutesText() {
            chrome.showMinutes(text)
        } else if userDriven, endVisible {
            chrome.hideMinutes()
        }

        // The bar text over the hero: light over a dark cover, the page's own once it has gone.
        let light: Bool
        if let m = heroModel, y < heroH - capsuleBottom { light = !m.isLight } else { light = theme.page.isDark }
        if light != statusLight {
            statusLight = light
            setNeedsStatusBarAppearanceUpdate()
        }

        if userDriven, Date().timeIntervalSince(lastSaveAt) > 5 { savePositionSoon() }
    }

    private func progress() -> CGFloat {
        let h = collectionView.contentSize.height
        let header = heroHeight
        guard phase == .ready, h - header > 1 else { return 0 }
        let p = (collectionView.contentOffset.y + collectionView.bounds.height - header) / (h - header)
        return min(max(p, 0), 1)
    }

    private var endVisible: Bool {
        guard let ip = dataSource.indexPath(for: .end) else { return false }
        return collectionView.indexPathsForVisibleItems.contains(ip)
    }

    /// The laid index of the first block whose bottom is below the top of the screen.
    private func topBlockIndex() -> Int? {
        let top = collectionView.contentOffset.y + view.safeAreaInsets.top
        var best: (Int, CGFloat)?
        for ip in collectionView.indexPathsForVisibleItems {
            guard case .block(let key)? = dataSource.itemIdentifier(for: ip), let i = keyIndex[key],
                  let f = collectionView.layoutAttributesForItem(at: ip)?.frame, f.maxY > top else { continue }
            if best == nil || f.minY < best!.1 { best = (i, f.minY) }
        }
        return best?.0
    }

    private func minutesText() -> String? {
        if endVisible || progress() >= 0.999 { return "Finished" }
        guard let i = topBlockIndex(), i < wordsBefore.count else { return nil }
        let left = max(0, totalWords - wordsBefore[i])
        let mins = max(1, Int((Double(left) / 200).rounded(.up)))
        return "\(mins) min left"
    }

    /// The row at the top of the screen and how far into it.
    private func currentAnchor() -> (key: ArticleReaderItem, offset: CGFloat)? {
        let y = collectionView.contentOffset.y
        guard y > 1 else { return nil }
        var best: (ArticleReaderItem, CGRect)?
        for ip in collectionView.indexPathsForVisibleItems {
            guard let item = dataSource.itemIdentifier(for: ip),
                  let f = collectionView.layoutAttributesForItem(at: ip)?.frame, f.maxY > y else { continue }
            if best == nil || f.minY < best!.1.minY { best = (item, f) }
        }
        guard let found = best else { return nil }
        return (found.0, y - found.1.minY)
    }

    private func restore(_ anchor: (key: ArticleReaderItem, offset: CGFloat)) {
        guard let ip = dataSource.indexPath(for: anchor.key),
              let f = collectionView.layoutAttributesForItem(at: ip)?.frame else { return }
        let maxY = max(0, collectionView.contentSize.height - collectionView.bounds.height)
        let y = min(max(0, f.minY + min(anchor.offset, f.height)), maxY)
        collectionView.setContentOffset(CGPoint(x: 0, y: y), animated: false)
    }

    private func savePositionSoon() {
        lastSaveAt = Date()
        DispatchQueue.main.async { [weak self] in self?.savePosition() }
    }

    private func savePosition() {
        guard phase == .ready, let doc else { return }
        let p = progress()
        var blockId = laid.first?.block.id ?? ""
        var offset = 0
        if let a = currentAnchor(), case .block(let key) = a.key, let i = keyIndex[key] {
            blockId = laid[i].block.id
            offset = Int(a.offset.rounded())
        }
        guard !blockId.isEmpty else { return }
        ArticlePositions.shared.save(ArticlePosition(aid: aid, rev: doc.rev ?? openRev, blockId: blockId,
                                                     offset: offset, pct: Double(p), at: Date()))
    }

    private func restorePosition() {
        restoredPosition = true
        guard let p = ArticlePositions.shared.position(aid), p.pct < 0.96 else { return }
        let maxY = max(0, collectionView.contentSize.height - collectionView.bounds.height)
        var y: CGFloat?
        if let key = blockKey[p.blockId], let ip = dataSource.indexPath(for: .block(key)),
           let f = collectionView.layoutAttributesForItem(at: ip)?.frame {
            y = f.minY + min(CGFloat(p.offset), f.height)
        } else if p.pct > 0 {
            // The block went in an edit: the share read.
            let header = heroHeight
            y = header + CGFloat(p.pct) * (collectionView.contentSize.height - header) - collectionView.bounds.height
        }
        guard let target = y, target > 1 else { return }
        collectionView.setContentOffset(CGPoint(x: 0, y: min(max(0, target), maxY)), animated: false)
        if Date().timeIntervalSince(p.at) > 3600, p.pct >= 0.05 { chrome.showResume() }
    }

    // MARK: Closing

    @objc private func edgeSwiped(_ g: UIScreenEdgePanGestureRecognizer) {
        guard g.state == .ended else { return }
        let t = g.translation(in: view).x
        let v = g.velocity(in: view).x
        let rtl = g.edges == .right
        if (rtl ? -t : t) > 80 || (rtl ? -v : v) > 600 { close() }
    }

    func close() {
        guard !closing else { return }
        closing = true
        savePosition()
        dismiss(animated: true)
    }

    /// Closes every reader, then runs something the channel screen has to present.
    private func closeThen(_ work: @escaping @MainActor () -> Void) {
        savePosition()
        ArticleOpener.closeAll(then: work)
    }

    // MARK: Actions

    private var postLink: String {
        if let conv = conversation, conv.isChannel {
            var m = postMessage ?? Message(id: aid, data: ["authorId": post.authorId], cid: cid, crypto: Crypto.shared)
            if m.postSeq == nil { m.postSeq = post.postSeq }
            if let link = ChannelPostLink.link(conv, post: m) { return link }
        }
        return "\(KulanApp.linkHost)/c/\(cid)/\(aid)"
    }

    private static let protectedLine = "This channel doesn't allow sharing"

    private func share() {
        guard !readerProtected else { chrome.showToast(Self.protectedLine); return }
        if let s = actions.share {
            let c = cid, a = aid, ch = conversation
            closeThen { s(c, a, ch) }
            return
        }
        presentShare([Self.shareItem(postLink)], from: chrome.moreButton)
    }

    private func copyLink() {
        guard !readerProtected else { chrome.showToast(Self.protectedLine); return }
        UIPasteboard.general.string = postLink
        Haptics.impact(.light)
        chrome.showToast("Link copied")
    }

    private func openComments() {
        if AppFeature.refused(.channelComments) { return }   // panel switch (owner 2026-12-04)
        guard let open = actions.openComments else { return }
        let c = cid, a = aid
        closeThen { open(c, a) }
    }

    private func report() {
        guard let r = actions.report else { return }
        let c = cid, a = aid
        closeThen { r(c, a) }
    }

    private func edit() {
        guard let e = actions.edit else { return }
        let c = cid, a = aid
        closeThen { e(c, a) }
    }

    private func confirmDelete() {
        GlassConfirmDoor.show(title: "Delete this article?",
                              message: "It will be deleted for everyone in the channel.",
                              confirm: "Delete") { [weak self] in
            self?.deleteArticle()
        }
    }

    private func deleteArticle() {
        let op = deleteOpId ?? ArticleService.newOpId()
        deleteOpId = op
        let c = cid, a = aid
        Task { [weak self] in
            do {
                try await ArticleService.delete(cid: c, aid: a, opId: op)
                guard let self else { return }
                self.deleteOpId = nil
                ArticlePositions.shared.remove(a)
                self.showGone(removed: false)
            } catch {
                self?.chrome.showToast(ArticleError(error).text)
            }
        }
    }

    private func follow() {
        guard followState != "requested" else { return }
        let c = cid
        Haptics.impact(.light)
        Task { [weak self] in
            do {
                let status = try await ChannelService.follow(cid: c)
                guard let self else { return }
                self.followState = status
                if status != "requested", self.phase == .noAccess, let card = self.card {
                    self.phase = .loading
                    self.loadBody(card)
                }
                self.refresh()
            } catch {
                self?.chrome.showToast("Couldn't follow. Try again.")
            }
        }
    }

    private func react(_ emoji: String) {
        let follows = ChannelFollows.shared
        let mine = follows.myReaction(cid, aid)
        let pick: String? = mine == emoji ? nil : emoji
        if let pick { ReactionRecents.add(pick) }
        Haptics.impact(.light)
        follows.react(cid: cid, mid: aid, emoji: pick) { [weak self] _ in
            self?.chrome.showToast("Couldn't react. Try again.")
        }
    }

    private func openOther(_ item: ArticleListItem) {
        ArticleOpener.open(cid: cid, aid: item.aid, from: nil, card: nil, conversation: conversation, actions: actions)
    }

    /// A link shares as a URL (so the share sheet offers its preview), anything else as text.
    private static func shareItem(_ s: String) -> Any {
        if let u = URL(string: s) { return u }
        return s
    }

    private func presentShare(_ items: [Any], from source: UIView?) {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        vc.popoverPresentationController?.sourceView = source ?? view
        present(vc, animated: true)
    }

    private func headings() -> [(id: String, text: String)] {
        (doc?.blocks ?? []).compactMap { b in
            if case .heading = b.kind, !b.text.isEmpty { return (b.id, b.text) }
            return nil
        }
    }

    private func scroll(toBlock id: String) {
        guard let key = blockKey[id], let ip = dataSource.indexPath(for: .block(key)),
              let f = collectionView.layoutAttributesForItem(at: ip)?.frame, let i = keyIndex[key] else { return }
        let maxY = max(0, collectionView.contentSize.height - collectionView.bounds.height)
        let y = f.minY + gap(i) - (ArticleReaderChrome.barTop(safeTop: view.safeAreaInsets.top) + 8)
        collectionView.setContentOffset(CGPoint(x: 0, y: min(max(0, y), maxY)), animated: !UIAccessibility.isReduceMotionEnabled)
    }

    private func reloadNewVersion() {
        guard let card else { return }
        chrome.setUpdateShown(false)
        loadBody(card)
    }
}

// MARK: - Scrolling

extension ArticleReaderController: UICollectionViewDelegateFlowLayout {
    func collectionView(_ collectionView: UICollectionView, layout: UICollectionViewLayout,
                        sizeForItemAt indexPath: IndexPath) -> CGSize {
        guard let item = dataSource.itemIdentifier(for: indexPath) else { return .zero }
        return CGSize(width: collectionView.bounds.width, height: max(0, height(for: item)))
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        scrolled(userDriven: scrollView.isTracking || scrollView.isDecelerating)
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        // Pulled past 120 pt at the top: the stretch becomes the close (4.2.1, R46).
        if scrollView.contentOffset.y < -120 { close() }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { stopped() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { stopped() }

    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        chrome.setTucked(false)
        return true
    }

    private func stopped() {
        chrome.scrollStopped()
        savePositionSoon()
    }
}

// MARK: - Chrome

extension ArticleReaderController: ArticleReaderChromeDelegate, UIPopoverPresentationControllerDelegate {
    func chromeClose() { close() }

    func chromeScrollToTop() {
        chrome.setTucked(false)
        collectionView.setContentOffset(.zero, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    func chromeShowContents() {
        let list = headings()
        guard list.count >= 3 else { return }
        let sheet = ArticleContentsSheet(items: list.map { ArticleContentsSheet.Item(id: $0.id, text: $0.text) },
                                         accent: Color(uiColor: theme.accent)) { [weak self] id in
            self?.dismiss(animated: true) { self?.scroll(toBlock: id) }
        }
        let host = UIHostingController(rootView: sheet)
        host.view.backgroundColor = .clear
        host.modalPresentationStyle = .popover
        host.preferredContentSize = CGSize(width: 320, height: min(CGFloat(list.count) * 48 + 64, 420))
        host.popoverPresentationController?.sourceView = chrome
        // The capsule is at the bottom now: the list opens upward from its top edge.
        let capsuleTop = view.bounds.height - ArticleReaderChrome.bottomClearance(safeBottom: view.safeAreaInsets.bottom)
        host.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: capsuleTop, width: 1, height: 1)
        host.popoverPresentationController?.permittedArrowDirections = .down
        host.popoverPresentationController?.delegate = self
        host.overrideUserInterfaceStyle = theme.page.isDark ? .dark : .light
        present(host, animated: true)
    }

    func chromeShowSettings(from source: UIView) {
        let settings = ArticleReaderSettingsView(accent: accent) { [weak self] in self?.prefsChanged() }
        let host = UIHostingController(rootView: settings)
        host.view.backgroundColor = .clear
        host.modalPresentationStyle = .popover
        host.preferredContentSize = CGSize(width: 300, height: ArticleReaderSettingsView.height)
        host.popoverPresentationController?.sourceView = source
        host.popoverPresentationController?.sourceRect = source.bounds
        host.popoverPresentationController?.permittedArrowDirections = .down
        host.popoverPresentationController?.delegate = self
        present(host, animated: true)
    }

    func adaptivePresentationStyle(for controller: UIPresentationController,
                                   traitCollection: UITraitCollection) -> UIModalPresentationStyle { .none }

    /// The Aa settings changed something: the new look with the block at the top kept in place.
    private func prefsChanged() {
        let keep = ArticleReaderPrefs.shared.keepAwake
        if keep, idleTimerWas == nil {
            idleTimerWas = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
        } else if !keep, let was = idleTimerWas {
            UIApplication.shared.isIdleTimerDisabled = was
            idleTimerWas = nil
        }
        let next = ArticleReaderPrefs.shared.theme(accent: accent, traits: traitCollection)
        guard next.cacheKey != theme.cacheKey else { return }
        if UIAccessibility.isReduceMotionEnabled {
            lookChanged()
        } else {
            UIView.transition(with: view, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                self.lookChanged()
            }
        }
    }

    func chromeMoreMenu() -> UIMenu {
        let protected = readerProtected
        var top: [UIMenuElement] = []
        let share = UIAction(title: "Share", image: ArticleIcons.image("ic_share_up_line", system: "square.and.arrow.up"),
                             attributes: protected ? [.disabled] : []) { [weak self] _ in self?.share() }
        let copy = UIAction(title: "Copy link", image: ArticleIcons.image("ic_link_copy", system: "link"),
                            attributes: protected ? [.disabled] : []) { [weak self] _ in self?.copyLink() }
        if protected {
            share.subtitle = Self.protectedLine
            copy.subtitle = Self.protectedLine
        }
        top.append(share)
        top.append(copy)
        if repliesShown {
            let n = post.replyCount
            top.append(UIAction(title: n > 0 ? "Comments (\(n.formatted()))" : "Comments",
                                image: ArticleIcons.image("ic_reply_comment", system: "bubble.left")) { [weak self] _ in
                self?.openComments()
            })
        }
        if headings().count >= 3 {
            top.append(UIAction(title: "Contents", image: ArticleIcons.image("ic_contents", system: "list.bullet")) { [weak self] _ in
                self?.chromeShowContents()
            })
        }
        var admin: [UIMenuElement] = []
        if canEdit, phase == .ready {
            let resume = ArticleDraftStore.hasWorkingCopy(uid: me, cid: cid, aid: aid)
            admin.append(UIAction(title: resume ? "Continue editing" : "Edit article", image: ArticleIcons.image("ic_edit", system: "square.and.pencil")) { [weak self] _ in
                self?.edit()
            })
        }
        if canDelete, phase == .ready || phase == .missing {
            admin.append(UIAction(title: "Delete", image: ArticleIcons.image("ic_delete", system: "trash"),
                                  attributes: .destructive) { [weak self] _ in self?.confirmDelete() })
        }
        var sections: [UIMenuElement] = [UIMenu(options: .displayInline, children: top)]
        if actions.report != nil, !iRunIt {
            sections.append(UIMenu(options: .displayInline, children: [
                UIAction(title: "Report", image: ArticleIcons.image("ic_report", system: "exclamationmark.bubble")) { [weak self] _ in
                    self?.report()
                },
            ]))
        }
        if !admin.isEmpty { sections.append(UIMenu(options: .displayInline, children: admin)) }
        return UIMenu(children: sections)
    }

    func chromeShowNewVersion() { reloadNewVersion() }

    func chromeStartOver() { chromeScrollToTop() }
}

// MARK: - Cells' requests

extension ArticleReaderController: ArticleReaderCellHost {
    var readerProtected: Bool {
        // ⛔ UNKNOWN IS PROTECTED (bughunt-1203 M1): opened from a link, a quote card or a News-only
        // follow, the channel may not be loaded yet, or its read may fail. The chat fails closed
        // there (ChatRestrictions.isOn); so does the reader, until the channel says otherwise.
        knownProtection?.share ?? true
    }

    func readerOpenLink(_ url: String, visibleText: String) {
        let lower = url.lowercased()
        if lower.hasPrefix("mailto:") || lower.hasPrefix("tel:") {
            if let u = URL(string: url) { UIApplication.shared.open(u) }
            return
        }
        if lower.hasPrefix("fariin:") {
            if let u = URL(string: url), routeOwn(u) { return }
            return
        }
        guard let clean = TextLink.cleanURL(url), let u = URL(string: clean) else {
            chrome.showToast("This link can't be opened.")
            return
        }
        if let host = u.host?.lowercased(), host == "fariin.com" || host.hasSuffix(".fariin.com"), routeOwn(u) { return }
        if linkNeedsConfirm(visible: visibleText, target: u, raw: url) {
            let host = u.host ?? clean
            GlassConfirmDoor.show(title: "Open this link?", message: "This link opens \(host).", confirm: "Open",
                                  confirmColor: Color(uiColor: theme.accent)) {
                WebLink.open(u)
            }
            return
        }
        WebLink.open(u)
    }

    /// Words that look like an address but name another site, or a punycode host (4.2.5).
    private func linkNeedsConfirm(visible: String, target: URL, raw: String) -> Bool {
        func bare(_ s: String) -> String {
            var h = s.lowercased()
            for p in ["https://", "http://"] where h.hasPrefix(p) { h.removeFirst(p.count) }
            if let cut = h.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) { h = String(h[..<cut]) }
            if h.hasPrefix("www.") { h.removeFirst(4) }
            return h
        }
        let host = (target.host ?? "").lowercased()
        if host.hasPrefix("xn--") || host.contains(".xn--") { return true }
        let v = visible.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.caseInsensitiveCompare(raw) == .orderedSame || v.caseInsensitiveCompare(target.absoluteString) == .orderedSame {
            return false
        }
        guard v.contains("."), !v.contains(where: { $0.isWhitespace }) else { return false }
        let shown = bare(v)
        return !shown.isEmpty && shown != bare(host)
    }

    /// Our own links: an article opens a new reader on top, a post opens its channel at the post,
    /// a channel, person or invite opens where it would from a chat. True when it was ours.
    @discardableResult
    private func routeOwn(_ u: URL) -> Bool {
        guard let route = KulanApp.route(from: u) else { return false }
        switch route {
        case .post(let name, let pcid, let mid):
            guard Flags.groupsEnabled else { return false }
            let target = ChannelPostLink.Target(name: name, cid: pcid, mid: mid)
            Task {
                guard let c = await ChannelPostLink.cid(for: target) else { return }
                var m = mid
                if ChannelPostLink.isNumber(m) { m = await ChannelPostLink.mid(for: target, cid: c) ?? "" }
                if !m.isEmpty, await ArticleOpener.openIfArticle(cid: c, mid: m) { return }
                ArticleOpener.closeAll {
                    Task { _ = await ChannelPostLink.open(target, push: false) }
                }
            }
            return true
        case .name(let name):
            ArticleOpener.closeAll {
                Task {
                    if Flags.groupsEnabled, case .group(let c) = await GroupDirectory.resolve(name) {
                        GroupDirectory.open(cid: c, name: name)
                    } else {
                        AppRouter.shared.pendingUserHandle = name
                    }
                }
            }
            return true
        case .group(let code):
            ArticleOpener.closeAll { AppRouter.shared.pendingInviteCode = code }
            return true
        case .user(let handle):
            ArticleOpener.closeAll { AppRouter.shared.pendingUserHandle = handle }
            return true
        default:
            return false
        }
    }

    func readerLinkMenu(_ url: String, visibleText: String) -> UIMenu {
        let protected = readerProtected
        let open = UIAction(title: "Open", image: UIImage(systemName: "safari")) { [weak self] _ in
            self?.readerOpenLink(url, visibleText: visibleText)
        }
        let copy = UIAction(title: "Copy link", image: ArticleIcons.image("ic_link_copy", system: "link"),
                            attributes: protected ? [.disabled] : []) { [weak self] _ in
            UIPasteboard.general.string = url
            self?.chrome.showToast("Link copied")
        }
        let share = UIAction(title: "Share", image: ArticleIcons.image("ic_share_up_line", system: "square.and.arrow.up"),
                             attributes: protected ? [.disabled] : []) { [weak self] _ in
            self?.presentShare([Self.shareItem(url)], from: self?.view)
        }
        return UIMenu(title: url, children: [open, copy, share])
    }

    func readerEditMenu(selected: String, suggested: [UIMenuElement]) -> UIMenu? {
        // Protected: only Look Up and Translate.
        if readerProtected {
            let kept = suggested.filter { ($0 as? UIMenu)?.identifier == .lookup }
            return UIMenu(children: kept)
        }
        var ours: [UIMenuElement] = []
        let text = selected.replacingOccurrences(of: "\u{2028}", with: "\n")
        if let quote = actions.quoteInChat {
            let c = cid, a = aid, ch = conversation
            ours.append(UIAction(title: "Quote in chat", image: ArticleIcons.image("ic_quote", system: "quote.opening")) { [weak self] _ in
                self?.closeThen { quote(c, a, text, ch) }
            })
        }
        // Mockup step 9: "Copy | Quote in chat | Share".
        ours.append(UIAction(title: "Share", image: ArticleIcons.image("ic_share_up_line", system: "square.and.arrow.up")) { [weak self] _ in
            guard let self else { return }
            self.presentShare(["\u{201C}\(text)\u{201D}\n\n\(self.postLink)"], from: self.view)
        })
        let kept = suggested.filter { ($0 as? UIMenu)?.identifier != .share }
        var children: [UIMenuElement] = Array(kept.prefix(1))
        children.append(UIMenu(options: .displayInline, children: ours))
        children.append(contentsOf: kept.dropFirst())
        return UIMenu(children: children)
    }

    func readerOpenImage(blockId: String, from source: UIView) {
        guard let doc else { return }
        var pages: [Message] = []
        var start: Message?
        let author = post.authorId
        func page(_ id: String, ref: String, w: Int, h: Int, bh: String?, cap: String?, cr: String?) -> Message {
            var m = Message(id: id, data: ["type": "image", "authorId": author], cid: cid, crypto: Crypto.shared)
            m.type = "image"
            m.imageUrl = ref
            m.width = Double(w)
            m.height = Double(h)
            m.blurhash = bh
            m.enc = nil
            let c = (cap ?? "").trimmingCharacters(in: .whitespaces)
            let r = (cr ?? "").trimmingCharacters(in: .whitespaces)
            m.text = [c, r].filter { !$0.isEmpty }.joined(separator: " \u{00B7} ")
            return m
        }
        if let c = doc.cover {
            pages.append(page("\(aid)-cover", ref: c.k, w: c.w, h: c.h, bh: c.bh, cap: c.cap, cr: c.cr))
        }
        var n = 0
        for b in doc.blocks {
            guard let img = b.image, !img.isLocal else { continue }
            n += 1
            let p = page("\(aid)-a\(n)", ref: img.k, w: img.w, h: img.h, bh: img.bh, cap: img.cap, cr: img.cr)
            pages.append(p)
            if b.id == blockId { start = p }
        }
        guard let first = start ?? pages.first else { return }
        captureViewerRects(pages.map(\.id))
        MediaOpenRects.capture(MediaOpenRects.key(.gallery, first.id), source.convert(source.bounds, to: nil),
                               cornerRadius: ArticleMetrics.imageCorner)
        let viewerSource = QuoteViewerSource(name: channelName, photoUrl: conversation?.avatarUrl,
                                             verified: conversation?.groupVerified == true, open: {})
        let viewer = ImageViewerView(message: first, in: pages, cid: cid, rectScope: .gallery, quoteSource: viewerSource)
        let host = UIHostingController(rootView: viewer)
        host.view.backgroundColor = .clear
        host.modalPresentationStyle = .overFullScreen
        // Not the system cross-dissolve: on the way out it put the viewer back at full opacity and
        // faded it again AFTER the photo had already flown home, so the black viewer flashed over
        // the article for a moment. This one leaves at once when the viewer is already faded out.
        host.transitioningDelegate = viewerTransition
        present(host, animated: true)
    }

    /// The viewer's page id for each picture block, the same ids `readerOpenImage` gives its pages
    /// (local pictures, still uploading, are not pages).
    static func viewerPageIds(_ doc: ArticleDoc, aid: String) -> [String: String] {
        var out: [String: String] = [:]
        var n = 0
        for b in doc.blocks {
            guard let img = b.image, !img.isLocal else { continue }
            n += 1
            out[b.id] = "\(aid)-a\(n)"
        }
        return out
    }

    /// Where each page's picture sits now, so a close after paging lands on THAT picture. A page
    /// whose picture is not on screen gets an empty rect, which the close reads as "nowhere to land"
    /// (it drifts down and fades) instead of flying to a place written down by an earlier visit.
    private func captureViewerRects(_ pageIds: [String]) {
        var onScreen: [String: CGRect] = [:]
        let visible = collectionView.convert(collectionView.bounds, to: nil)
        for cell in collectionView.visibleCells {
            guard let c = cell as? ArticleImageBlockCell, let page = viewerPages[c.blockId] else { continue }
            let r = c.imageView.convert(c.imageView.bounds, to: nil)
            if r.width > 1, r.height > 1, r.intersects(visible) { onScreen[page] = r }
        }
        for id in pageIds {
            MediaOpenRects.capture(MediaOpenRects.key(.gallery, id), onScreen[id] ?? .zero,
                                   cornerRadius: ArticleMetrics.imageCorner)
        }
    }

    func readerImageMenu(blockId: String) -> UIMenu? {
        guard let block = doc?.blocks.first(where: { $0.id == blockId }), let img = block.image else { return nil }
        let protected = readerProtected || conversation?.noSaving == true
        let ref = img.k
        let save = UIAction(title: "Save", image: UIImage(systemName: "square.and.arrow.down"),
                            attributes: protected ? [.disabled] : []) { [weak self] _ in self?.savePicture(ref) }
        let copy = UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc"),
                            attributes: protected ? [.disabled] : []) { [weak self] _ in
            Task {
                guard let image = await ArticleMedia.shared.image(ref: ref, maxPixel: 2560) else { return }
                UIPasteboard.general.image = image
                self?.chrome.showToast("Copied")
            }
        }
        let share = UIAction(title: "Share", image: ArticleIcons.image("ic_share_up_line", system: "square.and.arrow.up"),
                             attributes: protected ? [.disabled] : []) { [weak self] _ in
            Task {
                guard let image = await ArticleMedia.shared.image(ref: ref, maxPixel: 2560) else { return }
                self?.presentShare([image], from: self?.view)
            }
        }
        return UIMenu(children: [save, copy, share])
    }

    private func savePicture(_ ref: String) {
        Task { [weak self] in
            let bytes = DiskImageCache.shared.bytesSync(ref)
            let image = bytes == nil ? await ArticleMedia.shared.image(ref: ref, maxPixel: 4096) : nil
            guard bytes != nil || image != nil else {
                self?.chrome.showToast("Couldn't save the picture.")
                return
            }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                self?.chrome.showToast("Allow Fariin to add photos in Settings.")
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    if let bytes {
                        PHAssetCreationRequest.forAsset().addResource(with: .photo, data: bytes, options: nil)
                    } else if let image {
                        PHAssetChangeRequest.creationRequestForAsset(from: image)
                    }
                }
                Haptics.notify(.success)
                self?.chrome.showToast("Saved to Photos")
            } catch {
                self?.chrome.showToast("Couldn't save the picture.")
            }
        }
    }

    func readerUpdateApp() {
        if let u = URL(string: "itms-apps://apps.apple.com") { UIApplication.shared.open(u) }
    }

    func readerOpenChannel() {
        if let open = actions.openChannel {
            let c = cid
            closeThen { open(c) }
            return
        }
        let target = ChannelPostLink.Target(name: nil, cid: cid, mid: aid)
        closeThen { Task { _ = await ChannelPostLink.open(target, push: false) } }
    }

    func readerFollow() { follow() }

    func readerStateAction(_ action: ArticleStateAction) {
        switch action {
        case .none: break
        case .back: close()
        case .retry:
            guard let card else { return }
            phase = .loading
            refresh()
            loadBody(card)
        case .follow: follow()
        case .update: readerUpdateApp()
        case .report: report()
        }
    }
}

// MARK: - The photo viewer's door

/// Opens the photo viewer with a short fade and closes it without one when it has already gone.
///
/// The viewer's close (drag down, or its X) flies the photo home itself and fades the viewer's root
/// to 0 before it asks to be dismissed. The system cross-dissolve then ran its own exit on top: it
/// drew the viewer at full opacity again and faded it out over the article, after the photo had
/// landed. That was the flash at the end of every close. A viewer that is still visible (a plain
/// dismiss with no flight) fades out as before.
final class ArticleViewerTransition: NSObject, UIViewControllerTransitioningDelegate, UIViewControllerAnimatedTransitioning {
    private var presenting = true

    func animationController(forPresented _: UIViewController, presenting _: UIViewController,
                             source _: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        presenting = true
        return self
    }

    func animationController(forDismissed _: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        presenting = false
        return self
    }

    func transitionDuration(using _: UIViewControllerContextTransitioning?) -> TimeInterval { 0.25 }

    func animateTransition(using ctx: UIViewControllerContextTransitioning) {
        let duration = transitionDuration(using: ctx)
        if presenting {
            guard let to = ctx.view(forKey: .to), let toVC = ctx.viewController(forKey: .to) else {
                ctx.completeTransition(!ctx.transitionWasCancelled)
                return
            }
            to.frame = ctx.finalFrame(for: toVC)
            to.alpha = 0
            ctx.containerView.addSubview(to)
            UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut, .allowUserInteraction], animations: {
                to.alpha = 1
            }, completion: { _ in
                ctx.completeTransition(!ctx.transitionWasCancelled)
            })
            return
        }
        guard let from = ctx.view(forKey: .from) else {
            ctx.completeTransition(!ctx.transitionWasCancelled)
            return
        }
        // Already faded out by the viewer's own close: leave now, never draw it again.
        if from.alpha < 0.01 {
            from.removeFromSuperview()
            ctx.completeTransition(!ctx.transitionWasCancelled)
            return
        }
        UIView.animate(withDuration: duration * 0.8, delay: 0, options: [.curveEaseIn, .beginFromCurrentState], animations: {
            from.alpha = 0
        }, completion: { _ in
            let done = !ctx.transitionWasCancelled
            if done { from.removeFromSuperview() } else { from.alpha = 1 }
            ctx.completeTransition(done)
        })
    }
}

// MARK: - Protection (bughunt-1203 H1, M1)

/// What a channel's Protect Content means for the reader. `share`: no Share, Copy link, Copy or
/// Quote. `capture`: the article is drawn in the secure canvas and hidden from recordings.
struct ArticleReaderProtection: Equatable {
    var share: Bool
    var capture: Bool
}

extension ArticleReaderController {
    /// The channel's protection as far as this phone knows it: the document the reader read or was
    /// handed, the chat list's or a follow's copy, else the public preview. nil = nothing known yet.
    fileprivate var knownProtection: ArticleReaderProtection? {
        if let c = conversation ?? ArticleOpener.knownConversation(cid) ?? ChannelFollows.shared.liveDoc(cid) {
            let anyone = c.restrictedBy.values.contains(true)
            return ArticleReaderProtection(share: c.noForwarding || anyone, capture: c.isRestricted || anyone)
        }
        if let p = previewProtection { return p }
        if let p = GroupDirectory.cachedPreview(name: nil, cid: cid) {
            return ArticleReaderProtection(share: p.noForwarding, capture: p.noForwarding || p.noSaving)
        }
        return nil
    }

    /// The channel document could not be read: ask the public preview (the visitor's copy of the
    /// same switches). No answer keeps the reader protected.
    fileprivate func loadPreviewProtection() async {
        guard case .found(let p) = await GroupDirectory.preview(name: nil, cid: cid), conversation == nil else { return }
        previewProtection = ArticleReaderProtection(share: p.noForwarding, capture: p.noForwarding || p.noSaving)
        applyCaptureProtection()
        lookChanged()
    }

    /// ⛔ THE CHAT'S SHIELD ON THE ARTICLE (bughunt-1203 H1): a protected channel's article was
    /// recorded and screenshotted in full while its chat and News rows were hidden. Same two halves
    /// as the chat's message list (`NativeMessageList.setCaptureProtected`): the list moves into the
    /// secure text field's canvas (left out of screenshots, as far as iOS allows) and is hidden while
    /// the screen is recorded or mirrored (guaranteed). The chrome stays outside, as the chat's
    /// header and composer do.
    fileprivate func setUpCapture() {
        capturedNote.text = "Protected content"
        capturedNote.font = .preferredFont(forTextStyle: .body)
        capturedNote.adjustsFontForContentSizeCategory = true
        capturedNote.textAlignment = .center
        capturedNote.numberOfLines = 0
        capturedNote.isHidden = true
        capturedNote.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(capturedNote, at: 0)
        NSLayoutConstraint.activate([
            capturedNote.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 32),
            capturedNote.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -32),
            capturedNote.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        observers.append(NotificationCenter.default.addObserver(forName: UIScreen.capturedDidChangeNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyRecordingHide() }
        })
        applyCaptureProtection()
    }

    /// Moves the list into the secure canvas or back out, for the protection as it is now.
    fileprivate func applyCaptureProtection() {
        guard isViewLoaded else { return }
        let on = knownProtection?.capture ?? true
        if on != captureOn {
            if on {
                if captureCanvas == nil, let canvas = SecureCanvas.of(captureField) {
                    canvas.subviews.forEach { $0.removeFromSuperview() }
                    canvas.isUserInteractionEnabled = true
                    captureCanvas = canvas
                }
                // No canvas from UIKit: shown unshielded, as the chat does; recording still hides it.
                if let canvas = captureCanvas, collectionView.superview === view {
                    let index = view.subviews.firstIndex(of: collectionView) ?? 0
                    collectionView.removeFromSuperview()
                    canvas.removeFromSuperview()
                    // Frames, as the list itself: its bounds are read in viewDidLayoutSubviews and
                    // must follow the sheet's size at once.
                    canvas.translatesAutoresizingMaskIntoConstraints = true
                    canvas.frame = view.bounds
                    canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                    canvas.autoresizesSubviews = true
                    // At the list's own place: under the chrome, never on top of it.
                    view.insertSubview(canvas, at: index)
                    collectionView.frame = canvas.bounds
                    canvas.addSubview(collectionView)
                }
            } else if let canvas = captureCanvas, collectionView.superview === canvas {
                let index = view.subviews.firstIndex(of: canvas) ?? 0
                collectionView.removeFromSuperview()
                canvas.removeFromSuperview()
                collectionView.frame = view.bounds
                view.insertSubview(collectionView, at: index)
            }
            captureOn = on
        }
        applyRecordingHide()
    }

    /// The guaranteed half: nothing of the article is drawn while the screen is recorded or mirrored.
    fileprivate func applyRecordingHide() {
        let hide = captureOn && UIScreen.main.isCaptured
        collectionView.isHidden = hide
        capturedNote.textColor = theme.palette.secondary
        capturedNote.isHidden = !hide
    }
}
