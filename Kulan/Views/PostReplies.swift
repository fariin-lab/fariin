import SwiftUI
import Observation
import FirebaseFunctions
import FirebaseFirestore

/// One reply or answer under a channel post, as the server sends it (short keys, lib/replies.js).
struct PostReply: Identifiable, Equatable {
    enum Send: Equatable { case sent, sending, failed }
    var id: String
    var text: String
    var at: Date
    var name: String
    var photoUrl: String
    var verified: Bool
    var likes: Int
    var answers: Int
    var mine: Bool
    var canDelete: Bool
    var liked: Bool
    var held: Bool
    /// The author's uid: only for moderators (the server leaves it out for everyone else).
    var uid: String?
    /// Written by the channel's owner: it shows as the channel, with a "Creator" label (owner 2026-11-07).
    var creator = false
    var send: Send = .sent
    /// Changed after it was sent (shows "· edited").
    var edited = false
    /// The answer this one answers, inside the same thread (shown as "@name " before the text).
    var toId: String?
    var toName: String?
    /// Reactions as the chat has them (owner 2026-11-07): my emoji ("" = none) and each emoji's
    /// count, biggest first. `likes` stays the number of people who reacted.
    var my: String = ""
    var rx: [Reaction] = []
    struct Reaction: Equatable, Hashable { var emoji: String; var count: Int }

    static let heart = "❤️"

    /// Mine becomes `emoji` ("" takes mine back): the counts move with it.
    mutating func setMine(_ emoji: String) {
        guard emoji != my else { return }
        if !my.isEmpty, let i = rx.firstIndex(where: { $0.emoji == my }) {
            rx[i].count -= 1
            if rx[i].count <= 0 { rx.remove(at: i) }
        }
        if !emoji.isEmpty {
            if let i = rx.firstIndex(where: { $0.emoji == emoji }) { rx[i].count += 1 }
            else { rx.append(Reaction(emoji: emoji, count: 1)) }
        }
        likes = max(0, likes + (my.isEmpty ? 1 : 0) - (emoji.isEmpty ? 1 : 0))
        my = emoji
        liked = !emoji.isEmpty
    }

    init?(_ d: [String: Any]) {
        guard let id = d["id"] as? String else { return nil }
        self.id = id
        text = d["t"] as? String ?? ""
        at = Date(timeIntervalSince1970: ((d["at"] as? NSNumber)?.doubleValue ?? 0) / 1000)
        name = d["n"] as? String ?? "Someone"
        photoUrl = d["ph"] as? String ?? ""
        verified = d["v"] as? Bool ?? false
        likes = (d["lc"] as? NSNumber)?.intValue ?? 0
        answers = (d["ac"] as? NSNumber)?.intValue ?? 0
        mine = d["mine"] as? Bool ?? false
        canDelete = d["del"] as? Bool ?? false
        liked = d["liked"] as? Bool ?? false
        held = d["held"] as? Bool ?? false
        uid = d["u"] as? String
        creator = d["cr"] as? Bool ?? false
        edited = (d["edited"] as? Bool) ?? (d["ed"] as? Bool) ?? false
        if let to = d["to"] as? [String: Any], let tid = to["id"] as? String, !tid.isEmpty {
            toId = tid
            toName = to["name"] as? String ?? "Someone"
        }
        // A server from before emoji reactions sends only `liked` and `lc`: hearts.
        my = d["my"] as? String ?? (liked ? Self.heart : "")
        if let m = d["rx"] as? [String: Any] {
            rx = m.compactMap { k, v in
                let n = (v as? NSNumber)?.intValue ?? 0
                return n > 0 ? Reaction(emoji: k, count: n) : nil
            }.sorted { $0.count != $1.count ? $0.count > $1.count : $0.emoji < $1.emoji }
        } else if likes > 0 {
            rx = [Reaction(emoji: Self.heart, count: likes)]
        }
    }

    /// A reply of mine on its way (shown at once, "Sending…", Retry if it fails).
    init(pendingId: String, text: String, name: String, photoUrl: String) {
        id = pendingId
        self.text = text
        at = Date()
        self.name = name
        self.photoUrl = photoUrl
        verified = false
        likes = 0
        answers = 0
        mine = true
        canDelete = true
        liked = false
        held = false
        uid = nil
        send = .sending
    }
}

/// Where a send from the field goes: a thread (its answers), and the answer it answers, if any.
struct ReplyTarget: Equatable {
    var thread: String
    var name: String
    var to: String?
    /// My own reply: the line says "Replying to yourself" (owner 2026-11-09).
    var mine = false
}

/// A reply of mine being edited in the field.
struct ReplyEdit: Equatable {
    var id: String
    var thread: String?
    var text: String
}

/// ⛔ THE REPLIES OF ONE POST, KEPT BY ONE MODEL (owner 2026-11-06, rebuilt after five audits).
/// Threads arrive newest first a page at a time (shown oldest at the top); a thread's answers are
/// fetched when it is opened. While the sheet is open it listens to ONE tiny doc
/// (`messages/{mid}/rh/head`) and asks for the newest page only when that changes: no polling.
/// Every local action (a send, a heart, a delete) is applied at once and kept over any answer that
/// left the server before it (the `pendingLikes` / `deletedIds` overlays), so a late refresh never
/// flips it back. A send carries the phone's id, which becomes the reply's id on the server: a retry
/// after a lost answer cannot post twice.
@MainActor @Observable final class RepliesModel {
    struct Rights: Equatable { var del = false, ban = false, settings = false }

    let cid: String
    let mid: String
    private(set) var threads: [PostReply] = []           // oldest first
    /// The one pinned thread (owner 2026-11-07): shown first, never again in `threads`.
    private(set) var pinned: PostReply?
    private(set) var answers: [String: [PostReply]] = [:]  // thread id -> answers, oldest first
    private(set) var answerNext: [String: String] = [:]
    var openThreads: Set<String> = []
    private(set) var olderCursor = ""
    private(set) var loaded = false
    /// The post under the sheet said 0 replies when it opened (owner 2026-11-10: on a slow line the
    /// loading shapes stood there for seconds over a post with no replies). Then "No replies yet"
    /// shows at once and the server's first page, if any arrived meanwhile, replaces it.
    private(set) var seededEmpty = false
    private(set) var failed = false
    private(set) var loadingOlder = false
    private(set) var off = false
    /// The server's switches have been read at least once (`off` before that is only a default).
    private(set) var flagsLoaded = false
    private(set) var channelOff = false
    private(set) var postOff = false
    private(set) var may = Rights()
    private(set) var staff = false
    private(set) var count = 0
    /// ⛔ MY OWN SENDS AND DELETES STAY IN THE COUNT (2026-11-09 audit R-02/X4: the tab went 19, back
    /// to 18 two seconds later, then 19 again). The server counts them in a buffer it writes to the
    /// post about once a minute, and every page until then carries the old number. `count` is the
    /// server's number plus my changes it has not taken in yet; they are dropped once its number has
    /// moved by as much, or after 90 seconds.
    private var serverCount = 0
    private var myDelta = 0
    private var myDeltaBase = 0
    private var myDeltaAt: Date?
    /// A send or delete of mine changed the count this visit: the post under the sheet is told on close.
    private(set) var countTouched = false

    private func bumpCount(_ d: Int) {
        guard d != 0 else { return }
        if myDelta == 0 { myDeltaBase = serverCount }
        myDelta += d
        myDeltaAt = Date()
        countTouched = true
        count = max(0, serverCount + myDelta)
    }

    private func setServerCount(_ n: Int) {
        serverCount = max(0, n)
        if myDelta != 0 {
            // The server catching up on PART of my changes takes that part off what I still add
            // (5-pass check 2026-11-09: two sends, the server at +1, showed one too many for 90 s).
            let moved = serverCount - myDeltaBase
            let absorbed = myDelta > 0 ? min(max(moved, 0), myDelta) : max(min(moved, 0), myDelta)
            myDelta -= absorbed
            myDeltaBase = serverCount
            let stale = myDeltaAt.map { Date().timeIntervalSince($0) > 90 } ?? true
            if stale || myDelta == 0 { myDelta = 0; myDeltaAt = nil }
        }
        count = max(0, serverCount + myDelta)
    }

    /// Replies by others that landed while I was reading further up ("N new replies" pill).
    var unseenNew = 0
    /// The id the list should bring into view next (my own new reply).
    var scrollTarget: String?

    private var pendingLikes: [String: String] = [:]    // key -> wanted emoji ("" = none), while in flight
    private var likeInFlight: Set<String> = []
    private var deletedIds: Set<String> = []
    /// ⛔ DELETED WHILE "SENDING…" (2026-11-09 audit R-01: the server had no doc yet, said "removed 0",
    /// and the send then saved it, live for everyone and hidden only from me). Client id -> its thread
    /// ("" for a thread of its own). The send's answer deletes what it saved, success or not.
    private var deleteAfterSave: [String: String] = [:]
    private var headListener: ListenerRegistration?
    private var lastRev = -1
    private var refreshTask: Task<Void, Never>?
    /// Only the newest refresh may land (2026-11-06 audit: an older one finishing last flickered rows).
    private var refreshGen = 0
    /// My replies confirmed lately: a refresh that left before they were saved must not drop them.
    private var recentMine: [String: Date] = [:]
    /// Sends (by client id) already counted in `count` and the thread's answers.
    private var counted: Set<String> = []
    /// The list's two edges on screen now (set by their sentinels). Kept apart, so a sort switch does
    /// not have to guess (2026-11-09 audit R-07: `atEnd` was written and never read, and the pill
    /// counted a reply already in plain view).
    var startSeen = false
    var endSeen = false
    /// Is the edge where new replies land on screen (the top for Newest, the bottom for Top)? New
    /// ones then show where I am looking, and the pill does not count them.
    var atEnd: Bool { sort == .new ? startSeen : endSeen }
    /// Top's page one as it was last read: a thread on it then and not now was deleted, held or
    /// banned (2026-11-09 audit R-03: Top never dropped a row).
    private var lastTopPageIds: [String] = []   // in the server's order
    /// Top rows standing in for Newest until its first page lands (`setSort`): never kept past it
    /// (2026-11-09 audit R-04: they stayed between the newest and the older pages, out of order).
    private var standIns: Set<String> = []
    /// ⛔ SOMEONE ELSE'S NEW REPLY NEVER MOVES MY LIST, NEWEST TOO (2026-11-09 audit R-08): in Newest
    /// they land above what I am reading, which pushed it down. While the top is off screen they wait
    /// here, counted by the pill; they go in when the pill is tapped or the top comes into view.
    private var heldBack: [PostReply] = []

    /// Top (the server's best first, shown in its order) or Newest (newest at the top). Top is the
    /// default. A server from before sorting ignores it and sends newest first.
    enum Sort: String { case top, new }
    private(set) var sort: Sort = .top
    /// Open threads showing all their answers, not just the first three.
    var expandedAll: Set<String> = []
    /// ⛔ MY OWN NEW REPLIES AT THE TOP, FOR ME ONLY (owner 2026-11-08, "exactly like TikTok"):
    /// what I post this visit sits first under the pinned one, newest first, so I see it at once;
    /// everyone else sees the post's normal order. Both the sending id and the saved id are kept.
    private(set) var mineOnTop: [String] = []
    /// ⛔ FIVE AT A TIME (owner 2026-11-08: "View 5 replies" shows all five; a thread of 10, 20,
    /// 100 shows 5, then "View more" adds 5 each tap, so one big thread never buries the other
    /// replies). How many answers each open thread shows; missing = `answerStep`.
    var shownAnswers: [String: Int] = [:]
    static let answerStep = 5

    /// "View N more replies": five more, fetching the next page when the loaded ones run out.
    func revealMoreAnswers(_ rid: String) {
        let next = (shownAnswers[rid] ?? Self.answerStep) + Self.answerStep
        shownAnswers[rid] = next
        if (answers[rid]?.count ?? 0) < next, !(answerNext[rid] ?? "").isEmpty {
            Task { await loadAnswers(rid, more: true) }
        }
    }
    /// The row to bring to the middle of the screen next ("t-id" or "a-id"), and the one flashing.
    var jump: String?
    private(set) var flash: String?
    /// The first page has answered (or failed) at least once in this sheet.
    private(set) var firstDone = false
    /// Edits on their way: a refresh that left before they were saved must not put the old text back.
    private var pendingEdits: [String: String] = [:]

    /// The last first page per post and sort, for an instant paint when the sheet opens again (this launch).
    private static var cache: [String: [PostReply]] = [:]
    private static var pinCache: [String: PostReply] = [:]
    private var cacheKey: String { "\(mid)|\(sort.rawValue)" }

    /// `seedCount`: the count the post under it already shows (owner 2026-11-09: the tab's
    /// "18 Replies" came in late, after the server's first answer). The server's answer replaces it.
    init(cid: String, mid: String, seedCount: Int = 0, seedKnown: Bool = false) {
        self.cid = cid
        self.mid = mid
        seededEmpty = seedKnown && seedCount <= 0
        count = max(0, seedCount)
        serverCount = count
        if let c = Self.cache["\(mid)|top"] { threads = c; loaded = true }
        pinned = Self.pinCache[mid]
    }

    /// Time order for Newest; Top keeps the server's order.
    private func placed(_ list: [PostReply]) -> [PostReply] {
        sort == .new ? list.sorted { $0.at < $1.at } : list
    }

    private func listArgs(_ extra: [String: Any] = [:]) -> [String: Any] {
        var a = args(extra)
        a["sort"] = sort.rawValue
        return a
    }

    /// A new sort: the list starts again from its first page (pinned stays first).
    func setSort(_ s: Sort) {
        guard prepareSort(s) else { return }
        Task { await loadFirst() }
    }

    /// The switch itself, without the load (a reply alert awaits the load itself). False: no change.
    private func prepareSort(_ s: Sort) -> Bool {
        guard s != sort else { return false }
        sort = s
        refreshGen &+= 1
        let mineSending = threads.filter { $0.send != .sent }
        // ⛔ NO EMPTY LIST ON A SORT SWITCH (owner 2026-11-08: tapping Newest blanked the sheet, hid the
        // Top / Newest chips and drew the loading shapes over the pinned reply). With no saved page for
        // the new order yet, the rows already here stand in, in time order (Newest draws them
        // reversed), until the server's page replaces them.
        let saved = Self.cache[cacheKey] ?? []
        let standIn = saved.isEmpty ? threads.sorted { $0.at < $1.at } : saved + mineSending
        standIns = saved.isEmpty ? Set(threads.filter { $0.send == .sent }.map(\.id)) : []
        threads = placed(standIn)
        olderCursor = ""
        unseenNew = 0
        heldBack = []
        loaded = !threads.isEmpty
        return true
    }

    /// The pill tapped: replies held back go in now.
    func showNew() {
        releaseHeld()
        unseenNew = 0
    }

    private func releaseHeld() {
        guard !heldBack.isEmpty else { return }
        let have = Set(threads.map(\.id))
        threads = placed(threads + heldBack.filter { !have.contains($0.id) && !deletedIds.contains($0.id) })
        heldBack = []
    }

    /// An edge sentinel came into view or left it.
    func edgeSeen(top: Bool, seen: Bool) {
        if top { startSeen = seen } else { endSeen = seen }
        guard seen, top == (sort == .new) else { return }
        releaseHeld()
        unseenNew = 0
    }

    static func reset() { cache.removeAll(); pinCache.removeAll() }

    /// The first page's `pinned` (absent on a server from before pins: left as it is).
    private func applyPinned(_ d: [String: Any]) {
        guard d.keys.contains("pinned") else { return }
        let p = (d["pinned"] as? [String: Any]).flatMap(PostReply.init).map(overlay)
        setPinned(p.flatMap { deletedIds.contains($0.id) ? nil : $0 })
    }

    /// A new pin leaves the list; the one it replaces goes back into it, in time order.
    private func setPinned(_ p: PostReply?) {
        if let old = pinned, old.id != p?.id, !threads.contains(where: { $0.id == old.id }), !deletedIds.contains(old.id) {
            threads = placed(threads + [old])
        }
        if let p { threads.removeAll { $0.id == p.id } }
        pinned = p
        Self.pinCache[mid] = p
    }

    private var fn: Functions { Functions.functions(region: "me-central1") }
    private func args(_ extra: [String: Any] = [:]) -> [String: Any] {
        var a: [String: Any] = ["cid": cid, "mid": mid]
        for (k, v) in extra { a[k] = v }
        return a
    }

    // MARK: Loading

    func start() {
        Task { await loadFirst() }
        guard headListener == nil else { return }
        headListener = FirestoreHub.db.collection("conversations").document(cid).collection("messages").document(mid)
            .collection("rh").document("head")
            .addSnapshotListener { [weak self] snap, _ in
                let rev = (snap?.data()?["rev"] as? NSNumber)?.intValue ?? 0
                Task { @MainActor in self?.headChanged(rev) }
            }
        // The signal back: a first page that failed, or a reply alert still waiting, is read again.
        netObserver = NotificationCenter.default.addObserver(forName: .networkCameBack, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.networkCameBack() }
        }
    }

    func stop() {
        headListener?.remove()
        headListener = nil
        refreshTask?.cancel()
        if let o = netObserver { NotificationCenter.default.removeObserver(o) }
        netObserver = nil
    }

    private var netObserver: NSObjectProtocol?

    private func networkCameBack() {
        guard failed || pendingFocus != nil else { return }
        Task { await loadFirst() }
    }

    private func headChanged(_ rev: Int) {
        defer { lastRev = rev }
        guard lastRev >= 0, rev != lastRev, loaded else { return }
        // Several changes close together become one fetch (a busy thread).
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.refreshNewest()
        }
    }

    private func applyFlags(_ d: [String: Any]) {
        flagsLoaded = true
        off = d["off"] as? Bool ?? false
        channelOff = d["channelOff"] as? Bool ?? false
        postOff = d["postOff"] as? Bool ?? false
        staff = d["staff"] as? Bool ?? false
        if let n = (d["count"] as? NSNumber)?.intValue { setServerCount(n) }
        let m = d["may"] as? [String: Any] ?? [:]
        may = Rights(del: m["del"] as? Bool ?? false, ban: m["ban"] as? Bool ?? false, settings: m["settings"] as? Bool ?? false)
    }

    private func rows(_ d: [String: Any]) -> [PostReply] {
        ((d["items"] as? [[String: Any]]) ?? []).compactMap(PostReply.init).filter { !deletedIds.contains($0.id) }.map(overlay)
    }

    /// A heart still on its way wins over what an earlier answer said.
    private func overlay(_ r: PostReply) -> PostReply {
        var r = r
        if let want = pendingLikes[r.id] { r.setMine(want) }
        if let t = pendingEdits[r.id] { r.text = t; r.edited = true }
        return r
    }

    func loadFirst() async {
        let s = sort
        do {
            let res = try await fn.httpsCallable("getReplies").call(listArgs())
            guard s == sort else { return }   // the sort changed meanwhile: that load answers
            let d = res.data as? [String: Any] ?? [:]
            applyFlags(d)
            let ids: Set<String>
            if s == .top {
                // The server's order as it is; only mine still on their way stay below it.
                let page = rows(d)
                ids = Set(page.map(\.id))
                olderCursor = d["next"] as? String ?? ""
                let now = Date()
                let kept = threads.filter { r in !ids.contains(r.id)
                    && (r.send != .sent || recentMine[r.id].map { now.timeIntervalSince($0) < 8 } == true) }
                threads = page + kept
                lastTopPageIds = page.map(\.id)
                Self.cache[cacheKey] = page
            } else {
                let page = Array(rows(d).reversed())
                ids = Set(page.map(\.id))
                if threads.isEmpty || olderCursor.isEmpty { olderCursor = d["next"] as? String ?? "" }
                // Pages loaded further down stay (a Try Again or a switch flip used to drop them);
                // Top's rows standing in for this order do not.
                let firstAt = page.first?.at
                let kept = threads.filter { r in !ids.contains(r.id)
                    && (r.send != .sent || (!standIns.contains(r.id) && (firstAt.map { r.at < $0 } ?? true))) }
                threads = (kept + page).sorted { $0.at < $1.at }
                Self.cache[cacheKey] = page
            }
            standIns = []
            heldBack = []
            applyPinned(d)
            if lastRev < 0 { lastRev = (d["rev"] as? NSNumber)?.intValue ?? 0 }
            loaded = true
            failed = false
            goneMessage = nil
            prefetchAnswers()
            firstDone = true
            resumeFocus()
            return
        } catch {
            guard s == sort else { return }
            failed = true
            loaded = true
            // The server refused for a reason it explains (the post was deleted, the channel can't be
            // seen): that, not "check your connection". A dropped line leaves it nil.
            // getReplies refuses a deleted post with failed-precondition ("can't take replies"):
            // say plainly what happened (2026-11-09 audit X1).
            goneMessage = Self.isCode(error, .failedPrecondition) ? "This post was deleted."
                : Self.serverMessage(error, codes: [.notFound, .permissionDenied])
        }
        firstDone = true
    }

    /// Why the first page was refused, in the server's words, when it was not the connection.
    private(set) var goneMessage: String?

    /// A reply alert whose jump failed on a read (offline): run again once a first page lands.
    private var pendingFocus: (rid: String, aid: String?)?

    private func resumeFocus() {
        guard let p = pendingFocus else { return }
        pendingFocus = nil
        Task { await focus(rid: p.rid, aid: p.aid) }
    }

    /// A jump that could not finish. ⛔ A FAILED READ IS NOT "DELETED" (2026-11-09 audit X8/X1:
    /// offline, or the post itself gone, said "This reply was deleted"). The server's reason when it
    /// gave one; otherwise the connection, and the jump runs again when the line or a page is back.
    private func focusFailed(rid: String, aid: String?) {
        if let m = goneMessage { notice = m; return }
        notice = "Couldn't load replies. Check your connection."
        pendingFocus = (rid, aid)
    }

    /// ⛔ "VIEW N REPLIES" OPENS AT ONCE (owner 2026-11-07: it opened late). Right after the first page,
    /// the answers of the newest few replies that have any are fetched quietly, so the tap shows them
    /// straight away. At most 5, so a busy post does not cost a call per reply.
    private func prefetchAnswers() {
        var todo: [String] = []
        if let p = pinned, p.answers > 0 { todo.append(p.id) }
        // The first ones on screen: the top of the list for Top, the newest for Newest.
        let order = sort == .top ? threads : Array(threads.reversed())
        for r in order where r.answers > 0 && todo.count < 5 { todo.append(r.id) }
        for rid in todo where !answersLoaded.contains(rid) && !answersLoading.contains(rid) {
            Task { await loadAnswers(rid, more: false) }
        }
    }

    /// The newest page again, merged by id: new ones added at the end, changed ones updated, ones gone
    /// from inside the page's time range removed. Only the newest refresh lands; my own replies saved
    /// in the last seconds are kept; a page that does not reach back to what is shown replaces the
    /// list (and the "earlier" cursor), so no gap is left between them (2026-11-06 audits).
    func refreshNewest() async {
        refreshGen &+= 1
        let gen = refreshGen
        guard let res = try? await fn.httpsCallable("getReplies").call(listArgs()) else { return }
        guard gen == refreshGen else { return }
        let d = res.data as? [String: Any] ?? [:]
        applyFlags(d)
        if sort == .top {
            // Merged in place by id: rows keep their spot, new ones go below (the pill counts them).
            let page = rows(d)
            let newIds = Set(page.map(\.id))
            let wholeList = (d["next"] as? String ?? "").isEmpty
            let now = Date()
            let keepMine: (PostReply) -> Bool = { r in
                r.send != .sent || self.recentMine[r.id].map { now.timeIntervalSince($0) < 8 } == true }
            // Gone (deleted here or elsewhere, held after reports, banned): only when page one is the
            // whole list, any row not on it. With more pages a missing row may just have been pushed
            // to page two (Top order moves as others gain reactions, and a row below it can rise past
            // it), so it stays until the sheet reopens (5-pass check 2026-11-09).
            var gone = Set<String>()
            if wholeList {
                gone = Set(threads.map(\.id)).subtracting(newIds)
            }
            var list = threads.filter { r in newIds.contains(r.id) || keepMine(r) || !gone.contains(r.id) }
            // Only replies newer than any held are new; one rising into page one from a page not
            // read yet is not (2026-11-09 audit R-07).
            let newestHeld = threads.filter { $0.send == .sent }.map(\.at).max()
            var added = 0
            for r in page {
                if let i = list.firstIndex(where: { $0.id == r.id }) { list[i] = r }
                else {
                    list.append(r)
                    if !r.mine, newestHeld.map({ r.at > $0 }) ?? true { added += 1 }
                }
            }
            threads = list
            lastTopPageIds = page.map(\.id)
            applyPinned(d)
            // Never a scroll for someone else's reply (below); the pill only when the end is off screen.
            if added > 0 && !atEnd { unseenNew += added }
            Self.cache[cacheKey] = page
            dropStaleAnswers(page)
            await reloadChangedOpen(page)
            return
        }
        let page = Array(rows(d).reversed())
        let next = d["next"] as? String ?? ""
        let now = Date()
        recentMine = recentMine.filter { now.timeIntervalSince($0.value) < 8 }
        let keepMine: (PostReply) -> Bool = { $0.send != .sent || self.recentMine[$0.id] != nil }
        guard let oldestShown = page.first?.at else {
            // Nothing visible on the newest page: only rows newer than what that page covered can go.
            if next.isEmpty { threads.removeAll { !keepMine($0) }; unseenNew = max(0, unseenNew - heldBack.count); heldBack = [] }
            applyPinned(d)   // a pin or unpin still lands when the newest page is empty
            dropStaleAnswers(page)
            return
        }
        let ids = Set(page.map(\.id))
        let newestKnown = threads.filter { $0.send == .sent }.map(\.at).max()
        let overlaps = newestKnown.map { $0 >= oldestShown } ?? true
        var list: [PostReply]
        if overlaps {
            list = threads.filter { keepMine($0) || ids.contains($0.id) || ($0.at < oldestShown && !standIns.contains($0.id)) }
            let heldBefore = heldBack.count
            heldBack.removeAll { !ids.contains($0.id) }   // deleted before it was shown
            unseenNew = max(0, unseenNew - (heldBefore - heldBack.count))   // the pill counts only what is left
        } else {
            // More arrived than one page: start again from this page, older ones load on scroll.
            // The held ones come back through the page below and are counted there again.
            list = threads.filter(keepMine)
            olderCursor = next
            unseenNew = max(0, unseenNew - heldBack.count)
            heldBack = []
        }
        standIns = []
        // ⛔ SOMEONE ELSE'S NEW REPLY NEVER MOVES MY LIST (owner 2026-11-08, "exactly like TikTok"):
        // on a post with thousands of replies a scroll per arrival is jumpy and costly. The pill
        // counts it; while the top is off screen it waits in `heldBack`, since a row put in above
        // what I am reading pushes it down.
        var added = 0
        for r in page {
            let isNew = !r.mine && (newestKnown.map { r.at > $0 } ?? true)
            if let i = list.firstIndex(where: { $0.id == r.id }) { list[i] = r }
            else if let i = heldBack.firstIndex(where: { $0.id == r.id }) { heldBack[i] = r }
            else if isNew && overlaps && !atEnd { heldBack.append(r); added += 1 }
            else { list.append(r); if isNew { added += 1 } }
        }
        list.sort { $0.at < $1.at }
        threads = list
        applyPinned(d)
        if added > 0 && !atEnd { unseenNew += added }
        Self.cache[cacheKey] = page
        dropStaleAnswers(page)
        await reloadChangedOpen(page)
    }

    /// Open threads whose answer count moved, together.
    private func reloadChangedOpen(_ page: [PostReply]) async {
        let changed = openThreads.filter { t in
            guard let r = page.first(where: { $0.id == t }) ?? (pinned?.id == t ? pinned : nil) else { return false }
            return r.answers != loadedAnswerCount(t)
        }
        await withTaskGroup(of: Void.self) { g in
            for t in changed.prefix(5) { g.addTask { _ = await self.loadAnswers(t, more: false) } }
        }
    }

    private func loadedAnswerCount(_ t: String) -> Int {
        answers[t]?.filter { $0.send == .sent }.count ?? -1
    }

    /// A closed thread (prefetched, or opened and shut) whose answer count moved forgets its answers,
    /// so opening it loads them again instead of showing the old ones. My unsent ones stay.
    private func dropStaleAnswers(_ page: [PostReply]) {
        let shown = page + [pinned].compactMap { $0 }
        for r in shown where answersLoaded.contains(r.id) && !openThreads.contains(r.id) {
            guard r.answers != loadedAnswerCount(r.id) else { continue }
            answersLoaded.remove(r.id)
            let local = (answers[r.id] ?? []).filter { $0.send != .sent }
            answers[r.id] = local.isEmpty ? nil : local
            answerNext[r.id] = nil
        }
    }

    /// False only when the read failed (nothing to load, or one already on its way, is not a failure).
    @discardableResult
    func loadOlder() async -> Bool {
        guard !olderCursor.isEmpty, !loadingOlder else { return true }
        loadingOlder = true
        defer { loadingOlder = false }
        let s = sort
        guard let res = try? await fn.httpsCallable("getReplies").call(listArgs(["cursor": olderCursor])) else { return false }
        guard s == sort else { return true }
        let d = res.data as? [String: Any] ?? [:]
        let fresh = rows(d).filter { r in !threads.contains { $0.id == r.id } && r.id != pinned?.id }
        olderCursor = d["next"] as? String ?? ""
        if s == .top {
            // Below what is shown, before mine still sending.
            let at = threads.firstIndex { $0.send != .sent } ?? threads.count
            threads.insert(contentsOf: fresh, at: at)
        } else {
            // In time order, not just at the old end (2026-11-09 audit R-04).
            threads = (fresh + threads).sorted { $0.at < $1.at }
        }
        return true
    }

    /// Finds a row (thread, pinned, or an answer) by id.
    func find(_ id: String, thread: String?) -> PostReply? {
        if let t = thread { return answers[t]?.first { $0.id == id } }
        if pinned?.id == id { return pinned }
        return threads.first { $0.id == id }
    }

    private func isThread(_ id: String) -> Bool {
        pinned?.id == id || threads.contains { $0.id == id }
    }

    /// Brings a row into view and flashes it for about a second. An answer's thread opens, all of it.
    func reveal(_ id: String, thread: String?) {
        if let t = thread {
            openThreads.insert(t)
            expandedAll.insert(t)
            jump = "a-\(id)"
        } else {
            jump = "t-\(id)"
        }
        flash = id
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            if flash == id { flash = nil }
        }
    }

    /// A tap on "@name": the answer it answers (or the thread, when it answers the thread itself).
    /// False when a read failed on the way, so "not found" means nothing.
    @discardableResult
    func jumpTo(_ id: String, inThread t: String) async -> Bool {
        if id == t || isThread(id) { reveal(id, thread: nil); return true }
        var ok = true
        // ⛔ A NEW ANSWER IS NOT IN AN OLD LIST (owner 2026-11-09: an Activity tap on kream's fresh
        // answer opened the sheet and said "This reply was deleted"). The thread's answers loaded
        // earlier (a prefetch, an earlier visit) were read before that answer existed, so the search
        // ran over a stale list and gave up. Missing from what is held: the first page is read again.
        if !answersLoaded.contains(t) || answers[t]?.contains(where: { $0.id == id }) != true {
            ok = await loadAnswers(t, more: false)
        }
        var pages = 0
        while ok, answers[t]?.contains(where: { $0.id == id }) != true, !(answerNext[t] ?? "").isEmpty, pages < 5 {
            ok = await loadAnswers(t, more: true)
            pages += 1
        }
        if answers[t]?.contains(where: { $0.id == id }) == true { reveal(id, thread: t) } else { reveal(t, thread: nil) }
        return ok
    }

    /// A reply alert tapped: that thread (paging down to it if needed), opened, then the answer.
    func focus(rid: String, aid: String?) async {
        pendingFocus = nil
        for _ in 0..<60 where !firstDone { try? await Task.sleep(nanoseconds: 100_000_000) }
        // Still on its way (a slow line): the jump runs when it lands (`resumeFocus`).
        guard firstDone else { pendingFocus = (rid, aid); return }
        // Failed: a failed read proves nothing; the jump waits for a page.
        guard !failed else { focusFailed(rid: rid, aid: aid); return }
        releaseHeld()
        // ⛔ AN ALERT'S REPLY IS FOUND BY TIME, NOT BY SCORE (2026-11-09 audit R-06): Top lists by
        // score, so a new reply (no reactions yet) sits after every scored thread, pages down, and
        // five pages could miss it. Not on Top's first page: over to Newest, where it is near the top.
        if !isThread(rid), sort == .top, prepareSort(.new) {
            await loadFirst()
            guard !failed else { focusFailed(rid: rid, aid: aid); return }
        }
        var pages = 0
        while !isThread(rid), !olderCursor.isEmpty, pages < 5 {
            // A page my own scroll asked for first: wait for it, it is not one of these five.
            for _ in 0..<100 where loadingOlder { try? await Task.sleep(nanoseconds: 100_000_000) }
            guard !isThread(rid) else { break }
            guard await loadOlder() else { focusFailed(rid: rid, aid: aid); return }
            pages += 1
        }
        guard isThread(rid) else {
            // Every page read and still not there: deleted. Too far down: the sheet stays at the top.
            if olderCursor.isEmpty { notice = "This reply was deleted" }
            return
        }
        if let aid, !aid.isEmpty, aid != rid {
            let ok = await jumpTo(aid, inThread: rid)
            if !ok {
                focusFailed(rid: rid, aid: aid)
            } else if answers[rid]?.contains(where: { $0.id == aid }) != true, (answerNext[rid] ?? "").isEmpty {
                notice = "This reply was deleted"
            }
        } else {
            if !openThreads.contains(rid) { toggleThread(rid) }
            reveal(rid, thread: nil)
        }
    }

    /// True when the answers came back (or one already on its way came back); false on a failed read.
    @discardableResult
    func loadAnswers(_ rid: String, more: Bool) async -> Bool {
        if !more {
            if answersLoading.contains(rid) {
                // ⛔ WAIT FOR THE ONE ON ITS WAY (owner 2026-11-09: an Activity reply tap said "This
                // reply was deleted" for a reply that was there). The sheet prefetches its top threads'
                // answers the moment the first page lands; the Activity jump asked for the same thread
                // a moment later, got back at once with nothing, and searched an empty list.
                for _ in 0..<100 where answersLoading.contains(rid) { try? await Task.sleep(nanoseconds: 100_000_000) }
                return !answersLoading.contains(rid) && answersLoaded.contains(rid)
            }
            answersLoading.insert(rid)
        }
        defer { if !more { answersLoading.remove(rid) } }
        let cursor = more ? (answerNext[rid] ?? "") : ""
        guard let res = try? await fn.httpsCallable("getReplyAnswers").call(args(["rid": rid, "cursor": cursor])) else { return false }
        let d = res.data as? [String: Any] ?? [:]
        let page = rows(d)
        let next = d["next"] as? String ?? ""
        let had = answers[rid] ?? []
        // Mine still sending, and mine saved in the last seconds (a page asked for before the save
        // landed does not hold it yet, and the answer used to vanish).
        let now = Date()
        let local = had.filter { $0.send != .sent || recentMine[$0.id].map { now.timeIntervalSince($0) < 8 } == true }
        var list: [PostReply]
        var keepCursor = false
        if more {
            list = had.filter { $0.send == .sent }
        } else if !next.isEmpty, let lastAt = page.last?.at,
                  had.contains(where: { $0.send == .sent && $0.at > lastAt }) {
            // Pages past the first were loaded with "more": the first page is merged in by id and
            // those later pages (and their cursor) stay, instead of the list shrinking to one page.
            list = had.filter { $0.send == .sent && $0.at > lastAt }
            keepCursor = true
        } else {
            list = []
        }
        for r in page {
            if let i = list.firstIndex(where: { $0.id == r.id }) { list[i] = r } else { list.append(r) }
        }
        for l in local where !list.contains(where: { $0.id == l.id }) { list.append(l) }
        if keepCursor { list.sort { $0.at < $1.at } }
        answers[rid] = list
        if !keepCursor { answerNext[rid] = next }
        answersLoaded.insert(rid)
        return true
    }

    /// Threads whose answers came from the server at least once. A thread can hold my own answer
    /// (just sent) without the others; "View N replies" then showed only the newest (owner
    /// 2026-11-07: "show me the first ones"). Opened, it loads from the first answer down.
    private var answersLoaded: Set<String> = []
    /// Threads whose first answers are being fetched now (the toggle says "Loading..." meanwhile).
    private(set) var answersLoading: Set<String> = []

    func toggleThread(_ rid: String) {
        if openThreads.contains(rid) {
            openThreads.remove(rid); expandedAll.remove(rid); shownAnswers[rid] = nil; return
        }
        openThreads.insert(rid)
        if !answersLoaded.contains(rid) { Task { await loadAnswers(rid, more: false) } }
    }

    // MARK: Actions

    /// Sends a reply (`thread` nil) or an answer. Shown at once; on failure it stays with Retry.
    func send(_ text: String, thread: String?, to: (id: String, name: String)? = nil,
              me: (name: String, photo: String), clientId: String? = nil) {
        // Panel switch "Channel comments" (owner 2026-12-04): writing only. Reading the replies and
        // the Quotes tab stay open; the server's addReply refuses too.
        if AppFeature.refused(.channelComments) { return }
        let id = clientId ?? UUID().uuidString
        var row = PostReply(pendingId: id, text: text, name: me.name, photoUrl: me.photo)
        row.toId = to?.id
        row.toName = to?.name
        if let t = thread {
            expandedAll.insert(t)   // my new answer is at the end: the whole thread shows
            // A thread never opened: its other answers load too, or only this one would show and the
            // thread would look fully loaded (2026-11-06 verify pass). loadAnswers keeps this row.
            if answers[t] == nil { Task { await loadAnswers(t, more: false) } }
            var list = answers[t] ?? []
            if let i = list.firstIndex(where: { $0.id == id }) { list[i].send = .sending } else { list.append(row) }
            answers[t] = list
            openThreads.insert(t)
        } else {
            if let i = threads.firstIndex(where: { $0.id == id }) { threads[i].send = .sending } else { threads.append(row) }
            if !mineOnTop.contains(id) { mineOnTop.insert(id, at: 0) }
        }
        scrollTarget = id
        Task {
            var a: [String: Any] = ["text": text, "clientId": id]
            if let t = thread { a["rid"] = t }
            if let to, thread != nil { a["to"] = ["id": to.id, "name": to.name] }
            do {
                let res = try await fn.httpsCallable("addReply").call(args(a))
                // Deleted while it was on its way: what was just saved goes again, never counted.
                if deleteAfterSave.removeValue(forKey: id) != nil {
                    counted.insert(id)
                    let savedId = ((res.data as? [String: Any])?["reply"] as? [String: Any])?["id"] as? String ?? id
                    await removeAfterSave(savedId, row: (res.data as? [String: Any])?["reply"] as? [String: Any], thread: thread)
                    return
                }
                guard let d = (res.data as? [String: Any])?["reply"] as? [String: Any], var saved = PostReply(d) else {
                    mark(id, thread: thread, .failed)   // an answer it cannot read: Retry, not a row stuck sending
                    return
                }
                // Counted on the first save that worked, so a retried failed send counts too.
                let firstTime = !counted.contains(id)
                counted.insert(id)
                // A server that does not echo `to` yet: keep the one this phone sent.
                if saved.toId == nil, let to, thread != nil { saved.toId = to.id; saved.toName = to.name }
                replace(id, with: saved, thread: thread)
                if thread == nil, saved.id != id, let i = mineOnTop.firstIndex(of: id) { mineOnTop.insert(saved.id, at: i) }
                recentMine[id] = Date()
                recentMine[saved.id] = Date()
                if firstTime {
                    if let t = thread { update(t, thread: nil) { $0.answers += 1 } }
                    bumpCount(1)
                }
            } catch {
                // Deleted while it was on its way, and the send failed: nothing to show. A lost answer
                // may still have saved it, so it is deleted on the server all the same (a no-op if not).
                if deleteAfterSave.removeValue(forKey: id) != nil {
                    await removeAfterSave(id, row: nil, thread: thread)
                    return
                }
                mark(id, thread: thread, .failed)
                // A refusal says why, in the server's words: a held thread, a deleted one, a blocked
                // author, too fast (2026-11-09 audit R-09).
                if let m = Self.serverMessage(error) { notice = m }
                // The thread or the answer it answered is gone: read the list again, so a deleted
                // thread leaves the screen (with this failed answer) instead of hiding it.
                if let t = thread, Self.isCode(error, .notFound) {
                    await refreshNewest()
                    if isThread(t) { _ = await loadAnswers(t, more: false) }
                }
            }
        }
    }

    /// A reply deleted while "Sending…" was saved after all: it is deleted now. If that fails it comes
    /// back on screen as sent (it is live for everyone), so it can be deleted again.
    private func removeAfterSave(_ savedId: String, row: [String: Any]?, thread: String?) async {
        deletedIds.insert(savedId)
        var a: [String: Any] = [:]
        if let t = thread { a["rid"] = t; a["aid"] = savedId } else { a["rid"] = savedId }
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000) }
            if (try? await fn.httpsCallable("deleteReply").call(args(a))) != nil { return }
        }
        // Never saved (no row came back): nothing is live, nothing to show.
        guard let row, let saved = PostReply(row).map(overlay) else { return }
        deletedIds.remove(savedId)
        if let t = thread {
            if answers[t]?.contains(where: { $0.id == saved.id }) != true {
                answers[t, default: []].append(saved)
                answers[t]?.sort { $0.at < $1.at }
                update(t, thread: nil) { $0.answers += 1 }
            }
        } else if !threads.contains(where: { $0.id == saved.id }) {
            threads = placed(threads + [saved])
        }
        bumpCount(1)
        notice = "Couldn't delete the reply."
    }

    func retry(_ r: PostReply, thread: String?) {
        send(r.text, thread: thread, to: r.toId.map { ($0, r.toName ?? "") }, me: (r.name, r.photoUrl), clientId: r.id)
    }

    /// Changes the text of one of mine. Shown at once; the old text comes back if the server says no.
    func edit(_ id: String, thread: String?, text: String) async -> Bool {
        guard let old = find(id, thread: thread) else { return false }
        pendingEdits[id] = text
        update(id, thread: thread) { $0.text = text; $0.edited = true }
        var a: [String: Any] = ["text": text]
        if let t = thread { a["rid"] = t; a["aid"] = id } else { a["rid"] = id }
        do {
            let res = try await fn.httpsCallable("editReply").call(args(a))
            if pendingEdits[id] == text { pendingEdits[id] = nil }
            // The server's copy of the row, when it sends one (its text is the one that counts).
            if let d = (res.data as? [String: Any])?["reply"] as? [String: Any], let saved = PostReply(d) {
                update(id, thread: thread) { r in r.text = saved.text; r.edited = true }
            }
            return true
        } catch {
            if pendingEdits[id] == text { pendingEdits[id] = nil }
            update(id, thread: thread) { $0.text = old.text; $0.edited = old.edited }
            notice = Self.serverMessage(error) ?? "Couldn't edit the reply."
            return false
        }
    }

    /// A short line for the sheet's toast (the server's own words for a refusal it explains).
    var notice: String?

    /// The server's message for a refusal it explains ("Too late to edit.", "That reply was deleted.",
    /// "You're replying too fast. Wait a moment."). These codes carry words written for people
    /// (2026-11-09 audit R-09: only failed-precondition got through, the rest failed in silence);
    /// everything else (a dropped line, a crash) gets our own words.
    static let explainedCodes: [FunctionsErrorCode] = [.failedPrecondition, .notFound, .permissionDenied, .resourceExhausted]

    static func serverMessage(_ error: Error, codes: [FunctionsErrorCode] = explainedCodes) -> String? {
        let ns = error as NSError
        guard ns.domain == FunctionsErrorDomain, codes.contains(where: { $0.rawValue == ns.code }) else { return nil }
        let m = ns.localizedDescription
        return m.isEmpty ? nil : m
    }

    static func isCode(_ error: Error, _ code: FunctionsErrorCode) -> Bool {
        let ns = error as NSError
        return ns.domain == FunctionsErrorDomain && ns.code == code.rawValue
    }

    func discard(_ r: PostReply, thread: String?) {
        if let t = thread { answers[t]?.removeAll { $0.id == r.id } } else { threads.removeAll { $0.id == r.id } }
    }

    private func replace(_ id: String, with saved: PostReply, thread: String?) {
        if let t = thread {
            if let i = answers[t]?.firstIndex(where: { $0.id == id }) { answers[t]?[i] = saved }
        } else if let i = threads.firstIndex(where: { $0.id == id }) {
            threads[i] = saved
        }
    }

    private func mark(_ id: String, thread: String?, _ s: PostReply.Send) {
        if let t = thread {
            if let i = answers[t]?.firstIndex(where: { $0.id == id }) { answers[t]?[i].send = s }
        } else if let i = threads.firstIndex(where: { $0.id == id }) {
            threads[i].send = s
        }
    }

    private func update(_ id: String, thread: String?, _ change: (inout PostReply) -> Void) {
        if let t = thread {
            if let i = answers[t]?.firstIndex(where: { $0.id == id }) { change(&answers[t]![i]) }
        } else if let i = threads.firstIndex(where: { $0.id == id }) {
            change(&threads[i])
        } else if pinned?.id == id {
            change(&pinned!)
        }
    }

    /// A double tap: a heart, or mine taken back (the chat's quick reaction).
    func toggleLike(_ r: PostReply, thread: String?) {
        react(r, emoji: r.my.isEmpty ? QuickReaction.current : r.my, thread: thread)
    }

    /// Mine becomes `emoji` ("" takes it back); the same emoji again takes it back, as in the chat.
    /// One call in flight per reply; picks meanwhile only change what is wanted, sent when it returns.
    func react(_ r: PostReply, emoji: String, thread: String?) {
        guard r.send == .sent else { return }
        let want = emoji == r.my ? "" : emoji
        if confirmedMine[r.id] == nil { confirmedMine[r.id] = r.my }
        update(r.id, thread: thread) { $0.setMine(want) }
        pendingLikes[r.id] = want
        if !want.isEmpty { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        guard !likeInFlight.contains(r.id) else { return }
        likeInFlight.insert(r.id)
        Task { await flushLike(r.id, thread: thread) }
    }

    /// What the server last agreed mine was, per reply, so a failed call puts it back.
    private var confirmedMine: [String: String] = [:]

    private func flushLike(_ id: String, thread: String?) async {
        while let want = pendingLikes[id] {
            var a: [String: Any] = ["on": !want.isEmpty]
            if !want.isEmpty { a["emoji"] = want }
            if let t = thread { a["rid"] = t; a["aid"] = id } else { a["rid"] = id }
            let ok = (try? await fn.httpsCallable("likeReply").call(args(a))) != nil
            if pendingLikes[id] == want {
                pendingLikes[id] = nil
                if ok { confirmedMine[id] = nil }
                else if let back = confirmedMine.removeValue(forKey: id) { update(id, thread: thread) { $0.setMine(back) } }
            } else if ok {
                confirmedMine[id] = want
            }
        }
        likeInFlight.remove(id)
    }

    func delete(_ r: PostReply, thread: String?) async {
        // Still on its way (the row as it is now, not as the menu saw it): it goes from the screen
        // at once and the send deletes it on the server when it lands (`deleteAfterSave`). Nothing
        // was counted for it yet, so no count moves.
        if let live = find(r.id, thread: thread), live.send == .sending {
            deletedIds.insert(r.id)
            deleteAfterSave[r.id] = thread ?? ""
            if let t = thread { answers[t]?.removeAll { $0.id == r.id } }
            else { threads.removeAll { $0.id == r.id }; mineOnTop.removeAll { $0 == r.id } }
            return
        }
        deletedIds.insert(r.id)
        let threadsBefore = threads, answersBefore = answers[thread ?? ""]
        // A thread's own answers, put back with it if the delete fails (2026-11-09 audit R-11: they
        // came back empty, and `answersLoaded` kept a reload from fixing it).
        let ownAnswers = thread == nil ? answers[r.id] : nil
        let ownNext = thread == nil ? answerNext[r.id] : nil
        let wasPinned = thread == nil && pinned?.id == r.id ? pinned : nil
        if let t = thread {
            answers[t]?.removeAll { $0.id == r.id }
            update(t, thread: nil) { $0.answers = max(0, $0.answers - 1) }
        } else {
            threads.removeAll { $0.id == r.id }
            answers[r.id] = nil
            if wasPinned != nil { pinned = nil; Self.pinCache[mid] = nil }   // the server unpins it too
        }
        var a: [String: Any] = [:]
        if let t = thread { a["rid"] = t; a["aid"] = r.id } else { a["rid"] = r.id }
        do {
            let res = try await fn.httpsCallable("deleteReply").call(args(a))
            let removed = ((res.data as? [String: Any])?["removed"] as? NSNumber)?.intValue ?? 0
            bumpCount(-removed)
        } catch {
            deletedIds.remove(r.id)
            if let t = thread { update(t, thread: nil) { $0.answers += 1 } }
            if thread == nil {
                if let own = ownAnswers, answers[r.id] == nil {
                    answers[r.id] = own
                    answerNext[r.id] = ownNext
                } else if answers[r.id] == nil {
                    answersLoaded.remove(r.id)   // never held: the next open reads them
                }
            }
            if let p = wasPinned { pinned = p; Self.pinCache[mid] = p; return }
            // Only the one row comes back, never a whole saved list over newer arrivals.
            if let t = thread, let before = answersBefore, let row = before.first(where: { $0.id == r.id }) {
                answers[t, default: []].append(row)
                answers[t]?.sort { $0.at < $1.at }
            } else if thread == nil, let row = threadsBefore.first(where: { $0.id == r.id }) {
                // Back in its old place for Top, in time order for Newest.
                if sort == .top, let i = threadsBefore.firstIndex(where: { $0.id == r.id }) {
                    threads.insert(row, at: min(i, threads.count))
                } else {
                    threads = placed(threads + [row])
                }
            }
        }
    }

    /// Pins a thread at the top (owner, or admins who change channel info). At once; put back on failure.
    func pin(_ r: PostReply) async -> Bool {
        let before = pinned
        setPinned(r)
        guard (try? await fn.httpsCallable("pinReply").call(args(["rid": r.id]))) != nil else {
            setPinned(before)
            if !threads.contains(where: { $0.id == r.id }) { threads = placed(threads + [r]) }
            return false
        }
        return true
    }

    func unpin() async -> Bool {
        guard let before = pinned else { return true }
        setPinned(nil)
        guard (try? await fn.httpsCallable("pinReply").call(args(["rid": ""]))) != nil else {
            setPinned(before)
            return false
        }
        return true
    }

    /// Who wrote one reply, for a tap on its photo or name. Moderators already have it on the row.
    /// nil: not found, or a Creator reply (that one opens the channel).
    func author(_ r: PostReply, thread: String?) async -> String? {
        if let u = r.uid, !u.isEmpty { return u }
        var a: [String: Any] = [:]
        if let t = thread { a["rid"] = t; a["aid"] = r.id } else { a["rid"] = r.id }
        guard let res = try? await fn.httpsCallable("replyAuthor").call(args(a)),
              let u = (res.data as? [String: Any])?["uid"] as? String, !u.isEmpty else { return nil }
        return u
    }

    func report(_ r: PostReply, thread: String?, reason: String) async -> Bool {
        var a: [String: Any] = ["reason": reason]
        if let t = thread { a["rid"] = t; a["aid"] = r.id } else { a["rid"] = r.id }
        return (try? await fn.httpsCallable("reportReply").call(args(a))) != nil
    }

    func ban(_ r: PostReply, thread: String?, all: Bool) async -> Bool {
        var a: [String: Any] = ["all": all]
        if let t = thread { a["rid"] = t; a["aid"] = r.id } else { a["rid"] = r.id }
        guard let res = try? await fn.httpsCallable("banReplier").call(args(a)) else { return false }
        // ⛔ THEIR REPLIES LEAVE THE SCREEN NOW (2026-11-09 audit R-03: in Top the toast said "Their
        // replies are gone" over rows still there). The one banned for, and with `all` every row of
        // theirs held here (moderators have the author on each row).
        var gone = 0
        if let t = thread {
            if answers[t]?.contains(where: { $0.id == r.id }) == true { gone += 1 }
            dropLocally(r.id, thread: t)
        } else {
            gone += 1 + max(r.answers, answers[r.id]?.count ?? 0)
            dropLocally(r.id, thread: nil)
        }
        if all, let u = r.uid, !u.isEmpty {
            for row in threads + [pinned].compactMap({ $0 }) where row.uid == u {
                gone += 1 + max(row.answers, answers[row.id]?.count ?? 0)
                dropLocally(row.id, thread: nil)
            }
            let theirs = answers.flatMap { t, list in list.filter { $0.uid == u }.map { (t, $0.id) } }
            for (t, aid) in theirs { gone += 1; dropLocally(aid, thread: t) }
        }
        // One ban: the server's own number for this post. All: it counts the whole channel, so the
        // rows seen here are the guess until the server's recount lands.
        let removed = ((res.data as? [String: Any])?["removed"] as? NSNumber)?.intValue
        bumpCount(-((all ? nil : removed) ?? gone))
        await refreshNewest()
        return true
    }

    /// A row removed here for good (a ban): it never comes back from a page read before the ban.
    private func dropLocally(_ id: String, thread: String?) {
        deletedIds.insert(id)
        if let t = thread {
            guard answers[t]?.contains(where: { $0.id == id }) == true else { return }
            answers[t]?.removeAll { $0.id == id }
            update(t, thread: nil) { $0.answers = max(0, $0.answers - 1) }
        } else {
            threads.removeAll { $0.id == id }
            answers[id] = nil
            answerNext[id] = nil
            answersLoaded.remove(id)
            openThreads.remove(id)
            mineOnTop.removeAll { $0 == id }
            if pinned?.id == id { pinned = nil; Self.pinCache[mid] = nil }
        }
    }

    @discardableResult
    func setOff(post: Bool, off newValue: Bool) async -> Bool {
        var a: [String: Any] = ["cid": cid, "off": newValue]
        if post { a["mid"] = mid }
        guard (try? await fn.httpsCallable("setReplies").call(a)) != nil else { return false }
        await loadFirst()
        return true
    }

    func setAlerts(on: Bool) async {
        _ = try? await fn.httpsCallable("setReplyAlerts").call(["cid": cid, "on": on])
    }
}

/// ⛔ REPLIES AND QUOTES UNDER A CHANNEL POST (owner 2026-11-06). A sheet with two tabs, opening on
/// Replies. Replies are bubbles with the person's photo beside them, their name and age above; a
/// heart on each (tap it, or double-tap the bubble); answers gathered under a reply behind
/// "View N replies". Turning replies off makes the thread read-only; it stays readable.
struct PostThreadSheet: View {
    enum Tab: Hashable { case replies, quotes }

    let cid: String
    let mid: String
    let post: Message?
    /// Replies off for this post or the whole channel: the sheet is Quotes only (owner 2026-11-07).
    var repliesOff: Bool = false
    var sourceTitle: String
    var sourcePhoto: String?
    var sourceVerified: Bool
    var picture: () async -> UIImage?
    var onOpen: (QuotedInItem) -> Void
    var startTab: Tab = .replies
    /// The channel turned Quotes off: no Quotes tab at all (owner 2026-11-07).
    var quotesOff: Bool = false
    /// This post's replies switch changed here: the chat updates the post at once (owner 2026-11-07).
    var onPostRepliesChanged: (Bool) -> Void = { _ in }
    /// The sheet closed after a send or delete of mine: the count it showed, so the post's own bar
    /// says the same at once instead of waiting for the server's next write (2026-11-09 audit R-02).
    var onCountChanged: (Int) -> Void = { _ in }
    /// A tap on a reply's photo or name: that person's profile (uid, name), or the channel's own page
    /// for a Creator reply. The chat closes this sheet first, then opens it.
    var onOpenPerson: (String, String) -> Void = { _, _ in }
    var onOpenChannel: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var tab: Tab = .replies
    @State private var model: RepliesModel
    @State private var answering: ReplyTarget?
    @State private var editing: ReplyEdit?
    @State private var reporting: (PostReply, String?)?
    @State private var reportSheet: ReportTarget?   // the report sheet (2026-11-08)
    @State private var quickReport: ReportTarget?   // a reply's one-step report (2026-11-08)
    @State private var banning: (PostReply, String?)?
    @State private var toast: String?
    @State private var quotesShown = false
    /// Replies off right now: what the chat said at open, then whatever the server says (a switch
    /// flipped inside this sheet shows or hides the Replies tab and the field at once).
    @State private var offNow = false
    /// Opened by a reply alert or an Activity row onto one reply: Replies stays the open tab.
    @State private var openedOnReply = false
    /// Bumped by every Reply tap, so a second tap on the same row brings the keyboard back (R-12).
    @State private var focusTick = 0

    init(cid: String, mid: String, post: Message?, repliesOff: Bool = false, sourceTitle: String, sourcePhoto: String?,
         sourceVerified: Bool, picture: @escaping () async -> UIImage?, onOpen: @escaping (QuotedInItem) -> Void,
         startTab: Tab = .replies, quotesOff: Bool = false) {
        self.cid = cid
        self.quotesOff = quotesOff
        self.mid = mid
        self.post = post
        self.repliesOff = repliesOff
        let first: Tab = quotesOff ? .replies : (repliesOff ? .quotes : startTab)
        self.sourceTitle = sourceTitle
        self.sourcePhoto = sourcePhoto
        self.sourceVerified = sourceVerified
        self.picture = picture
        self.onOpen = onOpen
        self.startTab = first
        _tab = State(initialValue: first)
        _quotesShown = State(initialValue: first == .quotes)
        _offNow = State(initialValue: repliesOff)
        _model = State(initialValue: RepliesModel(cid: cid, mid: mid, seedCount: post?.replyCount ?? 0, seedKnown: post != nil))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // ⛔ A COMMENTS SHEET'S TOP (owner 2026-11-07, his reference picture): no channel card, no
                // segmented control, no Done. Two underlined word tabs on the left, a round 40pt X on
                // the right; the admin's ... sits beside the X.
                topBar
                // Both tabs stay built once shown, so switching back does not load them again.
                ZStack {
                    repliesTab.opacity(tab == .replies ? 1 : 0).allowsHitTesting(tab == .replies)
                    if quotesShown {
                        QuotesPage(cid: cid, mid: mid, post: post, sourceTitle: sourceTitle, sourcePhoto: sourcePhoto,
                                   sourceVerified: sourceVerified, picture: picture, onOpen: onOpen, embedded: true)
                            .opacity(tab == .quotes ? 1 : 0).allowsHitTesting(tab == .quotes)
                    }
                }
                .clipped()   // nothing of a tab draws over the tab row (owner 2026-11-07)
            }
            // The keys never shrink the sheet body: the Replies page makes its own room for them
            // (`repliesTab`), and a body shrunk by the system lift clipped the bar while it rose.
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .toolbar(.hidden, for: .navigationBar)
            .overlay(alignment: .top) { toastView }
        }
        // ⛔ 65% AND ONLY 65% (owner 2026-11-07, twice: a scroll made it full, then tapping the reply
        // field made it full). With a taller size on offer the system takes it when the keyboard comes
        // up; with one size the sheet stays and the field rides above the keyboard.
        .presentationDetents([.fraction(0.70)])   // 70% (owner 2026-11-07, was 65)
        .presentationContentInteraction(.scrolls)
        .presentationDragIndicator(.visible)
        .onChange(of: tab) { _, t in
            if t == .quotes {
                quotesShown = true
                // The field is on the Replies tab: the keyboard goes with it (2026-11-06 audit).
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
        }
        // The server says replies are off while Replies is open: over to Quotes, the only tab left.
        .onChange(of: model.off) { _, off in offNow = off }
        .onChange(of: model.flagsLoaded) { _, l in if l { offNow = model.off } }
        // Off: Quotes is the only tab left. Turned on again: back to Replies, where the field is.
        // ⛔ NOT WHEN OPENED ON A REPLY (2026-11-09 audit X12: an alert's reply on a post whose replies
        // were turned off landed on Quotes, the flash on a hidden tab). It stays on Replies, read-only.
        .onChange(of: offNow) { was, off in
            if off && !quotesOff { if !openedOnReply { tab = .quotes } } else if was { tab = .replies }
        }
        .onAppear {
            model.start()
            // A reply alert tapped: this post's thread, then the answer it was about.
            if let t = AppRouter.shared.pendingReplyTarget, t.mid == mid {
                AppRouter.shared.pendingReplyTarget = nil
                if Date().timeIntervalSince(t.at) < 60 {
                    openedOnReply = true
                    tab = .replies
                    Task { await model.focus(rid: t.rid, aid: t.aid) }
                }
            }
        }
        .onDisappear {
            model.stop()
            if model.countTouched { onCountChanged(model.count) }
        }
        .onChange(of: model.notice) { _, m in
            guard let m else { return }
            model.notice = nil
            show(m)
        }
        // `presenting:` hands each button the item itself (2026-11-06 audit: reading the state in the
        // action could find it already cleared by the dialog closing).
        // The system alert in the middle of the screen, not a popover over the row (owner 2026-11-07).
        // The report sheet (owner 2026-11-08) replaced the reason alert: `reportContent` kind "reply",
        // which runs reportReply's own code on the server (one per person, the hold at 3).
        .sheet(item: $reportSheet) { ReportSheet(target: $0) }
        .alert("Report this reply?", isPresented: Binding(get: { quickReport != nil },
                                                          set: { if !$0 { quickReport = nil } })) {
            Button("Cancel", role: .cancel) { quickReport = nil }
            Button("Report", role: .destructive) {
                if let t = quickReport { sendQuickReport(t) }
                quickReport = nil
            }
        }
        .alert("Remove this person?", isPresented: banningShown, presenting: banning) { item in
            Button("Delete and Ban", role: .destructive) { Task { show(await model.ban(item.0, thread: item.1, all: false) ? "Removed and banned." : "Couldn't do that.") } }
            Button("Ban and Delete All Their Replies", role: .destructive) { Task { show(await model.ban(item.0, thread: item.1, all: true) ? "Banned. Their replies are gone." : "Couldn't do that.") } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("They leave the channel and can't come back or reply.")
        }
    }

    private static let reasons: [(String, String)] = [
        ("spam", "Spam"), ("abuse", "Harassment or bullying"), ("hate", "Hate speech"),
        ("sexual", "Sexual content"), ("violence", "Violence"), ("other", "Something else"),
    ]

    private var reportingShown: Binding<Bool> { Binding(get: { reporting != nil }, set: { if !$0 { reporting = nil } }) }
    /// Opens the report sheet for a reply. A Creator reply is the channel's own voice, so it offers
    /// no Block.
    /// ⛔ A REPLY IS REPORTED IN ONE STEP (owner 2026-11-08: "it's a text comment, I don't need
    /// those options"): no reasons list, one "Report this reply?" and it is sent, filed as
    /// "other", the moderators read the words themselves. The full sheet stays for everything else.
    private func openReport(_ r: PostReply, _ thread: String?) {
        let person = r.creator ? "" : (r.uid ?? "")
        quickReport = ReportTarget(kind: .reply, targetId: thread ?? r.id, cid: cid, mid: mid,
                                   aid: thread == nil ? "" : r.id, personUid: person, name: r.name)
    }

    private func sendQuickReport(_ t: ReportTarget) {
        Task { @MainActor in
            do {
                try await ReportService.submit(t, category: "other", sub: nil, note: "", block: false, shareText: false)
                show("Reported. Thanks for letting us know.")
            } catch {
                show(error.localizedDescription)
            }
        }
    }
    private var banningShown: Binding<Bool> { Binding(get: { banning != nil }, set: { if !$0 { banning = nil } }) }

    private func show(_ text: String) {
        withAnimation { toast = text }
        Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if toast == text { withAnimation { toast = nil } }
        }
    }

    @ViewBuilder private var toastView: some View {
        if let toast {
            Text(toast).font(.footnote.weight(.semibold))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, 6)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    /// "Replies  Quotes" with a line under the open one, then the admin's ... and the X.
    private var topBar: some View {
        HStack(alignment: .center, spacing: 24) {
            // Replies off (here or found off by the server): no Replies tab, Quotes alone.
            // With Quotes off too, Replies stays (read-only): something has to be shown.
            // With the count (owner 2026-11-08: "show count comments"), as the post's own row says it.
            if !offNow || quotesOff || tab == .replies { tabButton(repliesTitle, .replies) }
            if !quotesOff { tabButton("Quotes", .quotes) }
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                if model.may.settings || model.may.del {
                    adminMenu
                }
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 40, height: 40)
                        .background(Color(.tertiarySystemFill), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
        }
        .padding(.leading, 20).padding(.trailing, 16)
        .padding(.top, 18).padding(.bottom, 6)
    }

    private var repliesTitle: String {
        let n = model.count
        if n <= 0 { return "Replies" }
        return n == 1 ? "1 Reply" : "\(n.formatted()) Replies"
    }

    private func tabButton(_ title: String, _ t: Tab) -> some View {
        let on = tab == t
        return Button { tab = t } label: {
            VStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 17, weight: on ? .bold : .regular))
                    .foregroundStyle(on ? Color.primary : Color.secondary)
                Capsule()
                    .fill(on ? Color.primary : Color.clear)
                    .frame(height: 2.5)
            }
            .fixedSize()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }

    // MARK: Replies

    private enum Item: Identifiable {
        case older
        case pinnedLabel
        case thread(PostReply)
        case answer(PostReply, String)
        case toggle(String, Int, Bool)
        case moreAnswers(String)
        /// "View N more replies": the rest of an open thread past its first three.
        case revealMore(String, Int)
        var id: String {
            switch self {
            case .older: return "older"
            case .pinnedLabel: return "pinned"
            case .thread(let r): return "t-\(r.id)"
            case .answer(let r, _): return "a-\(r.id)"
            case .toggle(let t, _, _): return "g-\(t)"
            case .moreAnswers(let t): return "m-\(t)"
            case .revealMore(let t, _): return "r-\(t)"
            }
        }
    }

    /// The list as one flat run of rows (lazy all the way down, a long thread included).
    private var items: [Item] {
        var out: [Item] = []
        // The pinned thread first, under a small "Pinned" line, then the rest (owner 2026-11-07).
        if let p = model.pinned { out.append(.pinnedLabel); appendThread(p, to: &out) }
        // Top: the server's order. Newest: newest at the top. Either way more load at the bottom.
        let list = model.sort == .new ? Array(model.threads.reversed()) : model.threads
        // Mine from this visit first (newest first), then the rest in their order. ⛔ NEVER ABOVE OR
        // IN PLACE OF THE PINNED REPLY (owner 2026-11-08): the pinned one is drawn above all of this,
        // untouched, and is never repeated here even when it is one of mine.
        let top = model.mineOnTop
        var shown = Set<String>()
        if let p = model.pinned { shown.insert(p.id) }
        for id in top { if let r = list.first(where: { $0.id == id }), shown.insert(r.id).inserted { appendThread(r, to: &out) } }
        for r in list where !shown.contains(r.id) { appendThread(r, to: &out) }
        if !model.olderCursor.isEmpty { out.append(.older) }
        return out
    }

    private func appendThread(_ r: PostReply, to out: inout [Item]) {
            out.append(.thread(r))
            let loaded = model.answers[r.id] ?? []
            let total = max(r.answers, loaded.count)
            guard total > 0 else { return }
            let open = model.openThreads.contains(r.id)
            if open {
                // Five, then "View N more replies" adds five more each tap (a long thread stays short).
                let cap = model.expandedAll.contains(r.id)
                    ? Int.max : (model.shownAnswers[r.id] ?? RepliesModel.answerStep)
                if total > cap {
                    for a in loaded.prefix(cap) { out.append(.answer(a, r.id)) }
                    out.append(.revealMore(r.id, total - min(cap, loaded.count)))
                } else {
                    for a in loaded { out.append(.answer(a, r.id)) }
                    if !(model.answerNext[r.id] ?? "").isEmpty { out.append(.moreAnswers(r.id)) }
                }
            }
            out.append(.toggle(r.id, total, open))
    }

    /// Where new replies land: the bottom for Top, the top for Newest.
    private func edgeSeen(top: Bool, seen: Bool) {
        model.edgeSeen(top: top, seen: seen)
    }

    /// "Top" and "Newest", small, over the list. Hidden until there is something to sort.
    @ViewBuilder private var sortBar: some View {
        if model.loaded || model.sort != .top, !model.threads.isEmpty || model.pinned != nil || model.sort != .top {
            HStack(spacing: 6) {
                sortChip("Top", .top)
                sortChip("Newest", .new)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 2)
        }
    }

    private func sortChip(_ title: String, _ s: RepliesModel.Sort) -> some View {
        let on = model.sort == s
        return Button { model.setSort(s) } label: {
            Text(title)
                .font(.system(size: 13, weight: on ? .semibold : .regular))
                .foregroundStyle(on ? Color.primary : Color.secondary)
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(on ? Color(.tertiarySystemFill) : Color.clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }

    private var repliesTab: some View {
        repliesColumn
            // ⛔ THE FIELD RIDES THE KEYS, NOT THE SHEET (owner 2026-11-28, screen recording 5-38-02:
            // tapping "Add a reply" threw the bar far above the keys, then it slid down onto them).
            // The system lifted the field for the keys while it was also growing the sheet, and the
            // two moves overshot. The keys' reach over this page's bottom is measured here (screen
            // points converted into the page, so the sheet's own growth cannot count twice) and the
            // page makes exactly that much room, on the keys' timing.
            // ⛔ FROM THE KEYS' FIRST FRAME (owner 2026-11-29: the keys were up with no bar above them
            // for a moment). Two causes: the room came in on its own late easeOut, and the tabs'
            // `.clipped()` box above still shrank with the system's keyboard lift, so the bar under
            // that edge was cut away until the room caught up. Now the probe writes the room inside the
            // keys' own animation (`ridesKeys`, no `.animation` here to replace it), and the whole
            // sheet body ignores the keyboard safe area (see `body`), so nothing clips the bar.
            .padding(.bottom, keysOverlap)
            .background(KeyboardOverlapProbe(overlap: $keysOverlap, ridesKeys: true))
            .ignoresSafeArea(.keyboard, edges: .bottom)
    }

    /// How far the keys reach over the Replies page's bottom (0 = down). See `repliesTab`.
    @State private var keysOverlap: CGFloat = 0

    private var repliesColumn: some View {
        VStack(spacing: 0) {
            sortBar
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Color.clear.frame(height: 1).id("start")
                            .onAppear { edgeSeen(top: true, seen: true) }
                            .onDisappear { edgeSeen(top: true, seen: false) }
                        let list = items
                        let links = Self.chainLinks(list)
                        ForEach(list) { item in itemView(item, links: links).id(item.id) }
                        Color.clear.frame(height: 6).id("end")
                            .onAppear { edgeSeen(top: false, seen: true) }
                            .onDisappear { edgeSeen(top: false, seen: false) }
                    }
                    .padding(.top, 4)
                }
                // Always opens at the top, on the first replies (owner 2026-11-07, twice); the newest are a
                // scroll away, and new ones arriving below do not pull the list down (the "new" pill does).
                .defaultScrollAnchor(.top, for: .alignment)
                .defaultScrollAnchor(.top, for: .initialOffset)
                .defaultScrollAnchor(.top, for: .sizeChanges)
                .scrollDismissesKeyboard(.interactively)
                .overlay { repliesOverlay }
                .overlay(alignment: .bottom) { newPill(proxy) }
                .onChange(of: model.scrollTarget) { _, id in
                    guard let id else { return }
                    let isThread = model.threads.contains(where: { $0.id == id }) || model.pinned?.id == id
                    // ⛔ MY NEW REPLY: TO THE TOP OF THE LIST, PINNED INCLUDED (owner 2026-11-08: "when I
                    // send a comment the pinned one disappears"). It sits just under the pinned reply
                    // (`mineOnTop`); scrolling the reply itself to the top edge hid the pin above it.
                    let key = isThread ? "start" : "a-\(id)"
                    // A new reply sits at the top for Newest, at the bottom for Top.
                    // My new reply sits at the top now (`mineOnTop`), so the list goes up to it.
                    let anchor: UnitPoint = isThread ? .top : .bottom
                    model.scrollTarget = nil
                    // After the new row is laid out, not in the same pass that added it.
                    Task { @MainActor in
                        await Task.yield()
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(key, anchor: anchor) }
                        // ⛔ AGAIN ONCE THE KEYBOARD IS DOWN (owner 2026-11-08: after Send my reply sat
                        // behind the field). Send closes the keyboard and the sheet settles back to its
                        // smaller size; the list keeps its top (`.sizeChanges` anchor), so the row it had
                        // just shown at the bottom went under the composer.
                        try? await Task.sleep(nanoseconds: 450_000_000)
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(key, anchor: anchor) }
                    }
                }
                // A tapped "@name" or a reply alert: that row to the middle (it flashes meanwhile).
                .onChange(of: model.jump) { _, key in
                    guard let key else { return }
                    model.jump = nil
                    Task { @MainActor in
                        await Task.yield()
                        withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(key, anchor: .center) }
                    }
                }
                // A new sort opens at the top.
                .onChange(of: model.sort) { _, _ in proxy.scrollTo("start", anchor: .top) }
            }
            // Off as the post already says, from the first frame (owner 2026-11-07: the field showed for
            // a second, then turned into the off line when the server answered).
            ReplyComposer(off: offNow, loaded: model.loaded, focusTick: focusTick, answering: $answering, editing: $editing,
                          onSend: { text, target in
                              let me = ProfileStore.shared.me
                              let to = target?.to.map { (id: $0, name: target?.name ?? "") }
                              model.send(text, thread: target?.thread, to: to, me: (me?.name ?? "You", me?.photoUrl ?? ""))
                          },
                          onEdit: { e, text in
                              Task { _ = await model.edit(e.id, thread: e.thread, text: text) }   // a refusal shows via notice
                          })
        }
    }

    @ViewBuilder private func newPill(_ proxy: ScrollViewProxy) -> some View {
        if model.unseenNew > 0 {
            let up = model.sort == .new
            Button {
                model.showNew()   // Newest: the ones held back go in first, then the list goes up to them
                Task { @MainActor in
                    await Task.yield()
                    withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(up ? "start" : "end", anchor: up ? .top : .bottom) }
                }
            } label: {
                Label("\(model.unseenNew) new \(model.unseenNew == 1 ? "reply" : "replies")", systemImage: up ? "arrow.up" : "arrow.down")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.bottom, 8)
        }
    }

    /// ⛔ A LINE ONLY BETWEEN AN ANSWER AND THE ANSWER IT ANSWERS, WHEN THEY ARE NEIGHBOURS (owner
    /// 2026-11-09, his reference: "remove this line"). The long line from a comment down past all its
    /// answers is gone. Ali answers, Salmo answers Ali right under him: one short line joins Ali's photo
    /// to Salmo's. Anyone else's answer between them, or an answer to the comment itself: no line.
    /// Per answer id: a line into its photo from above, and one out of it below.
    private static func chainLinks(_ list: [Item]) -> [String: (above: Bool, below: Bool)] {
        var out: [String: (above: Bool, below: Bool)] = [:]
        for i in list.indices.dropFirst() {
            guard case .answer(let r, let t) = list[i], case .answer(let prev, let pt) = list[i - 1],
                  t == pt, let to = r.toId, to == prev.id, to != t else { continue }
            out[r.id, default: (false, false)].above = true
            out[prev.id, default: (false, false)].below = true
        }
        return out
    }

    @ViewBuilder private func itemView(_ item: Item, links: [String: (above: Bool, below: Bool)]) -> some View {
        switch item {
        case .older:
            Button { Task { await model.loadOlder() } } label: {
                Text(model.loadingOlder ? "Loading…" : (model.sort == .new ? "Show earlier replies" : "Show more replies"))
                    .font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
            }
            .buttonStyle(.plain)
        case .pinnedLabel:
            Label("Pinned", systemImage: "pin.fill")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.leading, 16 + 40 + 10 + 14).padding(.top, 8)
                .accessibilityLabel("Pinned reply")
        case .thread(let r):
            // A line runs down from the photo when the reply has answers (shown or not yet).
            let hasAnswers = r.answers > 0 || !(model.answers[r.id] ?? []).isEmpty
            let _ = hasAnswers   // no line from a comment down any more (see `chainLinks`)
            ReplyRow(reply: r, small: false, actions: actions(r, thread: nil), line: .none)
                .background(flashFill(r.id))
        case .answer(let r, let t):
            let link = links[r.id] ?? (false, false)
            ReplyRow(reply: r, small: true, actions: actions(r, thread: t),
                     line: link.above || link.below ? .chain(above: link.above, below: link.below) : .none)
                .padding(.leading, ReplyThreadLine.answerIndent)
                .background(flashFill(r.id))
        case .revealMore(let t, let n):
            Button { withAnimation(.easeInOut(duration: 0.2)) { model.revealMoreAnswers(t) } } label: {
                Text("View \(n) more \(n == 1 ? "reply" : "replies")")
                    .font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .padding(.leading, Self.answerTextEdge).padding(.bottom, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        case .toggle(let t, let n, let open):
            Button { withAnimation(.easeInOut(duration: 0.2)) { model.toggleThread(t) } } label: {
                Text(open ? (model.answersLoading.contains(t) ? "Loading…" : "Hide replies")
                          : "View \(n) \(n == 1 ? "reply" : "replies")")
                    .font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            // ⛔ ONE EDGE (2026-11-09 audit R-17): a thread's words, its pills and this toggle all start
            // at 80 (16 + 40 photo + 10 + 14 bubble inset); an answer's words, pills and "View more"
            // at 114 (the same sum on a 28 photo, 46 in).
            .padding(.leading, Self.threadTextEdge).padding(.bottom, 10)
        case .moreAnswers(let t):
            Button { Task { await model.loadAnswers(t, more: true) } } label: {
                Text("Show more replies").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .padding(.leading, Self.answerTextEdge).padding(.bottom, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The short background flash on a row brought into view.
    private func flashFill(_ id: String) -> some View {
        // The reply being answered stays shaded grey while the field is open (owner 2026-11-09).
        let answered = answering.map { ($0.to ?? $0.thread) == id } ?? false
        return ZStack {
            // A light shade (owner 2026-11-09: "our grey looks bigger" than the reference's).
            Color.primary.opacity(answered ? 0.045 : 0)
                .animation(.easeInOut(duration: 0.2), value: answered)
            Color.accentColor.opacity(model.flash == id ? 0.14 : 0)
                .animation(.easeInOut(duration: 0.3), value: model.flash == id)
        }
        .allowsHitTesting(false)
    }

    /// Editing is open for 15 minutes after a reply is sent (the server holds the same limit).
    private static let editWindow: TimeInterval = 15 * 60

    /// Where a thread's words start (row 16 + photo 40 + 10 + bubble inset 14), and an answer's
    /// (row 16 + indent 46 + photo 28 + 10 + 14). Pills, toggles and "View more" line up on them.
    private static let threadTextEdge: CGFloat = 16 + 40 + 10 + 14
    private static let answerTextEdge: CGFloat = 16 + ReplyThreadLine.answerIndent + 28 + 10 + 14

    private func actions(_ r: PostReply, thread: String?) -> ReplyRow.Actions {
        ReplyRow.Actions(
            like: { model.toggleLike(r, thread: thread) },
            react: { e in model.react(r, emoji: e, thread: thread) },
            // On an answer, the send also says which answer it answers ("@name" on the new one).
            // Not on my own reply until it is sent: an answer to a reply the server does not have
            // yet is refused (2026-11-09 audit R-10).
            reply: (model.off || r.send != .sent) ? nil : {
                focusTick &+= 1
                editing = nil
                answering = ReplyTarget(thread: thread ?? r.id, name: r.name, to: thread == nil ? nil : r.id, mine: r.mine)
            },
            edit: (r.mine && r.send == .sent && !model.off && Date().timeIntervalSince(r.at) < Self.editWindow) ? {
                guard Date().timeIntervalSince(r.at) < Self.editWindow else { show("Replies can be edited for 15 minutes."); return }
                answering = nil
                editing = ReplyEdit(id: r.id, thread: thread, text: r.text)
            } : nil,
            mention: (thread != nil && r.toId != nil) ? {
                if let to = r.toId, let t = thread { Task { await model.jumpTo(to, inThread: t) } }
            } : nil,
            delete: r.canDelete ? { Task { await model.delete(r, thread: thread) } } : nil,
            report: r.mine ? nil : { openReport(r, thread) },
            ban: (model.may.ban && !r.mine) ? { banning = (r, thread) } : nil,
            retry: r.send == .failed ? { model.retry(r, thread: thread) } : nil,
            discard: r.send == .failed ? { model.discard(r, thread: thread) } : nil,
            pin: (model.may.settings && thread == nil && r.send == .sent) ? {
                let on = model.pinned?.id == r.id
                Task {
                    let ok = on ? await model.unpin() : await model.pin(r)
                    show(ok ? (on ? "Reply unpinned." : "Reply pinned.") : "Couldn't do that.")
                }
            } : nil,
            pinned: thread == nil && model.pinned?.id == r.id,
            openAuthor: r.send == .sent && (!r.mine || r.creator) ? { openAuthor(r, thread: thread) } : nil,
            openHandle: { h in openHandle(h) })
    }

    /// "@handle" tapped in a reply's words: the person with that username, else a short note.
    private func openHandle(_ handle: String) {
        Task {
            guard let u = await ChatService.findByHandle(handle, allowSelf: true) else { show("No one uses @\(handle)."); return }
            // My own @handle (owner 2026-11-09): a short note, nothing opens.
            if u.id == AuthService.shared.uid { show("@\(u.handle.isEmpty ? handle : u.handle) is your username."); return }
            // Someone else: the sheet closes and their profile opens (`onOpenPerson` does both).
            onOpenPerson(u.id, u.name)
        }
    }

    /// Photo or name tapped: the chat closes the sheet, then opens the person (or the channel).
    private func openAuthor(_ r: PostReply, thread: String?) {
        if r.creator { onOpenChannel(); return }
        Task {
            guard let uid = await model.author(r, thread: thread) else { show("Couldn't open this profile."); return }
            onOpenPerson(uid, r.name)
        }
    }

    @ViewBuilder private var repliesOverlay: some View {
        if model.failed && model.threads.isEmpty && model.pinned == nil {
            // The same icon and sizes as "No replies yet" below (owner 2026-11-09: the system's
            // empty view here was too big and not his icon).
            VStack(spacing: 6) {
                Image("ic_reply_comment")
                    .renderingMode(.template)
                    .resizable().scaledToFit()
                    .frame(width: 40, height: 40)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 6)
                Text("Couldn't load replies")
                    .font(.system(size: 15, weight: .semibold))
                // The server's reason when it refused (the post deleted), not the connection.
                Text(model.goneMessage ?? "Check your connection and try again.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Try Again") { Task { await model.loadFirst() } }
                    .font(.system(size: 15, weight: .semibold))
                    .padding(.top, 8)
            }
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !model.loaded && model.threads.isEmpty && model.pinned == nil && !model.seededEmpty {
            // The loading shapes only over an empty sheet, never over replies already drawn, and
            // never over a post that said it has none (seededEmpty: "No replies yet" below instead).
            RepliesSkeleton()
        } else if model.threads.isEmpty && model.pinned == nil {
            // The owner's comment icon, the one on the Reply bar, and smaller words than the system's
            // empty view (owner 2026-11-07: "this text looks big").
            VStack(spacing: 6) {
                Image("ic_reply_comment")
                    .renderingMode(.template)
                    .resizable().scaledToFit()
                    .frame(width: 40, height: 40)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 6)
                Text(model.off ? "Replies are off" : "No replies yet")
                    .font(.system(size: 15, weight: .semibold))
                Text(model.off ? "The channel turned off replies for this post." : "Be the first to reply.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)
        }
    }

    private var adminMenu: some View {
        Menu {
            if model.may.settings {
                Button {
                    let want = !model.postOff
                    Task { if await model.setOff(post: true, off: want) { onPostRepliesChanged(want) } }
                } label: {
                    if model.postOff {
                        Label("Turn On Replies for This Post", image: "ic_reply_comment")   // owner's icon
                    } else {
                        Label("Turn Off Replies for This Post", systemImage: "nosign")
                    }
                }
            }
            // The summaries go to admins who can delete messages; others have nothing to switch.
            if model.may.del {
                Menu("Reply Alerts") {
                    Button("On") { Task { await model.setAlerts(on: true); show("Reply alerts on.") } }
                    Button("Off") { Task { await model.setAlerts(on: false); show("Reply alerts off.") } }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 40, height: 40)
                .background(Color(.tertiarySystemFill), in: Circle())
                .accessibilityLabel("Reply settings")
        }
    }
}

/// One reply: photo, name and age above a bubble, a heart and Reply under it.
private struct ReplyRow: View {
    struct Actions {
        var like: () -> Void
        /// Mine becomes this emoji, or comes off when it already is (the chat's react bar and pills).
        var react: (String) -> Void = { _ in }
        var reply: (() -> Void)?
        /// Mine, within 15 minutes of sending.
        var edit: (() -> Void)?
        /// A tap on the "@name" before the text: the answer it answers.
        var mention: (() -> Void)?
        var delete: (() -> Void)?
        var report: (() -> Void)?
        var ban: (() -> Void)?
        var retry: (() -> Void)?
        var discard: (() -> Void)?
        /// Pin or unpin (owner and info admins, threads only); `pinned` says which it is now.
        var pin: (() -> Void)?
        var pinned = false
        var openAuthor: (() -> Void)?
        /// A tap on an "@handle" in the words (owner 2026-11-09): that person's profile.
        var openHandle: ((String) -> Void)?
    }

    let reply: PostReply
    let small: Bool
    let actions: Actions
    /// The thread line this row draws (owner 2026-11-07, his reference picture).
    var line: ReplyThreadLine = .none

    // ⛔ THE CHAT'S REACTION PILL, NOT A HEART BUTTON (owner 2026-11-07: "make it like how bubble
    // react works in my app"). A double tap on the bubble reacts; a pill shows each emoji and count,
    // mine the dark filled one, and a tap on it takes mine back or adds it.
    @ViewBuilder private var pills: some View {
        ForEach(Self.shownPills(reply), id: \.emoji) { r in
            let mine = r.emoji == reply.my
            Button { actions.react(r.emoji) } label: {
                HStack(spacing: 4) {
                    Text(r.emoji).font(.system(size: 14))
                    Text(r.count.formatted())
                        .font(.system(size: 13, weight: .semibold))
                        .contentTransition(.numericText())
                }
                .foregroundStyle(mine ? Color(.systemBackground) : Color.primary)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(mine ? Color(.label) : Color(.tertiarySystemFill), in: Capsule())
            }
            .accessibilityLabel("\(r.emoji) \(r.count)\(mine ? ", yours" : "")")
            .transition(.scale.combined(with: .opacity))
        }
    }

    @ViewBuilder private func replyButton(lead: CGFloat) -> some View {
        if let r = actions.reply {
            Button(action: r) { Text("Reply").font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
                .padding(.leading, lead)
        }
    }

    @ViewBuilder private var heldNote: some View {
        if reply.held {
            Text("Hidden after reports").font(.caption2).foregroundStyle(.secondary)
        }
    }

    /// At most four pills on a reply (owner 2026-11-07), the most used first; mine always stays in
    /// view, taking the fourth place when it is not among the top four.
    static func shownPills(_ r: PostReply) -> [PostReply.Reaction] {
        var out = Array(r.rx.prefix(4))
        if !r.my.isEmpty, !out.contains(where: { $0.emoji == r.my }),
           let mine = r.rx.first(where: { $0.emoji == r.my }), !out.isEmpty {
            out[out.count - 1] = mine
        }
        return out
    }

    var body: some View {
        // His reference picture (owner 2026-11-07): name and age over the bubble, the photo beside
        // the bubble's middle, the heart and Reply under it.
        let side: CGFloat = small ? 28 : 40
        VStack(alignment: .leading, spacing: 4) {
          // ⛔ THE PHOTO STARTS ON THE NAME'S LINE (owner 2026-11-09, screenshot: name and photo were
          // not on one line, the name sat above the photo's row). Photo on the left, the name line
          // and the bubble stacked beside it, their tops level with the photo's top.
          HStack(alignment: .top, spacing: 10) {
            AvatarView(name: reply.name, photoUrl: reply.photoUrl.isEmpty ? nil : reply.photoUrl, size: side)
                .avatarSquircle(reply.creator)   // the channel's photo, shaped as channels are
                .accessibilityHidden(true)
                .onTapGesture { actions.openAuthor?() }
                .anchorPreference(key: ReplyAvatarBounds.self, value: .bounds) { $0 }
                // Down a little (owner 2026-11-09: level with the name's top it read as raised
                // above the name): its top now sits by the name's middle, its body by the bubble.
                .padding(.top, 6)
            VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(reply.name).font(.footnote.weight(.semibold)).lineLimit(1)
                    .onTapGesture { actions.openAuthor?() }
                if reply.verified {
                    Image(systemName: "checkmark.seal.fill").font(.caption2).foregroundStyle(.blue)
                }
                if reply.creator {
                    Text("Creator")
                        .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                }
                // ⛔ "JAYZ ▸ SALMO" (owner 2026-11-08, his reference): an answer to another answer
                // names who it answers in the name line, not as "@name" in the words. A tap goes to
                // that answer, as the "@name" did.
                if let to = reply.toName, !to.isEmpty {
                    Image(systemName: "arrowtriangle.right.fill")
                        .font(.system(size: 7)).foregroundStyle(.secondary)
                    Text(to).font(.footnote.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
                        .onTapGesture { actions.mention?() }
                }
                Text(Self.age(reply.at)).font(.footnote).foregroundStyle(.secondary)
                if reply.edited {
                    Text("· edited").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 14)
                bodyText
                    .font(small ? .subheadline : .body)
                    .environment(\.openURL, OpenURLAction { url in
                        if url.scheme == Self.handleScheme, let h = url.host, !h.isEmpty {
                            actions.openHandle?(h)
                            return .handled
                        }
                        guard url.scheme == Self.mentionScheme else { return .systemAction }
                        actions.mention?()
                        return .handled
                    })
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Color(.secondarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .opacity(reply.held || reply.send != .sent ? 0.55 : 1)
                    // Beside the words' own links, not over them (2026-11-09 audit R-18): a plain
                    // count-2 tap made a tap on an "@handle" wait for the double tap to fail.
                    .simultaneousGesture(TapGesture(count: 2).onEnded { if reply.send == .sent { actions.like() } })
                    .contextMenu { menu }
            }
            Spacer(minLength: 24)
          }
            footer
                .padding(.leading, side + 10 + 14).padding(.top, 2)   // the bubble's text edge (R-17)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        // Drawn from where the photo really is, so a reply of several lines still lines up.
        .overlayPreferenceValue(ReplyAvatarBounds.self) { a in
            GeometryReader { g in
                if let a, line != .none {
                    ReplyThreadLine.path(line, avatar: g[a], height: g.size.height)
                        .stroke(ReplyThreadLine.color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                }
            }
            .allowsHitTesting(false)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(reply.name), \(reply.toName.map { "to \($0), " } ?? "")\(reply.text), \(Self.spokenAge(reply.at))\(reply.edited ? ", edited" : "")\(reply.likes > 0 ? ", \(reply.likes) likes" : "")")
        .accessibilityActions {
            if reply.send == .sent { Button(reply.liked ? "Unlike" : "Like") { actions.like() } }
            if let r = actions.reply { Button("Reply", action: r) }
            if let m = actions.mention { Button("Go to the Reply It Answers", action: m) }
            if let e = actions.edit { Button("Edit", action: e) }
            if let o = actions.openAuthor { Button(reply.creator ? "Open Channel" : "Open Profile", action: o) }
            if let p = actions.pin { Button(actions.pinned ? "Unpin" : "Pin", action: p) }
            if let r = actions.retry { Button("Retry", action: r) }
            if let d = actions.delete { Button("Delete", action: d) }
            if let r = actions.report { Button("Report", action: r) }
        }
    }

    private static let mentionScheme = "fariin-reply-to"

    /// The words alone: who an answer answers is in the name line now ("Jayz ▸ Salmo", 2026-11-08).
    /// ⛔ "@HANDLE" IS A MENTION (owner 2026-11-09, screenshot "@kream ..."): drawn in the app's blue
    /// and a tap opens that person. A handle is letters, digits, "_" and inner dots, as usernames are.
    private var bodyText: Text { Text(Self.mentionMarked(reply.text)) }

    static let handleScheme = "fariin-mention"
    static func mentionMarked(_ text: String) -> AttributedString {
        var out = AttributedString(text)
        guard text.contains("@"), let re = try? NSRegularExpression(pattern: "(?<![A-Za-z0-9_.])@([A-Za-z0-9_]+(?:\\.[A-Za-z0-9_]+)*)") else { return out }
        let ns = text as NSString
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard let whole = Range(m.range, in: text), let hr = Range(m.range(at: 1), in: text),
                  let lo = AttributedString.Index(whole.lowerBound, within: out),
                  let hi = AttributedString.Index(whole.upperBound, within: out) else { continue }
            let handle = String(text[hr])
            out[lo..<hi].foregroundColor = Color(.systemBlue)
            out[lo..<hi].link = URL(string: "\(handleScheme)://\(handle.lowercased())")
        }
        return out
    }

    @ViewBuilder private var footer: some View {
        switch reply.send {
        case .sending:
            Text("Sending…").font(.caption).foregroundStyle(.secondary)
        case .failed:
            HStack(spacing: 14) {
                Text("Not sent").font(.caption.weight(.semibold)).foregroundStyle(.red)
                if let retry = actions.retry { Button("Retry", action: retry).font(.caption.weight(.semibold)) }
                if let discard = actions.discard { Button("Delete", action: discard).font(.caption).foregroundStyle(.secondary) }
            }
            .buttonStyle(.plain)
        case .sent:
            // Pills and Reply on one line when they fit; with many pills, Reply starts a new line
            // under them instead of squeezing in at the right (owner 2026-11-07).
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    pills
                    replyButton(lead: reply.rx.isEmpty ? 0 : 8)
                    heldNote
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) { pills }
                    HStack(spacing: 6) { replyButton(lead: 0); heldNote }
                }
            }
            .buttonStyle(.plain)
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: reply.rx)
            .animation(.easeOut(duration: 0.2), value: reply.my)
        }
    }

    @ViewBuilder private var menu: some View {
        // The chat's react bar on a long press (owner 2026-11-07): the same six, in the same order, as
        // one row at the menu's top; mine is marked, a tap on it takes it back.
        if reply.send == .sent {
            ControlGroup {
                ForEach(QuickReaction.bar, id: \.self) { e in
                    Button { actions.react(e) } label: {
                        Image(uiImage: Self.emojiImage(e)).renderingMode(.original)
                    }
                    .accessibilityLabel(e == reply.my ? "\(e), yours" : e)
                }
            }
            .controlGroupStyle(.palette)
            // A pick closes the menu, as in the chat (owner 2026-11-07); a palette stays open otherwise.
            .menuActionDismissBehavior(.enabled)
        }
        if let r = actions.reply { Button { r() } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") } }
        if let e = actions.edit { Button { e() } label: { Label("Edit", systemImage: "pencil") } }
        Button { UIPasteboard.general.string = reply.text } label: { Label("Copy", systemImage: "doc.on.doc") }
        if let p = actions.pin {
            Button { p() } label: { Label(actions.pinned ? "Unpin" : "Pin", systemImage: actions.pinned ? "pin.slash" : "pin") }
        }
        if let r = actions.report { Button { r() } label: { Label("Report", systemImage: "exclamationmark.bubble") } }
        if let d = actions.delete { Button(role: .destructive) { d() } label: { Label("Delete", systemImage: "trash") } }
        if let b = actions.ban { Button(role: .destructive) { b() } label: { Label("Delete and Ban", systemImage: "nosign") } }
    }

    /// An emoji drawn as a 30pt picture, for the menu's palette row (a menu row shows images, not text).
    private static var emojiImages: [String: UIImage] = [:]
    static func emojiImage(_ e: String) -> UIImage {
        if let i = emojiImages[e] { return i }
        let size = CGSize(width: 30, height: 30)
        let img = UIGraphicsImageRenderer(size: size).image { _ in
            let s = NSAttributedString(string: e, attributes: [.font: UIFont.systemFont(ofSize: 25)])
            let b = s.size()
            s.draw(at: CGPoint(x: (size.width - b.width) / 2, y: (size.height - b.height) / 2))
        }
        emojiImages[e] = img
        return img
    }

    /// "now", "5m", "3h", "2d", "6w": the age of a reply, short.
    static func age(_ d: Date) -> String {
        let s = max(0, Date().timeIntervalSince(d))
        if s < 60 { return "now" }
        if s < 3600 { return "\(Int(s / 60))m" }
        if s < 86_400 { return "\(Int(s / 3600))h" }
        if s < 7 * 86_400 { return "\(Int(s / 86_400))d" }
        return "\(Int(s / (7 * 86_400)))w"
    }

    private static let spoken = RelativeDateTimeFormatter()
    static func spokenAge(_ d: Date) -> String {
        spoken.localizedString(for: d, relativeTo: Date())
    }
}

/// The field at the bottom: its own view, so typing redraws only it, not the whole list.
private struct ReplyComposer: View {
    let off: Bool
    let loaded: Bool
    /// Every Reply tap: the keyboard comes up even for the row already being answered (R-12).
    let focusTick: Int
    @Binding var answering: ReplyTarget?
    @Binding var editing: ReplyEdit?
    let onSend: (String, ReplyTarget?) -> Void
    let onEdit: (ReplyEdit, String) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool
    /// People offered while an "@..." is being typed (owner 2026-11-09).
    @State private var mentionHits: [UserProfile] = []

    /// ⛔ 250 THE WAY THE SERVER COUNTS (2026-11-09 audit R-13): it cuts at 250 code points
    /// (`Array.from`), and one flag or family emoji is several, so the field let through more than the
    /// server kept and the tail was lost in silence. Counted in Unicode scalars (the same unit), and
    /// cut only between whole characters, so an emoji is never split.
    static let maxScalars = 250
    static func capped(_ v: String) -> String {
        guard v.unicodeScalars.count > maxScalars else { return v }
        var out = ""
        var n = 0
        for ch in v {
            let k = ch.unicodeScalars.count
            if n + k > maxScalars { break }
            out.append(ch)
            n += k
        }
        return out
    }

    /// A short screen (iPhone SE, mini): fewer people offered, so the field and the row being
    /// answered still fit above the keyboard (2026-11-09 audit R-16).
    private var mentionRows: Int { AppWindow.bounds.height < 700 ? 3 : 5 }

    /// The "@word" being typed at the end of the field, without the "@"; nil when there is none.
    private var mentionToken: String? {
        guard let at = draft.lastIndex(of: "@") else { return nil }
        if at > draft.startIndex {
            let before = draft[draft.index(before: at)]
            guard before == " " || before == "\n" else { return nil }
        }
        let word = draft[draft.index(after: at)...]
        guard !word.contains(where: { $0 == " " || $0 == "\n" }), word.count <= 32 else { return nil }
        return String(word)
    }

    var body: some View {
        if off {
            Text("Replies are turned off for this post.")
                .font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).padding(14)
        } else {
            VStack(spacing: 6) {
                if editing != nil {
                    HStack {
                        Text("Editing").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button { editing = nil; draft = "" } label: { Image(systemName: "xmark").font(.caption.weight(.semibold)) }
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Cancel editing")
                    }
                    .padding(.horizontal, 20)
                } else if let a = answering {
                    // "Replying to yourself · Cancel" on my own reply, the name otherwise, and Cancel as a
                    // word right after it (owner 2026-11-09).
                    HStack(spacing: 4) {
                        (Text("Replying to ") + Text(a.mine ? "yourself" : a.name).fontWeight(.semibold))
                            .font(.footnote).foregroundStyle(.primary).lineLimit(1)
                        Text("·").font(.footnote).foregroundStyle(.secondary)
                        // Cancel ends the reply and puts the keyboard away (owner 2026-11-09).
                        Button { answering = nil; focused = false } label: {
                            Text("Cancel").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Cancel reply")
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 20)
                }
                // ⛔ "@" OFFERS PEOPLE (owner 2026-11-09): up to five matches for the word being typed;
                // a tap puts "@handle " in its place.
                if let token = mentionToken, !token.isEmpty, !mentionHits.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(mentionHits.prefix(mentionRows), id: \.id) { u in
                            Button {
                                if let at = draft.lastIndex(of: "@") { draft = String(draft[..<at]) + "@" + u.handle + " " }
                                mentionHits = []
                            } label: {
                                HStack(spacing: 10) {
                                    AvatarView(name: u.name, photoUrl: u.photoUrl, size: 30)
                                    VStack(alignment: .leading, spacing: 0) {
                                        Text(u.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                                        Text("@" + u.handle).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 16).padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .padding(.horizontal, 12)
                    .transition(.opacity)
                }
                let hasText = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                HStack(alignment: .bottom, spacing: 8) {
                    // Their name, blue, at the start of the field (owner 2026-11-09, his reference
                    // picture). Drawn, not typed: the sent reply already names who it answers
                    // ("A ▸ B"), so it is never sent as text. Cancel above takes it away.
                    if editing == nil, let a = answering, !a.mine {
                        // ⛔ ONLY AS WIDE AS THE NAME (owner 2026-11-09, screenshot: a wide empty gap
                        // between "Funder" and the cursor). The cap goes on first and the fixed size
                        // after it, so a short name takes its own width and a long one stops at 160
                        // with "…"; the other order made the frame always take the full 160.
                        Text(a.name).foregroundStyle(Color(.systemBlue)).lineLimit(1)
                            .frame(maxWidth: 160, alignment: .leading)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.vertical, 12)
                            .transition(.opacity)
                    }
                    TextField(answering == nil ? "Add a reply…" : "", text: $draft, axis: .vertical)
                        .lineLimit(1...5)
                        .focused($focused)
                        // The "@..." being typed asks for people, a quarter second after the last key.
                        .task(id: mentionToken ?? "") {
                            guard let token = mentionToken, !token.isEmpty else { mentionHits = []; return }
                            try? await Task.sleep(nanoseconds: 250_000_000)
                            guard !Task.isCancelled else { return }
                            let hits = await ChatService.searchUsers(prefix: token)
                            guard !Task.isCancelled else { return }
                            mentionHits = hits.filter { !$0.handle.isEmpty }
                        }
                        // At most 250 characters, the server's limit too (owner 2026-11-07).
                        .onChange(of: draft) { _, v in
                            let c = Self.capped(v)
                            if c != v { draft = c }
                        }
                        .padding(.vertical, 12)
                    // The chat's send: a white arrow on the blue pill (owner 2026-11-07), shown once
                    // there is something to send.
                    if hasText {
                        Button {
                            let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !text.isEmpty else { return }
                            if let e = editing {
                                if text != e.text { onEdit(e, text) }   // the same words: nothing to save
                                editing = nil
                            } else {
                                onSend(text, answering)
                                answering = nil
                            }
                            draft = ""
                            // The keyboard goes down once it is sent (owner 2026-11-08), so the
                            // new reply can be seen.
                            focused = false
                        } label: {
                            Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 40, height: 34)
                                .background(Capsule().fill(Theme.defaultBubble(false)))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(!loaded)
                        .opacity(loaded ? 1 : 0.5)
                        .padding(.bottom, 5)
                        .transition(.scale.combined(with: .opacity))
                        .accessibilityLabel("Send")
                    }
                }
                .animation(.spring(response: 0.25, dampingFraction: 0.8), value: hasText)
                .padding(.leading, 18).padding(.trailing, hasText ? 5 : 18)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .padding(.horizontal, 24)   // clear of the sheet's round corners (owner 2026-11-07)
            }
            .padding(.vertical, 8)
            .onChange(of: answering) { _, a in if a != nil { focused = true } }
            // The same row again (an equal target changes nothing above): the tap still focuses.
            .onChange(of: focusTick) { _, _ in if answering != nil { focused = true } }
            // Edit: the reply's words go in the field; leaving edit empties it again.
            .onChange(of: editing) { was, e in
                if let e { draft = Self.capped(e.text); focused = true } else if was != nil { draft = "" }
            }
        }
    }
}

/// Skeleton rows in the replies' own shape while the first page loads.
private struct RepliesSkeleton: View {
    /// Shown only after 0.3 s (owner 2026-11-10): a fast answer paints the replies with no flash.
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        // ⛔ A TIMELINE DRIVES THE PULSE, NEVER repeatForever (audit 2026-11-26 A15; build 959's
        // iOS 26 freeze, audit H3). The reply field sits in this sheet, and a repeating SwiftUI
        // animation during the keyboard's animation is the pattern that hung the main thread.
        // The same 1 to 0.5 to 1 in 1.8 s; paused while hidden, still under Reduce Motion.
        TimelineView(.animation(minimumInterval: nil, paused: !shown || reduceMotion)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            rows.opacity(reduceMotion ? 0.75 : 0.75 + 0.25 * cos(2 * .pi * t / 1.8))
        }
        .opacity(shown ? 1 : 0)
        .task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            withAnimation(.easeOut(duration: 0.2)) { shown = true }
        }
        .accessibilityLabel("Loading replies")
    }
    private var rows: some View {
        // Light and plain like the Quotes one (owner 2026-11-07): no solid background, faint shapes
        // in the reply row's own layout (name over a bubble, the photo beside it).
        VStack(alignment: .leading, spacing: 20) {
            ForEach(0..<4, id: \.self) { i in
                VStack(alignment: .leading, spacing: 6) {
                    Capsule().fill(fill).frame(width: 80, height: 9).padding(.leading, 54)
                    HStack(spacing: 10) {
                        Circle().fill(fill).frame(width: 40, height: 40)
                        RoundedRectangle(cornerRadius: 20, style: .continuous).fill(fill)
                            .frame(width: CGFloat([200, 150, 230, 120][i]), height: 40)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.top, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)   // against the left edge, like real rows (owner 2026-11-07)
    }
    private var fill: Color { Color.primary.opacity(0.08) }
}

/// ⛔ THREAD LINES BETWEEN ANSWERS (owner 2026-11-09, his reference: the long line from a comment
/// down past its answers is gone). Only a short line joining an answer's photo to the answer it
/// answers, when they are neighbours (`chainLinks`). Answers sit `answerIndent` in. The old kinds
/// (`below`, `answer`, the toggle's elbow) drew the removed line and went with it (2026-11-09 audit R-17).
enum ReplyThreadLine: Equatable {
    case none
    /// Between neighbouring answers where one answers the other (owner 2026-11-09): a short line
    /// into this photo from the row above, and/or out of it to the row below.
    case chain(above: Bool, below: Bool)

    static let answerIndent: CGFloat = 46
    // Solid, not see-through: where two rows' lines meet, a see-through grey showed a darker overlap.
    static let color = Color(.systemGray3)

    /// In the row's own coordinates (`avatar` is that row's photo).
    static func path(_ kind: ReplyThreadLine, avatar r: CGRect, height: CGFloat) -> Path {
        var p = Path()
        switch kind {
        case .none: break
        case .chain(let above, let below):
            if above {
                p.move(to: CGPoint(x: r.midX, y: 0))
                p.addLine(to: CGPoint(x: r.midX, y: r.minY - 2))
            }
            if below {
                p.move(to: CGPoint(x: r.midX, y: r.maxY + 2))
                p.addLine(to: CGPoint(x: r.midX, y: height))
            }
        }
        return p
    }
}

private struct ReplyAvatarBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}
