import Foundation
import Observation
import FirebaseAuth
import FirebaseFirestore
import FirebaseFunctions
import UIKit

/// Live chat list.
///
/// ⚠️ This used to say that Firestore's own disk persistence handled cold start "so there is no
/// manual cache to maintain". That was wrong in one specific way that mattered: Firestore's cache is
/// on disk, but it answers through a CALLBACK, and a callback cannot land in the first frame. The
/// list was therefore empty for the first frames of every cold launch no matter how warm the cache
/// was — which is what the splash and the shimmer were covering. `ConversationsDiskCache` is read
/// synchronously in `start()` for exactly that window; Firestore still owns everything after it.
@Observable
final class ConversationsRepository {
    static let shared = ConversationsRepository()
    /// People whose profile was read this session to fill an empty photo mirror (see the snapshot).
    @ObservationIgnored private var askedPhotoPeers = Set<String>()
    private init() {
        // 2026-09-26, owner: after sign-out and sign-in again the whole list said "…". The rows
        // re-decrypt when a PEER's key is fetched (`republishForKeys` below), but never when MY key
        // finishes loading, so a list drawn in the moment before it did stayed on the marker.
        NotificationCenter.default.addObserver(forName: .cryptoIdentityReady, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { ConversationsRepository.shared.republishForKeys() }
        }
        // 2026-09-28: the server let this phone back in (see `SessionRecovery`). A refused listener
        // is dead for good, and `loadFailed` is exactly "the last one was refused", so this is the
        // same fresh `start()` the Try Again button runs, only without anyone having to press it.
        NotificationCenter.default.addObserver(forName: SessionRecovery.recovered, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let repo = ConversationsRepository.shared
                if repo.loadFailed { repo.start() }
                // Owner, 2026-10-08: pinned chats kept below the window had their listener dropped by an
                // error; bring them back now that the server answers.
                repo.retryPinnedExtras()
            }
        }
        // 2026-10-20 (owner): the Firestore client froze and `FirestoreHub` swapped in a fresh one.
        // The list listener and every pinned extra belong to the stuck client, so all of them attach
        // again on the new one, whether or not they had failed.
        NotificationCenter.default.addObserver(forName: FirestoreHub.swapped, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ConversationsRepository.shared.reattachAfterSwap() }
        }
        // D5 (owner 2026-11-12): the phone's database filed or read something; its rows follow.
        localSummaryObserver = NotificationCenter.default.addObserver(
            forName: LocalMessageDB.summariesChanged, object: nil, queue: .main) { _ in
                ConversationsRepository.shared.scheduleLocalSummaries()
            }
    }

    /// 2026-10-20 (owner): after `FirestoreHub.swapped`. Old handles go to `FirestoreHub.drop` (removed
    /// off the main thread) and are set nil first, so `attach()`'s own `stop()` never calls `remove()`
    /// on them here. The pinned extras come back with the new window's first snapshot
    /// (`syncPinnedExtras` attaches every remembered one that has no handle); their rows stay on screen.
    private func reattachAfterSwap() {
        guard !DemoMode.active, listener != nil || loadFailed,
              let uid = Auth.auth().currentUser?.uid, uid == listenerUid else { return }
        FirestoreHub.drop([listener] + pinnedExtraListeners.values.map { Optional($0) })
        listener = nil
        pinnedExtraListeners = [:]
        ChannelFollows.shared.detachForSwap()   // attach() below starts it again
        listRetryWork?.cancel(); listRetryWork = nil
        listRetries = 0
        // A page asked of the stuck client never answers; `loadOlder` would wait behind it for ever.
        loadingOlder = false
        attach()
    }

    private var db: Firestore { FirestoreHub.db }
    private var listener: ListenerRegistration?

    /// owner 2026-10-18: every change also refreshes `GroupLinkDoor`'s list of my groups by invite
    /// code, so a group link card knows on its first frame whether it says Open Group.
    var conversations: [Conversation] = [] {
        didSet {
            listVersion &+= 1
            // S8 (perf audit 2026-11-11): the Calls tab follows my groups, not every typing flag.
            let gids = conversations.filter(\.isGroup).map(\.id)
            if gids != groupIds { groupIds = gids }
            GroupLinkDoor.noteConversations(conversations)
            HistoryCut.note(conversations, me: Auth.auth().currentUser?.uid ?? "")   // F-2
            // owner 2026-10-18 readable banners: names + photo URLs for the notification extension.
            // At most once a second: every typing flag lands here, and this walks the whole list.
            if !notifSharePending {
                notifSharePending = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                    guard let self else { return }
                    self.notifSharePending = false
                    NotifShare.noteConversations(self.conversations)
                    MainActor.assumeIsolated { WidgetShare.note() }
                }
            }
            // owner 2026-10-26: a group still showing an old "deleted" preview (written before groups
            // dropped that line) is re-pointed at its newest real message, once per group per launch.
            // Also a channel whose preview is an admin's wallpaper line, which the list hides (owner 2026-11-07).
            for c in conversations where c.isGroup
                && (c.lastMessageCipher == "This message was deleted"
                    || (c.isChannel && ThreadRepository.isWallpaperNotice(c.lastMessageCipher)))
                && repairedPreviews.insert(c.id).inserted {
                let cid = c.id
                Task { await ChatService.repairGroupDeletedPreview(cid: cid) }
            }
            noteReadsFromServer()   // D5, owner 2026-11-12
        }
    }
    @ObservationIgnored private var repairedPreviews = Set<String>()

    /// ⛔ D5, THE CHAT LIST FROM THE PHONE (owner 2026-11-12): cid -> the phone database's own
    /// summary of that chat (preview, time, unread). Read by `shown(_:me:)`, which lays it over a
    /// PRIVATE chat's row; the server's fields stay the fallback. Reloaded 0.5 s after the database
    /// says it changed, and on `start()`. Observed, so the list and the badges redraw with it.
    private(set) var localSummaries: [String: LocalMessageDB.Summary] = [:]
    @ObservationIgnored private var localSummaryPending = false
    @ObservationIgnored private var localSummaryObserver: NSObjectProtocol?
    /// cid -> the server time a read seen on the server was mirrored at (so it is asked once).
    @ObservationIgnored private var mirroredReads: [String: Double] = [:]
    /// Moves on every assignment of `conversations` (perf audit 2026-11-11, S2): the chat list keys
    /// its one filter-and-sort per change on it instead of re-running it on every read. Not observed:
    /// readers read `conversations` itself to subscribe.
    @ObservationIgnored private(set) var listVersion = 0
    /// The ids of my groups in the list, in list order, assigned only when they change (S8), so a
    /// screen that needs only these is not redrawn by every typing flag and read receipt.
    private(set) var groupIds: [String] = []
    @ObservationIgnored private var notifSharePending = false
    var hasLoaded = false   // false until the first real snapshot -> drives the skeleton
    /// owner 2026-10-27 (a brand-new account showed a blank list before "No chats yet"): set when
    /// this phone has just finished creating the profile. Such an account has no chats to wait for,
    /// so the empty state and the welcome card show at once instead of after the first answer.
    var freshAccount = false
    /// ⛔ CATCHING UP, NOT HAPPENING NOW (owner 2026-10-27: "I open the app and see chats moving
    /// for changes that should have happened earlier"). True from the moment the list starts, or the
    /// app comes back to the front, until the server's first answer since then has been published.
    /// Everything in that answer happened while we were away (iOS suspends the listener in the
    /// background), so the list puts it in place without animating it; the reference app likewise
    /// only animates changes that land while the list is on screen and the app is active. Read by
    /// ChatListTableController.apply. Not observed by views (no re-render on change).
    @ObservationIgnored var catchingUp = true
    @ObservationIgnored private var catchUpTimeout: DispatchWorkItem?

    /// Starts a catch-up window. Ended by the next server answer, or after 4 s if none comes (a
    /// listener with nothing new may stay quiet on resume).
    func beginCatchUp() {
        catchingUp = true
        catchUpTimeout?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.catchingUp = false }
        catchUpTimeout = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: w)
    }

    /// The server's answer is on screen: from here on a change is live and may animate. A beat
    /// later than the snapshot, because `publish` may hold it for its throttle interval.
    private func endCatchUpAfterPublish() {
        guard catchingUp else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + minPublishInterval + 0.15) { [weak self] in
            self?.catchUpTimeout?.cancel()
            self?.catchingUp = false
        }
    }
    /// 2026-09-24 audit: the listener ended in an error and no snapshot has arrived since. A failed
    /// listener used to print and nothing else, and the 3s safety net below then flipped `hasLoaded`,
    /// so a returning account whose chats could not load was shown the first-run welcome. The chat
    /// list reads this ahead of its empty state and offers a retry instead. Firestore ends a listener
    /// for good once it errors, so the retry is a fresh `start()`.
    var loadFailed = false

    /// The skeleton is for a genuinely COLD load, not for the ~100ms Firestore's persistent cache
    /// takes to hand back chats it already has on disk. Shown immediately, it flashed shimmer rows
    /// on EVERY launch and replaced them almost at once, which reads as the app struggling to find
    /// its own data (owner screenshots). It is armed only if the first snapshot has still not
    /// arrived after a beat, so a warm launch goes straight from splash to real rows.
    var skeletonArmed = false

    // "Has this account ever shown a non-empty chat list on this device?" — decides whether the FIRST
    // load may show the skeleton. A fresh sign-up has nothing coming, and shimmer rows there fake
    // content that does not exist (user report: "first time sign up have this loading, what is this");
    // they go straight to the empty state instead. A returning account, whose chats really are on the
    // way, keeps the skeleton. Keyed per uid so switching accounts on one device stays honest.
    var expectsChats: Bool {
        guard let uid = Auth.auth().currentUser?.uid else { return false }
        return UserDefaults.standard.bool(forKey: "everHadChats-\(uid)")
    }
    private func rememberHadChats() {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        let key = "everHadChats-\(uid)"
        if !UserDefaults.standard.bool(forKey: key) { UserDefaults.standard.set(true, forKey: key) }
    }

    // MARK: - Window (2026-09-24 fix-all #6)
    //
    // The query used to have no bound at all: every conversation this account was ever a member of
    // (cleared, declined, long dead) was downloaded on every attach, for the life of the account.
    // It is now the newest `pageSize` by `updatedAt`, and the list asks for the next page when it
    // is scrolled to its end (`loadOlder`). Needs the composite index users(CONTAINS) +
    // updatedAt(DESC) in firestore.indexes.json, deployed before an app build that carries this.
    static let pageSize = 300
    /// 2026-09-24 feature-audit: the ceiling on the window. One listener over this many documents is
    /// already far past any real account; past it the paging stops instead of growing without end.
    static let maxWindow = pageSize * 20
    @ObservationIgnored private var windowLimit = ConversationsRepository.pageSize
    /// The last snapshot filled the window, so there may be older chats on the server.
    /// 2026-09-24 feature-audit: only a SERVER answer may lower this; see the listener.
    var hasOlder = false
    /// A bigger window has been asked for and its first snapshot has not landed yet.
    var loadingOlder = false
    @ObservationIgnored private var listenerUid: String?

    /// Disappearing messages in chats that are NOT open (owner, 2026-10-07). See `scheduleListBurn`.
    @ObservationIgnored private var listBurnTimer: Timer?
    @ObservationIgnored private var listBurnAsked: [String: Date] = [:]
    @ObservationIgnored private var foregroundObserver: NSObjectProtocol?
    /// The last list handed to `publish` (block-filtered, before the demo rows and the expiry
    /// blanking), kept so a timer can re-publish it without a snapshot. Not `lastRaw` below, which
    /// is the listener's unfiltered window and serves the block re-filter.
    @ObservationIgnored private var lastPublished: [Conversation] = []

    /// 2026-09-24 feature-audit: there is an older page and the window may still grow to fetch it.
    var canLoadOlder: Bool { hasOlder && windowLimit < Self.maxWindow }

    /// 2026-09-24 fix-all #6: the next page. The listener is re-attached with a bigger limit, so the
    /// chats already on screen come straight back from the local cache and only the older ones cost
    /// reads. A no-op while a page is already on its way or there is nothing older.
    func loadOlder() {
        guard canLoadOlder, !loadingOlder, listener != nil, !DemoMode.active else { return }
        loadingOlder = true
        // 2026-09-24 feature-audit: one page at a time, never past the ceiling.
        windowLimit = min(windowLimit + Self.pageSize, Self.maxWindow)
        attach()
    }

    // MARK: - Whole-list modes (2026-09-24 feature-audit)
    //
    // Nothing a person owns may become unreachable. A search, a filter other than All, the Message
    // Requests page and the Archive page all need EVERY chat, not the newest page of them, so while
    // any of them is showing the window keeps growing, one page per server answer, until the server
    // says there is nothing older. The plain All list still pages only when scrolled to its end.
    @ObservationIgnored private var wholeListHolders = Set<String>()
    /// A screen needs the whole list and older pages are still coming in. The screens show a
    /// loading row while this is true, and hold back an empty state that is not settled yet.
    var loadingWholeList = false

    /// `holder` names the screen (or mode) so two of them can overlap without one switching the
    /// other off.
    func needWholeList(_ holder: String, _ on: Bool) {
        if on { wholeListHolders.insert(holder) } else { wholeListHolders.remove(holder) }
        continueWholeList()
    }

    /// Asks for the next page while a holder still needs one. Called again after every server answer.
    ///
    /// Search fix #44 (2026-12-02): with no route off the phone the next page can only come from
    /// the cache, and a cache snapshot never settles a page request, so `loadingWholeList` stayed
    /// on for as long as the phone was offline: search spun forever and never said No Results.
    /// Offline, the cached chats are all there is, so the whole-list screens settle on them. A
    /// one-shot watch on the route calls this again when it changes, so paging (and the loading
    /// row) comes back by itself when the network does.
    private func continueWholeList() {
        let offline = MainActor.assumeIsolated { !ConnectionStatus.shared.routeUp }
        if !wholeListHolders.isEmpty { watchRouteForWholeList() }
        let want = !wholeListHolders.isEmpty && canLoadOlder && !loadFailed && !DemoMode.active && !offline
        if loadingWholeList != want { loadingWholeList = want }
        if want { loadOlder() }
    }

    /// Armed while a whole-list screen is up; one-shot, so it is re-armed by `continueWholeList`.
    @ObservationIgnored private var routeWatchArmed = false
    private func watchRouteForWholeList() {
        guard !routeWatchArmed else { return }
        routeWatchArmed = true
        MainActor.assumeIsolated {
            withObservationTracking {
                _ = ConnectionStatus.shared.routeUp
            } onChange: {
                // Fires before the new value is stored; hop so `continueWholeList` reads it.
                DispatchQueue.main.async {
                    let repo = ConversationsRepository.shared
                    repo.routeWatchArmed = false
                    repo.continueWholeList()
                }
            }
        }
    }

    func start() {
        // The full demo takeover (the demo login) has already put its data in; there is no account
        // to listen to. This is NOT the "Demo chats" switch, which leaves the real listener running
        // and has its rows added in `publish`.
        if DemoMode.active { hasLoaded = true; return }
        loadLocalSummaries()   // D5 (owner 2026-11-12): the phone's own rows, from the first frames
        // 2026-10-07: coming back to the front re-checks every chat's newest expiry at once, instead
        // of waiting on a timer that could not fire while the app was asleep. One observer for the life
        // of the app; this method runs again on every re-attach.
        if foregroundObserver == nil {
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                    self?.listBurnTick()
                    Self.clearWhatWentAway()
                    self?.beginCatchUp()   // 2026-10-27: what changed while away lands without animating
                }
        }
        Self.clearWhatWentAway()
        // Media a Sign Out kept on this phone: back to its own account, or wiped before anyone else's
        // session sees it. A no-op unless a keep is pending. (2026-09-26)
        if let signedIn = Auth.auth().currentUser?.uid { SessionWipe.claimKeptMedia(for: signedIn) }
        // 2026-09-24 fix-all #57: ONE LISTENER FOR THE APP, NOT ONE PER SCREEN. The Chats tab, the
        // Archive, and both search pages each call this from their own `onAppear`, and every call
        // used to tear the running listener down and attach a fresh one (a full re-fetch, just for
        // pushing a screen that reads the same data). Decision: the listener lives for the signed-in
        // session (the tab badge and the unread total read it on every tab), so no screen releases
        // it and a count of holders would never reach zero; `start()` is simply idempotent. It
        // re-attaches only when nothing is attached, the account changed, or the last one failed
        // (Firestore ends a listener for good on an error, which is what "Try Again" relies on).
        if listener != nil, !loadFailed, let uid = Auth.auth().currentUser?.uid, uid == listenerUid { return }
        // Safety net FIRST — before the uid guard / listener — so the chat-list skeleton can NEVER spin
        // forever: even if auth isn't ready yet, or Firestore's realtime channel is blocked/slow (a cloud
        // simulator like Appetize, or a brand-new user on a poor connection). Real chats clear it sooner.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.hasLoaded = true }
        skeletonArmed = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, !self.hasLoaded else { return }   // cache already answered; never flash
            self.skeletonArmed = true
        }
        guard let uid = Auth.auth().currentUser?.uid else { return }
        // 2026-09-24 decision D8: my account block list, which `hideAccountBlocked` reads. Idempotent.
        BlockList.shared.start()
        // THE FIRST FRAME, BEFORE ANY CALLBACK. Read straight off disk, on this thread, right here.
        //
        // Everything below is asynchronous — the listener, and Firestore's own persistent cache with
        // it. A callback cannot land in the first frame no matter how quick it is, so before this
        // there was always a moment with no chats in it, and the splash and the shimmer existed to
        // cover that moment. This fills it with the real list instead. The snapshot that arrives a
        // beat later replaces this, and `publish` skips it outright if nothing actually changed.
        //
        // ⚠️ `hasLoaded` is set here as well, which is what disarms the skeleton: having chats on
        // screen IS being loaded, and the shimmer must never appear over rows that are already there.
        if conversations.isEmpty {
            // 2026-09-26 block rebuild: through the block filter too. The disk copy is the RAW list,
            // and `BlockList.start()` above has already put this account's saved list in memory.
            let cached = hideAccountBlocked(ConversationsDiskCache.shared.load(uid: uid), me: uid)
                .map(Self.burnedIfDue)   // a message that ran out while the app was closed is not shown again
            // Followed channels from the disk copy hold their rows until their own documents answer
            // (owner 2026-11-11: VE3 popped in after the first frame). See `withPinnedExtras`.
            savedFollowed = cached.filter { $0.followerRead != nil }
            if !cached.isEmpty {
                conversations = cached
                hasLoaded = true
                PerfTrace.mark("chatlist_first_rows_cache")
            } else if ConversationsDiskCache.shared.savedEmpty(uid: uid) {
                // The server said "no chats" last time: show No chats yet now, not after the first
                // server answer or the 3s net (owner 2026-10-21: it came late). A chat that arrived
                // since lands with the snapshot a beat later.
                hasLoaded = true
            }
        }
        // 2026-09-24 fix-all #6: a new account (or the first attach) starts from one page again.
        if listenerUid != uid { windowLimit = Self.pageSize; hasOlder = false; loadingOlder = false }
        attach()
        Task { try? await Crypto.shared.ensureReady() }   // key setup in the background
    }

    /// 2026-09-24 fix-all #6: the listener itself, split out of `start()` so `loadOlder` can widen
    /// the window without re-running the launch-only work above.
    @ObservationIgnored private var listRetries = 0
    @ObservationIgnored private var listRetryWork: DispatchWorkItem?
    private func scheduleListRetry() {
        let steps: [Double] = [5, 15, 30, 60]
        let delay = steps[min(listRetries, steps.count - 1)]
        listRetries += 1
        listRetryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.loadFailed else { return }
            debugLog("[Recovery] chat list re-attach after back-off")
            self.attach()
        }
        listRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func newestMillis(_ convs: [Conversation]) -> Double { convs.map(\.updatedAtMillis).max() ?? 0 }

    /// ⛔ IS THE LIST BEHIND THE SERVER? (owner 2026-11-01). The stall watchdog has one clock, and
    /// any answer from the server counts as healthy for everything, so a list stuck on old data
    /// looked fine for as long as the heartbeat answered. This asks the server for the same query's
    /// newest row, one document, and compares. Well behind: the list's listener is rebuilt, at most
    /// once in five minutes, so a slow line cannot make it churn.
    ///
    /// WHEN IT ASKS (perf audit 2026-11-11, E4): it used to ask once a minute for as long as the app
    /// was in front, about 60 queries an hour on a quiet screen. Like the reference app, which trusts
    /// its update stream and checks its state when it comes back to the front or reconnects, it now
    /// asks 15 s after the app becomes active, a minute after the list attaches, after a recovery or a swapped Firestore client
    /// (the moments a stale list showed up), and otherwise once per `behindLongGap` while on screen.
    @ObservationIgnored private var behindCheck: Task<Void, Never>?
    @ObservationIgnored private var lastBehindRepair = Date.distantPast
    /// With a time limit: on a stuck client this read never answers, and the loop that asks must
    /// survive that, or the check is dead for the rest of the run.
    private func newestOnServer(_ uid: String) async -> QueryDocumentSnapshot? {
        let (answers, reply) = AsyncStream.makeStream(of: QueryDocumentSnapshot?.self)
        let query = db.collection("conversations").whereField("users", arrayContains: uid)
            .order(by: "updatedAt", descending: true).limit(to: 1)
        Task {
            reply.yield((try? await query.getDocuments(source: .server))?.documents.first)
            reply.finish()
        }
        Task {
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            reply.yield(nil); reply.finish()
        }
        for await top in answers { return top }
        return nil
    }

    private static let behindLongGap: UInt64 = 600_000_000_000   // 10 min

    private func startBehindServerCheck() {
        guard behindCheck == nil else { return }
        behindCheck = Task { @MainActor [weak self] in
            // Wakes: back in front, a recovery, a swapped client, or the long gap. A wake that lands
            // while one is already queued folds into it.
            let (wakes, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            let nc = NotificationCenter.default
            let tokens = [UIApplication.didBecomeActiveNotification, SessionRecovery.recovered, FirestoreHub.swapped]
                .map { nc.addObserver(forName: $0, object: nil, queue: nil) { _ in wake.yield() } }
            // The first ask a minute after the list attaches, as before (a stale saved copy shows up
            // at launch), then the long gap.
            let gap = Task {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                while !Task.isCancelled {
                    wake.yield()
                    try? await Task.sleep(nanoseconds: ConversationsRepository.behindLongGap)
                }
            }
            defer { gap.cancel(); wake.finish(); tokens.forEach { nc.removeObserver($0) } }
            for await _ in wakes {
                guard !Task.isCancelled else { return }
                // Give the list's own listener time to reconnect and bring its answer first.
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, UIApplication.shared.applicationState == .active,
                      self.listener != nil, let uid = Auth.auth().currentUser?.uid, uid == self.listenerUid,
                      let top = await self.newestOnServer(uid) else { continue }
                let server = Conversation(id: top.documentID, data: top.data(with: .estimate)).updatedAtMillis
                let behind = server - self.newestMillis(self.lastRaw)
                guard behind > 60_000, Date().timeIntervalSince(self.lastBehindRepair) > 300 else { continue }
                self.lastBehindRepair = Date()
                DiagLog.add("CHATLIST# \(Int(behind / 1000))s behind the server: listening again")
                DiagUpload.flag(after: 5)
                self.attach()
            }
        }
    }

    private func attach() {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        stop()
        startBehindServerCheck()
        listenerUid = uid
        ChannelFollows.shared.start(uid: uid)   // 2026-10-28: the channels I follow, beside the window
        Task { @MainActor in ActivityStore.shared.start(uid: uid) }   // 2026-11-09: replies/reactions to my comments
        beginCatchUp()   // 2026-10-27: a fresh listener's first answers are a catch-up, not live moves
        let limit = windowLimit
        // Attach the listener IMMEDIATELY — never block the chat list behind ensureReady.
        // Cached chats render instantly (hasLoaded flips on the first non-empty snapshot);
        // a true cold start shows the skeleton until the server responds.
        listener = db.collection("conversations")
            .whereField("users", arrayContains: uid)
            .order(by: "updatedAt", descending: true)
            .limit(to: limit)
            .addSnapshotListener { [weak self] snap, error in
                guard let self, let snap else {
                    if let error {
                        debugLog("conversations listen error:", error)
                        Task { @MainActor in SessionRecovery.noteRefusal(error, "chat list") }
                        // 2026-09-24 audit: see `loadFailed`. `hasLoaded` too, because we HAVE heard
                        // back, and it is what takes the skeleton down so the error can show.
                        self?.loadFailed = true
                        self?.hasLoaded = true
                        self?.loadingOlder = false
                        self?.loadingWholeList = false   // 2026-09-24 feature-audit: no page is coming now
                        // Owner, 2026-10-08: ANY error ends the listener, not only the refusal codes, so
                        // it always re-attaches after a back-off (5s, 15s, 30s, 60s) as well as on `recovered`.
                        self?.scheduleListRetry()
                    }
                    return
                }
                self.listRetries = 0
                if self.loadFailed { self.loadFailed = false }
                // 2026-09-24 fix-all #6: a full window means there may be more behind it. Only a
                // server answer settles a page request; the cache can hand back fewer than exist.
                // 2026-09-24 feature-audit: and only a server answer may say "nothing older". A cache
                // snapshot right after the window widened holds fewer than the limit, and used to
                // flip this off, stop the paging and drop every pinned chat kept below the window.
                let fromServer = !snap.metadata.isFromCache
                if fromServer { PerfTrace.mark("chatlist_first_server_answer") }
                let full = snap.count >= limit
                if fromServer || full { self.hasOlder = full }
                // The next page for a whole-list screen is asked for in `applySnapshot`, once this
                // snapshot has been decoded and published.
                if fromServer { self.loadingOlder = false }
                // ⚠️ REPORTED BEFORE THE GUARD BELOW, on purpose. The empty-cached case is exactly
                // the offline cold start, and it is the one the header most needs to hear about —
                // returning first would make this listener silent precisely when it has the most to
                // say. One line, no extra read; see `ConnectionStatus`.
                Task { @MainActor in ConnectionStatus.shared.noteSnapshot(fromCache: snap.metadata.isFromCache, pendingWrites: snap.metadata.hasPendingWrites) }
                // Offline cold-start: ignore an empty cached snapshot so the
                // last-known chats stay visible (parity with the RN fromCache guard).
                if snap.metadata.isFromCache && snap.isEmpty { return }

                // ⛔ DECODED OFF THE MAIN THREAD (perf audit 2026-11-11, S1/E2). This handler runs on
                // main for EVERY hot-field change in ANY chat (typing flags, read receipts), and it
                // used to re-read and re-build all of the window (up to 300 documents, more after a
                // search) right here, every time. Now only the documents that changed are decoded,
                // on `decodeQueue`, and a burst that lands while one decode is running collapses
                // into one more pass over the newest snapshot. Main gets back a finished list and
                // only applies it (`applySnapshot`), the way the reference app's list prepares its
                // transition on a background queue and hands the main thread something to apply.
                self.enqueueDecode(snap, uid: uid)
            }
    }

    // MARK: - Snapshot decode, off the main thread (perf audit 2026-11-11, S1/E2)

    /// One decoded window, ready for main: the raw documents (for the launch cache), the parsed
    /// conversations in snapshot order, the ones parsed fresh this pass, and the key owners whose
    /// public key should be warmed (fresh chats, plus any whose key is still not cached).
    private struct DecodedWindow {
        var docs: [(id: String, data: [String: Any])] = []
        var convs: [Conversation] = []
        var fresh: [Conversation] = []
        var keysToWarm: [String] = []
    }

    private static let decodeQueue = DispatchQueue(label: "fariin.chatlist.decode", qos: .userInitiated)
    /// Parsed documents by id from the last decode. `decodeQueue` only.
    @ObservationIgnored private var decodeCache: [String: (data: [String: Any], conv: Conversation)] = [:]
    @ObservationIgnored private var decodeCacheGeneration = -1
    /// Moves on every `stop()` (so on every attach): a decode still running for a listener that has
    /// been replaced is thrown away, and the parse cache starts again. Main only.
    @ObservationIgnored private var decodeGeneration = 0
    @ObservationIgnored private var decodeBusy = false
    /// The newest snapshot not decoded yet. Newest wins: they are whole windows, not deltas.
    @ObservationIgnored private var queuedSnap: (snap: QuerySnapshot, uid: String)?
    /// Ids changed by every snapshot since the last decode began, replaced ones included, so a
    /// snapshot that was overtaken in the queue cannot hide a change from the parse cache.
    @ObservationIgnored private var dirtyIds = Set<String>()

    private func enqueueDecode(_ snap: QuerySnapshot, uid: String) {
        for change in snap.documentChanges { dirtyIds.insert(change.document.documentID) }
        queuedSnap = (snap, uid)
        runDecodeIfIdle()
    }

    private func runDecodeIfIdle() {
        guard !decodeBusy, let job = queuedSnap else { return }
        queuedSnap = nil
        let dirty = dirtyIds
        dirtyIds = []
        decodeBusy = true
        let gen = decodeGeneration
        Self.decodeQueue.async { [weak self] in
            guard let self else { return }
            let window = self.decode(job.snap, dirty: dirty, generation: gen, uid: job.uid)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.decodeBusy = false
                if gen == self.decodeGeneration { self.applySnapshot(job.snap, window, uid: job.uid) }
                self.runDecodeIfIdle()
            }
        }
    }

    /// `decodeQueue` only. A document is parsed again only if a snapshot said it changed, it has a
    /// write of mine still pending (its `.estimate` time may move), or it was not in the last pass.
    private func decode(_ snap: QuerySnapshot, dirty: Set<String>, generation: Int, uid: String) -> DecodedWindow {
        if decodeCacheGeneration != generation { decodeCache = [:]; decodeCacheGeneration = generation }
        var next: [String: (data: [String: Any], conv: Conversation)] = [:]
        var out = DecodedWindow()
        var warmed = Set<String>()
        for d in snap.documents {
            let id = d.documentID
            let entry: (data: [String: Any], conv: Conversation)
            var isFresh = false
            if !dirty.contains(id), !d.metadata.hasPendingWrites, let hit = decodeCache[id] {
                entry = hit
            } else {
                // .estimate: an offline send leaves updatedAt as a PENDING server timestamp,
                // which plain data() reads as nil → updatedAtMillis 0 → isCleared() treats the
                // chat as delete-for-me and it vanishes from the list until the server acks.
                let data = d.data(with: .estimate)
                entry = (data, Conversation(id: id, data: data, me: uid))
                out.fresh.append(entry.conv)
                isFresh = true
            }
            next[id] = entry
            out.docs.append((id: id, data: entry.data))
            out.convs.append(entry.conv)
            // Key warming only where it can matter: a chat that just changed, or one whose key is
            // still missing (a fetch that failed offline is retried on the next snapshot, as
            // before). It used to start one task per chat per snapshot, all of them cache hits.
            let key = entry.conv.isGroup ? entry.conv.lastSender : entry.conv.otherUid(uid)
            if !key.isEmpty, (isFresh || !Crypto.shared.hasCachedKey(key)), warmed.insert(key).inserted {
                out.keysToWarm.append(key)
            }
        }
        decodeCache = next
        return out
    }

    /// Main: everything the listener did after parsing, in the same order, fed a decoded window.
    private func applySnapshot(_ snap: QuerySnapshot, _ window: DecodedWindow, uid: String) {
        let docs = window.docs
        let convs = window.convs
        let freshConvs = window.fresh
        let fromServer = !snap.metadata.isFromCache
        // 2026-09-24 feature-audit: the next page for a whole-list screen, after this snapshot has
        // been published (hopped, so it never re-attaches from inside it). Moved here from the
        // listener with the decode, so the re-attach cannot throw away the decode in flight.
        if !snap.metadata.isFromCache { DispatchQueue.main.async { [weak self] in self?.continueWholeList() } }
        // ⛔ A SAVED COPY NEVER WALKS THE LIST BACKWARDS (owner 2026-11-01: the whole list went
        // back to old pins, old photos, old names until the app was reopened). Only an empty
        // cached snapshot was ever refused, so an older one replaced what was on screen and
        // then overwrote the launch file too. The cache can be old: after a client swap the
        // default client missed that session, and a fresh client reopens an earlier run's
        // files under the same app name. Refused here, before anything is written; the
        // server's answer still comes through, and `startBehindServerCheck` catches a list
        // that stays behind.
        if snap.metadata.isFromCache, !snap.metadata.hasPendingWrites {   // my own delete or leave passes
            // Chats only: a channel is not in this query, so a newer one refused a good copy.
            let shownNewest = newestMillis(lastRaw + conversations.filter { !$0.isChannel })
            if newestMillis(convs) + 1_000 < shownNewest {
                DiagLog.add("CHATLIST# refused an older saved copy, \((shownNewest - newestMillis(convs)) / 1000)s behind")
                DiagUpload.flag(after: 5)
                return
            }
        }
        // Keep the launch cache current. The RAW documents go in, so the cache is rebuilt by
        // the same initializer the live path uses and cannot drift from it as fields are
        // added. Written off the main thread; see ConversationsDiskCache.
        // L10: merged with any pinned chat below this window, via `writeDiskCache` — storing
        // just this window left a below-window pin out of the cache that answers the first
        // frame, so it only showed up a moment later once the live listener caught up.
        lastRawDocs = docs
        writeDiskCache(uid: uid)
        // "Automatically Archive new chats from unknown users" (Settings > Chats). Here
        // rather than inside publish() because publish coalesces and can skip a snapshot
        // outright — this must see every one, since the request it has to catch may arrive
        // in a snapshot that changes nothing else. No-op while the setting is off.
        // 2026-09-24 decision D8: the raw list is kept so a block list change can re-filter it.
        lastRaw = convs
        // owner 2026-10-18: each group's shared wallpaper, before anyone opens the group.
        WallpaperStore.shared.syncGroupWallpapers(convs)
        // 2026-09-24 fix-all #6: a pinned chat older than the window stays on the list.
        syncPinnedExtras(convs, uid: uid, fromServer: !snap.metadata.isFromCache)
        // 2026-09-26 block rebuild: NOTHING IS PUBLISHED BEFORE MY BLOCK LIST HAS ANSWERED.
        // This listener can beat the block list's own; a chat from somebody I blocked, and
        // its preview, would be on screen for that moment. `blockListChanged` publishes the
        // held list the instant the block list lands (from its saved copy, usually at once).
        guard BlockList.shared.isLoaded else { return }
        let visible = hideAccountBlocked(withPinnedExtras(convs), me: uid)
        UnknownChatArchiver.sweep(visible)
        publish(visible)
        if fromServer { endCatchUpAfterPublish() }
        // 2026-09-25 delivered ticks: this phone has these chats' newest messages now. Only
        // from the server (a cached snapshot proves nothing arrived), and never for a chat
        // I blocked, so a blocked sender keeps seeing one tick.
        if !snap.metadata.isFromCache { Task { @MainActor in DeliveryReceipts.mark(visible, me: uid) } }
        // 2026-09-27: a request I answered the old way is written as accepted (see the note
        // on `healAnsweredRequests`). Server data only, like the line above.
        if !snap.metadata.isFromCache {
            Task { @MainActor in MessageRequests.healAnsweredRequests(visible, me: uid) }
        }

        // Warm recipient public keys so last-message previews can decrypt — CONCURRENTLY
        // (was N sequential round-trips → slow cold start). Only the keys `decode` picked: chats
        // that changed and keys still missing (perf audit 2026-11-11), so a typing tick starts
        // nothing at all.
        guard !window.keysToWarm.isEmpty || !freshConvs.isEmpty else { return }
        Task {
            // ⛔ AND TELL THE LIST WHEN A KEY ARRIVES — owner, 2026-09-11: "when I send a
            // message for someone for request message, in the chat list I can't see the
            // message I sent ... 2 people I sent request message but the message I sent I
            // can't see."
            //
            // ⚠️ THE PREVIEW WAS NOT EMPTY, IT WAS THE "KEYS NOT READY" MARKER. `decrypt`
            // returns "…" when the other person's public key is not in the cache yet, and
            // that ellipsis is exactly what he photographed. The order here is what put it
            // there: `publish` hands the rows to SwiftUI, the rows decrypt immediately, and
            // only THEN does this task fetch the keys they needed.
            //
            // ⚠️ WHY IT ONLY BIT REQUEST CHATS, which is the part worth keeping. The sentinel
            // is deliberately not memoised (see `decryptCached`), so any later render heals
            // it — and a busy chat gets one within seconds, because every typing flag and
            // read receipt is another snapshot. A request nobody has answered produces NO
            // further snapshots at all: the one message is the last thing that will ever
            // happen in it until they reply. So the first render was the only render, and
            // the ellipsis was permanent in precisely the chats that never change.
            //
            // Republishing once, and only when something was actually fetched, is the whole
            // fix: the rows re-decrypt with the keys now in hand. `wasCached` costs a
            // dictionary read, so a snapshot whose keys are all warm — which is nearly all
            // of them — does nothing at all.
            var fetchedAny = false
            let keysToWarm = window.keysToWarm
            await withTaskGroup(of: Bool.self) { group in
                for key in keysToWarm {
                    group.addTask {
                        let alreadyWarm = Crypto.shared.hasCachedKey(key)
                        _ = await Crypto.shared.preloadKey(key)
                        return !alreadyWarm && Crypto.shared.hasCachedKey(key)
                    }
                }
                for await didFetch in group where didFetch { fetchedAny = true }
            }
            // ⛔ AND THE PHOTOS THE MIRROR NEVER GOT — owner, 2026-09-27: some people have a
            // photo, hide nothing, and still draw as a silhouette. A chat's `photos` entry
            // is written only by that person's own phone; if it never did, this list had
            // nothing to draw. Their profile record is read once per session per person
            // (only where the mirror is empty and nothing is known yet), and
            // `Conversation.photoUrl(for:)` then prefers it.
            let peers: [String] = await MainActor.run {
                var out: [String] = []
                for c in freshConvs where !c.isGroup {
                    let o = c.otherUid(uid)
                    guard !o.isEmpty, (c.photos[o] ?? "").isEmpty,
                          ProfilePhotoIndex.facts(o) == nil,
                          !self.askedPhotoPeers.contains(o) else { continue }
                    self.askedPhotoPeers.insert(o)
                    out.append(o)
                }
                return out
            }
            var learnedPhoto = false
            for o in peers.prefix(20) {
                if let p = await ProfileStore.shared.fetch(o), !(p.photoUrl ?? "").isEmpty { learnedPhoto = true }
            }
            guard fetchedAny || learnedPhoto else { return }
            await MainActor.run { self.republishForKeys() }
        }
    }

    // Coalesced publish (change-observer idea): the conversations query fires on EVERY
    // hot-field change in ANY chat (typing flags, lastRead, presence-adjacent fields), and reassigning
    // the whole array each time forces a full SwiftUI chat-list recomputation. Publish immediately when
    // idle, but collapse bursts to one publish per interval — and skip no-op snapshots entirely.
    private var pendingConvs: [Conversation]?
    private var lastPublish = Date.distantPast
    private var flushScheduled = false
    private let minPublishInterval: TimeInterval = 0.15

    // MARK: - Arrival voice prefetch
    //
    // His "what makes them fast" order: the reference downloads a voice note when it ARRIVES, so
    // the first tap never spins. The in-chat sweep covers the chat you are inside; this covers
    // every other chat, straight off the list's own snapshots — a chat whose newest message
    // becomes a voice note from the other side gets its recent notes pulled into the AudioCache
    // before the chat is ever opened. The stamp map makes each new marker fire exactly once.
    private var voicePrefetchStamp: [String: String] = [:]
    private var voicePrefetchInFlight = Set<String>()

    private func prefetchArrivedVoice(_ convs: [Conversation]) {
        let me = Auth.auth().currentUser?.uid ?? ""
        guard !me.isEmpty else { return }
        for c in convs {
            let marker = c.lastMessageCipher
            // The voice marker is written PLAIN (sendAudio), so the prefix test needs no decrypt.
            // One-time notes also carry the 🎤 prefix and are filtered inside the fetch — they are
            // never cached anywhere, arrival included.
            guard marker.hasPrefix("🎤"), !c.lastSender.isEmpty, c.lastSender != me else { continue }
            guard voicePrefetchStamp[c.id] != marker else { continue }
            voicePrefetchStamp[c.id] = marker
            guard !voicePrefetchInFlight.contains(c.id) else { continue }
            voicePrefetchInFlight.insert(c.id)
            let cid = c.id
            Task { @MainActor [weak self] in
                await ChatService.prefetchNewestVoice(cid: cid)
                self?.voicePrefetchInFlight.remove(cid)
            }
        }
    }

    /// ⛔ NUDGE THE LIST AFTER A KEY LANDS — see the warm task in the listener for the report and the
    /// reasoning. This is NOT a re-run of `publish`: that would re-add the demo chats, re-run the
    /// voice prefetch and re-warm the history preloader, none of which has anything to do with a
    /// public key arriving. All that is needed is for SwiftUI to ask the rows for their text again.
    ///
    /// ⚠️ REASSIGNING THE SAME VALUES IS THE POINT, not a mistake. `Conversation` is `Equatable` and
    /// nothing about it has changed — what changed is a cache OUTSIDE it, which `@Observable` cannot
    /// see. Writing the array is the one thing that makes the rows re-decrypt. It happens at most
    /// once per genuinely new key, so it is not a loop and not a per-snapshot cost.
    @MainActor
    private func republishForKeys() {
        guard !conversations.isEmpty else { return }
        let current = conversations
        conversations = []
        conversations = current
    }

    private func publish(_ raw: [Conversation]) {
        lastPublished = raw
        scheduleListBurn()   // what is due now is burned, and the next expiry gets its timer
        // The demo chats are added HERE and nowhere else. The live listener reassigns the whole
        // array on every snapshot, so injecting them at the switch would have them wiped a second
        // later by the next presence or typing flag. A no-op unless the switch is on.
        // `burnedIfDue`: a summary whose timer has run out is shown blank until the server's rewrite
        // lands, the same hide-first rule the open thread follows for its bubbles.
        let convs = DemoMode.withDemoChats(raw).map(Self.burnedIfDue)
        if !convs.isEmpty { rememberHadChats() }
        // owner 2026-11-15: each chat's last good line is kept for a cold start (see `shown`), and a
        // chat whose server line went blank is repaired even when its row is drawn from the phone.
        if let me = Auth.auth().currentUser?.uid, !me.isEmpty {
            LastGoodPreview.note(raw, uid: me, newest: localSummaries)
            let blanks = raw.filter(Self.blankLine).map(\.id)
            if !blanks.isEmpty {
                Task { @MainActor in for cid in blanks { ChatService.repairBlankSummary(cid) } }
            }
        }
        prefetchArrivedVoice(convs)
        // Warm the chats that just changed, so opening one lands on a full screen instead of drawing
        // a beat after the push settles. Cheap when nothing went stale — see ChatHistoryPreloader.
        // Hopped rather than called straight: this snapshot handler is not statically main-isolated,
        // and the preloader builds ThreadRepository objects, which belong to the main actor. Same
        // shape as the voice prefetch a few lines up.
        // 2026-09-24 feature-audit: only the chats near the top. The window arrives newest first, so
        // its first page is the top of the list; a chat that was only PAGED IN (a search, a filter,
        // the archive) is not about to be opened and no longer queues a warm-up. It rejoins the
        // first page the moment anything happens in it. A pinned chat counts as near the top.
        let warmMe = Auth.auth().currentUser?.uid ?? ""
        let warmList = Array(convs.prefix(Self.pageSize))
            + convs.dropFirst(Self.pageSize).filter { $0.isPinned(warmMe) }
        Task { @MainActor in ChatHistoryPreloader.shared.refresh(warmList, me: warmMe) }
        guard convs != conversations else { hasLoaded = true; return }   // no-op snapshot → no re-render
        Task { @MainActor in InboxSync.shared.kick() }   // owner 2026-11-12: unopened private chats file too (phase 2)
        if Date().timeIntervalSince(lastPublish) >= minPublishInterval {
            lastPublish = Date()
            conversations = convs
            hasLoaded = true
            // 2026-09-24 fix-all #166: the app badge follows the list, so a read on another device lowers it.
            Task { @MainActor in NotificationCleaner.syncBadgeFromList() }
            // Drop anything the flush was still holding (audit): an immediate publish left an older
            // buffered snapshot armed, and the scheduled flush then assigned it OVER this newer one —
            // the list regressed up to 150ms and stayed wrong until the next server event, which on a
            // quiet account can be minutes. Newest wins is the whole point of the coalescer.
            pendingConvs = nil
        } else {
            pendingConvs = convs
            guard !flushScheduled else { return }
            flushScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + minPublishInterval) { [weak self] in
                guard let self else { return }
                self.flushScheduled = false
                if let p = self.pendingConvs {
                    self.pendingConvs = nil
                    self.lastPublish = Date()
                    if p != self.conversations { self.conversations = p }
                    self.hasLoaded = true
                    Task { @MainActor in NotificationCleaner.syncBadgeFromList() }   // 2026-09-24 fix-all #166
                }
            }
        }
    }

    // MARK: - Account block list (2026-09-24 decision D8, rebuilt 2026-09-26)
    //
    // Blocking is SILENT: the rules let a blocked person's new chat and messages land, so they look
    // sent to them. The blocker must never see them.
    //   · A chat that was ours before the block stays on my list, frozen at the block
    //     (`Conversation.displayUpdatedAt`, `leaksBlocked`): its history is mine, and the thread
    //     shows it with an Unblock bar, the way the reference apps do.
    //   · A REQUEST from somebody I blocked (theirs, never accepted) is dropped here, before every
    //     screen (chat list, requests, search, forward) reads it: blocking a request removes it, and
    //     a new one they send while blocked never appears.
    @ObservationIgnored private var lastRaw: [Conversation] = []

    private func hideAccountBlocked(_ convs: [Conversation], me: String) -> [Conversation] {
        guard !me.isEmpty else { return convs }
        let list = BlockList.snapshot
        guard !list.entries.isEmpty || convs.contains(where: { $0.blockedBy[me] == true }) else { return convs }
        return convs.filter { c in
            guard !c.isGroup, c.isBlockedByMe(me) else { return true }
            let theirRequest = !c.accepted && !c.startedBy.isEmpty && c.startedBy != me
            return !theirRequest
        }
    }

    /// Called by `BlockList` when my list changes (or first loads), so a block or unblock applies to
    /// the list at once, and a list held back for it is published.
    func blockListChanged() {
        guard listener != nil, !lastRaw.isEmpty, let me = Auth.auth().currentUser?.uid,
              BlockList.shared.isLoaded else { return }
        let visible = hideAccountBlocked(withPinnedExtras(lastRaw), me: me)
        publish(visible)
        BlockList.shared.migrate(lastRaw)
    }

    // MARK: - Pinned chats older than the window (2026-09-24 fix-all #6)
    //
    // The window is the newest `pageSize` chats, and a pin does not bump `updatedAt`, so on a big
    // account a chat pinned long ago can sit below the window and would drop off the top of the
    // list. The pinned ids are remembered per account; any that a FULL window does not contain get
    // a listener of their own on that one document (pins are few, so this is a handful at most).
    // A window that is not full holds every chat there is, so a remembered id missing from it was
    // unpinned, left or deleted and is forgotten.
    @ObservationIgnored private var pinnedExtraListeners: [String: ListenerRegistration] = [:]
    @ObservationIgnored private var pinnedExtraDocs: [String: Conversation] = [:]
    /// Followed channels drawn from the disk copy at launch, until their live documents answer.
    @ObservationIgnored private var savedFollowed: [Conversation] = []
    /// The same extras, as the RAW document `ConversationsDiskCache.store` needs (see `writeDiskCache`).
    @ObservationIgnored private var pinnedExtraRaw: [String: (id: String, data: [String: Any])] = [:]
    /// The current window's raw documents, kept so a pinned extra that arrives later can still be
    /// merged into a disk-cache write without needing the window's snapshot again.
    @ObservationIgnored private var lastRawDocs: [(id: String, data: [String: Any])] = []
    /// Pinned chats whose listener was refused once and has not answered since (2026-09-28).
    @ObservationIgnored private var pinnedRefusedOnce = Set<String>()

    private func pinnedIdsKey(_ uid: String) -> String { "pinnedChatIds-\(uid)" }

    private func syncPinnedExtras(_ window: [Conversation], uid: String, fromServer: Bool) {
        let inWindow = Set(window.map(\.id))
        let pinnedInWindow = Set(window.filter { $0.isPinned(uid) }.map(\.id))
        let remembered = Set(UserDefaults.standard.stringArray(forKey: pinnedIdsKey(uid)) ?? [])
        let outside = hasOlder ? remembered.subtracting(inWindow) : []
        // Only a server answer may forget an id: a cold cache can hold fewer chats than exist.
        let keep = fromServer ? pinnedInWindow.union(outside) : pinnedInWindow.union(remembered)
        UserDefaults.standard.set(Array(keep), forKey: pinnedIdsKey(uid))
        // 2026-09-24 feature-audit: and only a server answer may tear a listener down. A cache
        // snapshot can only ADD pinned chats; it used to remove every one kept below the window.
        for id in Array(pinnedExtraListeners.keys) where fromServer && !outside.contains(id) {
            pinnedExtraListeners.removeValue(forKey: id)?.remove()
            pinnedExtraDocs[id] = nil
            pinnedExtraRaw[id] = nil
        }
        for id in outside where pinnedExtraListeners[id] == nil {
            pinnedExtraListeners[id] = db.collection("conversations").document(id)
                .addSnapshotListener { [weak self] snap, error in
                    guard let self else { return }
                    // ⛔ ONE ERROR IS NOT "THE CHAT IS GONE" — 2026-09-28. With no snapshot this fell
                    // into the branch below and FORGOT the pin, so one refused moment (the whole
                    // session refused, see `SessionRecovery`) took a pinned chat off the list. The
                    // listener is dead either way, so drop the handle; the next window snapshot
                    // attaches a fresh one. A window snapshot only arrives while the chat list itself
                    // is being answered, so a SECOND refusal with the list healthy is about this chat
                    // alone (I was removed from it), and that one forgets, as before.
                    // Owner, 2026-10-08: and no number of errors forgets the pin any more. Only a server
                    // snapshot that lacks the chat may remove it (below). An error drops the handle,
                    // reports, and retries after a back-off and on `recovered`.
                    if snap == nil {
                        self.pinnedExtraListeners.removeValue(forKey: id)?.remove()
                        self.pinnedRefusedOnce.insert(id)
                        debugLog("[Recovery] pinned chat listener ended: \(error?.localizedDescription ?? "?")")
                        Task { @MainActor in SessionRecovery.noteRefusal(error, "pinned chat") }
                        self.schedulePinnedRetry()
                        return
                    }
                    self.pinnedRefusedOnce.remove(id)
                    self.pinnedRetries = 0
                    // Offline and not cached yet says nothing about the chat; wait for the server.
                    if let snap, snap.metadata.isFromCache, !snap.exists { return }
                    guard let snap, snap.exists, let data = snap.data(with: .estimate),
                          (data["users"] as? [String] ?? []).contains(uid) else {
                        self.forgetPinnedExtra(id, uid: uid); return
                    }
                    let c = Conversation(id: snap.documentID, data: data)
                    // 2026-09-24 feature-audit: a cleared chat (delete for me) is off every list, so
                    // its listener is released like an unpinned one. A new message un-clears it and
                    // brings it back to the top of the window, where its pin is remembered again.
                    guard c.isPinned(uid), !c.isCleared(uid) else { self.forgetPinnedExtra(id, uid: uid); return }
                    self.pinnedExtraDocs[id] = c
                    WallpaperStore.shared.syncGroupWallpapers([c])   // owner 2026-10-18
                    self.pinnedExtraRaw[id] = (id: snap.documentID, data: data)
                    // L10: the disk cache must hold this too, or the very cache that exists to answer
                    // the first frame instantly is again missing this pin on the next cold launch.
                    self.writeDiskCache(uid: uid)
                    self.blockListChanged()   // re-publish the window with this chat merged in
                }
        }
    }

    @ObservationIgnored private var pinnedRetries = 0
    @ObservationIgnored private var pinnedRetryWork: DispatchWorkItem?
    private func schedulePinnedRetry() {
        let steps: [Double] = [5, 15, 30, 60]
        let delay = steps[min(pinnedRetries, steps.count - 1)]
        pinnedRetries += 1
        pinnedRetryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.retryPinnedExtras() }
        pinnedRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Re-attach the listener of every remembered pinned chat whose handle was dropped by an error.
    func retryPinnedExtras() {
        guard let uid = Auth.auth().currentUser?.uid, listenerUid == uid, !pinnedRefusedOnce.isEmpty else { return }
        let window = conversations.filter { pinnedExtraDocs[$0.id] == nil }
        syncPinnedExtras(window, uid: uid, fromServer: false)
    }

    private func forgetPinnedExtra(_ id: String, uid: String) {
        pinnedExtraListeners.removeValue(forKey: id)?.remove()
        let had = pinnedExtraDocs.removeValue(forKey: id) != nil
        pinnedExtraRaw.removeValue(forKey: id)
        let kept = (UserDefaults.standard.stringArray(forKey: pinnedIdsKey(uid)) ?? []).filter { $0 != id }
        UserDefaults.standard.set(kept, forKey: pinnedIdsKey(uid))
        if had {
            writeDiskCache(uid: uid)
            blockListChanged()
        }
    }

    /// The window plus any pinned chat that sits below it (never twice: the window wins).
    private func withPinnedExtras(_ window: [Conversation]) -> [Conversation] {
        // Channels I follow (2026-10-28) are not in `users`, so never in the window: added here.
        let followed = ChannelFollows.shared.conversations
        // ⛔ A FOLLOWED CHANNEL IS IN THE FIRST FRAME (owner 2026-11-11, screen recording: VE3
        // appeared a beat after the list and pushed every row below it down). Its live document
        // comes two reads later (follow list, then the channel), so the disk copy's row stands in
        // until that answers, or until the follow list says it is no longer followed.
        savedFollowed.removeAll { !ChannelFollows.shared.savedRowStillValid($0.id) }
        guard !pinnedExtraDocs.isEmpty || !followed.isEmpty || !savedFollowed.isEmpty else { return window }
        var seen = Set(window.map(\.id))
        var out = window
        for c in pinnedExtraDocs.values where seen.insert(c.id).inserted { out.append(c) }
        for c in followed where seen.insert(c.id).inserted { out.append(c) }
        for c in savedFollowed where seen.insert(c.id).inserted { out.append(c) }
        return out
    }

    /// A followed channel changed (ChannelFollows): publish the list again without a snapshot.
    /// Unlike `blockListChanged`, also when I have no chats at all (only channels).
    func channelsChanged() {
        guard listener != nil, let me = Auth.auth().currentUser?.uid, BlockList.shared.isLoaded else { return }
        publish(hideAccountBlocked(withPinnedExtras(lastRaw), me: me))
        writeDiskCache(uid: me)   // the channels' rows ride the disk copy too
    }

    /// News ADDED (newsfeed SPEC 6.2): a chat's own document as the list's listener last had it (the
    /// window, or a pinned chat below it), for the `postPreview` head of a channel I run. nil when
    /// the list holds no live copy (ADDED then reads the head itself). No read.
    func newsRawDoc(_ id: String) -> [String: Any]? {
        if let d = pinnedExtraRaw[id] { return d.data }
        return lastRawDocs.first(where: { $0.id == id })?.data
    }

    /// L10: the same merge `withPinnedExtras` makes for the live list, but as the raw Firestore
    /// documents `ConversationsDiskCache.store` needs. Storing only the window's `docs` left a
    /// pinned chat below it out of the very cache that exists to answer the first frame instantly —
    /// it only reappeared a moment later, once the live listener re-merged it in memory.
    private func writeDiskCache(uid: String) {
        var seen = Set(lastRawDocs.map { $0.id })
        var merged = lastRawDocs
        for d in pinnedExtraRaw.values where seen.insert(d.id).inserted { merged.append(d) }
        // Followed channels too (owner 2026-11-11), so the next launch draws them in the first frame.
        // A launch's first window write can come before them; `channelsChanged` writes again once
        // they answer (both collapse into one write, ConversationsDiskCache.writeDelay).
        for d in ChannelFollows.shared.rawForDisk where seen.insert(d.id).inserted { merged.append(d) }
        ConversationsDiskCache.shared.store(merged, uid: uid)
    }

    func stop() {
        listener?.remove()
        listener = nil
        // A decode still running belongs to the listener that just went (perf audit 2026-11-11).
        decodeGeneration &+= 1
        queuedSnap = nil
        dirtyIds = []
        listBurnTimer?.invalidate(); listBurnTimer = nil
    }

    // MARK: - Disappearing messages in chats that are not open (owner, 2026-10-07)
    //
    // The thread's own burn timer runs only while a chat is on screen (ThreadRepository). Every other
    // chat had nothing watching it: a message due at 9:00 stayed in the chat list, on this phone and
    // on the other person's, until the server's five-minute sweep. The server now stamps the newest
    // message's expiry on the conversation (`lastExpiresAt`), so this list can do for a closed chat
    // what the thread does for an open one: hide first, then ask the server to delete, and the
    // server's summary rewrite is what the listener brings back.

    /// The list's copy of a summary whose timer has run out, blanked. Derived from the data on every
    /// publish rather than remembered, so it ends by itself when the server rewrites the summary (which
    /// moves or clears `lastExpiresAt`) and never hides a message that is still alive.
    private static func burnedIfDue(_ c: Conversation) -> Conversation {
        guard let due = c.lastExpiresAt, due <= ServerClock.now else { return c }   // 2026-11-26 (audit A60): server time, as `expiresAt` is (ServerClock)
        var m = c
        m.lastMessageCipher = ""
        m.lastImageUrl = nil
        m.lastImageEnc = nil
        m.lastImages = []
        return m
    }

    /// One timer for the whole list, re-armed from every publish: burns what is due, then waits for the
    /// next expiry. Something due that the server has not rewritten yet (offline, or still working)
    /// gets a retry every 30s, so a chat is never left half-burned.
    private func scheduleListBurn() {
        listBurnTimer?.invalidate(); listBurnTimer = nil
        let now = ServerClock.now   // 2026-11-26 (audit A60): server time, as `expiresAt` is (ServerClock)
        let due = lastPublished.filter { c in c.lastExpiresAt.map { $0 <= now } ?? false }
        if !due.isEmpty { burnList(due) }
        var next = lastPublished.compactMap(\.lastExpiresAt).filter { $0 > now }.min()
        if !due.isEmpty { next = min(next ?? .distantFuture, now.addingTimeInterval(30)) }
        guard let next, next != .distantFuture else { return }
        // A fifth of a second past the mark, so the message is genuinely due when it is looked at.
        let delay = max(0.2, next.timeIntervalSince(now) + 0.2)
        listBurnTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.listBurnTick()
        }
    }

    /// Re-publish the last list: blanks what has just fallen due, burns it, re-arms the timer.
    private func listBurnTick() {
        guard !lastPublished.isEmpty else { return }   // nothing has arrived yet; the first snapshot will do all of this
        publish(lastPublished)
    }

    /// Ask the server to delete what is due in each chat. No ids: the server finds them itself
    /// (`burnExpiredMessages`), and the deletion is the server's, so the other person's copy goes too.
    private func burnList(_ due: [Conversation]) {
        let now = Date()
        for c in due where !DemoMode.isDemoConversation(c.id) {
            // One ask per chat per 20s: the server answers by rewriting the summary, and until that
            // lands the chat still looks due on every tick.
            if let asked = listBurnAsked[c.id], now.timeIntervalSince(asked) < 20 { continue }
            listBurnAsked[c.id] = now
            Functions.functions(region: "me-central1").httpsCallable("burnExpiredMessages")
                .call(["cid": c.id, "ids": [String]()]) { _, _ in }
        }
        NotificationCleaner.pruneExpired()
        Self.clearWhatWentAway()
    }

    /// Words and banners of messages that went while the app was away. On launch and on return too:
    /// `burnList` runs only when a row's newest message is due, and the server's sweep may have got
    /// there first. Each is throttled by itself.
    private static func clearWhatWentAway() {
        NotificationCleaner.pruneDeleted()
        ThreadMessageCache.shared.sweepExpired()
        // The phone's history too, for chats not opened since (bug hunt J-31).
        if let me = Auth.auth().currentUser?.uid { LocalMessageDB.shared.purgeExpired(uid: me) }
    }

    /// The "Demo chats" switch was flipped. Redraw the list from what is already in memory rather
    /// than asking the server for anything: `publish` is where the demo rows are added and removed,
    /// so handing it the real ones is the whole operation.
    ///
    /// The filter matters on the way OFF. `publish` bails early when the array it is given equals
    /// the one on screen, and the array on screen still has the demo rows in it, so passing the
    /// current value unfiltered would compare equal and nothing would happen.
    @MainActor
    func refreshForDemo() {
        publish(conversations.filter { !DemoMode.isDemoConversation($0.id) })
    }

    /// Sign-out/delete: drop the previous account's chats so the next account on this
    /// device starts empty. Without this the singleton kept the old list alive — and the
    /// empty-cache guard in the listener then preserved it for the NEW user forever.
    func reset() {
        stop()
        ChannelFollows.shared.stop()   // the old account's channels
        savedFollowed = []
        ChannelViewQueue.shared.reset()   // and the views it sent (audit P14)
        // Channel articles (2026-12-01): reading places and laid-out bodies belong to the old account.
        // Its local drafts are KEPT in its own uid folder (never shown to another account), so a
        // draft only on this phone is not lost by a log-out and needs no extra confirm (SPEC R16
        // asked for one only because it deleted them; keeping them is the safer reading).
        ArticlePositions.shared.clearAll()
        ArticleLayoutCache.shared.clear()
        Task { @MainActor in ArticleMedia.shared.clearMemory() }
        Task { @MainActor in ChannelStoryCounts.shared.stop() }   // its story numbers (audit P15)
        // 2026-09-24 fix-all #6: the per-document pin listeners and the window belong to the old account.
        pinnedExtraListeners.values.forEach { $0.remove() }
        pinnedExtraListeners = [:]
        pinnedExtraDocs = [:]
        pinnedExtraRaw = [:]
        lastRawDocs = []
        listenerUid = nil
        windowLimit = Self.pageSize
        hasOlder = false
        loadingOlder = false
        loadingWholeList = false   // 2026-09-24 feature-audit
        pendingConvs = nil
        lastRaw = []   // 2026-09-24 decision D8
        lastPublished = []; listBurnAsked = [:]   // the old account's expiry timer must not re-publish into the new one
        conversations = []
        localSummaries = [:]   // D5: the old account's rows
        mirroredReads = [:]
        hasLoaded = false
        freshAccount = false
        loadFailed = false   // 2026-09-24 audit: belongs to the account that just went away
        // The warm-up listeners belong to an account that just went away.
        Task { @MainActor in ChatHistoryPreloader.shared.stopAll() }

    }
}

// MARK: - The chat list from the phone (plan D5, owner 2026-11-12)
//
// A PRIVATE chat (1:1, private group) shows the phone database's own preview, time and unread count
// when the phone has that chat's newest message (its time is at or past the server's). Otherwise, and
// for channels, public groups, the official chat and demo chats, the row is the server's as before.
// The overlay is applied where a row or a badge is drawn (`shown`), never to `conversations` itself:
// that array also feeds the disk cache, the widget and the notification names, which must not carry
// decrypted words.
extension ConversationsRepository {
    /// Reload `localSummaries` in 0.5 s (bursts of filing collapse into one read).
    func scheduleLocalSummaries() {
        guard LocalSummaries.enabled, !localSummaryPending else { return }
        localSummaryPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.localSummaryPending = false
            self.loadLocalSummaries()
        }
    }

    /// One read of every chat's summary; published only when something changed.
    func loadLocalSummaries() {
        guard LocalSummaries.enabled, !DemoMode.active,
              let uid = Auth.auth().currentUser?.uid, !uid.isEmpty else { return }
        LocalMessageDB.shared.chatSummaries(uid: uid) { [weak self] all in
            guard let self, Auth.auth().currentUser?.uid == uid, all != self.localSummaries else { return }
            self.localSummaries = all
            self.noteReadsFromServer()
            // The app icon follows the rows (the Chats tab badge reads `shown` and redraws by itself).
            MainActor.assumeIsolated { NotificationCleaner.syncBadgeFromList() }
        }
    }

    /// The chats D5 covers: private ones. Channels and public groups keep the server's rows.
    static func takesLocalSummary(_ c: Conversation, me: String) -> Bool {
        !c.isChannel && !c.isPublic && !c.isFollower(me) && !c.fariinLocked
            && !OfficialChannel.isOfficial(c.id) && !DemoMode.isDemoConversation(c.id)
    }

    /// ⛔ THE ROW AS DRAWN (owner 2026-11-12, D5): `c` with the phone's preview, time and unread laid
    /// over it when they may be. Every filter the row already runs (blocked, cleared, hidden history,
    /// a message that ran out) still decides: the overlay steps aside for each of them, so the
    /// server's row and its existing filters handle that chat exactly as before.
    ///
    /// ⛔ A BLANK SERVER LINE IS FILLED FROM THE PHONE FIRST (owner 2026-11-15: a chat whose newest
    /// message is a call showed an empty line for seconds on every launch, then "Missed voice call").
    /// The server's expiry sweep rewrites the summary with its own label list, which has no call
    /// label, so it writes `lastMessage` "" and keeps `lastSender`; the row then waited on the
    /// network repair (`ChatService.repairBlankSummary`). Such a line ("" with a sender, and not a
    /// timer that ran out) now takes the last line this phone saw for the same event
    /// (`LastGoodPreview`), and failing that the phone database's newest message even when it is
    /// older than the server's time (a call row is stamped when it rang, the chat when it ended).
    /// The repair still runs from `publish`, so the server copy heals for the other phone too.
    func shown(_ c: Conversation, me: String) -> Conversation {
        let blank = Self.blankLine(c)
        // The remembered line first: it is the server's own words for this same event, where the
        // phone's copy of a call row can still say how it stood when it rang.
        if blank, let g = LastGoodPreview.line(for: c, uid: me, newest: localSummaries[c.id]) {
            var o = c
            o.lastMessageCipher = g.text
            o.lastForwarded = g.forwarded
            return o
        }
        return localOverlay(c, me: me, blank: blank) ?? c
    }

    /// "" with a sender: a chat that has messages and lost its line. A summary blanked here because
    /// its timer ran out (`burnedIfDue`) is not one: that line is meant to be empty.
    static func blankLine(_ c: Conversation) -> Bool {
        c.lastMessageCipher.isEmpty && !c.lastSender.isEmpty && !(c.lastExpiresAt.map { $0 <= ServerClock.now } ?? false)
    }

    /// The D5 overlay itself; nil = the server's row stands. `blank` lifts the "phone has the newest
    /// message" test only (see `shown`); every other filter still applies, and the unread count is
    /// left to the server then, since the phone's newest may not be the chat's newest.
    private func localOverlay(_ c: Conversation, me: String, blank: Bool) -> Conversation? {
        guard LocalSummaries.enabled, !me.isEmpty, let s = localSummaries[c.id], s.usable,
              Self.takesLocalSummary(c, me: me), !c.isBlockedByMe(me) else { return nil }
        // Deleted for me (bug hunt H-90): the server's row stands, so `HiddenLast` (keyed on the
        // server's time) puts the line before it there. The overlay's own time is the phone's whole
        // milliseconds, which missed that key about half the time and showed the deleted words.
        if HiddenMessages.isHidden(s.lastId) { return nil }
        // 1 ms of slack: the server's time keeps microseconds, the phone's row whole milliseconds.
        let phoneHasNewest = s.lastAt + 1 >= c.updatedAtMillis
        guard phoneHasNewest || blank else { return nil }   // the server has a newer message
        // ⛔ A DELETE OR AN EDIT MOVES NO TIME (bug hunt H-31): the server rewrote the line of the
        // message the phone holds, so the phone's words and unread count are stale. The server wins.
        if c.lastMessageCipher == "This message was deleted", !s.deleted { return nil }
        if !blank, !LocalLineMatch.same(c, s, uid: me) { return nil }
        guard s.lastAt > (c.clearedAt[me] ?? 0) else { return nil }   // cleared for me
        if let start = c.historyStart(for: me), s.lastAt < start.timeIntervalSince1970 * 1000 { return nil }
        if let e = s.expiresAt, e <= ServerClock.now.timeIntervalSince1970 * 1000 { return nil }   // ran out (server time, audit A60)
        var o = c
        o.lastMessageCipher = s.text   // plain words: the row's decrypt passes them through untouched
        o.lastSender = s.authorId
        o.updatedAtMillis = max(c.updatedAtMillis, s.lastAt)
        // A member's words carry their name in a group row (the server's `lastPlainTag` rule).
        if c.isGroup { o.lastPlainTag = s.isMemberWords ? Conversation.plainTag(s.text) : nil }
        if let u = s.imageUrl {
            o.lastImageUrl = u
            o.lastImageEnc = s.imageEnc
            o.lastImages = s.images
        } else if s.lastAt > c.updatedAtMillis + 1 {
            // The server's picture belongs to an older message.
            o.lastImageUrl = nil
            o.lastImageEnc = nil
            o.lastImages = []
        }
        if phoneHasNewest, let n = s.unread, !Self.readOnServer(c, s, me: me), (c.unreadCount[me] ?? 0) >= 0 {
            o.unreadCount[me] = n   // an old -1 "marked unread" stays as it was
        }
        return o
    }

    /// While the server still counts: it says 0 for a chat whose newest message the phone has, and
    /// nothing is marked unread by hand. Read on another device, or before this phone kept a read
    /// mark; `noteReadsFromServer` copies it into the database.
    private static func readOnServer(_ c: Conversation, _ s: LocalMessageDB.Summary, me: String) -> Bool {
        c.unreadCount[me] == 0 && !c.manuallyUnread(me) && c.updatedAtMillis + 1 >= s.lastAt
    }

    /// Copies reads the server knows about into the phone's read marks (once per chat per server
    /// time). This also gives every chat already read its first read mark.
    func noteReadsFromServer() {
        guard LocalSummaries.enabled, !localSummaries.isEmpty,
              let me = Auth.auth().currentUser?.uid, !me.isEmpty else { return }
        for c in conversations {
            guard let s = localSummaries[c.id], s.unread != 0, Self.takesLocalSummary(c, me: me),
                  Self.readOnServer(c, s, me: me), mirroredReads[c.id] != c.updatedAtMillis else { continue }
            mirroredReads[c.id] = c.updatedAtMillis
            LocalMessageDB.shared.markRead(cid: c.id, uid: me, upTo: c.updatedAtMillis)
        }
    }
}

/// The server line seen when the phone's newest message and the server's newest were first the same
/// event, per chat (bug hunt H-31). Delete for everyone and edit rewrite the server line but leave
/// `updatedAt` alone, so the time test alone keeps the old words. A later different line for that
/// same message means the server changed it, and the overlay steps aside. Kept on disk so a delete
/// that came while the app was closed is still caught. Lines over 4 KB are not kept (no check).
enum LocalLineMatch {
    private static let key = "localLineMatch"
    private static let maxBytes = 4096
    private static let lock = NSLock()
    private static var cache: [String: [String: String]] =
        (UserDefaults.standard.dictionary(forKey: key) as? [String: [String: String]]) ?? [:]

    /// false = the server's line for the phone's newest message changed since it was first seen.
    static func same(_ c: Conversation, _ s: LocalMessageDB.Summary, uid: String) -> Bool {
        // Only while both sides describe the same message: a send of mine the server has not
        // summarised yet must not record the older line.
        guard !s.lastId.isEmpty, s.lastAt + 1 >= c.updatedAtMillis, c.updatedAtMillis + 1 >= s.lastAt,
              c.lastMessageCipher.utf8.count <= maxBytes else { return true }
        return lock.withLock {
            if let e = cache[c.id], e["u"] == uid, e["m"] == s.lastId {
                return e["t"] == c.lastMessageCipher
            }
            cache[c.id] = ["u": uid, "m": s.lastId, "t": c.lastMessageCipher]
            UserDefaults.standard.set(cache, forKey: key)
            return true
        }
    }

    /// Sign-out: the stored key and its in-memory copy.
    static func clear() {
        lock.withLock { cache.removeAll() }
        UserDefaults.standard.removeObject(forKey: key)
    }
}

/// ⛔ EACH CHAT'S LAST GOOD LINE, ON THIS PHONE (owner 2026-11-15: a call chat's row was empty for
/// seconds on every launch). The line exactly as the server's conversation gave it (a plain marker
/// such as "📞 Missed call", or ciphertext the row decrypts as always, so nothing decrypted is kept),
/// with the sender, the chat's time and its expiry when it was seen. `shown` uses it only for a chat
/// whose server line is "" with a sender, and only while the sender and the time are still the ones
/// that line came with: a summary rewrite (a delete, the expiry sweep) leaves `updatedAt` alone, a new
/// message moves it. A line whose own timer has run out is never put back.
///
/// A delete blanks the line the same way (sender and time unchanged), and putting the line back
/// then showed the deleted message's words again. So each entry also keeps the id of the phone's
/// newest message it belongs to ("m"), and the line comes back only while that message is still
/// the newest here and not deleted or hidden. `forget` drops a chat's entry whenever this phone
/// deletes a message there (for everyone or for me) and whenever the chat's newest message goes
/// (a tombstone or a removal from the listener, see `ThreadRepository.notePreviewNewest`).
enum LastGoodPreview {
    private static let key = "lastGoodPreview"
    /// A group line carries a key wrap per member; those are not worth a defaults write.
    private static let maxBytes = 2048
    private static let lock = NSLock()
    private static var cache: [String: [String: Any]] =
        (UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Any]]) ?? [:]

    /// Remember every chat's line from a server list. One defaults write, only when one changed.
    /// - Parameter newest: the phone database's newest message per chat (`localSummaries`).
    static func note(_ convs: [Conversation], uid: String, newest: [String: LocalMessageDB.Summary]) {
        lock.withLock {
            var changed = false
            for c in convs where !c.lastMessageCipher.isEmpty {
                guard c.lastMessageCipher.utf8.count <= maxBytes else {
                    if cache.removeValue(forKey: c.id) != nil { changed = true }
                    continue
                }
                var entry: [String: Any] = [
                    "u": uid, "t": c.lastMessageCipher, "f": c.lastForwarded, "s": c.lastSender,
                    "at": c.updatedAtMillis,
                    "x": (c.lastExpiresAt?.timeIntervalSince1970 ?? 0) * 1000,
                ]
                // The message this line belongs to, when the phone has it (not newer than the
                // server's event: a call row is stamped when it rang, the chat when it ended).
                if let s = newest[c.id], !s.deleted, !s.lastId.isEmpty, s.lastAt <= c.updatedAtMillis + 1 {
                    entry["m"] = s.lastId
                }
                if let old = cache[c.id], NSDictionary(dictionary: old).isEqual(to: entry) { continue }
                cache[c.id] = entry
                changed = true
            }
            if changed { UserDefaults.standard.set(cache, forKey: key) }
        }
    }

    /// The remembered line for `c`, when it still describes the same newest event.
    /// - Parameter newest: the phone database's newest message in this chat, if it has one.
    static func line(for c: Conversation, uid: String,
                     newest: LocalMessageDB.Summary?) -> (text: String, forwarded: Bool)? {
        lock.withLock {
            guard !uid.isEmpty, let e = cache[c.id], e["u"] as? String == uid,
                  let text = e["t"] as? String, !text.isEmpty,
                  e["s"] as? String == c.lastSender,
                  (e["at"] as? NSNumber)?.doubleValue == c.updatedAtMillis else { return nil }
            // The newest message here was deleted: the blank line is that delete, not a lost line.
            if let n = newest, n.deleted { return nil }
            if let mid = e["m"] as? String {
                if HiddenMessages.isHidden(mid) { return nil }               // deleted for me
                if let n = newest, n.lastId != mid { return nil }            // no longer the newest
            }
            let expires = (e["x"] as? NSNumber)?.doubleValue ?? 0
            if expires > 0, expires <= ServerClock.now.timeIntervalSince1970 * 1000 { return nil }   // ran out (server time, triple check 2026-11-26)
            return (text, e["f"] as? Bool ?? false)
        }
    }

    /// A message in `cid` was deleted or went away: its remembered line may be that message's words.
    static func forget(_ cid: String) {
        lock.withLock {
            guard cache.removeValue(forKey: cid) != nil else { return }
            UserDefaults.standard.set(cache, forKey: key)
        }
    }

    /// Sign-out: the stored key and its in-memory copy.
    static func clear() {
        lock.withLock { cache.removeAll() }
        UserDefaults.standard.removeObject(forKey: key)
    }
}
