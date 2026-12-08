import Foundation
import Observation
import UIKit
import FirebaseAuth
import FirebaseFirestore

/// A short message under the News page (SPEC 6.4): "No new posts right now", "<channel> hidden" with
/// Undo. The page draws `NewsForYouStore.toast`; the action button calls `performToastAction`.
struct NewsToast: Identifiable, Equatable {
    enum Action: Equatable {
        case plain
        case unhideChannel(cid: String)
    }
    let id: UUID
    let text: String
    let action: Action
    /// Seconds on screen.
    let duration: Double

    init(text: String, action: Action = .plain, duration: Double = 3) {
        id = UUID()
        self.text = text
        self.action = action
        self.duration = duration
    }

    var actionTitle: String? {
        if case .unhideChannel = action { return "Undo" }
        return nil
    }
}

/// FOR YOU: server-ranked posts from public channels (newsfeed SPEC 6.4, 5.3).
///
/// - Opens from the disk copy (no skeleton), then the open rule: no posts -> first load
///   (`limit 100`, `restore` when there was no disk copy); else a refresh at most every 10 min.
/// - Refresh (open / pull / reload) = `refresh: true, limit 100`, new posts on top; load more =
///   `limit 40` at the end. `gone` posts and hidden channels / posts are dropped from every batch and
///   from the disk copy. A refresh never cancels a load more; a reload gives the old rows back after
///   5 s and still applies a late answer.
/// - Votes, hides and unhides go through `NewsVoteQueue` (sent at once, in order).
/// - Stamped with its account: an answer for another account is dropped.
/// - TOPIC CHIPS (owner 2026-12-03): `selectTopic` puts All's rows and paging aside untouched and
///   loads the chip's own feed (`newsForYou` with `topic`, first page as a restore, then refresh / load
///   more as usual), never written to disk. All (or the same chip again) gives All's rows back as they
///   were. Not saved: every launch starts on All. A server that answers a topic call as All (the
///   rollout is off for this account) sends the list back to All and hides the row (`topicsRefused`).
@MainActor @Observable final class NewsForYouStore {
    static let shared = NewsForYouStore()
    /// First load / refresh size and load-more size (SPEC 6.4).
    static let pageSize = 100
    static let moreSize = 40
    /// A reload's old rows come back after this long without an answer (s).
    static let giveBackAfter: Double = 5
    /// "You're all caught up" shows under fewer posts than this.
    static let caughtUpBelow = 10
    /// Timings of the hidden panel (ANIMATIONS 12).
    static let fadeOut: Double = 0.16
    static let channelFadeStart: Double = 0.45
    static let channelFadeStep: Double = 0.12
    static let channelFadeMax = 8
    static let panelStay: Double = 1.7
    static let toastSeconds: Double = 5

    var items: [NewsItem] = []
    var didLoadSnapshot = false
    var isRefreshing = false
    var isLoadingMore = false
    var exhausted = false
    var caughtUp = false
    var firstLoadFailed = false
    var loadMoreFailed = false
    var lastRefreshAt: Date? = nil
    /// The phone is picking its own rows after an empty server answer (`fillFallback`): the list
    /// keeps its skeleton rather than flashing "No posts for you yet" first.
    var isFillingFallback = false
    var freshKeys: [String] = []
    var seenFresh: Set<String> = []
    /// Persisted; every batch and the cache are filtered by these.
    var hiddenChannels: Set<String> = []
    var hiddenPostKeys: Set<String> = []
    /// Show more state, by pk.
    var expandedPosts: Set<String> = []
    /// Item ids on their way out (a post id, or "hidden-<post id>" for a panel): no taps, swipes or
    /// long presses, and the row fades.
    var leavingIds: Set<String> = []
    /// The Hidden Channels page's rows, newest first.
    var hiddenChannelList: [NewsHiddenChannel] = []
    /// Votes cast on this phone, by pk.
    var votes: [String: NewsVoteState] = [:]
    var toast: NewsToast? = nil
    /// The topic chip on; nil = All.
    var topic: NewsTopicKey? = nil
    /// The server answered a topic call as All this session: the topic filter stays hidden.
    var topicsRefused = false

    /// Posts in the list now.
    var postCount: Int {
        core.reduce(0) { n, item in
            if case .post = item { return n + 1 }
            return n
        }
    }

    /// Fresh posts not yet seen.
    var hasUnseenFresh: Bool { freshKeys.contains { !seenFresh.contains($0) } }

    @ObservationIgnored private var core: [NewsItem] = []
    @ObservationIgnored private var uid: String?
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var visible = false
    @ObservationIgnored private var hadCache = false
    @ObservationIgnored private var reloadStash: [NewsItem]?
    @ObservationIgnored private var giveBackTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    /// The refresh running now (open, pull or reload): a pull that comes while it runs waits for it
    /// and takes its answer; a reload goes after it (refresh check 2026-12-03, B6).
    @ObservationIgnored private var runningRefresh: Task<NewsPullOutcome, Never>?
    @ObservationIgnored private var refreshToken = 0
    @ObservationIgnored private var fullCache: [String: NewsPost] = [:]
    @ObservationIgnored private var hiddenKeyOrder: [String] = []
    @ObservationIgnored private var voteOrder: [String] = []
    @ObservationIgnored private var observing = false
    /// Changes on every topic switch: an answer asked for the feed shown before is dropped.
    @ObservationIgnored private var feedGen = 0
    /// All's list while a topic is shown, exactly as it was.
    @ObservationIgnored private var allStash: AllStash?

    private struct AllStash {
        var core: [NewsItem]
        var exhausted: Bool
        var caughtUp: Bool
        var firstLoadFailed: Bool
        var loadMoreFailed: Bool
        var lastRefreshAt: Date?
        var fallbackActive: Bool
        var hadCache: Bool
    }

    // MARK: - Showing

    /// A row on its way out takes no taps, swipes or long presses.
    func isLeaving(_ postId: String) -> Bool {
        leavingIds.contains(postId) || leavingIds.contains("hidden-" + postId)
    }

    func voteState(_ post: NewsPost) -> NewsVoteState { votes[post.pk] ?? .cleared }

    /// For you shown (segment selected, page appeared, app back with it on screen).
    func appear() {
        // ⛔ ACCOUNT FIRST, THEN VISIBLE (2026-12-08, the real cause of the skeleton that never
        // ended): on a cold launch `ensureAccount` meets a new uid and runs `reset()`, which clears
        // `visible`; set before it, the flag was wiped, so the disk read's "visible? then open" never
        // asked the server and only a pull did.
        guard ensureAccount() != nil else {
            visible = true
            retryAppear()
            return
        }
        visible = true
        NewsInterestsStore.shared.load()
        NewsAPI.warm()
        runOpenRule()
    }

    /// ⛔ THE FIRST OPEN WAITED FOREVER (owner 2026-12-08: "skeleton the first time is not ending,
    /// it runs a lifetime if I don't refresh"). On a fresh launch the page appears before News is
    /// known to be on for me (the features doc) or before sign-in is back, so `appear` found no
    /// account and nothing ever asked again; only a pull did. Ask again every half second while the
    /// page stays up, for 30 s.
    @ObservationIgnored private var appearRetryTask: Task<Void, Never>?

    private func retryAppear() {
        guard appearRetryTask == nil else { return }
        appearRetryTask = Task { @MainActor [weak self] in
            // Every half second while the page is up, however long sign-in or the features doc
            // takes (a slow network went past the old 30 s cap and stuck again).
            while true {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, self.visible else { break }
                if self.ensureAccount() != nil {
                    self.appearRetryTask = nil
                    self.appear()
                    return
                }
            }
            self?.appearRetryTask = nil
        }
    }

    /// For you no longer on screen (another segment, page left). The page calls this.
    func disappear() {
        visible = false
    }

    /// The fresh posts among `rows` (post rows on the list, in order, with frames) that count as seen.
    func noteVisible(rows: [(pk: String, frame: CGRect)], viewport: CGRect) {
        guard hasUnseenFresh else { return }
        let fresh = Set(freshKeys).subtracting(seenFresh)
        let seen = NewsForYouMerge.seen(fresh: fresh, rows: rows, viewport: viewport)
        guard !seen.isEmpty else { return }
        seenFresh.formUnion(seen)
    }

    /// The "New posts" pill: unseen fresh posts above the first visible row.
    func freshPillVisible(above firstVisiblePostId: String?) -> Bool {
        guard hasUnseenFresh, let firstVisiblePostId else { return false }
        let fresh = Set(freshKeys).subtracting(seenFresh)
        for item in core {
            guard case .post(let p) = item else { continue }
            if p.id == firstVisiblePostId { return false }
            if fresh.contains(p.pk) { return true }
        }
        return false
    }

    func markFreshSeen(_ pks: [String]) {
        let add = Set(pks).intersection(freshKeys).subtracting(seenFresh)
        if !add.isEmpty { seenFresh.formUnion(add) }
    }

    /// The interests list or its `ready` changed: the block shows or goes.
    func interestsChanged() {
        publish()
    }

    func toggleExpanded(_ post: NewsPost) {
        if expandedPosts.contains(post.pk) { expandedPosts.remove(post.pk) } else { expandedPosts.insert(post.pk) }
    }

    // MARK: - Topic chips (2026-12-03)

    /// Shows `key`'s feed (nil = All). The list shows its skeleton until the chip's first page is in;
    /// All comes back with the rows, paging and state it had. The list calls this (it lands a running
    /// mode change and the pull drop first).
    func selectTopic(_ key: NewsTopicKey?) {
        guard ensureAccount() != nil, didLoadSnapshot, key != topic else { return }
        feedGen += 1
        giveBackTask?.cancel()
        giveBackTask = nil
        if topic == nil {
            // During a reload the old rows are All's real ones.
            allStash = AllStash(core: reloadStash ?? core, exhausted: exhausted, caughtUp: caughtUp,
                                firstLoadFailed: firstLoadFailed, loadMoreFailed: loadMoreFailed,
                                lastRefreshAt: lastRefreshAt, fallbackActive: fallbackActive, hadCache: hadCache)
        }
        reloadStash = nil
        topic = key
        isRefreshing = false
        // The running refresh belongs to the feed that is leaving: nothing waits for it.
        runningRefresh = nil
        isLoadingMore = false
        isFillingFallback = false
        leavingIds = []
        freshKeys = []
        seenFresh = []
        if key != nil {
            core = []
            exhausted = false
            caughtUp = false
            firstLoadFailed = false
            loadMoreFailed = false
            lastRefreshAt = nil
            fallbackActive = false
            publish()
            Task { @MainActor [weak self] in _ = await self?.refresh(reason: .open) }
        } else {
            if let s = allStash {
                // Anything hidden while the topic was on stays hidden in All too.
                core = s.core.filter { item in
                    switch item {
                    case .post(let p): return !hiddenChannels.contains(p.channel.cid) && !hiddenPostKeys.contains(p.pk)
                    case .hidden: return false
                    default: return true
                    }
                }
                exhausted = s.exhausted
                caughtUp = s.caughtUp
                firstLoadFailed = s.firstLoadFailed
                loadMoreFailed = s.loadMoreFailed
                lastRefreshAt = s.lastRefreshAt
                fallbackActive = s.fallbackActive
                hadCache = s.hadCache
            }
            allStash = nil
            saveCache()
            publish()
            if visible { runOpenRule() }
        }
    }

    /// FILTER TOPICS WITH MANY (owner 2026-12-03): the topics turned off changed and the server has
    /// the list. All starts over under its skeleton: the first page is a restore, so the recent posts
    /// the server still allows come back first, without the topics now off (the server filters).
    /// While one topic is shown, All starts over when it comes back instead. The list calls this
    /// (it lands a running mode change and the pull drop first).
    func topicsExcludedChanged() {
        guard ensureAccount() != nil, didLoadSnapshot else { return }
        if topic != nil {
            allStash?.core = []
            allStash?.exhausted = false
            allStash?.caughtUp = false
            allStash?.firstLoadFailed = false
            allStash?.loadMoreFailed = false
            allStash?.lastRefreshAt = nil
            allStash?.fallbackActive = false
            allStash?.hadCache = false
            return
        }
        feedGen += 1
        giveBackTask?.cancel()
        giveBackTask = nil
        reloadStash = nil
        isRefreshing = false
        // The running refresh asked with the old list: nothing waits for it, its answer is dropped.
        runningRefresh = nil
        isLoadingMore = false
        isFillingFallback = false
        leavingIds = []
        freshKeys = []
        seenFresh = []
        core = []
        exhausted = false
        caughtUp = false
        firstLoadFailed = false
        loadMoreFailed = false
        lastRefreshAt = nil
        fallbackActive = false
        hadCache = false
        // The disk copy goes too, so a launch before the first page is in starts with a restore.
        saveCache()
        publish()
        Task { @MainActor [weak self] in _ = await self?.refresh(reason: .open) }
    }

    /// The server filtered by something other than what was asked (the rollout is off for this
    /// account): back to All, and the row hides for the rest of the session.
    private func topicRefused() {
        topicsRefused = true
        selectTopic(nil)
    }

    // MARK: - Loading

    func loadMore() {
        guard let me = ensureAccount(), didLoadSnapshot, !isLoadingMore, !isRefreshing, !exhausted,
              postCount > 0 else { return }
        isLoadingMore = true
        loadMoreFailed = false
        let ep = epoch
        let fg = feedGen
        let asked = topic
        Task { @MainActor [weak self] in
            var page: NewsForYouPage? = nil
            do {
                page = try await NewsAPI.forYou(refresh: false, restore: false, limit: NewsForYouStore.moreSize,
                                                topic: asked)
            } catch {}
            guard let self, self.epoch == ep, self.feedGen == fg, self.uid == me else { return }
            self.isLoadingMore = false
            // Only a chip's call can be refused; All ignores whatever the answer echoes.
            if asked != nil, let page, page.topic != asked {
                self.topicRefused()
                return
            }
            guard let page else {
                self.loadMoreFailed = true
                self.publish()
                return
            }
            let base = self.reloadStash ?? self.core
            let r = self.merged(base, page, refresh: false)
            if self.reloadStash != nil { self.reloadStash = r.items } else { self.core = r.items }
            // A page whose posts were all dropped here (hidden channels, Not Interested, repeats) is
            // not the end while the server says it has more: ask again, up to `emptyPagesMax` in a row.
            let askAgain = r.added == 0 && !page.exhausted && self.emptyPages < NewsForYouStore.emptyPagesMax
            self.emptyPages = r.added > 0 || page.exhausted ? 0 : (askAgain ? self.emptyPages + 1 : 0)
            self.exhausted = page.exhausted || (r.added == 0 && !askAgain)
            self.saveCache()
            self.publish()
            if askAgain { self.loadMore() }
        }
    }

    static let emptyPagesMax = 3
    /// Load-more pages in a row that added no rows although the server had more.
    @ObservationIgnored private var emptyPages = 0

    /// Refresh (open / pull / reload). With no posts it is the first load. The answer says how many
    /// new posts came; a pull that finds none shows "No new posts right now".
    /// One refresh at a time. While one runs: open does nothing, a pull waits for it and answers with
    /// its outcome (the drop keeps loading until it lands), a reload waits and then runs.
    func refresh(reason: NewsRefreshReason) async -> NewsPullOutcome {
        guard ensureAccount() != nil, didLoadSnapshot else { return .nothing }
        let ep = epoch
        let fg = feedGen
        while let running = runningRefresh {
            if reason == .open { return .nothing }
            let outcome = await running.value
            if reason == .pull { return outcome }
            // A reload asked for a feed (or account) that has gone since: the new one's own open
            // refresh is enough, no second server call that burns its served list.
            guard epoch == ep, feedGen == fg else { return .nothing }
        }
        refreshToken += 1
        let token = refreshToken
        let task = Task { @MainActor [weak self] () -> NewsPullOutcome in
            guard let self else { return .nothing }
            let outcome = await self.runRefresh(reason: reason)
            if self.refreshToken == token { self.runningRefresh = nil }
            return outcome
        }
        runningRefresh = task
        return await task.value
    }

    /// A pull's posts went in while the list was scrolled away from them: they count as fresh, so
    /// the "New posts" pill shows until they are seen (refresh check 2026-12-03, B12).
    func markPulledFresh(_ pks: [String]) {
        guard !pks.isEmpty else { return }
        freshKeys = pks
        seenFresh = []
    }

    private func runRefresh(reason: NewsRefreshReason) async -> NewsPullOutcome {
        guard let me = ensureAccount(), didLoadSnapshot else { return .nothing }
        // Rows the phone picked itself (`fillFallback`) are not the server's: ask as a first load.
        // They stay on screen while the server is asked, and give way only to a real answer.
        let wasFallback = fallbackActive
        let first = (postCount == 0 || wasFallback) && (reloadStash?.isEmpty ?? true)
        let ep = epoch
        let fg = feedGen
        let asked = topic
        let startedAt = Date()
        isRefreshing = true
        if first { firstLoadFailed = false }
        if reason != .open {
            freshKeys = []
            seenFresh = []
        }
        if reason == .reload, !first {
            reloadStash = core
            core = []
            publish()
            scheduleGiveBack(ep)
        }
        var page: NewsForYouPage? = nil
        var failure: NewsError? = nil
        for attempt in 0..<2 {
            do {
                // A chip keeps no disk copy: its first page is always a restore (its recent posts again).
                // ⛔ The pull keeps the full 60 s too: the server marks a refresh's posts served (and
                // moves its pool mark) when it answers, so an answer the phone gave up on is gone from
                // every later refresh. The drop stops at 12 s on its own; a late answer still goes in.
                page = try await NewsAPI.forYou(refresh: !first, restore: first && (!hadCache || asked != nil),
                                                limit: NewsForYouStore.pageSize, topic: asked)
                failure = nil
            } catch {
                failure = NewsError(error)
            }
            // NEWS_RETRY (no pool yet, build busy): once more after 2 s.
            guard attempt == 0, failure?.isServerRetry == true, epoch == ep, feedGen == fg else { break }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard epoch == ep, feedGen == fg else { break }
        }
        guard epoch == ep, feedGen == fg, uid == me, Auth.auth().currentUser?.uid == me else { return .failed }
        // Only a chip's call can be refused; All ignores whatever the answer echoes (a stray echo
        // must never leave All without its rows).
        if asked != nil, let page, page.topic != asked {
            isRefreshing = false
            topicRefused()
            return .failed
        }
        isRefreshing = false
        giveBackTask?.cancel()
        giveBackTask = nil
        let base = reloadStash ?? core
        reloadStash = nil
        guard let page else {
            core = base
            if first, postCount == 0 { firstLoadFailed = true }
            publish()
            // The server could not answer: the phone's own pick rather than an error page (All only;
            // a chip's own error row offers Retry).
            if first, postCount == 0, asked == nil { await fillFallback(me, ep) }
            return .failed
        }
        lastRefreshAt = Date()
        if !first { exhausted = false }
        caughtUp = page.caughtUp
        let r = merged(wasFallback ? [] : base, page, refresh: !first)
        if wasFallback, !r.items.contains(where: NewsForYouStore.isPost) {
            // Still nothing from the server: the phone's pick stays as it is.
            caughtUp = false
            exhausted = true
            publish()
            if reason == .pull, pullDropStillOut(since: startedAt) { show(NewsToast(text: "No new posts right now")) }
            return .nothing
        }
        fallbackActive = false
        core = r.items
        if first {
            exhausted = page.exhausted && r.added == 0
        }
        if reason == .open, !first, !r.fresh.isEmpty {
            freshKeys = r.fresh
            seenFresh = []
        }
        // The disk copy first, then the rows (SPEC 6.4 [M74]).
        saveCache()
        publish()
        // ⛔ NEVER THE BARE EMPTY PAGE WHILE POSTS EXIST (owner 2026-12-03, "No posts for you yet /
        // Refresh"). The server's pick came back empty (channels not tagged yet, or every listed
        // channel is the reader's own): the phone fills For you itself (`fillFallback`).
        if postCount == 0, asked == nil { await fillFallback(me, ep) }
        if reason == .pull, r.added == 0, !fallbackActive, pullDropStillOut(since: startedAt) {
            show(NewsToast(text: "No new posts right now"))
        }
        return r.added > 0 ? .posts(r.added) : .nothing
    }

    /// A pull's answer that comes after the list's drop gave up (12 s, "Couldn't refresh") says
    /// nothing more: no "No new posts right now" on top of that toast.
    private func pullDropStillOut(since start: Date) -> Bool {
        Date().timeIntervalSince(start) < NewsPullGate.deadline - 0.25
    }

    nonisolated static func isPost(_ item: NewsItem) -> Bool {
        if case .post = item { return true }
        return false
    }

    // MARK: - The phone's own pick (owner 2026-12-03)

    /// The rows on screen were picked by the phone, not the server (see `fillFallback`).
    @ObservationIgnored private var fallbackActive = false
    /// Channels asked, posts per channel, rows kept.
    static let fallbackChannels = 12
    static let fallbackPerChannel = 5
    static let fallbackMax = 40

    /// FOR YOU WHEN THE SERVER HAS NOTHING: the newest posts of the channels this account already
    /// reads (followed, News-only follows, and run ones; the same set Added reads, so every read is
    /// one the rules already allow), ranked by `NewsForYouFallbackRank`. At most 12 channels with a
    /// post in the last week, 5 posts each: a capped, one-off cost, only when the server answered
    /// empty. No load more (`exhausted`), never written to the disk copy, and the next refresh asks
    /// the server again as a first load.
    private func fillFallback(_ me: String, _ ep: Int) async {
        let fg = feedGen
        isFillingFallback = true
        defer { if epoch == ep, feedGen == fg { isFillingFallback = false } }
        // The channel lists answer a moment after launch: wait up to 3 s for them.
        var snap = NewsAddedSources.snapshot(me: me)
        var waited = 0
        while !snap.loaded, waited < 6 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard epoch == ep, feedGen == fg, uid == me else { return }
            snap = NewsAddedSources.snapshot(me: me)
            waited += 1
        }
        let weekAgo = NewsTime.nowMs() - 7 * 86_400_000
        var refs: [String: NewsChannelRef] = [:]
        var order: [(cid: String, ms: Int64)] = []
        for cid in snap.ids where !hiddenChannels.contains(cid) {
            if let h = snap.heads[cid] {
                if let top = h.top {
                    guard top.ms >= weekAgo else { continue }
                    order.append((cid: cid, ms: top.ms))
                } else if h.topUnknown {
                    order.append((cid: cid, ms: 0))
                } else {
                    continue
                }
                refs[cid] = h.ref
            } else {
                refs[cid] = NewsChannelRef(cid: cid, title: snap.fallbackTitles[cid] ?? "Channel", photoRef: nil,
                                           photoUrl: nil, verified: false, colorIndex: nil)
                order.append((cid: cid, ms: 0))
            }
        }
        let picked = order.sorted { $0.ms != $1.ms ? $0.ms > $1.ms : $0.cid < $1.cid }
            .prefix(Self.fallbackChannels).map { $0.cid }
        guard !picked.isEmpty else { return }
        let fetcher = NewsFirestorePageFetcher(channels: refs)
        let per = Self.fallbackPerChannel
        var found: [NewsPost] = []
        await withTaskGroup(of: [NewsPost].self) { group in
            for cid in picked {
                group.addTask {
                    let result = await fetcher.page(cid: cid, direction: .older, boundary: nil, limit: per)
                    if case .success(let page) = result { return page.posts }
                    return []
                }
            }
            for await list in group { found.append(contentsOf: list) }
        }
        guard epoch == ep, feedGen == fg, topic == nil, uid == me, postCount == 0 || fallbackActive else { return }
        let keep = found.filter { !hiddenChannels.contains($0.channel.cid) && !hiddenPostKeys.contains($0.pk) }
        let ranked = NewsForYouFallbackRank.rank(keep, nowMs: NewsTime.nowMs(), max: Self.fallbackMax)
        guard !ranked.isEmpty else { return }
        fallbackActive = true
        exhausted = true
        caughtUp = false
        firstLoadFailed = false
        core = ranked.map { NewsItem.post($0) }
        publish()
    }

    /// Retry from a status row: the first load, or the failed load more.
    func retry() {
        if postCount == 0 {
            Task { @MainActor [weak self] in _ = await self?.refresh(reason: .open) }
        } else {
            loadMore()
        }
    }

    /// The full message for an Expanded row cut short or an album (SPEC 6.5): one read, kept in memory.
    /// nil when it cannot be had (the row keeps the pool data).
    func fullPost(for post: NewsPost) async -> NewsPost? {
        guard post.truncated || post.type == .album else { return post }
        if let hit = fullCache[post.pk] { return hit }
        guard let me = ensureAccount() else { return nil }
        let ref = FirestoreHub.db.collection("conversations").document(post.channel.cid)
            .collection("messages").document(post.pos.mid)
        let data: [String: Any]?
        do {
            data = try await ref.getDocument().data()
        } catch {
            return nil
        }
        guard uid == me, let data,
              var full = NewsPostBuilder.build(cid: post.channel.cid, mid: post.pos.mid, data: data,
                                               channel: post.channel, nowMs: NewsTime.nowMs()) else { return nil }
        full.rec = post.rec
        // The server's quote, forward source and reply win over the message's own copies (its quote
        // is checked per reader and carries the seal).
        full.quote = post.quote ?? full.quote
        full.forwardRef = post.forwardRef ?? full.forwardRef
        full.forwardPhoto = post.forwardPhoto ?? full.forwardPhoto
        full.replyText = post.replyText ?? full.replyText
        if fullCache.count >= 200 { fullCache.removeAll() }
        fullCache[post.pk] = full
        return full
    }

    // MARK: - Votes and hiding

    /// Interesting (like: true) toggles; Not Interested goes through the hidden panel.
    func vote(_ post: NewsPost, like: Bool) {
        guard like else {
            notInterested(post)
            return
        }
        guard ensureAccount() != nil else { return }
        let cid = post.channel.cid, mid = post.pos.mid
        switch voteState(post) {
        case .liked:
            setVote(post.pk, .cleared)
            NewsVoteQueue.shared.enqueue(cid: cid, mid: mid, action: .undo)
        case .disliked:
            // The server's `like` on a disliked post only takes the dislike away (SPEC 5.4), so the
            // dislike is undone first and the like then lands on a clean post.
            setVote(post.pk, .liked)
            NewsVoteQueue.shared.enqueue(cid: cid, mid: mid, action: .undo)
            NewsVoteQueue.shared.enqueue(cid: cid, mid: mid, action: .like)
        case .cleared:
            setVote(post.pk, .liked)
            NewsVoteQueue.shared.enqueue(cid: cid, mid: mid, action: .like)
        }
        // The reference app says what Interesting does (owner 2026-12-08); our own words.
        if voteState(post) == .liked { ToastNotice.show("You'll see more posts like this.") }
        saveHidden()
    }

    /// Not Interested: dislike sent, the row fades (0.16 s), then the "Post hidden" panel takes its
    /// place. The post never comes back unless Undo.
    func notInterested(_ post: NewsPost) {
        guard ensureAccount() != nil, !leavingIds.contains(post.id), !hiddenPostKeys.contains(post.pk) else { return }
        // The server's `dislike` on a liked post only takes the like away (SPEC 5.4): undo it first,
        // so the post ends disliked there too (and the panel's Undo then leaves no vote).
        if voteState(post) == .liked {
            NewsVoteQueue.shared.enqueue(cid: post.channel.cid, mid: post.pos.mid, action: .undo)
        }
        setVote(post.pk, .disliked)
        NewsVoteQueue.shared.enqueue(cid: post.channel.cid, mid: post.pos.mid, action: .dislike)
        addHiddenKey(post.pk)
        saveHidden()
        guard indexOfPost(post.id) != nil else {
            saveCache()
            return
        }
        leavingIds.insert(post.id)
        after(NewsForYouStore.fadeOut) { s in
            s.leavingIds.remove(post.id)
            guard s.hiddenPostKeys.contains(post.pk), let i = s.indexOfPost(post.id) else { return }
            s.core[i] = .hidden(NewsHiddenState(post: post, phase: .asking))
            s.saveCache()
            s.publish()
        }
    }

    /// "Don't show posts like this": the dislike stays; the panel says so and leaves.
    func hidePostOnly(_ post: NewsPost) {
        guard ensureAccount() != nil, let i = indexOfPanel(post.id) else { return }
        core[i] = .hidden(NewsHiddenState(post: post, phase: .postHidden))
        publish()
        removePanel(post, after: NewsForYouStore.panelStay, thenToast: nil)
    }

    /// "Don't show posts from <channel>": sent at once; the channel's other posts fade one by one, the
    /// panel leaves, then a 5 s toast offers Undo.
    func hideChannel(from post: NewsPost) {
        guard ensureAccount() != nil else { return }
        let cid = post.channel.cid
        let title = post.channel.title
        if !hiddenChannels.contains(cid) {
            hiddenChannels.insert(cid)
            hiddenChannelList.removeAll { $0.cid == cid }
            hiddenChannelList.insert(NewsHiddenChannel(cid: cid, title: title, photoRef: post.channel.photoRef,
                                                       mid: post.pos.mid, at: NewsTime.nowMs()), at: 0)
            if hiddenChannelList.count > NewsHiddenSnapshot.cap {
                let drop = hiddenChannelList.suffix(hiddenChannelList.count - NewsHiddenSnapshot.cap).map(\.cid)
                hiddenChannelList.removeLast(hiddenChannelList.count - NewsHiddenSnapshot.cap)
                hiddenChannels.subtract(drop)
            }
            NewsVoteQueue.shared.enqueue(cid: cid, mid: post.pos.mid, action: .hide_channel)
            saveHidden()
        }
        let others: [NewsPost] = core.compactMap {
            if case .post(let p) = $0, p.channel.cid == cid, p.id != post.id { return p }
            return nil
        }
        for (i, p) in others.enumerated() {
            let delay = NewsForYouStore.channelFadeStart + NewsForYouStore.channelFadeStep
                * Double(min(i, NewsForYouStore.channelFadeMax - 1))
            after(delay) { s in
                guard s.hiddenChannels.contains(cid), s.indexOfPost(p.id) != nil else { return }
                s.leavingIds.insert(p.id)
                s.after(NewsForYouStore.fadeOut) { s in
                    s.leavingIds.remove(p.id)
                    if let j = s.indexOfPost(p.id) { s.core.remove(at: j) }
                    s.publish()
                }
            }
        }
        let toast = NewsToast(text: "\(title) hidden", action: .unhideChannel(cid: cid),
                              duration: NewsForYouStore.toastSeconds)
        if let i = indexOfPanel(post.id) {
            core[i] = .hidden(NewsHiddenState(post: post, phase: .channelHidden))
            publish()
            let n = min(others.count, NewsForYouStore.channelFadeMax)
            let stay = max(NewsForYouStore.panelStay,
                           NewsForYouStore.channelFadeStart + NewsForYouStore.channelFadeStep * Double(n) + 0.6)
            removePanel(post, after: stay, thenToast: toast)
        } else {
            saveCache()
            show(toast)
        }
    }

    /// Stops hiding a channel (toast Undo, Hidden Channels page). Rows already removed stay removed.
    /// Also sent for a channel this phone does not know as hidden (the server keeps its own list,
    /// which outlives this phone's files); then without a mid.
    func unhideChannel(_ cid: String) {
        guard ensureAccount() != nil, !cid.isEmpty else { return }
        let mid = hiddenChannelList.first(where: { $0.cid == cid })?.mid ?? ""
        hiddenChannels.remove(cid)
        hiddenChannelList.removeAll { $0.cid == cid }
        NewsVoteQueue.shared.enqueue(cid: cid, mid: mid, action: .unhide_channel)
        saveHidden()
    }

    /// The server's hidden channels (`newsInterests`, oldest first; S2 review fix 12): channels hidden
    /// before a reinstall or on another phone join the local list (no title known: the page names them
    /// from a chat it knows, else "Channel"), so they can be unhidden here. Nothing is sent.
    func seedServerHidden(_ cids: [String]) {
        guard ensureAccount() != nil else { return }
        var added = false
        for cid in cids where !cid.isEmpty && !hiddenChannels.contains(cid) {
            hiddenChannels.insert(cid)
            hiddenChannelList.append(NewsHiddenChannel(cid: cid, title: "", photoRef: nil, mid: "", at: 0))
            added = true
        }
        guard added else { return }
        if hiddenChannelList.count > NewsHiddenSnapshot.cap {
            let drop = hiddenChannelList.suffix(hiddenChannelList.count - NewsHiddenSnapshot.cap).map(\.cid)
            hiddenChannelList.removeLast(hiddenChannelList.count - NewsHiddenSnapshot.cap)
            hiddenChannels.subtract(drop)
        }
        saveHidden()
        publish()
    }

    /// Undo on the panel (or on a row still fading out): `undo` sent (never a like), the post back.
    func undoHidden(_ post: NewsPost) {
        guard ensureAccount() != nil else { return }
        let panelPhase: NewsHiddenState.Phase? = indexOfPanel(post.id).flatMap {
            if case .hidden(let h) = core[$0] { return h.phase }
            return nil
        }
        if panelPhase == .channelHidden { unhideChannel(post.channel.cid) }
        hiddenPostKeys.remove(post.pk)
        hiddenKeyOrder.removeAll { $0 == post.pk }
        if voteState(post) == .disliked {
            setVote(post.pk, .cleared)
            NewsVoteQueue.shared.enqueue(cid: post.channel.cid, mid: post.pos.mid, action: .undo)
        }
        saveHidden()
        leavingIds.remove(post.id)
        let leaveId = "hidden-" + post.id
        // 12.13: the panel fades first (0.16 s), then the post takes its slot and rises in (the
        // list delays that rise by 0.08 s). A row still fading (no panel yet) comes back at once.
        guard indexOfPanel(post.id) != nil, !leavingIds.contains(leaveId) else {
            leavingIds.remove(leaveId)
            if let i = indexOfPanel(post.id) { core[i] = .post(post) }
            saveCache()
            publish()
            return
        }
        leavingIds.insert(leaveId)
        publish()
        after(NewsForYouStore.fadeOut) { s in
            s.leavingIds.remove(leaveId)
            guard !s.hiddenPostKeys.contains(post.pk), let i = s.indexOfPanel(post.id) else {
                s.publish()
                return
            }
            s.core[i] = .post(post)
            s.saveCache()
            s.publish()
        }
    }

    // MARK: - Toast

    func performToastAction(_ t: NewsToast) {
        if case .unhideChannel(let cid) = t.action { unhideChannel(cid) }
        dismissToast()
    }

    func dismissToast() {
        toastTask?.cancel()
        toastTask = nil
        toast = nil
    }

    // MARK: - Account

    /// Everything back to empty (sign-out, another account). The disk copy is the caller's business.
    func reset() {
        epoch += 1
        giveBackTask?.cancel(); giveBackTask = nil
        toastTask?.cancel(); toastTask = nil
        uid = nil
        visible = false
        hadCache = false
        reloadStash = nil
        fullCache = [:]
        hiddenKeyOrder = []
        voteOrder = []
        core = []
        items = []
        didLoadSnapshot = false
        isRefreshing = false
        runningRefresh = nil
        isLoadingMore = false
        exhausted = false
        caughtUp = false
        firstLoadFailed = false
        loadMoreFailed = false
        lastRefreshAt = nil
        fallbackActive = false
        isFillingFallback = false
        freshKeys = []
        seenFresh = []
        hiddenChannels = []
        hiddenPostKeys = []
        expandedPosts = []
        leavingIds = []
        hiddenChannelList = []
        votes = [:]
        toast = nil
        topic = nil
        topicsRefused = false
        allStash = nil
        feedGen += 1
    }

    // MARK: - Private

    /// The signed-in account (owner gate on); a new account starts from its disk copy.
    @discardableResult private func ensureAccount() -> String? {
        guard NewsFeature.isOn, let me = Auth.auth().currentUser?.uid else { return nil }
        observe()
        if uid != me {
            reset()
            uid = me
            NewsVoteQueue.shared.start(uid: me)
            readDisk(me)
        }
        return me
    }

    private func readDisk(_ me: String) {
        let ep = epoch
        Task { @MainActor [weak self] in
            let hidden = await NewsDisk.load(NewsHiddenSnapshot.self, name: NewsHiddenSnapshot.name, uid: me)
            let snap = await NewsDisk.load(NewsForYouSnapshot.self, name: NewsForYouSnapshot.name, uid: me)
            guard let self, self.epoch == ep, self.uid == me else { return }
            if let hidden, hidden.v == NewsHiddenSnapshot.version {
                // Anything hidden since the start (before the file was read) stays hidden too.
                self.hiddenChannelList = hidden.channels + self.hiddenChannelList.filter { c in
                    !hidden.channels.contains { $0.cid == c.cid }
                }
                self.hiddenChannels.formUnion(hidden.channels.map(\.cid))
                self.hiddenKeyOrder = hidden.postKeys + self.hiddenKeyOrder.filter { !hidden.postKeys.contains($0) }
                self.hiddenPostKeys.formUnion(hidden.postKeys)
                for (k, v) in hidden.votes where self.votes[k] == nil { self.votes[k] = v }
                self.voteOrder = hidden.voteOrder + self.voteOrder.filter { !hidden.voteOrder.contains($0) }
            }
            if let snap, snap.v == NewsForYouSnapshot.version, self.core.isEmpty {
                self.core = snap.items(hiddenChannels: self.hiddenChannels, hiddenPostKeys: self.hiddenPostKeys)
                self.hadCache = !snap.posts.isEmpty
            }
            self.didLoadSnapshot = true
            self.publish()
            if self.visible { self.runOpenRule() }
        }
    }

    private func runOpenRule() {
        switch NewsForYouMerge.openAction(snapshotRead: didLoadSnapshot, postCount: postCount,
                                          refreshing: isRefreshing, lastRefreshAt: lastRefreshAt, now: Date()) {
        case .wait, .skip:
            return
        case .firstLoad, .refresh:
            Task { @MainActor [weak self] in _ = await self?.refresh(reason: .open) }
        }
    }

    private func observe() {
        guard !observing else { return }
        observing = true
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            Task { @MainActor in self?.foregrounded() }
        }
    }

    private func foregrounded() {
        guard visible, ensureAccount() != nil else { return }
        runOpenRule()
    }

    private func merged(_ base: [NewsItem], _ page: NewsForYouPage, refresh: Bool) -> NewsForYouMerge.Outcome {
        let interests = NewsInterestsStore.shared
        return NewsForYouMerge.merge(existing: base, batch: page.items, gone: Set(page.gone),
                                     hiddenChannels: hiddenChannels, hiddenPostKeys: hiddenPostKeys, refresh: refresh,
                                     interestsAllowed: interests.showsBlock,
                                     dropOldBlock: interests.ready && interests.selected.count >= NewsInterestsStore.enough)
    }

    /// `items` from `core`: the interests block only while it may be drawn, "caught up" under a short list.
    private func publish() {
        var out = core
        if !NewsInterestsStore.shared.showsBlock { out.removeAll(where: NewsForYouMerge.isInterests) }
        let posts = postCount
        if caughtUp, topic == nil, posts < NewsForYouStore.caughtUpBelow, !isRefreshing, !firstLoadFailed, reloadStash == nil {
            out.append(.status(.caughtUp))
        }
        if out != items { items = out }
    }

    private func scheduleGiveBack(_ ep: Int) {
        giveBackTask?.cancel()
        giveBackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(NewsForYouStore.giveBackAfter * 1_000_000_000))
            guard !Task.isCancelled, let self, self.epoch == ep, let stash = self.reloadStash else { return }
            self.reloadStash = nil
            self.core = stash
            self.giveBackTask = nil
            self.publish()
        }
    }

    private func indexOfPost(_ id: String) -> Int? {
        core.firstIndex {
            if case .post(let p) = $0 { return p.id == id }
            return false
        }
    }

    private func indexOfPanel(_ postId: String) -> Int? {
        core.firstIndex {
            if case .hidden(let h) = $0 { return h.post.id == postId }
            return false
        }
    }

    /// The panel fades (0.16 s) after `seconds`, then goes; then `thenToast`.
    private func removePanel(_ post: NewsPost, after seconds: Double, thenToast: NewsToast?) {
        let leaveId = "hidden-" + post.id
        after(seconds) { s in
            // Gone, or already leaving for an Undo: nothing to do (and no toast after an Undo).
            guard s.indexOfPanel(post.id) != nil, !s.leavingIds.contains(leaveId) else { return }
            s.leavingIds.insert(leaveId)
            s.after(NewsForYouStore.fadeOut) { s in
                s.leavingIds.remove(leaveId)
                if let i = s.indexOfPanel(post.id) { s.core.remove(at: i) }
                s.saveCache()
                s.publish()
                if let thenToast { s.show(thenToast) }
            }
        }
    }

    /// Runs `work` on the main actor after `seconds`, unless the account changed meanwhile.
    private func after(_ seconds: Double, _ work: @escaping @MainActor (NewsForYouStore) -> Void) {
        let ep = epoch
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            guard let self, self.epoch == ep else { return }
            work(self)
        }
    }

    private func show(_ t: NewsToast) {
        toastTask?.cancel()
        toast = t
        let id = t.id
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(t.duration * 1_000_000_000))
            guard !Task.isCancelled, let self, self.toast?.id == id else { return }
            self.toast = nil
            self.toastTask = nil
        }
    }

    private func setVote(_ pk: String, _ state: NewsVoteState) {
        voteOrder.removeAll { $0 == pk }
        if state == .cleared {
            votes[pk] = nil
        } else {
            votes[pk] = state
            voteOrder.append(pk)
            if voteOrder.count > NewsHiddenSnapshot.cap {
                let drop = voteOrder.prefix(voteOrder.count - NewsHiddenSnapshot.cap)
                for k in drop { votes[k] = nil }
                voteOrder.removeFirst(drop.count)
            }
        }
    }

    private func addHiddenKey(_ pk: String) {
        guard hiddenPostKeys.insert(pk).inserted else { return }
        hiddenKeyOrder.append(pk)
        if hiddenKeyOrder.count > NewsHiddenSnapshot.cap {
            let drop = hiddenKeyOrder.prefix(hiddenKeyOrder.count - NewsHiddenSnapshot.cap)
            hiddenPostKeys.subtract(drop)
            hiddenKeyOrder.removeFirst(drop.count)
        }
    }

    private func saveHidden() {
        guard let uid else { return }
        NewsDisk.save(NewsHiddenSnapshot(channels: hiddenChannelList, postKeys: hiddenKeyOrder, votes: votes,
                                         voteOrder: voteOrder),
                      name: NewsHiddenSnapshot.name, uid: uid, delay: 0.3)
    }

    private func saveCache() {
        // The phone's own pick is never kept as if the server had sent it.
        // A topic chip's rows never go to disk (the disk copy is All's).
        guard let uid, didLoadSnapshot, !fallbackActive, topic == nil else { return }
        // During a reload the old rows are what the disk keeps.
        let rows = reloadStash ?? core
        NewsDisk.save(NewsForYouSnapshot.make(items: rows, hiddenChannels: hiddenChannels,
                                              hiddenPostKeys: hiddenPostKeys, nowMs: NewsTime.nowMs()),
                      name: NewsForYouSnapshot.name, uid: uid)
    }
}

/// How the phone ranks its own For you pick: reach (views, and reactions counted five times) over
/// age, so a well-read post from this morning beats a quiet one from a minute ago, and a big post
/// from last week sinks under both. At most 3 posts from one channel, so one busy channel does not
/// fill the page. Pure, so it can be tested.
enum NewsForYouFallbackRank {
    static let perChannelMax = 3

    static func score(_ p: NewsPost, nowMs: Int64) -> Double {
        let reach = Double(max(0, p.views)) + 5 * Double(max(0, p.topReaction?.total ?? 0)) + 1
        let ageH = max(0, Double(nowMs - p.pos.ms) / 3_600_000)
        return reach / pow(ageH + 2, 1.5)
    }

    static func rank(_ posts: [NewsPost], nowMs: Int64, max limit: Int) -> [NewsPost] {
        var seen = Set<String>()
        let unique = posts.filter { seen.insert($0.id).inserted }
        let sorted = unique.sorted { a, b in
            let sa = score(a, nowMs: nowMs), sb = score(b, nowMs: nowMs)
            return sa != sb ? sa > sb : b.pos < a.pos
        }
        var perChannel: [String: Int] = [:]
        var out: [NewsPost] = []
        for p in sorted where out.count < limit {
            let n = perChannel[p.channel.cid, default: 0]
            guard n < perChannelMax else { continue }
            perChannel[p.channel.cid] = n + 1
            out.append(p)
        }
        return out
    }
}
