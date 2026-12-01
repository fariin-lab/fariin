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
    /// The chats counted, newest last.
    @ObservationIgnored private var watched: [String] = []
    @ObservationIgnored private var waiting: [String: DispatchWorkItem] = [:]
    /// The latest read per chat: an older answer landing late never replaces a newer one.
    @ObservationIgnored private var runs: [String: Int] = [:]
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
            waiting[old]?.cancel(); waiting[old] = nil
            runs[old] = nil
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
            GroupReplyCounts.shared.noteFiled(cid)
        }
        // A reply deleted "for me" leaves the count and the replies screen at once (2026-12-01):
        // it is not in the database's changes, so every chat still counted is read again.
        NotificationCenter.default.addObserver(forName: .hiddenMessagesChanged, object: nil, queue: .main) { _ in
            let counts = GroupReplyCounts.shared
            for cid in counts.watched { counts.noteFiled(cid) }
        }
    }

    private func noteFiled(_ cid: String) {
        guard watched.contains(cid) else { return }
        waiting[cid]?.cancel()
        let w = DispatchWorkItem { GroupReplyCounts.shared.recount(cid) }
        waiting[cid] = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    private func recount(_ cid: String, done: (() -> Void)? = nil) {
        waiting[cid]?.cancel(); waiting[cid] = nil
        guard let me = Auth.auth().currentUser?.uid else { done?(); return }
        let run = (runs[cid] ?? 0) + 1
        runs[cid] = run
        LocalMessageDB.shared.replyEdges(cid: cid, uid: me) { [weak self] edges in
            guard let self else { done?(); return }
            guard self.runs[cid] == run, self.watched.contains(cid) else { done?(); return }
            let (n, ids) = Self.tally(edges)
            let changed = self.counts[cid] != n || self.replies[cid] != ids
            self.counts[cid] = n
            self.replies[cid] = ids
            if changed {
                self.versions[cid, default: 0] &+= 1
                self.tick &+= 1
                #if DEBUG
                NSLog("REPLYCNT# %@ replies=%ld roots=%ld", cid, edges.count, n.count)
                #endif
            }
            NotificationCenter.default.post(name: Self.recounted, object: cid)
            done?()
        }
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
