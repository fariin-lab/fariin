import Foundation
import CoreGraphics
import FirebaseFirestore

// ADDED's read mark (newsfeed SPEC 4.4, 6.2, 6.3; stage 2). One document per account,
// `users/{uid}/news/added {pk, at, updatedAt, v: 1}`, shared by every device: it only moves
// forward (the rule refuses an equal or older pk), a write goes out at most every 5 s while
// reading, and at once when News leaves the screen or the app goes to the background.
//
// The maths is pure (`NewsReadMarkMath`, `NewsMarkQueue`) so the unit tests drive it without
// Firebase; `NewsReadMarkDoc` is the only code that touches the document.

/// What the "N new" pill shows in ADDED (SPEC 6.3).
enum NewsAddedPill: Equatable {
    case hidden
    /// More posts than the window holds wait above: "New posts" with an up arrow, no count.
    case newPosts
    /// "N new": unread rows above the first visible row.
    case count(Int)
}

/// What the store does when the listener's first server answer arrives (SPEC 6.2 [M18], 4.4).
struct NewsMarkArrival: Equatable {
    /// The mark to show from now on (forward only; nil = no mark anywhere).
    var readMark: NewsPosition?
    /// This phone's mark is ahead of the server's (a write that never went out): send it once.
    var resend = false
    /// The window was built around another mark, or does not hold the mark: load a new window
    /// around it (only when the list has not been scrolled; otherwise just keep the new mark).
    var reload = false
}

enum NewsReadMarkMath {
    /// One write at most this often while reading (v2: 5 s, cheaper than the reference's 2 s).
    static let writeDelay: TimeInterval = 5.0
    /// Page sizes around the mark (the reference app's numbers).
    static let aroundNewer = 50
    static let aroundOlder = 50
    /// A row counts as read only when its whole frame is inside the viewport, give or take this.
    static let visibleSlack: CGFloat = 0.5
    /// On a cold open the first window waits this long for the server's mark before loading from
    /// the newest (then reloads around the mark if one arrives later and nothing was scrolled).
    static let coldWait: TimeInterval = 2.0

    /// The same id characters the rule accepts (`^[0-9]{13}![A-Za-z0-9_-]{1,128}![A-Za-z0-9_-]{1,128}$`):
    /// a post whose ids fall outside them is still marked on this phone, never sent.
    static func writable(_ p: NewsPosition) -> Bool {
        guard p.ms >= 0, p.ms <= 9_999_999_999_999 else { return false }
        func ok(_ s: String) -> Bool {
            guard !s.isEmpty, s.utf8.count <= 128 else { return false }
            return s.utf8.allSatisfy { c in
                (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x2D
            }
        }
        return ok(p.cid) && ok(p.mid)
    }

    /// The smallest position after `p`: an `.older` page from it holds `p` itself (the inclusive
    /// half of the window around the mark). `"\0"` sorts below every id character, so no real pk
    /// lies between the two. Never written anywhere.
    static func successor(_ p: NewsPosition) -> NewsPosition {
        NewsPosition(ms: p.ms, cid: p.cid, mid: p.mid + "\u{0}")
    }

    static func isForward(_ new: NewsPosition, over cur: NewsPosition?) -> Bool {
        cur.map { $0 < new } ?? true
    }

    /// The opening row: nil = open at the top (no mark [m3], or nothing unread in the window);
    /// else the index of the OLDEST unread row (the last entry newer than the window's mark).
    static func firstUnreadIndex(entries: [NewsPost], windowReadMark: NewsPosition?, readMark: NewsPosition?) -> Int? {
        guard readMark != nil, let w = windowReadMark else { return nil }
        let n = entries.prefix(while: { w < $0.pos }).count
        return n > 0 ? n - 1 : nil
    }

    /// Unread rows above `index` (rows before it in the newest-first list), against the LIVE mark.
    static func unreadAbove(entries: [NewsPost], index: Int, readMark: NewsPosition?) -> Int {
        guard let m = readMark, index > 0 else { return 0 }
        return entries.prefix(min(index, entries.count)).prefix(while: { m < $0.pos }).count
    }

    /// The pill: "New posts" while more lie above the window; else the unread count above the first
    /// visible row; hidden at 0 (and when the list does not know its first row yet).
    static func pill(entries: [NewsPost], readMark: NewsPosition?, hasNewer: Bool, firstVisibleIndex: Int?) -> NewsAddedPill {
        if hasNewer { return .newPosts }
        guard let i = firstVisibleIndex else { return .hidden }
        let n = unreadAbove(entries: entries, index: i, readMark: readMark)
        return n > 0 ? .count(n) : .hidden
    }

    /// The newest row whose whole frame lies inside the viewport (+-0.5 pt), nil when none does.
    static func newestFullyVisible(rows: [NewsVisibleRow], viewport: CGRect) -> NewsPosition? {
        guard !viewport.isEmpty else { return nil }
        let box = viewport.insetBy(dx: -visibleSlack, dy: -visibleSlack)
        var best: NewsPosition? = nil
        for r in rows where r.frame.height > 0 && r.frame.minY >= box.minY && r.frame.maxY <= box.maxY {
            if best.map({ $0 < r.post.pos }) ?? true { best = r.post.pos }
        }
        return best
    }

    /// The window holds the mark: it lies between the window's oldest and newest rows.
    static func windowContains(_ entries: [NewsPost], _ mark: NewsPosition) -> Bool {
        guard let first = entries.first, let last = entries.last else { return false }
        return !(mark < last.pos) && !(first.pos < mark)
    }

    /// The unread dot after "Added": something newer than the mark exists. Before any mark source
    /// has answered nothing shows (no flash of a dot that then goes).
    static func hasUnread(newest: NewsPosition?, readMark: NewsPosition?, markKnown: Bool) -> Bool {
        guard markKnown, let newest else { return false }
        return isForward(newest, over: readMark)
    }

    /// The listener's first server answer (SPEC 6.2 [M18], 4.4 "resend on start").
    /// - server: the document's mark (nil = no document)
    /// - local: this phone's mark (the disk copy's, or one made since)
    /// - windowMark: the mark the window on screen was built around (nil = built from the newest)
    static func firstArrival(server: NewsPosition?, local: NewsPosition?, entries: [NewsPost],
                             windowMark: NewsPosition?) -> NewsMarkArrival {
        var out = NewsMarkArrival(readMark: local)
        if let s = server, isForward(s, over: local) { out.readMark = s }
        if let l = local, server.map({ $0 < l }) ?? true { out.resend = true }
        guard let s = server, !entries.isEmpty else { return out }
        // Only a server mark AHEAD of what the window was built from moves the list; a phone that
        // is ahead keeps its window (it is the newer truth, and it is being sent).
        let phoneAhead = local.map { s < $0 } ?? false
        let ahead = isForward(s, over: windowMark) && isForward(s, over: local)
        let outside = !windowContains(entries, s) && !phoneAhead
        out.reload = ahead || outside
        return out
    }
}

/// The one-shot write timer and the forward-only bookkeeping (SPEC 4.4): a write is skipped when
/// its pk is not past the last acknowledged one (no equal-pk loop); one write in flight at a time.
struct NewsMarkQueue: Equatable {
    /// The newest pk the server is known to hold.
    private(set) var acked: String?
    /// The newest pk marked on this phone and not acknowledged yet.
    private(set) var pending: String?
    /// The pk travelling now.
    private(set) var inFlight: String?
    /// A flush came while a write travelled: send again when it lands.
    private(set) var again = false
    /// When the one-shot timer fires (nil = no timer).
    private(set) var dueAt: Date?

    /// A forward mark. Returns true when it is pending now (and arms the timer if none runs).
    @discardableResult
    mutating func mark(_ pk: String, now: Date) -> Bool {
        if let a = acked, pk <= a { return false }
        if let p = pending, pk <= p { return false }
        pending = pk
        if dueAt == nil { dueAt = now.addingTimeInterval(NewsReadMarkMath.writeDelay) }
        return true
    }

    /// The timer fired (or `force`: leaving the screen / background / menu): the pk to send, or nil
    /// (nothing new, not due yet, or a write already travelling).
    mutating func take(now: Date, force: Bool) -> String? {
        if !force, let d = dueAt, now < d { return nil }
        if inFlight != nil {
            if pending != nil { again = true }
            return nil
        }
        dueAt = nil
        guard let p = pending else { return nil }
        if let a = acked, p <= a {
            pending = nil
            return nil
        }
        inFlight = p
        return p
    }

    /// The server took `pk`.
    mutating func sent(_ pk: String) {
        if inFlight == pk { inFlight = nil }
        acked = max(acked ?? pk, pk)
        if let p = pending, let a = acked, p <= a { pending = nil }
    }

    /// The write failed. `refused` (permission-denied: the rule saw a pk at or past this one, or
    /// the gate is off there): that pk is dropped, never retried. Any other failure keeps it for the
    /// next mark or flush; nothing retries on a timer. (Offline is NOT a failure: `setData` waits
    /// for the server, so the write stays in flight and the SDK sends it when the network is back;
    /// do not add a retry timer for it.)
    mutating func failed(_ pk: String, refused: Bool) {
        if inFlight == pk { inFlight = nil }
        if refused, let p = pending, p <= pk { pending = nil }
    }

    /// The document holds `pk` (listener or re-read).
    mutating func serverSays(_ pk: String?) {
        guard let pk else { return }
        acked = max(acked ?? pk, pk)
        if let p = pending, p <= pk { pending = nil }
    }

    /// Whether a send waits for the travelling one (cleared by the caller's flush).
    mutating func takeAgain() -> Bool {
        let a = again
        again = false
        return a
    }
}

/// The document itself.
enum NewsReadMarkDoc {
    enum WriteResult: Equatable { case ok, refused, failed }
    /// Why the listener stopped: `refused` = permission-denied (rule not deployed, or the gate is
    /// off on the server); `broken` = anything else (unavailable, resource-exhausted, ...), which
    /// passes.
    enum ListenFailure: Equatable { case refused, broken }

    static func ref(uid: String) -> DocumentReference {
        FirestoreHub.db.collection("users").document(uid).collection("news").document("added")
    }

    /// The mark a document holds; nil when it has none or a malformed one.
    static func parse(_ data: [String: Any]?) -> NewsPosition? {
        guard let pk = data?["pk"] as? String, pk.utf8.count <= 300 else { return nil }
        return NewsPosition(pk: pk)
    }

    /// Changes from every device. `onChange(pk, fromCache, failure)`, on the main queue.
    static func listen(uid: String, onChange: @escaping (String?, Bool, ListenFailure?) -> Void) -> ListenerRegistration {
        ref(uid: uid).addSnapshotListener { snap, error in
            if let e = error as NSError? {
                let denied = e.domain == FirestoreErrorDomain && e.code == FirestoreErrorCode.permissionDenied.rawValue
                onChange(nil, false, denied ? .refused : .broken)
                return
            }
            if snap == nil {
                onChange(nil, false, .broken)
                return
            }
            // This phone's own write echoed before the server took it: not news from the server
            // (the write's own answer says whether it landed).
            if snap?.metadata.hasPendingWrites == true { return }
            let pk = NewsReadMarkDoc.parse(snap?.data())?.pk
            onChange(pk, snap?.metadata.isFromCache ?? false, nil)
        }
    }

    /// `{pk, at, updatedAt, v: 1}` merged into the document (the rule ties `at` to the pk's ms and
    /// `updatedAt` to the request time).
    static func write(uid: String, pos: NewsPosition) async -> WriteResult {
        let data: [String: Any] = [
            "pk": pos.pk,
            "at": NewsTime.timestamp(ms: pos.ms),
            "updatedAt": FieldValue.serverTimestamp(),
            "v": 1,
        ]
        do {
            try await ref(uid: uid).setData(data, merge: true)
            return .ok
        } catch {
            let e = error as NSError
            if e.domain == FirestoreErrorDomain && e.code == FirestoreErrorCode.permissionDenied.rawValue { return .refused }
            return .failed
        }
    }

    /// One read from the server (after a refused write). `.some(nil)` = no document; nil = failed.
    static func read(uid: String) async -> NewsPosition?? {
        do {
            let snap = try await ref(uid: uid).getDocument(source: .server)
            return .some(snap.exists ? parse(snap.data()) : nil)
        } catch {
            return nil
        }
    }
}
