import Foundation
import Observation
import FirebaseAuth

/// ⛔ HOW MANY REPLIES A GROUP MESSAGE HAS (owner 2026-12-01: "in groups we missed the message reply
/// count, and on long press see the replies"). Groups only; a channel keeps its own comments
/// (`Message.replyCount`).
///
/// The rule is the reference app's: the whole reply chain is counted once, under the message it
/// started from. A reply to a reply goes to the first message of the chain (`ReplyRef.rootId` when
/// the sender knew it, else the chain is walked up here). My own replies count. Story replies,
/// story react-bar items, notices, deleted and run-out messages do not.
///
/// Counted from the phone's own database (`LocalMessageDB`), so it works with no server change:
/// a reply counts once it is stored from the server's copy, never at the tap. The number drawn is
/// the larger of this and the server's own count (`Message.threadReplies`), which a phone that
/// joined late or was reinstalled needs.
///
/// One count per chat, read again 0.3 s after rows of that chat are written (any writer: the open
/// chat, the inbox sync, the history pull). Only the last few chats opened are kept in memory.
/// Main thread only, like `ThreadRepository`.
@Observable
final class GroupReplyCounts {
    static let shared = GroupReplyCounts()

    /// Posted on the main thread after every count of a chat, changed or not; `object` is the cid.
    /// The replies screen reads its rows again from it.
    static let recounted = Notification.Name("GroupReplyCounts.recounted")

    /// Moves whenever a watched chat's numbers change. Read through `version(_:)`, which a chat
    /// screen keys its rows on.
    private(set) var tick = 0
    /// cid -> how many times that chat's numbers changed. A chat screen keys its rows on its own
    /// chat's, so a reply landing in another watched group (the inbox sync files them too) does not
    /// make every row of the open chat build its key again.
    @ObservationIgnored private var versions: [String: Int] = [:]

    /// cid -> root message id -> replies.
    @ObservationIgnored private var counts: [String: [String: Int]] = [:]
    /// cid -> root message id -> the reply ids under it (the thread screen's rows).
    @ObservationIgnored private var replies: [String: [String: [String]]] = [:]
    /// cid -> reply id -> its edge, as last read. A write is patched in from just its rows (deep
    /// check 2026-12-01): reading every reply of a big group after each new message or receipt was
    /// a whole scan on the queue pages are read from.
    @ObservationIgnored private var edges: [String: [String: LocalMessageDB.ReplyEdge]] = [:]
    /// cid -> rows written since the last read.
    @ObservationIgnored private var pendingIds: [String: Set<String>] = [:]
    /// Chats to read whole at the next read (rows removed, or never read yet).
    @ObservationIgnored private var pendingFull: Set<String> = []
    /// The chats counted, newest last.
    @ObservationIgnored private var watched: [String] = []
    @ObservationIgnored private var waiting: [String: DispatchWorkItem] = [:]
    @ObservationIgnored private var started = false

    private static let keepChats = 6
    /// The longest reply chain walked up to its first message (a loop guard as much as a cap).
    private static let maxWalk = 32

    private init() {}

    /// Count `cid` and keep it counted (the group's chat screen, on appear).
    func watch(_ cid: String) {
        startListening()
        if let i = watched.firstIndex(of: cid) { watched.remove(at: i) }
        watched.append(cid)
        while watched.count > Self.keepChats {
            let old = watched.removeFirst()
            counts[old] = nil
            replies[old] = nil
            edges[old] = nil
            pendingIds[old] = nil
            pendingFull.remove(old)
            waiting[old]?.cancel(); waiting[old] = nil
        }
        recount(cid)
    }

    /// How many times `cid`'s numbers have changed. Reads `tick` too, so a SwiftUI body that calls
    /// it is drawn again when any watched chat moves; the value only moves for `cid`.
    func version(_ cid: String) -> Int {
        _ = tick
        return versions[cid] ?? 0
    }

    /// Replies to `messageId` as this phone counts them (0 when none, or the chat is not watched).
    func localCount(cid: String, messageId: String) -> Int {
        counts[cid]?[messageId] ?? 0
    }

    /// The number to draw for `m`: the larger of the server's count and this phone's.
    func count(cid: String, for m: Message) -> Int {
        max(m.threadReplies, localCount(cid: cid, messageId: m.id))
    }

    /// The reply ids under `root` this phone holds, as last counted.
    func replyIds(cid: String, root: String) -> [String] {
        replies[cid]?[root] ?? []
    }

    /// Count `cid` again now, then call `done` (the thread screen's first load).
    func refresh(_ cid: String, done: (() -> Void)? = nil) {
        recount(cid, done: done)
    }

    // MARK: - Counting

    private func startListening() {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(forName: LocalMessageDB.messagesFiled, object: nil, queue: .main) { note in
            guard let cid = note.object as? String else { return }
            GroupReplyCounts.shared.noteFiled(cid, ids: note.userInfo?[LocalMessageDB.filedIdsKey] as? [String])
        }
        // A reply deleted "for me" leaves the count and the replies screen at once (2026-12-01):
        // it is not in the database's changes, so every chat still counted is tallied again from
        // the edges already read.
        NotificationCenter.default.addObserver(forName: .hiddenMessagesChanged, object: nil, queue: .main) { _ in
            let counts = GroupReplyCounts.shared
            for cid in counts.watched { counts.retally(cid) }
        }
    }

    /// Rows of `cid` were written (`ids`) or removed (`ids` nil). Gathered for 0.3 s after the
    /// first one, then read once. Later writes do not restart the wait, so a busy group still
    /// sees its numbers move (before, they never did while writes came under 0.3 s apart).
    private func noteFiled(_ cid: String, ids: [String]?) {
        guard watched.contains(cid) else { return }
        if let ids, edges[cid] != nil, !pendingFull.contains(cid) {
            pendingIds[cid, default: []].formUnion(ids)
        } else {
            pendingFull.insert(cid)
            pendingIds[cid] = nil
        }
        guard waiting[cid] == nil else { return }
        let w = DispatchWorkItem { GroupReplyCounts.shared.readPending(cid) }
        waiting[cid] = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    private func readPending(_ cid: String) {
        waiting[cid] = nil
        let ids = pendingIds.removeValue(forKey: cid) ?? []
        if pendingFull.remove(cid) != nil || edges[cid] == nil {
            recount(cid)
        } else if !ids.isEmpty {
            patch(cid, ids: Array(ids))
        }
    }

    /// Read only `ids` of `cid` and patch them into the edges last read.
    private func patch(_ cid: String, ids: [String]) {
        guard let me = Auth.auth().currentUser?.uid else { return }
        LocalMessageDB.shared.replyEdges(cid: cid, uid: me, ids: ids) { [weak self] found in
            // One database queue, answers on main in the order asked: every answer is applied in
            // turn, so a patch never lands under a whole read asked before it.
            guard let self, self.watched.contains(cid) else { return }
            guard let found else { self.noteFiled(cid, ids: nil); return }   // not read: read it all later
            guard var all = self.edges[cid] else { return }
            for id in ids { all[id] = nil }
            for e in found { all[e.id] = e }
            self.edges[cid] = all
            self.apply(cid)
        }
    }

    /// Tally `cid` again from the edges already read (a hide or unhide "for me").
    private func retally(_ cid: String) {
        guard edges[cid] != nil else { noteFiled(cid, ids: nil); return }
        apply(cid)
    }

    private func recount(_ cid: String, done: (() -> Void)? = nil) {
        waiting[cid]?.cancel(); waiting[cid] = nil
        pendingIds[cid] = nil
        pendingFull.remove(cid)
        guard let me = Auth.auth().currentUser?.uid else { done?(); return }
        LocalMessageDB.shared.replyEdges(cid: cid, uid: me) { [weak self] found in
            guard let self else { done?(); return }
            guard self.watched.contains(cid) else { done?(); return }
            // Not read (database closed in the background): keep the last count, and read the
            // whole chat at the next write instead of patching edges that missed rows.
            guard let found else { self.pendingFull.insert(cid); done?(); return }
            var all: [String: LocalMessageDB.ReplyEdge] = [:]
            all.reserveCapacity(found.count)
            for e in found { all[e.id] = e }
            self.edges[cid] = all
            self.apply(cid)
            done?()
        }
    }

    /// Count `cid` from its edges; the screens hear of it.
    private func apply(_ cid: String) {
        guard let all = edges[cid] else { return }
        // By id, so the same edges always give the same lists (a dictionary's order moves, and a
        // moved list would count as a change and rebuild every row's key).
        let (n, ids) = Self.tally(all.values.sorted { $0.id < $1.id })
        let changed = counts[cid] != n || replies[cid] != ids
        counts[cid] = n
        replies[cid] = ids
        if changed {
            versions[cid, default: 0] &+= 1
            tick &+= 1
            #if DEBUG
            NSLog("REPLYCNT# %@ replies=%ld roots=%ld", cid, all.count, n.count)
            #endif
        }
        NotificationCenter.default.post(name: Self.recounted, object: cid)
    }

    /// root -> count and root -> reply ids (oldest-first order is the caller's: the thread reads
    /// the rows by time).
    private static func tally(_ edges: [LocalMessageDB.ReplyEdge]) -> ([String: Int], [String: [String]]) {
        var byId: [String: LocalMessageDB.ReplyEdge] = [:]
        byId.reserveCapacity(edges.count)
        for e in edges { byId[e.id] = e }
        var n: [String: Int] = [:]
        var ids: [String: [String]] = [:]
        for e in edges {
            // Hidden for me: not counted and not listed, but still a link of the chain above it.
            if HiddenMessages.isHidden(e.id) { continue }
            let root = rootOf(e, byId)
            guard root != e.id else { continue }
            n[root, default: 0] += 1
            ids[root, default: []].append(e.id)
        }
        return (n, ids)
    }

    /// The first message of `e`'s chain: the sender's `rootId` when there is one, else up the
    /// quotes while the quoted message is itself a stored reply.
    private static func rootOf(_ e: LocalMessageDB.ReplyEdge, _ byId: [String: LocalMessageDB.ReplyEdge]) -> String {
        if let r = e.root { return r }
        var cur = e.parent
        var seen: Set<String> = [e.id]
        var steps = 0
        while let up = byId[cur], steps < maxWalk, !seen.contains(cur) {
            seen.insert(cur)
            if let r = up.root { return r }
            cur = up.parent
            steps += 1
        }
        return cur
    }
}
