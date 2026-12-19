import Foundation
import Observation
import UIKit
import FirebaseAuth
import FirebaseFirestore

/// ADDED: every post from the channels I follow and run, newest first (newsfeed SPEC 6.2).
///
/// Stage 1: newest first; `loadOlder` near the end; pull = `loadNewer`; "New posts" from `hasNewer`
/// (a channel head newer than the top row).
///
/// Stage 2 (read mark, SPEC 4.4, 6.2, 6.3): the window opens around `users/{uid}/news/added` (50
/// newer + 50 older, the mark's row included) at the OLDEST unread row (`firstUnreadIndex`); the
/// list hands its fully visible rows to `noteVisible` / `markRead`, which moves the mark forward at
/// once on this phone and writes it at most every 5 s (`flushMark` at once when News leaves the
/// screen or the app goes to the background). A listener adopts forward moves from other devices
/// (never the frozen `windowReadMark`). "N new" = `pill(firstVisibleIndex:)`; the dot after
/// "Added" = `hasUnread`. The mark is separate from the chats' read state [M30].
///
/// Costs (SPEC 11): heads come off channel documents the app already listens to (0 reads); a cold
/// window is about 110-140 reads; an open from the disk copy asks only for what is newer than its
/// top row. No listener of its own.
@MainActor @Observable final class NewsAddedStore {
    static let shared = NewsAddedStore()

    var entries: [NewsPost] = []
    var readMark: NewsPosition? = nil
    var windowReadMark: NewsPosition? = nil
    var newestKnown: NewsPosition? = nil
    var hasNewer = false
    var hasOlder = false
    var hasError = false
    /// Drives the unread dot after "Added" in the island (stage 2).
    var hasUnread = false
    var isLoadingInitial = false
    var isLoadingNewer = false
    var isLoadingOlder = false
    var isJumping = false
    var didLoadSnapshot = false
    var windowGeneration = 0
    var anchor: NewsAnchor = .readMark

    // MARK: Added by L1 (members beyond the stub; nothing above is renamed)

    /// The last `loadOlder` failed: the list shows the "load more failed" row (Retry = `loadOlder()`).
    var loadOlderFailed = false
    /// The last `loadNewer` failed (pull to refresh ends without new rows).
    var loadNewerFailed = false

    /// What an EMPTY list shows: the skeleton while the first window is on its way, the error with
    /// Retry (`reload()`), or "no posts". nil while there are rows.
    var emptyStatus: NewsStatus? {
        guard entries.isEmpty else { return nil }
        if !didLoadSnapshot || isLoadingInitial || isJumping || (!serverWindowReady && !hasError) { return .loadingSkeleton }
        return hasError ? .error : .emptyAdded
    }

    /// Window cap (SPEC 6.2 [m4]) and page sizes (the reference app's numbers).
    static let windowCap = 600
    static let initialPage = 100
    static let morePage = 40
    /// A channel head without a live document is read again at most this often.
    static let headsInterval: TimeInterval = 5 * 60
    /// The rows on screen are checked for edits and deletes at most this often.
    static let recheckInterval: TimeInterval = 10 * 60
    /// A revalidate (page appear, Back from a post, foreground) forces a newer load at most this often;
    /// in between it only runs while `hasNewer`.
    static let newerInterval: TimeInterval = 45

    /// nil when there is no read mark [m3] (or nothing in the window is unread): open at the top.
    /// Else the OLDEST unread row (the last index with `pos > windowReadMark`): it opens with its
    /// bottom at the viewport's bottom (SPEC 6.2 "Opening position", L2 draws it).
    var firstUnreadIndex: Int? {
        NewsReadMarkMath.firstUnreadIndex(entries: entries, windowReadMark: windowReadMark, readMark: readMark)
    }

    // MARK: Private state (not observed)

    @ObservationIgnored private var uid: String?
    @ObservationIgnored private var sources = NewsSourceSnapshot()
    /// Heads read for channels with no live document (cid -> head), and when.
    @ObservationIgnored private var fetchedHeads: [String: NewsChannelHead] = [:]
    @ObservationIgnored private var headsAskedAt: [String: Date] = [:]
    @ObservationIgnored private var headsTask: Task<Void, Never>?
    /// cid -> the `postPreview.mid` a `.newer` read found nothing past (SPEC 6.2 checkedTop): that
    /// channel stays out of `newestKnown` until its head moves.
    @ObservationIgnored private var checkedTop: [String: String] = [:]
    /// Channels refused this window (retried on reload).
    @ObservationIgnored private var blocked: Set<String> = []
    /// Bumped when the window is replaced from the newest end (initial load, jump): loads begun before
    /// it are dropped when they answer.
    @ObservationIgnored private var loadEpoch = 0
    /// A load from the server has filled the window this session (until then `hasNewer` stays false).
    @ObservationIgnored private var serverWindowReady = false
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    @ObservationIgnored private var initialTask: Task<Bool, Never>?
    @ObservationIgnored private var newerTask: Task<NewsPullOutcome, Never>?
    @ObservationIgnored private var lastRecheckAt: Date?
    @ObservationIgnored private var onScreen: [String] = []
    @ObservationIgnored private var visible = false
    @ObservationIgnored private var observing = false
    @ObservationIgnored private var sourcesDirty = false
    @ObservationIgnored private var trackToken = 0
    @ObservationIgnored private var foregroundObserver: NSObjectProtocol?
    /// Channels whose head read found nothing (no document, or refused both ways): skipped this window.
    @ObservationIgnored private var goneHeads: Set<String> = []
    // Read mark (stage 2)
    @ObservationIgnored private var markQueue = NewsMarkQueue()
    @ObservationIgnored private var markTimer: Task<Void, Never>?
    @ObservationIgnored private var markListener: ListenerRegistration?
    /// The listener's first SERVER answer has come (or the listener failed): the cold-open wait ends
    /// and the reload rule [M18] has been applied.
    @ObservationIgnored private var markServerKnown = false
    /// Some source of the mark has answered (disk copy, listener), so the dot may show.
    @ObservationIgnored private var markKnown = false
    /// A cold open waits up to 2 s for the server's mark before its first window.
    @ObservationIgnored private var markWaitTask: Task<Void, Never>?
    @ObservationIgnored private var markWaitDone = false
    /// The phone's mark was found ahead of the server's and sent once (4.4 "resend on start").
    @ObservationIgnored private var markResent = false
    /// The list was scrolled by the person since the window was last placed (cache shown, window
    /// loaded, jump): a late server mark then only moves the mark, never the list.
    @ObservationIgnored private var userScrolled = false
    /// The server's mark lies outside the window on screen (or the window was built around an
    /// older one): the next revalidate loads a window around it (once the channel documents have
    /// settled), unless the person scrolls first.
    @ObservationIgnored private var pendingMarkReload = false
    /// The listener was refused (permission-denied: rules not deployed, or the gate is off on the
    /// server). Cleared by the next listener answer from the server (attached again on appear).
    @ObservationIgnored private var listenerRefused = false
    /// A write was refused for something other than order (the document is not at or past it: gate
    /// off on the server, a pk too far ahead), or its re-read failed. Cleared on the next appear, so
    /// a refused write costs at most one write and one read per visit, never a loop while reading.
    @ObservationIgnored private var writesRefused = false
    /// No writes while either holds: the mark stays on this phone (disk copy) meanwhile.
    private var markWritesOff: Bool { listenerRefused || writesRefused }
    /// Marks made while the server's mark is not known yet AND the window was built without a mark
    /// (cold open from the newest, a stage 1 disk copy, a jump): they move the dot and pill on this
    /// phone but are not saved or sent, and they never beat the server's mark when it arrives (the
    /// account's real mark from another device would be lost). With no document on the server they
    /// become the mark and are sent. `markBeforeProvisional` is the mark they started from.
    @ObservationIgnored private var markProvisional = false
    @ObservationIgnored private var markBeforeProvisional: NewsPosition?
    @ObservationIgnored private var backgroundObserver: NSObjectProtocol?
    @ObservationIgnored private var swapObserver: NSObjectProtocol?
    /// After a restore, a short wait for the live channel documents before the first merge (so
    /// channels whose document is on its way are not read as "missing").
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    /// Rows were cut off the top of the window: there is more newer than the top row whatever the heads say.
    @ObservationIgnored private var topTrimmed = false
    /// The window came from the disk copy and no newer load has answered since.
    @ObservationIgnored private var openedFromCache = false
    @ObservationIgnored private var lastNewerOkAt: Date?
    /// A first load came back empty before the follow list had answered: run it again when it does.
    @ObservationIgnored private var emptyBeforeSources = false

    private init() {}

    // MARK: - Opening

    /// The page is on screen with Added selected: restore the disk copy once, then revalidate.
    func appear() {
        guard NewsFeature.isOn, let me = Auth.auth().currentUser?.uid else {
            // Fresh launch before News is known on / sign-in is back (owner 2026-12-08, the skeleton
            // that never ended): ask again every half second while the page is up, for 30 s.
            wantsAppear = true
            retryAppear()
            return
        }
        wantsAppear = false
        if uid != me { resetForAccount(me) }
        visible = true
        writesRefused = false
        startObserving()
        startMarkListener()
        if !didLoadSnapshot {
            guard restoreTask == nil else { return }
            restoreTask = Task { @MainActor [weak self] in
                let snap = await NewsAddedCache.load(uid: me)
                self?.restored(snap, uid: me)
            }
            return
        }
        revalidate()
    }

    /// The page left the screen (or Added was deselected): no foreground revalidation until it is
    /// back, and a mark waiting for its timer goes now.
    @ObservationIgnored private var wantsAppear = false
    @ObservationIgnored private var appearRetryTask: Task<Void, Never>?

    private func retryAppear() {
        guard appearRetryTask == nil else { return }
        appearRetryTask = Task { @MainActor [weak self] in
            while true {   // no cap: a slow sign-in past 30 s stuck the skeleton again
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, self.wantsAppear else { break }
                if NewsFeature.isOn, Auth.auth().currentUser != nil {
                    self.appearRetryTask = nil
                    self.appear()
                    return
                }
            }
            self?.appearRetryTask = nil
        }
    }

    func disappear() {
        wantsAppear = false
        visible = false
        flushMark()
        // News was switched off while on screen: the mark document is not followed any more.
        if !NewsFeature.isOn, markListener != nil {
            FirestoreHub.drop([markListener])
            markListener = nil
        }
    }

    /// The Stories page is on screen with News but ADDED is not selected (stage 3's For you): keeps
    /// the mark listener and the channel heads live so the dot after "Added" is right (0 reads
    /// beyond the mark document). Loads no posts.
    func prime() {
        guard NewsFeature.isOn, let me = Auth.auth().currentUser?.uid else { return }
        if uid != me { resetForAccount(me) }
        startObserving()
        startMarkListener()
        refreshSources()
    }

    /// The person dragged or flung the list (L2 calls it on a user scroll, not on a programmatic
    /// one): a late server mark no longer moves the list (SPEC 6.2 [M18]).
    func noteUserScrolled() {
        userScrolled = true
    }

    /// The list's rows on screen, top first (post ids). Used for the 10 min edit/delete recheck;
    /// without it the first 10 rows are checked.
    func noteOnScreen(_ postIds: [String]) {
        onScreen = Array(postIds.prefix(20))
    }

    private func restored(_ snap: NewsAddedSnapshot?, uid me: String) {
        restoreTask = nil
        guard uid == me else { return }
        // The disk copy's mark (forward only: the listener may already have brought a newer one).
        if let p = snap?.readPk.flatMap({ NewsPosition(pk: $0) }), NewsReadMarkMath.isForward(p, over: readMark) {
            readMark = p
        }
        if readMark != nil { markKnown = true }
        if let snap, entries.isEmpty, !snap.entries.isEmpty {
            entries = snap.entries
            hasOlder = snap.hasOlder ?? true
            // The window's frozen mark is the LIVE mark as last known [M18]: what was unread when
            // the person left is what opens now.
            windowReadMark = readMark
            anchor = readMark == nil ? .top : .readMark
            openedFromCache = true
            userScrolled = false
            windowGeneration += 1
        }
        // The server's mark came before the disk copy (the rule could not look at an empty list):
        // apply it to the window now.
        if markServerKnown, !entries.isEmpty, let m = readMark, !NewsReadMarkMath.windowContains(entries, m) {
            pendingMarkReload = true
        }
        resendIfAhead()
        didLoadSnapshot = true
        refreshSources()
        // Right after launch the channel documents arrive one by one; reading each one not here yet
        // as "missing" costs a read per channel. Give them a second (the skeleton or the disk copy is
        // on screen meanwhile).
        if !sources.loaded || !sources.missing.isEmpty {
            settleTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.uid == me, !Task.isCancelled else { return }
                self.settleTask = nil
                self.revalidate()
            }
            return
        }
        revalidate()
    }

    /// On appear, app foreground while visible, Added selected (SPEC 6.2 [M20]): initial loading ->
    /// nothing; no rows -> the first window; else what is newer than the top row.
    func revalidate() {
        guard NewsFeature.isOn, let auth = Auth.auth().currentUser?.uid else { return }
        // Not opened yet (or opened for another account): open first; `appear` revalidates itself.
        guard uid == auth, didLoadSnapshot else { appear(); return }
        guard settleTask == nil, !isLoadingInitial, !isJumping else { return }
        refreshSources()
        fetchMissingHeads()
        if pendingMarkReload {
            pendingMarkReload = false
            if !userScrolled && !entries.isEmpty {
                loadInitial()
                return
            }
        }
        if entries.isEmpty || !serverWindowReady && hasError {
            // Cold open: the first window is built around the mark, so wait (2 s at most) for the
            // server's answer instead of loading from the newest and loading again.
            if entries.isEmpty, !markServerKnown, !markWaitDone, markListener != nil {
                startMarkWait()
                return
            }
            loadInitial()
            return
        }
        let due = lastNewerOkAt.map { Date().timeIntervalSince($0) >= Self.newerInterval } ?? true
        loadNewer(force: due || topTrimmed)
        recheckOnScreen()
    }

    // MARK: - Loads

    private func loadInitial() {
        guard initialTask == nil, let me = uid else { return }
        loadEpoch += 1               // newer / older loads in flight are dropped
        newerTask = nil
        isLoadingNewer = false
        isLoadingOlder = false
        isJumping = false
        isLoadingInitial = true
        hasError = false
        let epoch = loadEpoch
        let sourcesLoaded = sources.loaded
        if markProvisional {
            // A new window is built around the real mark, never one read off a window from the newest.
            readMark = markBeforeProvisional
            markProvisional = false
            markBeforeProvisional = nil
            recompute()
        }
        let mark = readMark
        pendingMarkReload = false
        markWaitTask?.cancel()
        markWaitTask = nil
        markWaitDone = true
        // The heads as they were when the newer half went out (see `startNewer`).
        let askedTops = currentHeads().compactMapValues { $0.top?.mid }
        initialTask = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            guard let mark else {
                // No mark: the newest 100.
                let out = await self.runMerge(.older, boundary: nil, limit: Self.initialPage)
                return self.initialArrived(out, newer: nil, around: nil, askedTops: [:], uid: me, epoch: epoch,
                                           sourcesLoaded: sourcesLoaded)
            }
            // Around the mark: 50 older from it (its own row included) and 50 newer than it.
            let older = await self.runMerge(.older, boundary: NewsReadMarkMath.successor(mark),
                                            limit: NewsReadMarkMath.aroundOlder)
            if older.failed {
                return self.initialArrived(older, newer: nil, around: mark, askedTops: [:], uid: me, epoch: epoch,
                                           sourcesLoaded: sourcesLoaded)
            }
            let newer = await self.runMerge(.newer, boundary: mark, limit: NewsReadMarkMath.aroundNewer)
            return self.initialArrived(older, newer: newer, around: mark, askedTops: askedTops, uid: me, epoch: epoch,
                                       sourcesLoaded: sourcesLoaded)
        }
    }

    /// `sourcesLoaded`: both lists had answered when the load began. An empty answer from before
    /// that is not "no posts": the skeleton stays, and the load runs again once they answer.
    /// `older` is the whole page (no mark) or the half at and below the mark; `newer` the half above
    /// it (nil without a mark, or when the older half failed).
    private func initialArrived(_ older: NewsMergeOutcome, newer: NewsMergeOutcome?, around mark: NewsPosition?,
                                askedTops: [String: String], uid me: String, epoch: Int, sourcesLoaded: Bool) -> Bool {
        guard uid == me, epoch == loadEpoch else { return false }
        initialTask = nil
        isLoadingInitial = false
        var out = older
        if let newer {
            out.failed = older.failed || newer.failed
            out.blocked.formUnion(newer.blocked)
            out.posts = Self.sortedUnique(newer.posts + older.posts)
        } else if mark != nil {
            out.failed = true
        }
        if out.failed {
            hasError = true
            return false
        }
        blocked.formUnion(out.blocked)
        if !sourcesLoaded && out.posts.isEmpty {
            if sources.loaded { loadInitial() } else { emptyBeforeSources = true }
            return true
        }
        emptyBeforeSources = false
        entries = out.posts
        // A page that stopped at a cap still has older posts, even when it picked nothing.
        hasOlder = older.capped || (older.moreRemain && !older.posts.isEmpty)
        hasError = false
        loadOlderFailed = false
        topTrimmed = false
        if let newer {
            // More than 50 unread above: the top of the window is not the newest ("New posts").
            if newer.moreRemain || newer.capped { topTrimmed = true }
            for cid in newer.exhausted {
                if let mid = askedTops[cid] { checkedTop[cid] = mid }
            }
        }
        openedFromCache = false
        windowReadMark = mark
        anchor = .readMark
        userScrolled = false
        windowGeneration += 1
        serverWindowReady = true
        applyBlockedDrops(out.blocked)
        recompute()
        save()
        return true
    }

    /// What is newer than the top row (40 at a time). Runs when forced or while `hasNewer`, never
    /// beside the first load or another newer load.
    func loadNewer(force: Bool) {
        _ = startNewer(force: force)
    }

    @discardableResult
    private func startNewer(force: Bool) -> Task<NewsPullOutcome, Never>? {
        if let running = newerTask { return running }
        guard let me = uid, let first = entries.first, !isLoadingInitial, !isJumping, force || hasNewer else { return nil }
        isLoadingNewer = true
        loadNewerFailed = false
        let epoch = loadEpoch
        // The heads as they were when the read went out: a channel that posts while it is out must
        // not have its new post marked as already checked.
        let askedTops = currentHeads().compactMapValues { $0.top?.mid }
        let task = Task { @MainActor [weak self] () -> NewsPullOutcome in
            guard let self else { return .failed }
            let out = await self.runMerge(.newer, boundary: first.pos, limit: Self.morePage)
            return self.newerArrived(out, askedTops: askedTops, uid: me, epoch: epoch)
        }
        newerTask = task
        return task
    }

    private func newerArrived(_ out: NewsMergeOutcome, askedTops: [String: String], uid me: String,
                              epoch: Int) -> NewsPullOutcome {
        guard uid == me, epoch == loadEpoch else { return .nothing }
        newerTask = nil
        isLoadingNewer = false
        if out.failed {
            loadNewerFailed = true
            return .failed
        }
        lastNewerOkAt = Date()
        blocked.formUnion(out.blocked)
        let fromCache = openedFromCache
        openedFromCache = false
        // Opened from an old disk copy with more than a page of new posts above it, and the list has
        // not been scrolled: start at the newest (SPEC 16 stage 1 "opens at the top, newest first"),
        // not on yesterday's top row under a pill.
        // With a read mark the window stays where the person stopped; the rows above load as they
        // scroll up (or the "New posts" pill jumps).
        if fromCache, readMark == nil, out.moreRemain, onScreen.isEmpty || onScreen.first == entries.first?.id {
            jumpToNewest()
            return .nothing
        }
        for cid in out.exhausted {
            if let mid = askedTops[cid] { checkedTop[cid] = mid }
        }
        let have = Set(entries.map(\.pk))
        let rows = out.posts.filter { !have.contains($0.pk) }
        if !rows.isEmpty {
            entries = Self.sortedUnique(rows + entries)
            trim(keepTop: true)
        }
        if !out.moreRemain { topTrimmed = false }
        serverWindowReady = true
        applyBlockedDrops(out.blocked)
        recompute()
        // Nothing came and nothing was left behind a cap: no "New posts" until a head moves again.
        if rows.isEmpty && !out.capped { hasNewer = false }
        save()
        return rows.isEmpty ? .nothing : .posts(rows.count)
    }

    /// 40 older than the last row (the list calls it near the end, and Retry on the failed row).
    func loadOlder() {
        guard let me = uid, let last = entries.last, hasOlder || loadOlderFailed, !isLoadingOlder,
              !isLoadingInitial, !isJumping else { return }
        isLoadingOlder = true
        loadOlderFailed = false
        let epoch = loadEpoch
        Task { @MainActor [weak self] in
            guard let self else { return }
            let out = await self.runMerge(.older, boundary: last.pos, limit: Self.morePage)
            self.olderArrived(out, uid: me, epoch: epoch)
        }
    }

    private func olderArrived(_ out: NewsMergeOutcome, uid me: String, epoch: Int) {
        guard uid == me, epoch == loadEpoch else { return }
        isLoadingOlder = false
        if out.failed {
            loadOlderFailed = true
            return
        }
        blocked.formUnion(out.blocked)
        let have = Set(entries.map(\.pk))
        let rows = out.posts.filter { !have.contains($0.pk) }
        if !rows.isEmpty {
            entries = Self.sortedUnique(entries + rows)
            trim(keepTop: false)
        }
        // A page that stopped at a cap still has older posts, even when it picked nothing.
        hasOlder = out.capped || (out.moreRemain && !rows.isEmpty)
        applyBlockedDrops(out.blocked)
        recompute()
        save()
    }

    /// The newest 40, replacing the window ("New posts" while the gap above is too big to fill).
    /// On failure the old window stays and the list goes to its top (`anchor == .top`, new generation).
    func jumpToNewest() {
        guard let me = uid, !isJumping, !isLoadingInitial else { return }
        loadEpoch += 1
        newerTask = nil
        isLoadingNewer = false
        isLoadingOlder = false
        isJumping = true
        let epoch = loadEpoch
        Task { @MainActor [weak self] in
            guard let self else { return }
            let out = await self.runMerge(.older, boundary: nil, limit: Self.morePage)
            self.jumpArrived(out, uid: me, epoch: epoch)
        }
    }

    private func jumpArrived(_ out: NewsMergeOutcome, uid me: String, epoch: Int) {
        guard uid == me, epoch == loadEpoch else { return }
        isJumping = false
        anchor = .top
        windowReadMark = nil
        userScrolled = false
        if out.failed {
            // The local top: keep the rows, scroll to index 0.
            windowGeneration += 1
            return
        }
        blocked.formUnion(out.blocked)
        entries = out.posts
        hasOlder = out.capped || (out.moreRemain && !out.posts.isEmpty)
        loadOlderFailed = false
        serverWindowReady = true
        topTrimmed = false
        openedFromCache = false
        windowGeneration += 1
        applyBlockedDrops(out.blocked)
        recompute()
        hasNewer = false
        save()
    }

    /// Menu Reload / error Retry: a fresh window from the newest end; refused channels are asked again.
    /// News Settings changed which channels feed Added: drop what left, load what came in.
    func settingsChanged() {
        guard uid != nil, didLoadSnapshot else { return }
        reload()
    }

    func reload() {
        guard uid != nil, didLoadSnapshot else { appear(); return }
        blocked = []
        goneHeads = []
        checkedTop = [:]
        headsAskedAt = [:]
        lastRecheckAt = nil
        settleTask?.cancel()
        settleTask = nil
        initialTask?.cancel()
        initialTask = nil
        isLoadingInitial = false
        refreshSources()
        fetchMissingHeads()
        loadInitial()
    }

    /// Pull to refresh: what is newer than the top row (the first window when there is none).
    func pullRefresh() async -> NewsPullOutcome {
        guard uid != nil, didLoadSnapshot else { return .nothing }
        if entries.isEmpty {
            if initialTask == nil { loadInitial() }
            guard let t = initialTask else { return .failed }
            let ok = await t.value
            return ok ? (entries.isEmpty ? .nothing : .posts(entries.count)) : .failed
        }
        refreshSources()
        guard let t = startNewer(force: true) else { return .nothing }
        return await t.value
    }

    // MARK: - Read mark (stage 2, SPEC 4.4, 6.2, 6.3)

    /// The rows on screen after a scroll, a settled programmatic scroll, a list pass or Added being
    /// selected (L2; only while News is on screen, Added selected and search closed). The newest row
    /// whose whole frame is inside `viewport` (the feed bounds minus the bars) becomes the mark.
    func noteVisible(rows: [NewsVisibleRow], viewport: CGRect) {
        guard visible, let p = NewsReadMarkMath.newestFullyVisible(rows: rows, viewport: viewport) else { return }
        markRead(upTo: p)
    }

    /// Forward only: moves at once on this phone (dot, pill, disk copy); the document is written by
    /// a one-shot 5 s timer, or at once by `flushMark`. The window's frozen mark does not move.
    /// Before the server's mark is known, in a window built without a mark, the move is
    /// provisional (see `markProvisional`).
    func markRead(upTo pos: NewsPosition) {
        guard NewsFeature.isOn, uid != nil else { return }
        applyMark(pos, sure: false)
    }

    /// News menu "Mark All as Read": the newest post known (a channel head past the window, or the
    /// top row), written at once. The rows' dots and the "You stopped here" divider go too (the
    /// frozen mark moves with it; no new generation, so the list stays where it is).
    func markAllRead() {
        guard NewsFeature.isOn, uid != nil else { return }
        let tops = [newestKnown, entries.first?.pos].compactMap { $0 }
        guard let newest = tops.max() else { return }
        applyMark(newest, sure: true)
        if let m = readMark, NewsReadMarkMath.isForward(m, over: windowReadMark) {
            windowReadMark = m
            save()
        }
        flushMark()
    }

    /// `sure`: the person asked for it (Mark All), so it is never provisional and makes a
    /// provisional mark real.
    private func applyMark(_ pos: NewsPosition, sure: Bool) {
        let forward = NewsReadMarkMath.isForward(pos, over: readMark)
        if !sure && !markServerKnown && windowReadMark == nil {
            guard forward else { return }
            if !markProvisional {
                markProvisional = true
                markBeforeProvisional = readMark
            }
            readMark = pos
            markKnown = true
            recompute()
            return
        }
        let wasProvisional = markProvisional
        markProvisional = false
        markBeforeProvisional = nil
        guard forward || wasProvisional else { return }
        if forward { readMark = pos }
        markKnown = true
        if let m = readMark, NewsReadMarkMath.writable(m), markQueue.mark(m.pk, now: Date()) { armMarkTimer() }
        recompute()
        save()
    }

    /// Writes a waiting mark now (News leaving the screen, the segment changing, background).
    func flushMark() {
        markTimer?.cancel()
        markTimer = nil
        sendMark()
    }

    /// Unread rows above `index` (the first visible row) against the live mark (SPEC 6.3).
    func unreadAbove(index: Int) -> Int {
        NewsReadMarkMath.unreadAbove(entries: entries, index: index, readMark: readMark)
    }

    /// The pill for the list's first visible row (first row whose `maxY > viewport.minY + 1`):
    /// "New posts" while more lie above the window, else "N new", else hidden. L2 also hides it
    /// while search is open or a jump runs.
    func pill(firstVisibleIndex: Int?) -> NewsAddedPill {
        if isJumping || isLoadingInitial { return .hidden }
        return NewsReadMarkMath.pill(entries: entries, readMark: readMark, hasNewer: hasNewer,
                                     firstVisibleIndex: firstVisibleIndex)
    }

    /// Per-row unread flag (the optional per-row dot, VoiceOver): newer than the live mark. With no
    /// mark nothing is flagged.
    func isUnread(_ post: NewsPost) -> Bool {
        guard let m = readMark else { return false }
        return m < post.pos
    }

    /// Expanded rows: Added rows are built from the message doc already (SPEC 6.5): full text (up
    /// to 4096), links, gallery, views and the top reaction. No extra read.
    func fullPost(for post: NewsPost) async -> NewsPost? { post }

    /// A channel's copy protection as its head says (for channels the chat list does not hold).
    func knownRestrictions(cid: String) -> NewsRestrictions? {
        (sources.heads[cid] ?? fetchedHeads[cid])?.restrictions
    }

    private func armMarkTimer() {
        guard markTimer == nil, let me = uid else { return }
        markTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(NewsReadMarkMath.writeDelay * 1_000_000_000))
            guard let self, !Task.isCancelled, self.uid == me else { return }
            self.markTimer = nil
            self.sendMark()
        }
    }

    /// Sends the waiting mark if it is past the acknowledged one and nothing travels (the store's
    /// own timer decides when; the queue only keeps the forward-only bookkeeping).
    private func sendMark() {
        guard NewsFeature.isOn, !markWritesOff, let me = uid, Auth.auth().currentUser?.uid == me,
              let pk = markQueue.take(now: Date(), force: true), let pos = NewsPosition(pk: pk) else { return }
        Task { @MainActor [weak self] in
            let result = await NewsReadMarkDoc.write(uid: me, pos: pos)
            self?.markWritten(pk, result: result, uid: me)
        }
    }

    private func markWritten(_ pk: String, result: NewsReadMarkDoc.WriteResult, uid me: String) {
        guard uid == me else { return }
        switch result {
        case .ok:
            markQueue.sent(pk)
        case .failed:
            // Kept: the next mark or flush sends it. Nothing retries on its own. (Offline does not
            // land here: the write waits in flight until the network is back.)
            markQueue.failed(pk, refused: false)
        case .refused:
            // The document holds this pk or a later one (another device), or the gate is off on the
            // server: drop it, and read the document ONCE to adopt what it holds. Never a loop.
            markQueue.failed(pk, refused: true)
            Task { @MainActor [weak self] in
                let got = await NewsReadMarkDoc.read(uid: me)
                self?.refusedReadBack(got, refusedPk: pk, uid: me)
            }
        }
        if markQueue.takeAgain() { sendMark() }
    }

    /// The one re-read after a refused write. When the document is not at or past the refused pk,
    /// the refusal was not about order (gate off on the server, a pk too far ahead): writes stop
    /// until the next appear, so reading on does not repeat write, refusal and read every 5 s.
    private func refusedReadBack(_ got: NewsPosition??, refusedPk pk: String, uid me: String) {
        guard uid == me else { return }
        guard let server = got else {
            writesRefused = true
            return
        }
        markAdopted(server, uid: me)
        let covered = server.map { $0.pk >= pk } ?? false
        if !covered { writesRefused = true }
    }

    /// A forward move from the server (listener after the first answer, or the re-read).
    private func markAdopted(_ server: NewsPosition?, uid me: String) {
        guard uid == me else { return }
        markQueue.serverSays(server?.pk)
        markKnown = true
        if let s = server, NewsReadMarkMath.isForward(s, over: readMark) {
            readMark = s
            save()
        }
        recompute()
    }

    private func startMarkListener() {
        guard markListener == nil, NewsFeature.isOn, let me = uid else { return }
        markListener = NewsReadMarkDoc.listen(uid: me) { pk, fromCache, failure in
            Task { @MainActor in NewsAddedStore.shared.markArrived(pk, fromCache: fromCache, failure: failure, uid: me) }
        }
        if swapObserver == nil {
            swapObserver = NotificationCenter.default.addObserver(
                forName: FirestoreHub.swapped, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { NewsAddedStore.shared.firestoreSwapped() }
            }
        }
    }

    /// The Firestore client was replaced: the listener attaches again on the fresh one.
    private func firestoreSwapped() {
        guard markListener != nil else { return }
        FirestoreHub.drop([markListener])
        markListener = nil
        startMarkListener()
    }

    private func markArrived(_ pk: String?, fromCache: Bool, failure: NewsReadMarkDoc.ListenFailure?, uid me: String) {
        guard uid == me else { return }
        if let failure {
            // This phone's mark stands (a provisional one becomes the mark); the cold wait ends.
            // Attached again on the next appear. Only a refusal stops the writes, and only until a
            // later listener answers from the server; a passing error (unavailable, ...) does not.
            FirestoreHub.drop([markListener])
            markListener = nil
            markServerKnown = true
            markKnown = true
            if failure == .refused { listenerRefused = true }
            if markProvisional {
                markProvisional = false
                markBeforeProvisional = nil
                if let m = readMark, NewsReadMarkMath.writable(m), markQueue.mark(m.pk, now: Date()) { armMarkTimer() }
                save()
            }
            endMarkWait()
            recompute()
            return
        }
        let server = pk.flatMap { NewsPosition(pk: $0) }
        // A cache answer may be old: it only moves the mark forward, the server's first answer
        // decides the rest.
        guard !fromCache else {
            if let s = server {
                if markProvisional, NewsReadMarkMath.isForward(s, over: markBeforeProvisional) {
                    markBeforeProvisional = s
                }
                if NewsReadMarkMath.isForward(s, over: readMark) {
                    readMark = s
                    markKnown = true
                    recompute()
                }
            }
            return
        }
        // The server answered: the rule lets this account read its mark again.
        listenerRefused = false
        guard !markServerKnown else {
            markAdopted(server, uid: me)
            return
        }
        markServerKnown = true
        markKnown = true
        markQueue.serverSays(server?.pk)
        // Provisional marks (read off a window built without a mark) never beat the server's: with
        // a document, the mark from before them stands against it (and the list reloads around the
        // server's); with none, what was read here is the mark, and it is sent.
        var local = readMark
        // Marks were read off a window from the newest and the server holds the real one: the list
        // goes around the server's even after a scroll (else the next rows on screen would move the
        // account's mark past everything it never showed).
        var provisionalDropped = false
        if markProvisional {
            if server != nil {
                local = markBeforeProvisional
                provisionalDropped = true
            }
            markProvisional = false
            markBeforeProvisional = nil
        }
        let plan = NewsReadMarkMath.firstArrival(server: server, local: local, entries: entries,
                                                 windowMark: windowReadMark)
        if plan.readMark != readMark { readMark = plan.readMark }
        if plan.resend { resendIfAhead() }
        recompute()
        save()
        if plan.reload && (!userScrolled || provisionalDropped) {
            // A cached open whose window was built around another mark [M18]: a new window around
            // the server's, placed at its oldest unread row, unless the person already scrolled
            // (then the mark alone moves). Through revalidate, so it waits for the channel
            // documents to settle and never runs beside another first load.
            if provisionalDropped { userScrolled = false }
            pendingMarkReload = true
            if didLoadSnapshot && settleTask == nil && !isLoadingInitial && !isJumping { revalidate() }
        }
        endMarkWait()
    }

    /// 4.4 "resend on start": the phone holds a mark the server does not have (a write that never
    /// went out); send it once.
    private func resendIfAhead() {
        guard markServerKnown, !markResent, let m = readMark, NewsReadMarkMath.writable(m) else { return }
        if let a = markQueue.acked, m.pk <= a { return }
        markResent = true
        markQueue.mark(m.pk, now: Date())
        sendMark()
    }

    private func startMarkWait() {
        guard markWaitTask == nil, let me = uid else { return }
        markWaitTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(NewsReadMarkMath.coldWait * 1_000_000_000))
            guard let self, !Task.isCancelled, self.uid == me else { return }
            self.markWaitTask = nil
            self.markWaitDone = true
            self.revalidate()
        }
    }

    /// The server's mark (or its failure) is here: a cold open that waited for it goes on now.
    private func endMarkWait() {
        guard let t = markWaitTask else { return }
        t.cancel()
        markWaitTask = nil
        markWaitDone = true
        revalidate()
    }

    private func backgrounded() {
        guard uid != nil else { return }
        flushMark()
    }

    // MARK: - Sources and heads

    /// The channel set's heads: the live documents' (free) over the ones read for channels without one.
    private func currentHeads() -> [String: NewsChannelHead] {
        var out: [String: NewsChannelHead] = [:]
        for cid in sources.ids {
            if let h = sources.heads[cid] ?? fetchedHeads[cid] { out[cid] = h }
        }
        return out
    }

    private func refreshSources() {
        guard let me = uid else { return }
        sources = NewsAddedSources.snapshot(me: me)
        sourcesDirty = false
        applySourceDrops()
        recompute()
        // The follow list answered after a first load that ran without it: load again.
        if emptyBeforeSources, sources.loaded, entries.isEmpty, didLoadSnapshot, settleTask == nil, !isJumping,
           NewsFeature.isOn {
            emptyBeforeSources = false
            loadInitial()
        }
    }

    /// Rows of channels a load was just refused drop now, not at the next source refresh.
    private func applyBlockedDrops(_ newly: Set<String>) {
        guard !newly.isEmpty else { return }
        applySourceDrops()
    }

    /// Rows of channels no longer in the set (once both lists answered), refused this window, or
    /// whose post number is in the channel's `deletedPostSeqs` (SPEC 6.2 [M26], [B7]).
    private func applySourceDrops() {
        let heads = currentHeads()
        let ids = sources.ids
        let loaded = sources.loaded
        let kept = entries.filter { p in
            let cid = p.pos.cid
            if blocked.contains(cid) || goneHeads.contains(cid) { return false }
            if loaded && !ids.contains(cid) { return false }
            if p.postSeq > 0, let h = heads[cid], h.deletedPostSeqs.contains(p.postSeq) { return false }
            return true
        }
        if kept.count != entries.count {
            entries = kept
            save()
        }
        if loaded {
            fetchedHeads = fetchedHeads.filter { ids.contains($0.key) }
            checkedTop = checkedTop.filter { ids.contains($0.key) }
        }
    }

    /// `newestKnown` = the newest head over the set, leaving out channels whose head a `.newer` read
    /// already passed (checkedTop) or whose head row is in the window; `hasNewer` = it beats the top row.
    private func recompute() {
        let heads = currentHeads()
        var present = Set<String>()
        for p in entries { present.insert(p.pos.cid + "!" + p.pos.mid) }
        var best: NewsPosition? = nil
        for (cid, h) in heads where !blocked.contains(cid) {
            guard let top = h.top else { continue }
            if checkedTop[cid] == top.mid { continue }
            if present.contains(cid + "!" + top.mid) { continue }
            if best.map({ $0 < top }) ?? true { best = top }
        }
        if newestKnown != best { newestKnown = best }
        let newer: Bool = {
            guard serverWindowReady, !entries.isEmpty else { return false }
            if topTrimmed { return true }
            guard let best, let first = entries.first else { return false }
            return first.pos < best
        }()
        if hasNewer != newer { hasNewer = newer }
        // The dot after "Added" [M30]: anything newer than the mark (a head past the window, or a row).
        let newest = [best, entries.first?.pos].compactMap { $0 }.max()
        let unread = NewsReadMarkMath.hasUnread(newest: newest, readMark: readMark, markKnown: markKnown)
        if hasUnread != unread { hasUnread = unread }
    }

    /// Reads the heads of channels with no live document, at most every 5 min per channel, 6 at a time.
    private func fetchMissingHeads() {
        guard headsTask == nil, let me = uid else { return }
        let now = Date()
        let due = sources.missing.filter { cid in
            guard !blocked.contains(cid), !goneHeads.contains(cid) else { return false }
            guard let at = headsAskedAt[cid] else { return true }
            return now.timeIntervalSince(at) >= Self.headsInterval
        }
        guard !due.isEmpty else { return }
        for cid in due { headsAskedAt[cid] = now }
        headsTask = Task { @MainActor [weak self] in
            let got = await Self.readHeads(due)
            self?.headsArrived(got, uid: me)
        }
    }

    /// The heads read, and the channels whose read found nothing at all (failed reads are in neither).
    private nonisolated static func readHeads(_ cids: [String]) async -> (heads: [String: NewsChannelHead], gone: Set<String>) {
        var heads: [String: NewsChannelHead] = [:]
        var gone = Set<String>()
        var i = 0
        while i < cids.count {
            let chunk = Array(cids[i..<min(i + ChannelCursorMerge.maxInFlight, cids.count)])
            i += ChannelCursorMerge.maxInFlight
            let got = await withTaskGroup(of: (String, NewsFirestore.HeadRead).self,
                                          returning: [(String, NewsFirestore.HeadRead)].self) { group in
                for cid in chunk { group.addTask { (cid, await NewsFirestore.head(cid: cid)) } }
                var reads: [(String, NewsFirestore.HeadRead)] = []
                for await r in group { reads.append(r) }
                return reads
            }
            for (cid, r) in got {
                switch r {
                case .head(let h): heads[cid] = h
                case .gone: gone.insert(cid)
                case .failed: break
                }
            }
        }
        return (heads, gone)
    }

    private func headsArrived(_ got: (heads: [String: NewsChannelHead], gone: Set<String>), uid me: String) {
        headsTask = nil
        guard uid == me else { return }
        for (cid, h) in got.heads { fetchedHeads[cid] = h }
        goneHeads.formUnion(got.gone)
        applySourceDrops()
        recompute()
    }

    // MARK: - Edits and deletes on screen (SPEC 6.2 [B7][M23])

    /// At most every 10 min: the rows on screen read again (about 10 reads). A missing, deleted,
    /// held or now-filtered doc drops its row; an edited one replaces it.
    private func recheckOnScreen() {
        guard let me = uid, !entries.isEmpty else { return }
        if let at = lastRecheckAt, Date().timeIntervalSince(at) < Self.recheckInterval { return }
        lastRecheckAt = Date()
        let byId = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var rows = onScreen.compactMap { byId[$0] }
        if rows.isEmpty { rows = Array(entries.prefix(10)) }
        rows = Array(rows.prefix(12))
        var byChannel: [String: [NewsPost]] = [:]
        for p in rows { byChannel[p.pos.cid, default: []].append(p) }
        let epoch = loadEpoch
        let generation = windowGeneration
        Task { @MainActor [weak self] in
            let answers = await Self.readDocs(byChannel)
            self?.recheckArrived(answers, asked: byChannel, uid: me, epoch: epoch, generation: generation)
        }
    }

    private nonisolated static func readDocs(_ byChannel: [String: [NewsPost]]) async -> [String: [String: NewsPost?]] {
        var out: [String: [String: NewsPost?]] = [:]
        let now = NewsTime.nowMs()
        for (cid, posts) in byChannel {
            guard let docs = await NewsFirestore.messages(cid: cid, mids: posts.map { $0.pos.mid }) else { continue }
            var res: [String: NewsPost?] = [:]
            for p in posts {
                if let d = docs[p.pos.mid] {
                    res[p.id] = .some(NewsPostBuilder.build(cid: cid, mid: p.pos.mid, data: d, channel: p.channel, nowMs: now))
                } else {
                    res[p.id] = .some(nil)
                }
            }
            out[cid] = res
        }
        return out
    }

    private func recheckArrived(_ answers: [String: [String: NewsPost?]], asked: [String: [NewsPost]],
                                uid me: String, epoch: Int, generation: Int) {
        guard uid == me, epoch == loadEpoch, !answers.isEmpty else { return }
        var changed = false
        var next: [NewsPost] = []
        next.reserveCapacity(entries.count)
        for p in entries {
            guard let res = answers[p.pos.cid], let fresh = res[p.id] else { next.append(p); continue }
            if let fresh {
                // Same place in the list (createdAt does not change on an edit).
                if fresh != p { changed = true }
                next.append(fresh.pos == p.pos ? fresh : p)
            } else {
                changed = true
            }
        }
        guard changed else { return }
        entries = next
        recompute()
        save()
    }

    // MARK: - Merge plumbing

    private func runMerge(_ direction: NewsMergeDirection, boundary: NewsPosition?, limit: Int) async -> NewsMergeOutcome {
        let heads = currentHeads()
        var refs: [String: NewsChannelRef] = [:]
        var list: [NewsMergeSource] = []
        for cid in sources.ids.sorted() where !blocked.contains(cid) && !goneHeads.contains(cid) {
            if let h = heads[cid] {
                refs[cid] = h.ref
                // A known head with no post: nothing to read. Posts but no preview: unknown, read it.
                guard let top = h.top else {
                    if h.topUnknown { list.append(NewsMergeSource(cid: cid, top: nil)) }
                    continue
                }
                if direction == .newer, checkedTop[cid] == top.mid { continue }
                list.append(NewsMergeSource(cid: cid, top: top))
            } else {
                refs[cid] = NewsChannelRef(cid: cid, title: sources.fallbackTitles[cid] ?? "Channel", photoRef: nil,
                                           photoUrl: nil, verified: false, colorIndex: nil)
                list.append(NewsMergeSource(cid: cid, top: nil))
            }
        }
        let fetcher = NewsFirestorePageFetcher(channels: refs)
        var out = await ChannelCursorMerge.run(direction: direction, boundary: boundary, limit: limit,
                                               sources: list, fetcher: fetcher)
        // A post whose number was deleted lately drops even if its doc was read a moment before.
        out.posts = out.posts.filter { p in
            !(p.postSeq > 0 && (heads[p.pos.cid]?.deletedPostSeqs.contains(p.postSeq) ?? false))
        }
        return out
    }

    /// Newest first, each pk once.
    nonisolated static func sortedUnique(_ rows: [NewsPost]) -> [NewsPost] {
        var seen = Set<String>()
        // A collab post followed in both its channels shows once (owner 2026-12-19).
        var pairs = Set<String>()
        return rows.sorted { $1.pos < $0.pos }.filter { p in
            guard seen.insert(p.pk).inserted else { return false }
            if let k = p.collabKey { return pairs.insert(k).inserted }
            return true
        }
    }

    /// The window holds at most 600 rows: after a newer load the bottom goes (more older left), after
    /// an older load the top (more newer left).
    private func trim(keepTop: Bool) {
        guard entries.count > Self.windowCap else { return }
        if keepTop {
            entries = Array(entries.prefix(Self.windowCap))
            hasOlder = true
        } else {
            entries = Array(entries.suffix(Self.windowCap))
            serverWindowReady = true
            topTrimmed = true
            // The cut rows' channels must be read again by the next newer load.
            checkedTop = [:]
            hasNewer = true
        }
    }

    private func save() {
        guard let me = uid else { return }
        // A provisional mark is never kept on disk (it must not come back as this phone's mark).
        let kept = markProvisional ? markBeforeProvisional : readMark
        NewsAddedCache.save(NewsAddedSnapshot(entries: entries, readPk: kept?.pk, windowReadPk: windowReadMark?.pk,
                                              savedAt: NewsTime.nowMs(), hasOlder: hasOlder), uid: me)
    }

    // MARK: - Live heads

    /// Follows the follow list and the chat list (both observed, already live) while News is in use:
    /// a channel's new post moves its head, which moves `hasNewer` (0 reads).
    private func startObserving() {
        guard !observing else { return }
        observing = true
        if foregroundObserver == nil {
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { NewsAddedStore.shared.foregrounded() }
            }
        }
        if backgroundObserver == nil {
            backgroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { NewsAddedStore.shared.backgrounded() }
            }
        }
        track()
    }

    private func track() {
        guard observing else { return }
        trackToken &+= 1
        let token = trackToken
        withObservationTracking {
            _ = ChannelFollows.shared.conversations
            _ = ConversationsRepository.shared.conversations
            // News Settings picked folders: a folder edit changes which channels feed Added.
            if !NewsSettings.shared.folderIds.isEmpty { _ = ChatFoldersStore.shared.folders }
        } onChange: {
            Task { @MainActor in NewsAddedStore.shared.sourcesChanged(token) }
        }
    }

    /// `token`: the registration that fired; an older one (left from before a reset) is ignored, so
    /// there is only ever one registration.
    private func sourcesChanged(_ token: Int) {
        guard observing, token == trackToken else { return }
        track()
        guard !sourcesDirty else { return }
        sourcesDirty = true
        // One recompute per burst (at launch every channel document arrives on its own).
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, self.sourcesDirty, self.uid != nil else { return }
            self.refreshSources()
        }
    }

    private func foregrounded() {
        guard visible, NewsFeature.isOn, uid != nil, Auth.auth().currentUser?.uid == uid else { return }
        revalidate()
    }

    // MARK: - Account

    /// Everything back to empty (sign-out, another account). The disk copy is the caller's business.
    /// A mark still waiting for its 5 s timer is dropped on purpose: SessionWipe runs after
    /// Auth has signed out (and an account switch after the new one signed in), so it could not be
    /// written as the leaving account anyway. At most 5 s of reading is lost.
    func reset() {
        loadEpoch += 1
        restoreTask?.cancel(); restoreTask = nil
        initialTask?.cancel(); initialTask = nil
        newerTask = nil
        headsTask?.cancel(); headsTask = nil
        settleTask?.cancel(); settleTask = nil
        goneHeads = []
        topTrimmed = false
        openedFromCache = false
        lastNewerOkAt = nil
        emptyBeforeSources = false
        markTimer?.cancel(); markTimer = nil
        markWaitTask?.cancel(); markWaitTask = nil
        FirestoreHub.drop([markListener])
        markListener = nil
        markQueue = NewsMarkQueue()
        markServerKnown = false
        markKnown = false
        markWaitDone = false
        markResent = false
        userScrolled = false
        pendingMarkReload = false
        listenerRefused = false
        writesRefused = false
        markProvisional = false
        markBeforeProvisional = nil
        uid = nil
        sources = NewsSourceSnapshot()
        fetchedHeads = [:]
        headsAskedAt = [:]
        checkedTop = [:]
        blocked = []
        serverWindowReady = false
        lastRecheckAt = nil
        onScreen = []
        visible = false
        observing = false
        sourcesDirty = false
        entries = []
        readMark = nil
        windowReadMark = nil
        newestKnown = nil
        hasNewer = false
        hasOlder = false
        hasError = false
        hasUnread = false
        isLoadingInitial = false
        isLoadingNewer = false
        isLoadingOlder = false
        isJumping = false
        loadOlderFailed = false
        loadNewerFailed = false
        didLoadSnapshot = false
        windowGeneration += 1
        anchor = .readMark
    }

    private func resetForAccount(_ me: String) {
        reset()
        uid = me
    }
}
