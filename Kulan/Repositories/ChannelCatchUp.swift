import Foundation
import FirebaseAuth
import FirebaseFirestore

/// ⛔ A CLOSED CHANNEL'S STORE CATCHES UP IN THE BACKGROUND — owner 2026-11-17: "the owner deleted a
/// post hours ago, I open the channel and that post shows, then disappears".
///
/// The open screen syncs its channel from `lastChg` (ThreadRepository channel extension), but only
/// once it is open, so the store's file still held the deleted post and the first frame drew it.
/// The reference app keeps its local history current while the chat is closed: every channel update
/// is applied to the database as it arrives, and a gap is closed with a "difference" request from
/// the last known point, so the chat opens already right. This is that for Fariin: the channel's
/// conversation doc carries `chSeq` (the server's change counter, channelSync.js); when it is ahead
/// of the store's `lastChg`, the changes in between are read once and applied to the store, deletes
/// included, before anyone opens it. Same reads and the same apply rules as the open screen, so a
/// delete becomes a tombstone that no older copy can bring back.
///
/// Only stores that exist and are synced, and only while no screen shows the channel (an open screen
/// has its own listeners). More than one page of changes is left to the screen's "too long" path.
@MainActor
enum ChannelCatchUp {
    private static let limit = 200
    private static var running: Set<String> = []
    /// The newest `chSeq` seen per channel while a read was running: read again after it.
    private static var again: [String: Int] = [:]

    /// A channel's conversation doc arrived (`chSeq` = its change counter). Cheap when current.
    static func note(cid: String, chSeq: Int?) {
        guard let chSeq, chSeq > 0, !cid.contains("_"),
              let uid = Auth.auth().currentUser?.uid,
              ChannelHistoryStore.shared.memory(uid: uid, cid: cid) != nil
                || ChannelHistoryStore.shared.hasFile(uid: uid, cid: cid) else { return }
        if running.contains(cid) { again[cid] = max(again[cid] ?? 0, chSeq); return }
        ChannelHistoryStore.shared.open(uid: uid, cid: cid) { box in
            guard Auth.auth().currentUser?.uid == uid, !box.isHeld,
                  let from = box.history.lastChg, chSeq > from,
                  !box.history.changeRecordsMayHaveExpired(now: Date()),
                  !running.contains(cid) else { return }
            run(uid: uid, cid: cid, box: box, chSeq: chSeq)
        }
    }

    private static func run(uid: String, cid: String, box: ChannelHistoryBox<Message>, chSeq: Int) {
        running.insert(cid)
        let from = box.history.lastChg ?? 0
        let goneFrom = box.history.lastGoneChg ?? from
        let conv = FirestoreHub.db.collection("conversations").document(cid)
        Task {
            defer {
                running.remove(cid)
                if let next = again.removeValue(forKey: cid), next > (box.history.lastChg ?? 0) {
                    note(cid: cid, chSeq: next)
                }
            }
            guard let msgs = try? await conv.collection("messages")
                    .whereField("chg", isGreaterThan: from).order(by: "chg").limit(to: limit)
                    .getDocuments(source: .server),
                  let gone = try? await conv.collection("changes")
                    .whereField("chg", isGreaterThan: goneFrom).order(by: "chg").limit(to: limit)
                    .getDocuments(source: .server) else { return }
            // A page full means the gap is too long for one read: the screen re-verifies on open.
            guard msgs.documents.count < limit, gone.documents.count < limit else { return }
            let docs = msgs.documents
            let built: [(Message, Int?)] = await Task.detached(priority: .utility) {
                docs.map { d in
                    (Message(id: d.documentID, data: d.data(), cid: cid, crypto: Crypto.shared),
                     (d.get("chg") as? NSNumber)?.intValue)
                }
            }.value
            // Signed out, or the channel opened meanwhile (its own listeners apply the same changes).
            guard Auth.auth().currentUser?.uid == uid, !box.isHeld else { return }
            let now = Date()
            var forgotten: [Message] = []
            var removed = 0
            for (m, chg) in built {
                let old = box.history.posts[m.id]
                if box.history.applyChange(ChannelDoc(post: m, chg: chg), now: now) == .removed {
                    removed += 1
                    if let old { forgotten.append(old) }
                }
            }
            for d in gone.documents {
                if (d.get("clear") as? Bool) == true {
                    guard let ms = (d.get("before") as? NSNumber)?.doubleValue else { continue }
                    let cut = box.history.clearBefore(Date(timeIntervalSince1970: ms / 1000), now: now)
                    removed += cut.count
                    forgotten += cut
                    continue
                }
                guard (d.get("gone") as? Bool) == true, let mid = d.get("mid") as? String else { continue }
                let old = box.history.posts[mid]
                let chg = (d.get("chg") as? NSNumber)?.intValue ?? Int(d.documentID)
                if box.history.remove(mid, chg: chg, now: now) == .removed {
                    removed += 1
                    if let old { forgotten.append(old) }
                }
            }
            if let top = docs.compactMap({ ($0.get("chg") as? NSNumber)?.intValue }).max() {
                box.history.lastChg = max(box.history.lastChg ?? top, top)
            }
            if let top = gone.documents.compactMap({ ($0.get("chg") as? NSNumber)?.intValue ?? Int($0.documentID) }).max() {
                box.history.lastGoneChg = max(box.history.lastGoneChg ?? top, top)
            }
            box.history.syncedAt = now
            box.scheduleSave()
            for old in forgotten {
                ChatService.forgetLocalCopies(of: old, cid: cid)
                NotificationCleaner.remove(messageId: old.id)
            }
            DiagLog.add("SYNC# catchup cid=\(cid.suffix(5)) from=\(from) seq=\(chSeq) docs=\(docs.count) gone=\(gone.documents.count) removed=\(removed) lastChg=\(box.history.lastChg ?? -1)")
        }
    }
}
