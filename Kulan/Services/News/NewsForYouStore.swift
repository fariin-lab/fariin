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
    @ObservationIgnored private var fullCache: [String: NewsPost] = [:]
    @ObservationIgnored private var hiddenKeyOrder: [String] = []
    @ObservationIgnored private var voteOrder: [String] = []
    @ObservationIgnored private var observing = false

    // MARK: - Showing

    /// A row on its way out takes no taps, swipes or long presses.
    func isLeaving(_ postId: String) -> Bool {
        leavingIds.contains(postId) || leavingIds.contains("hidden-" + postId)
    }

    func voteState(_ post: NewsPost) -> NewsVoteState { votes[post.pk] ?? .cleared }

    /// For you shown (segment selected, page appeared, app back with it on screen).
    func appear() {
        visible = true
        guard ensureAccount() != nil else { return }
        NewsInterestsStore.shared.load()
        NewsAPI.warm()
        runOpenRule()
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

    // MARK: - Loading

    func loadMore() {
        guard let me = ensureAccount(), didLoadSnapshot, !isLoadingMore, !isRefreshing, !exhausted,
              postCount > 0 else { return }
        isLoadingMore = true
        loadMoreFailed = false
        let ep = epoch
        Task { @MainActor [weak self] in
            var page: NewsForYouPage? = nil
            do {
                page = try await NewsAPI.forYou(refresh: false, restore: false, limit: NewsForYouStore.moreSize)
            } catch {}
            guard let self, self.epoch == ep, self.uid == me else { return }
            self.isLoadingMore = false
            guard let page else {
                self.loadMoreFailed = true
                self.publish()
                return
            }
            let base = self.reloadStash ?? self.core
            let r = self.merged(base, page, refresh: false)
            if self.reloadStash != nil { self.reloadStash = r.items } else { self.core = r.items }
            self.exhausted = r.added == 0 || page.exhausted
            self.saveCache()
            self.publish()
        }
    }

    /// Refresh (open / pull / reload). With no posts it is the first load. The answer says how many
    /// new posts came; a pull that finds none shows "No new posts right now".
    func refresh(reason: NewsRefreshReason) async -> NewsPullOutcome {
        guard let me = ensureAccount(), didLoadSnapshot else { return .nothing }
        if isRefreshing { return .nothing }
        let first = postCount == 0 && (reloadStash?.isEmpty ?? true)
        let ep = epoch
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
                page = try await NewsAPI.forYou(refresh: !first, restore: first && !hadCache, limit: NewsForYouStore.pageSize)
                failure = nil
            } catch {
                failure = NewsError(error)
            }
            // NEWS_RETRY (no pool yet, build busy): once more after 2 s.
            guard attempt == 0, failure?.isServerRetry == true, epoch == ep else { break }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard epoch == ep else { break }
        }
        guard epoch == ep, uid == me, Auth.auth().currentUser?.uid == me else { return .failed }
        isRefreshing = false
        giveBackTask?.cancel()
        giveBackTask = nil
        let base = reloadStash ?? core
        reloadStash = nil
        guard let page else {
            core = base
            if first, postCount == 0 { firstLoadFailed = true }
            publish()
            return .failed
        }
        lastRefreshAt = Date()
        if !first { exhausted = false }
        caughtUp = page.caughtUp
        let r = merged(base, page, refresh: !first)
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
        if reason == .pull, r.added == 0 {
            show(NewsToast(text: "No new posts right now"))
        }
        return r.added > 0 ? .posts(r.added) : .nothing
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
        isLoadingMore = false
        exhausted = false
        caughtUp = false
        firstLoadFailed = false
        loadMoreFailed = false
        lastRefreshAt = nil
        freshKeys = []
        seenFresh = []
        hiddenChannels = []
        hiddenPostKeys = []
        expandedPosts = []
        leavingIds = []
        hiddenChannelList = []
        votes = [:]
        toast = nil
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
        if caughtUp, posts < NewsForYouStore.caughtUpBelow, !isRefreshing, !firstLoadFailed, reloadStash == nil {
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
        guard let uid, didLoadSnapshot else { return }
        // During a reload the old rows are what the disk keeps.
        let rows = reloadStash ?? core
        NewsDisk.save(NewsForYouSnapshot.make(items: rows, hiddenChannels: hiddenChannels,
                                              hiddenPostKeys: hiddenPostKeys, nowMs: NewsTime.nowMs()),
                      name: NewsForYouSnapshot.name, uid: uid)
    }
}
