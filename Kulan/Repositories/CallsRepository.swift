import Foundation
import Observation
import FirebaseAuth
import FirebaseFirestore
import FirebaseFunctions

// One row in the call history. Direction is derived by the viewer (callerUid == me).
struct CallEntry: Identifiable, Hashable {
    let id: String          // call message doc id
    let cid: String
    let name: String
    let photoUrl: String?
    let otherUid: String
    let callerUid: String
    let outcome: String     // answered | missed ("declined" exists only in legacy records and counts as missed)
    let video: Bool         // placed as a video call (old records default to voice)
    let durationSec: Int
    let date: Date
    /// Set only on a multi-person (ad-hoc) call; nil on every 1:1 row. For those rows `id` and `cid`
    /// are the room id, `callerUid` is whoever started it, and `name` is the people's title.
    var adhoc: AdhocCallInfo? = nil
    /// Set on a group chat's call (owner 2026-10-20: "group calls show the group's photo and
    /// name"): the group's cid. Its row shows the group and calls the group again.
    var groupCid: String? = nil

    var mine: Bool { callerUid == (Auth.auth().currentUser?.uid ?? "") }
    /// A live row still reading "ringing" after 120s is a call nobody finalised (both phones died
    /// or went offline mid-ring). Audit 2026-09-24: it listed here as an answered call forever. Same
    /// 120s ageing rule the chat bubble already uses.
    var missed: Bool {
        outcome == "missed" || outcome == "declined"
            || (outcome == "ringing" && Date().timeIntervalSince(date) >= 120)
    }
    /// Red/badge-worthy only when THEY called and I didn't pick up — my own
    /// unanswered outgoing call is just "Outgoing" (standard call-history rule).
    var missedIncoming: Bool { missed && !mine }
}

/// ⛔ A GROUP CHAT'S CALL, AS I SAW IT (group call audit 2026-10-23, the reference app's rule).
/// The record (`conversations/{cid}/messages/gcall_*`) is one row shared by the whole group, so its
/// `callOutcome` used to be everybody's: a member who joined a call the server closed "missed" saw
/// red Missed, and one who ignored the ring saw "Incoming · 3 min" because somebody else answered.
/// The server now writes `joinedUids` (everyone who was in it, any device) when the call closes, and
/// `rungUids` (who it rang) when it knows them. Each phone works out its own line from those:
/// - I started it: answered if anybody else came, otherwise my unanswered call ("No answer").
/// - I was in it on any device: answered, whatever else happened.
/// - Rung and never in it: missed.
/// - Never rung (muted group, a group too big to ring) and never in it: `notJoined`, a plain call
///   line with no length, neither missed nor answered (controls audit 5-5, 2026-10-23: it read
///   "answered", an answered-call line for someone who was not in the call).
/// A record without `joinedUids` (an older server, a call still going, any 1:1 call) keeps its
/// stored outcome exactly as before.
/// The server keeps at most `listCap` uids in each list (sorted, `functions/groupCallRecord.js`
/// JOINED_MAX), so a full list may have left me out: a full `joinedUids` makes no claim (stored
/// outcome), and a full `rungUids` counts as not known (rung).
enum GroupCallOutcome {
    static let listCap = 64
    /// Neither missed nor answered; `CallEntry` rows drop the call's length for it.
    static let notJoined = "notJoined"

    static func mine(stored: String?, callerUid: String?, joined: [String]?, rung: [String]?,
                     me: String) -> String? {
        guard let joined, !me.isEmpty, stored != "ongoing", stored != "ringing" else { return stored }
        if callerUid == me { return joined.contains(where: { $0 != me }) ? "answered" : "missed" }
        if joined.contains(me) { return "answered" }
        if joined.count >= listCap { return stored }
        if let rung, rung.count < listCap, !rung.contains(me) { return notJoined }
        return "missed"
    }
}

/// The people on a multi-person call, read from groupCalls/{roomId} (kind == "adhoc").
struct AdhocCallInfo: Hashable {
    let roomId: String
    let members: [String]            // everyone invited, starter included
    let names: [String: String]
    let photos: [String: String]
    let joined: [String]             // everyone who actually connected
    let startedBy: String
    let video: Bool
    let active: Bool
    let startedAt: Date
    let endedAt: Date?

    func name(_ uid: String) -> String { names[uid] ?? "Unknown" }
    func photo(_ uid: String) -> String? { photos[uid].flatMap { $0.isEmpty ? nil : $0 } }
    func others(_ me: String) -> [String] { members.filter { $0 != me } }
    func joinedOthers(_ me: String) -> [String] { joined.filter { $0 != me && members.contains($0) } }
    /// Who the row is named after: the people who joined, or everyone invited when nobody did.
    func titleUids(_ me: String) -> [String] {
        let j = joinedOthers(me)
        return j.isEmpty ? others(me) : j
    }

    init?(id: String, data: [String: Any]) {
        guard data["kind"] as? String == "adhoc" else { return nil }
        roomId = id
        members = data["members"] as? [String] ?? []
        names = data["names"] as? [String: String] ?? [:]
        photos = data["photos"] as? [String: String] ?? [:]
        joined = data["joined"] as? [String] ?? []
        startedBy = data["startedBy"] as? String ?? ""
        video = data["video"] as? Bool ?? false
        active = data["active"] as? Bool ?? false
        startedAt = (data["startedAt"] as? Timestamp)?.dateValue() ?? Date(timeIntervalSince1970: 0)
        endedAt = (data["endedAt"] as? Timestamp)?.dateValue()
    }

    /// The call as I saw it. Started by me and nobody else came → my unanswered outgoing call.
    /// I joined → answered. Invited and never joined → missed. While the room is still live and I
    /// have not joined it reads "ringing", which CallEntry.missed ages into a miss after 120s,
    /// the same rule the 1:1 rows use for a call nobody finalised.
    func entry(me: String, title: String) -> CallEntry {
        let outcome: String
        if startedBy == me {
            outcome = !joinedOthers(me).isEmpty ? "answered" : (active && endedAt == nil ? "ringing" : "missed")
        } else if joined.contains(me) {
            outcome = "answered"
        } else {
            outcome = active && endedAt == nil ? "ringing" : "missed"
        }
        var duration = 0
        if outcome == "answered", let end = endedAt { duration = max(0, Int(end.timeIntervalSince(startedAt))) }
        let first = titleUids(me).first ?? ""
        return CallEntry(
            id: roomId, cid: roomId,
            name: title, photoUrl: photo(first), otherUid: first,
            callerUid: startedBy, outcome: outcome, video: video,
            durationSec: duration, date: startedAt, adhoc: self)
    }
}

// Aggregates call records across all of my conversations into one history list.
// Each per-conversation query is an equality filter (type == "call"), newest 100 by createdAt
// (composite index (type, createdAt desc), see `callRows`). Sorted client-side.
@Observable
final class CallsRepository {
    static let shared = CallsRepository()
    private init() {
        // 2026-10-20 (owner): the Firestore client froze and `FirestoreHub` swapped in a fresh one. A
        // load waiting on the stuck client never ends, and `loading` would turn every later load away.
        // Its answer is retired (`generation`) and the log is read again on the fresh client.
        NotificationCenter.default.addObserver(forName: FirestoreHub.swapped, object: nil, queue: .main) { _ in
            let repo = CallsRepository.shared
            guard repo.loading else { return }
            repo.generation &+= 1
            repo.loading = false
            repo.reloadRequested = false
            Task { await repo.load(force: true) }
        }
    }

    private var db: Firestore { FirestoreHub.db }
    var calls: [CallEntry] = []
    var loading = false
    var hasLoaded = false   // false until the first load finishes -> drives the skeleton
    /// The last load failed or stalled before any history arrived. With an empty list the tab shows
    /// the failure and Try Again instead of "No Calls Yet". Cleared by the next good load.
    var loadFailed = false
    private var lastLoadedAt: Date?
    /// audit M-090, 2026-10-07: a forced load that arrived while another was running used to be
    /// dropped, so the post-call refresh could publish the row as it was BEFORE the call's final
    /// write. Now it is remembered here and the load runs once more when the current one ends.
    private var reloadRequested = false

    /// Bumped by reset(). A load that was already in flight when the account changed must NOT
    /// publish its results afterwards — it would repaint the previous account's call log for the
    /// next person, and the 30s TTL then blocked the correcting reload (audit).
    private var generation = 0

    /// One chat's call rows as last read, with the chat's `updatedAt` at that read (05-calls F3).
    struct ChatCalls {
        let updatedAtMillis: Double
        let entries: [CallEntry]
        let readAt: Date
    }
    @ObservationIgnored private var chatCache: [String: ChatCalls] = [:]
    @ObservationIgnored private var lastFullAt: Date?
    /// Release audit H10: the disk copy of `chatCache` is read once per account, on the first load.
    @ObservationIgnored private var restoredFromDisk = false
    /// When the running load began (release audit M23, see `load`).
    @ObservationIgnored private var loadStartedAt: Date?
    /// How often every chat's calls are read again, whether or not the chat moved. Was 10 minutes,
    /// which made most returns to the app a full read of the whole log (release audit H10). Rows that
    /// can still change (ringing, ongoing, the last two hours) are read on every load anyway.
    static let fullEvery: TimeInterval = 6 * 3600

    /// Perf audit 2026-11-11, S7: every return to the app read the WHOLE conversations collection
    /// again just to learn which chats had moved. The reference app's call list is a view over what
    /// it already holds, moved along by the updates that arrive; it never rereads every chat to build
    /// it. Here: the chats as last read (`convIndex`), and a return to the app asks the server only
    /// for the chats whose `updatedAt` reached the newest one seen (the chat list's own index:
    /// users array-contains + updatedAt). Chats that did not move cost nothing. The whole collection
    /// is still read on the first load of a run, on a forced load (pull to refresh, Try Again), and
    /// once per `convFullEvery`, which is what drops chats I left or deleted.
    @ObservationIgnored private var convIndex: [String: Conversation] = [:]
    @ObservationIgnored private var convIndexAt: Date?
    static let convFullEvery: TimeInterval = 30 * 60

    /// The chat's name, photo and other person, as its call rows show them.
    static func label(_ c: Conversation, me: String) -> (name: String, photo: String?, other: String) {
        if c.isGroup { return (name: c.title.isEmpty ? "Group" : c.title, photo: c.avatarUrl, other: "") }
        return (name: c.name(for: me), photo: c.photoUrl(for: me), other: c.otherUid(me))
    }

    /// A cached row with the chat's current name and photo.
    static func relabel(_ e: CallEntry, name: String, photo: String?, other: String) -> CallEntry {
        var r = CallEntry(
            id: e.id, cid: e.cid, name: name, photoUrl: photo, otherUid: other,
            callerUid: e.callerUid, outcome: e.outcome, video: e.video,
            durationSec: e.durationSec, date: e.date)
        r.groupCid = e.groupCid
        return r
    }

    /// A chat's calls are read again when the chat moved since (a new call record bumps `updatedAt`),
    /// when one of its calls may still close (ringing / ongoing: the close does not bump the chat),
    /// or when it had a call in the last two hours (the server closes a record late, after a sweep).
    static func needsRead(_ hit: ChatCalls, updatedAtMillis: Double) -> Bool {
        if updatedAtMillis != hit.updatedAtMillis { return true }
        let recent = Date().addingTimeInterval(-2 * 3600)
        return hit.entries.contains { $0.outcome == "ongoing" || $0.outcome == "ringing" || $0.date > recent }
    }

    /// Sign-out/delete: drop the previous account's call log.
    func reset() {
        generation &+= 1
        chatCache = [:]
        lastFullAt = nil
        convIndex = [:]
        convIndexAt = nil
        restoredFromDisk = false
        CallLogDiskCache.remove()   // H10: the disk copy is the previous account's too
        calls = []
        hasLoaded = false
        loadFailed = false
        loading = false
        reloadRequested = false
        lastLoadedAt = nil
        HiddenCalls.clear()   // the Calls tab's own hidden set is account-scoped too
    }

    // force: true bypasses the 30s TTL (pull-to-refresh). Normal tab-switch passes false so we
    // don't re-fire N concurrent Firestore queries every time the Calls tab becomes visible.
    func load(force: Bool = false) async {
        if !force, hasLoaded, let last = lastLoadedAt, Date().timeIntervalSince(last) < 30 { return }
        // Atomically claim the load so two concurrent calls can't both fan out N queries.
        let proceed = await MainActor.run { () -> Bool in
            if loading {
                // Release audit M23: the safety net below no longer clears `loading`, so a load
                // still running after 30 s counts as stuck, and a forced one (Try Again, pull to
                // refresh) retires it (`generation`) and reads again instead of waiting on it.
                if force, let started = loadStartedAt, Date().timeIntervalSince(started) > 30 {
                    generation &+= 1
                } else {
                    if force { reloadRequested = true }   // audit M-090: run again after, never drop it
                    return false
                }
            }
            loading = true
            loadStartedAt = Date()
            return true
        }
        guard proceed else { return }
        guard let me = Auth.auth().currentUser?.uid else { await MainActor.run { loading = false; hasLoaded = true }; return }
        let myGeneration = await MainActor.run { generation }   // see `generation`
        let database = db

        // Multi-person calls I was part of, read alongside the chats. `members` array-contains is the
        // automatic single-field index; kind is filtered client-side so no composite index is needed.
        async let adhocSnap = database.collection("groupCalls")
            .whereField("members", arrayContains: me).getDocuments()

        // Safety net: never leave the shimmer skeleton up forever if a query stalls on bad network.
        // Release audit M23: it only changes what the tab shows. `loading` stays true, because this
        // load is still running and will publish when its reads land; clearing it let the next tab
        // switch start a second full read alongside. It also leaves a newer account's list alone.
        Task { try? await Task.sleep(nanoseconds: 8_000_000_000)
            await MainActor.run {
                guard self.generation == myGeneration, !self.hasLoaded else { return }
                self.hasLoaded = true; self.loadFailed = true
            } }

        // audit M-090, 2026-10-07: a thrown query is NOT an empty history. `try?` made the two the
        // same, so a weak network published "No calls", zeroed the badge, and the 30 s TTL then
        // protected the empty list. On a failure the list on screen stays as it was.
        // S7: only the chats that moved, when the known set is recent enough to build on.
        let (known, knownAt) = await MainActor.run { (self.convIndex, self.convIndexAt) }
        let mine = database.collection("conversations").whereField("users", arrayContains: me)
        var convDocs: [QueryDocumentSnapshot]?
        var incremental = false
        if !force, let knownAt, !known.isEmpty, Date().timeIntervalSince(knownAt) < Self.convFullEvery {
            // From two minutes before the newest `updatedAt` seen: a few chats come back again, which
            // is cheaper than missing one whose time was a local estimate or written in the same moment.
            let newest = known.values.map(\.updatedAtMillis).max() ?? 0
            let since = Timestamp(date: Date(timeIntervalSince1970: max(0, newest - 120_000) / 1000))
            if let delta = try? await mine.whereField("updatedAt", isGreaterThanOrEqualTo: since)
                .order(by: "updatedAt", descending: true).getDocuments() {
                convDocs = delta.documents
                incremental = true
            }
        }
        if convDocs == nil { convDocs = try? await mine.getDocuments().documents }
        guard let convDocs else {
            let again = await MainActor.run { () -> Bool in
                guard self.generation == myGeneration else { return false }
                self.loading = false; self.hasLoaded = true; self.loadFailed = true
                defer { self.reloadRequested = false }
                return self.reloadRequested
            }
            if again { await load(force: true) }
            return
        }
        var index = incremental ? known : [:]
        for d in convDocs { index[d.documentID] = Conversation(id: d.documentID, data: d.data(with: .estimate)) }
        let newIndex = index, indexWasFull = !incremental
        let convs = Array(index.values)
            // A silently blocked contact's activity is hidden everywhere else — frozen previews, no
            // unread badges, no reordering — but their timed-out call still wrote a shared record,
            // so the Calls tab showed "Missed call" and badged it red (audit).
            .filter { !$0.isBlockedByMe(me) }
            // 2026-09-24 fix-all #97: groups carry call records (GroupCallService.writeRecord).
            // Owner 2026-10-20: they are listed too, as the GROUP (its photo and name), and a tap
            // calls the group again, never one member.

        // Fetch every chat's call records CONCURRENTLY (was sequential = N round-trips in
        // series). Each task builds its own CallEntry list off-main; results merged after.
        var all: [CallEntry] = []
        // audit M-090: the chats whose query failed keep the rows already on screen (below).
        var failedCids: Set<String> = []
        // Full audit 05-calls F3 (2026-10-23): every foreground re-downloaded every call row of every
        // chat. Now a chat is read again only when it can have changed (see `needsRead`); the rest
        // reuse what the last read of that chat found. Every `fullEvery` the whole log is read anyway.
        // Release audit H10: the per-chat cache now also lives on disk (`CallLogDiskCache`), so a cold
        // launch reads only the chats that moved instead of every call row the account ever had.
        let needDisk = await MainActor.run { !self.restoredFromDisk && self.chatCache.isEmpty }
        let stored = needDisk ? CallLogDiskCache.read(uid: me) : nil
        let (cache, fullDue) = await MainActor.run { () -> ([String: ChatCalls], Bool) in
            if self.generation == myGeneration, !self.restoredFromDisk {
                self.restoredFromDisk = true
                if let stored, self.chatCache.isEmpty {
                    self.chatCache = stored.chats
                    self.lastFullAt = stored.lastFullAt
                }
            }
            return (self.chatCache, self.lastFullAt.map { Date().timeIntervalSince($0) > Self.fullEvery } ?? true)
        }
        var reused: [String: ChatCalls] = [:]
        var toRead: [Conversation] = []
        for c in convs {
            if !fullDue, let hit = cache[c.id], !Self.needsRead(hit, updatedAtMillis: c.updatedAtMillis) {
                // The rows keep the chat's current name and photo, not the ones from the last read.
                let label = Self.label(c, me: me)
                let rows = hit.entries.map {
                    Self.relabel($0, name: label.name, photo: label.photo, other: label.other)
                }
                reused[c.id] = ChatCalls(updatedAtMillis: hit.updatedAtMillis, entries: rows, readAt: hit.readAt)
                all.append(contentsOf: rows)
            } else {
                toRead.append(c)
            }
        }
        var freshCache: [String: ChatCalls] = reused
        await withTaskGroup(of: (String, Double, [CallEntry]?).self) { group in
            for c in toRead {
                group.addTask {
                    let group = c.isGroup
                    let label = Self.label(c, me: me)
                    let other = label.other, name = label.name, photo = label.photo
                    guard let snap = try? await Self.callRows(database.collection("conversations").document(c.id))
                    else { return (c.id, c.updatedAtMillis, nil) }
                    return (c.id, c.updatedAtMillis,
                            Self.entries(snap.documents, cid: c.id, name: name, photo: photo, other: other,
                                         group: group))
                }
            }
            for await (cid, updated, chunk) in group {
                if let chunk {
                    all.append(contentsOf: chunk)
                    freshCache[cid] = ChatCalls(updatedAtMillis: updated, entries: chunk, readAt: Date())
                } else {
                    failedCids.insert(cid)
                }
            }
        }
        let newCache = freshCache, wasFull = fullDue
        let adhocResult = try? await adhocSnap
        let adhocInfos = (adhocResult?.documents ?? [])
            .compactMap { AdhocCallInfo(id: $0.documentID, data: $0.data(with: .estimate)) }
        // The title comes from GroupCallService, which lives on the main actor.
        let adhocEntries = await MainActor.run {
            adhocInfos.map { info in
                info.entry(me: me, title: GroupCallService.title(for: info.titleUids(me).map { info.name($0) }))
            }
        }
        all.append(contentsOf: adhocEntries)
        let loaded = all, failed = failedCids, adhocFailed = adhocResult == nil
        let again = await MainActor.run { () -> Bool in
            // The account changed while this was in flight → drop the results on the floor.
            guard self.generation == myGeneration else { return false }
            var merged = loaded
            // audit M-090: what could not be read this time stays as it was, instead of vanishing.
            if !failed.isEmpty { merged += self.calls.filter { $0.adhoc == nil && failed.contains($0.cid) } }
            if adhocFailed { merged += self.calls.filter { $0.adhoc != nil } }
            // Locally deleted entries stay gone, and so does everything up to Clear Chat History (K-51).
            merged.removeAll { HiddenCalls.isHidden($0.id) || CallsCleared.covers($0.date) }
            merged.sort { $0.date > $1.date }
            self.calls = merged; self.loading = false; self.hasLoaded = true; self.loadFailed = false
            self.chatCache = newCache   // chats gone from my list drop out with it
            self.convIndex = newIndex   // S7
            if indexWasFull { self.convIndexAt = Date() }
            // A partial read is not a fresh list: leave the TTL open so the next visit tries again.
            if failed.isEmpty, !adhocFailed {
                self.lastLoadedAt = Date()
                if wasFull { self.lastFullAt = Date() }
            }
            CallLogDiskCache.write(uid: me, chats: newCache, lastFullAt: self.lastFullAt)   // H10
            defer { self.reloadRequested = false }
            return self.reloadRequested
        }
        if again { await load(force: true) }
    }

    /// The newest call rows of one chat (audit H10 check). Every call row a chat ever had was read
    /// whenever the chat moved. Newest first and capped, which needs the (type, createdAt desc)
    /// index in firestore.indexes.json; until that index is live the server refuses the ordered
    /// query, and the old unordered read is used instead, so nothing breaks before the deploy.
    private static let callRowsLimit = 100
    private static func callRows(_ conv: DocumentReference) async throws -> QuerySnapshot {
        let base = conv.collection("messages").whereField("type", isEqualTo: "call")
        do {
            return try await HistoryCut.bound(base.order(by: "createdAt", descending: true), cid: conv.documentID)
                .limit(to: callRowsLimit).getDocuments()
        } catch let e as NSError where e.domain == FirestoreErrorDomain
                                    && e.code == FirestoreErrorCode.failedPrecondition.rawValue {
            return try await base.getDocuments()
        }
    }

    /// One chat's call rows as history entries (shared by the full load and the post-call refresh).
    private static func entries(_ docs: [QueryDocumentSnapshot], cid: String,
                                name: String, photo: String?, other: String,
                                group: Bool = false) -> [CallEntry] {
        let me = Auth.auth().currentUser?.uid ?? ""
        return docs.map { d in
            let data = d.data()
            let ts = data["createdAt"] as? Timestamp
            let caller = data["callerUid"] as? String ?? ""
            // A group chat's call reads as I saw it (`GroupCallOutcome`); a 1:1 record never carries
            // `joinedUids`, so it is untouched.
            let stored = data["callOutcome"] as? String ?? "answered"
            let outcome = group
                ? (GroupCallOutcome.mine(stored: stored, callerUid: caller,
                                         joined: data["joinedUids"] as? [String],
                                         rung: data["rungUids"] as? [String], me: me) ?? stored)
                : stored
            var e = CallEntry(
                id: d.documentID, cid: cid,
                name: name, photoUrl: photo, otherUid: other,
                callerUid: caller,
                outcome: outcome,
                video: data["callVideo"] as? Bool ?? false,
                // 5-5: a call I was never in has no length for me.
                durationSec: outcome == GroupCallOutcome.notJoined
                    ? 0 : (data["callDuration"] as? NSNumber)?.intValue ?? 0,
                date: ts?.dateValue() ?? Date(timeIntervalSince1970: 0))
            if group { e.groupCid = cid }
            return e
        }
    }

    /// audit M-150, 2026-10-07: the end of a 1:1 call. Every call end ran a FULL load, one query per
    /// chat downloading every call row ever made, when only this one chat's rows can have changed.
    /// Now just that chat is re-read and swapped in. Falls back to the full load when the list has
    /// no row for this chat yet (its name and photo come from there), or a load is already running
    /// (the forced load then queues a re-run, see `reloadRequested`).
    func refreshAfterCall(cid: String) async {
        let known: CallEntry? = await MainActor.run {
            (hasLoaded && !loading) ? calls.first(where: { $0.cid == cid && $0.adhoc == nil }) : nil
        }
        guard let known else { await load(force: true); return }
        let myGeneration = await MainActor.run { generation }
        guard let snap = try? await Self.callRows(db.collection("conversations").document(cid)) else { return }
        // A group's rows stay group rows (audit 2026-10-23: group calls refresh through here too).
        let fresh = Self.entries(snap.documents, cid: cid, name: known.name,
                                 photo: known.photoUrl, other: known.otherUid,
                                 group: known.groupCid != nil)
        await MainActor.run {
            guard self.generation == myGeneration else { return }
            // A full load started meanwhile will publish this chat too, after it ends.
            guard !self.loading else { self.reloadRequested = true; return }
            // Full audit 05-calls F5: HiddenCalls is a plain Set a swipe-delete changes on main; this
            // runs from ChatService.recordCall off main, so it is read here, on main, not before.
            let shown = fresh.filter { !HiddenCalls.isHidden($0.id) && !CallsCleared.covers($0.date) }
            var merged = self.calls.filter { !($0.cid == cid && $0.adhoc == nil) } + shown
            merged.sort { $0.date > $1.date }
            self.calls = merged
        }
    }

    // DELETING A CALL IS LOCAL-ONLY (audit). A call entry IS the shared
    // conversations/<cid>/messages/call_<id> doc — it is also the other person's history row and the
    // call bubble in both threads. Deleting the doc from a swipe (no confirmation) destroyed THEIR
    // record too, or, if the rules refuse a delete of a doc the other side authored, did nothing at
    // all and the row came straight back on the next load. Every standard messenger hides call-log
    // entries per user, which is what HiddenMessages already does for messages.
    // A multi-person row's id is its room id, so the same hide covers those too.
    func delete(_ entry: CallEntry) async {
        await MainActor.run {
            // Owner audit 2026-10-06 #37: HiddenCalls, not HiddenMessages, so the chat bubble stays.
            HiddenCalls.hide(entry.id)
            calls.removeAll { $0.id == entry.id }
        }
    }

    func delete(ids: Set<String>) async {
        await MainActor.run {
            for id in ids { HiddenCalls.hide(id) }
            calls.removeAll { ids.contains($0.id) }
        }
    }
}

/// Release audit H10: `CallsRepository.chatCache` kept on disk, one file for the signed-in account.
/// Without it every cold launch read every call row of every chat. Anything unexpected (no file, a
/// half-written one, another account's, an older format) reads as "no cache" and the load simply
/// reads every chat, as it always did. Only 1:1 and group chat rows live here; multi-person rows are
/// read fresh on every load.
enum CallLogDiskCache {
    private static let version = 1
    private static let io = DispatchQueue(label: "fariin.calls.cache", qos: .utility)

    private struct Row: Codable {
        let id, cid, name, otherUid, callerUid, outcome: String
        let photoUrl: String?
        let video: Bool
        let durationSec: Int
        let date: Date
        let groupCid: String?
    }
    private struct Chat: Codable {
        let updatedAtMillis: Double
        let readAt: Date
        let rows: [Row]
    }
    struct Stored {
        let chats: [String: CallsRepository.ChatCalls]
        let lastFullAt: Date?
    }
    private struct File: Codable {
        let version: Int
        let uid: String
        let lastFullAt: Date?
        let chats: [String: Chat]
    }

    /// Application Support, like the chat list's disk cache: Caches can be evicted under pressure.
    private static var fileURL: URL? {
        (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                      appropriateFor: nil, create: true))?
            .appendingPathComponent("callslog.json")
    }

    /// Synchronous; called from `CallsRepository.load`, off the main thread (a nonisolated async func).
    static func read(uid: String) -> Stored? {
        guard !uid.isEmpty, let url = fileURL, let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(File.self, from: data),
              file.version == version, file.uid == uid else { return nil }
        let chats = file.chats.mapValues { chat in
            CallsRepository.ChatCalls(
                updatedAtMillis: chat.updatedAtMillis,
                entries: chat.rows.map { r in
                    var e = CallEntry(
                        id: r.id, cid: r.cid, name: r.name, photoUrl: r.photoUrl, otherUid: r.otherUid,
                        callerUid: r.callerUid, outcome: r.outcome, video: r.video,
                        durationSec: r.durationSec, date: r.date)
                    e.groupCid = r.groupCid
                    return e
                },
                readAt: chat.readAt)
        }
        return Stored(chats: chats, lastFullAt: file.lastFullAt)
    }

    static func write(uid: String, chats: [String: CallsRepository.ChatCalls], lastFullAt: Date?) {
        guard !uid.isEmpty else { return }
        io.async {
            guard let url = fileURL else { return }
            let file = File(
                version: version, uid: uid, lastFullAt: lastFullAt,
                chats: chats.mapValues { c in
                    Chat(updatedAtMillis: c.updatedAtMillis, readAt: c.readAt,
                         rows: c.entries.filter { $0.adhoc == nil }.map { e in
                             Row(id: e.id, cid: e.cid, name: e.name, otherUid: e.otherUid,
                                 callerUid: e.callerUid, outcome: e.outcome, photoUrl: e.photoUrl,
                                 video: e.video, durationSec: e.durationSec, date: e.date,
                                 groupCid: e.groupCid)
                         })
                })
            guard let data = try? JSONEncoder().encode(file) else { return }
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            // Out of iCloud and computer backups (audit H10 check): names, photos and call times of
            // this account's calls, like the other decrypted stores. An atomic write replaces the
            // file, so the flag is set again after each one.
            var marked = url
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? marked.setResourceValues(values)
        }
    }

    /// Sign-out and account delete. On the same queue as `write`, so a write queued before it
    /// cannot bring the file back afterwards.
    static func remove() {
        io.async {
            guard let url = fileURL else { return }
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// The Calls tab's own "deleted for me" set. Owner audit 2026-10-06 #37: history rows and chat call
/// bubbles used to share HiddenMessages, so deleting in one place hid the call in the other.
/// Upgrade: the first time it is read, the set is seeded from the existing HiddenMessages ids, so
/// every call row already deleted stays gone (and those bubbles stay hidden in chat, as before).
enum HiddenCalls {
    private static let key = "hiddenCalls"
    private static var cache: Set<String> = {
        let d = UserDefaults.standard
        if let stored = d.string(forKey: key) {
            return Set(stored.split(separator: " ").map(String.init))
        }
        let seed = d.string(forKey: "hiddenMessages") ?? ""
        d.set(seed, forKey: key)
        return Set(seed.split(separator: " ").map(String.init))
    }()
    static func isHidden(_ id: String) -> Bool { cache.contains(id) }
    static func hide(_ id: String) {
        guard !id.isEmpty, !cache.contains(id) else { return }
        cache.insert(id)
        UserDefaults.standard.set(cache.joined(separator: " "), forKey: key)
    }
    static func clear() {
        cache.removeAll()
        UserDefaults.standard.removeObject(forKey: key)
    }
}

/// K-51: Clear Chat History clears the call history on every device (owner). The server keeps one
/// stamp, `users/{uid}.callsClearedAt`, written by `clearCallHistory`; every phone drops call rows
/// at or before it, multi-person rows included. Kept per account on this phone so the list hides
/// them before the profile arrives. A server without the callable: this phone only, as before.
enum CallsCleared {
    private static func key(_ uid: String) -> String { "callsClearedAt.\(uid)" }

    /// This phone's own tap, before the server answers: kept in memory for this session only, so
    /// a phone clock that runs ahead never becomes a lasting stamp that hides later calls.
    private static var sessionStamp: (uid: String, ms: Double)?

    /// Milliseconds; 0 = never cleared. The server's stamp, or this session's tap while it waits.
    static var ms: Double {
        guard let uid = Auth.auth().currentUser?.uid else { return 0 }
        var stored = UserDefaults.standard.double(forKey: key(uid))
        // An older build kept this phone's clock here; one past now (plus a minute) is not a stamp.
        if stored > Date().timeIntervalSince1970 * 1000 + 60_000 { stored = 0 }
        if let s = sessionStamp, s.uid == uid { return max(stored, s.ms) }
        return stored
    }

    static func covers(_ date: Date) -> Bool {
        let stamp = ms
        return stamp > 0 && date.timeIntervalSince1970 * 1000 <= stamp
    }

    /// The server's stamp (clearCallHistory's answer or my profile's callsClearedAt). It replaces
    /// what is stored, lower or not; a stamp more than 60 s past this phone's clock is refused.
    static func record(_ stamp: Double, uid: String) {
        guard stamp > 0, uid == Auth.auth().currentUser?.uid,
              stamp <= Date().timeIntervalSince1970 * 1000 + 60_000,
              stamp != UserDefaults.standard.double(forKey: key(uid)) else { return }
        UserDefaults.standard.set(stamp, forKey: key(uid))
        Task { @MainActor in CallsRepository.shared.calls.removeAll { covers($0.date) } }
    }

    /// Clear Chat History: hide the rows here at once (this session only), then ask the server for
    /// the stamp every phone reads, and keep only that.
    static func clearEverywhere() async {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        sessionStamp = (uid, Date().timeIntervalSince1970 * 1000)
        await MainActor.run { CallsRepository.shared.calls.removeAll { covers($0.date) } }
        do {
            let res = try await Functions.functions(region: "me-central1")
                .httpsCallable("clearCallHistory").call()
            if let at = (res.data as? [String: Any])?["callsClearedAt"] as? NSNumber {
                if sessionStamp?.uid == uid { sessionStamp = nil }
                record(at.doubleValue, uid: uid)
            }
        } catch {
            debugLog("[calls] clearCallHistory failed: \(error.localizedDescription)")
        }
    }
}
