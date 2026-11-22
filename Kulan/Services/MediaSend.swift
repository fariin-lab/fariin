import Foundation

/// The in-flight media sends, held so Cancel can actually CANCEL.
///
/// "Cancel Sending" used to call `repo.removePending` and nothing else: the bubble disappeared and
/// the upload Task kept running to the end, wrote the message document, and the photos appeared in
/// the chat a minute later anyway (owner 2026-08-05, on device). Nothing held the Task, so nothing
/// could stop it. This holds it.
///
/// Two levels, matching the two cancels the album bubble offers:
///  • the WHOLE message (`cancel`): the send task and every item upload under it are cancelled;
///    the storage tasks abort mid-flight (uploadEncrypted's cancellation handler calls
///    `StorageUploadTask.cancel()`), the send throws before its batch commit, and the caller
///    removes the bubble instead of marking it failed.
///  • ONE album item (`cancelItem`, the X on a tile): that item's upload aborts and the send loop
///    SKIPS it — the album ships without it, everything else unharmed. Keys are "clientId#index",
///    the same keys the per-item progress rings read.
///
/// ObservableObject so the album tiles can watch `cancelledItems` and dim an X'd tile the moment
/// it is cancelled, without waiting on the send loop to notice.
@MainActor
final class MediaSend: ObservableObject {
    static let shared = MediaSend()
    private init() {}

    private var sendTasks: [String: Task<Void, Error>] = [:]
    private var itemTasks: [String: Task<String, Error>] = [:]
    private var cancelledSends: Set<String> = []
    /// clientId → the message document this send has ALREADY committed, if it got that far.
    ///
    /// ⛔ THE REASON CANCEL LOOKED LIKE IT DID NOTHING. The note at the top of this file says the
    /// send "throws before its batch commit", and that stopped being true: the media paths now
    /// commit the message FIRST and upload the bytes afterwards, deliberately, so the recipient
    /// sees the bubble immediately ("NOW the bytes. Everything above is already on the recipient's
    /// screen"). Cancelling therefore stopped the transfer and removed the LOCAL optimistic row,
    /// while the committed document stayed behind with `uploading: true` and no url — a bubble
    /// spinning for ever on both phones. His screenshot, two "Video" rows left doing exactly that.
    ///
    /// The document id is a Firestore auto-id, so the cancel site cannot work it out from the
    /// clientId; the send has to say. Recorded at the commit, read by the cancel, dropped in
    /// `finish` with everything else filed under this send.
    private var announcedIds: [String: String] = [:]
    @Published private(set) var cancelledItems: Set<String> = []
    /// Items whose MAIN transfer has landed. The tiles read this to drop their ring the moment
    /// their own upload is done — the message stays `.sending` until the whole batch commits, and
    /// per-message state was all a tile had, so a finished photo kept spinning while its
    /// neighbours uploaded (owner's screenshot, 2026-08-05). Worse than spinning: its BYTES were
    /// gone from UploadProgress the moment it finished, so the ring fell back to the indeterminate
    /// spinner and looked stuck on purpose.
    @Published private(set) var doneItems: Set<String> = []

    /// Pure string math — callable from the send loops without hopping to the main actor.
    nonisolated static func itemKey(_ clientId: String, _ index: Int) -> String { "\(clientId)#\(index)" }

    // MARK: whole-message

    func register(_ clientId: String, _ task: Task<Void, Error>) { sendTasks[clientId] = task }

    /// ⛔ FORWARDED BUBBLES (bug 9, 2026-11-20). The forward sheet adds every bubble at once and then
    /// sends them one at a time, so items 2..n waited with no task filed here: the stuck-send sweep
    /// called them failed, a reconnect's auto-retry sent them again, and the forward loop then sent
    /// them too (two messages). Filed here up front as in flight until the loop is done with each
    /// (`finish`). And they stay known as forwards: their bubble holds only a poster rebuilt from the
    /// cache, so a retry must never send it as a new, untagged photo (`isForward`).
    private var queuedForwards: Set<String> = []
    private var forwardIds: Set<String> = []
    func noteForwardQueued(_ clientId: String) {
        queuedForwards.insert(clientId)
        forwardIds.insert(clientId)
    }
    /// This bubble is a forward's copy (any state). Kept for the life of the process.
    func isForward(_ clientId: String) -> Bool { forwardIds.contains(clientId) }

    /// Is a send for this clientId running in THIS process right now? Asked by the stuck-send sweep,
    /// which must never delete a message whose upload is simply taking a long time. False after a
    /// relaunch by definition: the task died with the process, which is exactly the case the sweep
    /// exists to clean up.
    func isInFlight(_ clientId: String) -> Bool { sendTasks[clientId] != nil || queuedForwards.contains(clientId) }
    /// 2026-09-24 decision D17: is ANY media send running in this process? Clear Cache asks, so it
    /// leaves the staged upload files alone while one is.
    var anyInFlight: Bool { !sendTasks.isEmpty }

    /// Cancel the whole send: the outer task AND every item upload currently in flight under it.
    /// Both matter — cancelling only the outer task would leave the current item's own child task
    /// running (an unstructured Task does not inherit its awaiter's cancellation).
    func cancel(_ clientId: String) {
        cancelledSends.insert(clientId)
        // On disk too, so every send path, the queue and the next launch honour it (`SendCancel`).
        SendCancel.cancel(clientId)
        // A voice note waiting in the queue is not sent later either.
        SendQueue.remove(clientId: clientId)
        AudioRecorder.dropInFlight(clientId: clientId)
        sendTasks[clientId]?.cancel()
        for (key, t) in itemTasks where key.hasPrefix("\(clientId)#") { t.cancel() }
    }

    /// The send has committed its message document. Called at the commit, not at the end.
    func noteAnnounced(_ clientId: String, messageId: String) { announcedIds[clientId] = messageId }

    /// The document this send committed, if any — what Cancel has to delete.
    func announcedId(_ clientId: String) -> String? { announcedIds[clientId] }

    /// True when the failure the send path just caught was this user pressing Cancel — the caller
    /// then removes the bubble quietly instead of marking it failed.
    func wasCancelled(_ clientId: String) -> Bool { cancelledSends.contains(clientId) }

    /// The send finished, failed or was cleaned up: forget everything filed under its id.
    func finish(_ clientId: String) {
        sendTasks[clientId] = nil
        queuedForwards.remove(clientId)
        cancelledSends.remove(clientId)
        announcedIds[clientId] = nil
        let prefix = "\(clientId)#"
        for key in itemTasks.keys where key.hasPrefix(prefix) { itemTasks[key] = nil }
        if cancelledItems.contains(where: { $0.hasPrefix(prefix) }) {
            cancelledItems = cancelledItems.filter { !$0.hasPrefix(prefix) }
        }
        if doneItems.contains(where: { $0.hasPrefix(prefix) }) {
            doneItems = doneItems.filter { !$0.hasPrefix(prefix) }
        }
        // ⚠️ AND THE BARE ID. An album item's key is "clientId#index" and the prefix above clears
        // those; a SINGLE photo or video files its done mark under the clientId itself, with no
        // "#", so the prefix never matched it. Without this a retry of the same bubble would find
        // the previous attempt's mark still standing and hide the ring for an upload that had not
        // started.
        doneItems.remove(clientId)
    }

    // MARK: one album item

    func registerItem(_ key: String, _ task: Task<String, Error>) { itemTasks[key] = task }
    func finishItem(_ key: String) { itemTasks[key] = nil }

    /// The item's MAIN transfer succeeded (a video's poster does not count — the clip is what the
    /// ring was filling with). The send loops call this at the one moment it becomes true.
    func markItemDone(_ key: String) { doneItems.insert(key) }
    func isItemDone(_ key: String) -> Bool { doneItems.contains(key) }

    func cancelItem(_ key: String) {
        cancelledItems.insert(key)
        itemTasks[key]?.cancel()
        itemTasks[key] = nil
    }

    func isItemCancelled(_ key: String) -> Bool { cancelledItems.contains(key) }
}

/// ⛔ A CANCELLED SEND STAYS CANCELLED, on every path and after a relaunch (owner 2026-11-22: he
/// cancelled a playlist while it uploaded, the bubble went, and when the upload finished the
/// message showed up anyway as a "Document" with a spinner). Nothing held that send's task, and
/// nothing after the upload asked whether it had been cancelled.
///
/// One list, kept on disk. Every media send asks it before it writes its message, between its
/// uploads and before it attaches the media (`ChatService.stopIfCancelled`, `commitMediaMessage`,
/// `attachMedia`); so do the voice queue's drain, the launch resume of a killed upload and the
/// chat, which never draws a cancelled send's unfinished message. Each send also files the id of
/// the message it is about to write, so a message written just as Cancel was pressed is still
/// taken down, on the next launch if the app died first (`ChatService.takeDownCancelledSends`).
/// Not main-actor bound: the send paths ask it from wherever they run.
enum SendCancel {
    private struct Entry: Codable {
        var at: Double
        var cancelled = false
        var cid: String?
        var mid: String?
    }

    private static let key = "sendCancel.v1"
    private static let lock = NSLock()
    /// Kept three days: far past any send still running or any write still waiting in the queue.
    private static var entries: [String: Entry] = {
        guard let data = UserDefaults.standard.data(forKey: key),
              let saved = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [:] }
        let cutoff = Date().timeIntervalSince1970 - 3 * 86400
        return saved.filter { $0.value.at > cutoff }
    }()
    /// Files of a send that already landed. Memory only: after a relaunch no send is left to
    /// clean up after, and the message's own fields name what it got.
    private static var landedFiles: [String: [String]] = [:]

    /// Under the lock.
    private static func save() {
        if let data = try? JSONEncoder().encode(entries) { UserDefaults.standard.set(data, forKey: key) }
    }

    static func cancel(_ clientId: String) {
        lock.lock(); defer { lock.unlock() }
        var e = entries[clientId] ?? Entry(at: Date().timeIntervalSince1970)
        e.cancelled = true
        e.at = Date().timeIntervalSince1970
        entries[clientId] = e
        save()
    }

    static func isCancelled(_ clientId: String?) -> Bool {
        guard let clientId else { return false }
        lock.lock(); defer { lock.unlock() }
        return entries[clientId]?.cancelled == true
    }

    /// Every cancelled send, for the chat's filter.
    static var cancelledIds: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return Set(entries.compactMap { $0.value.cancelled ? $0.key : nil })
    }

    /// A message a cancelled send had written (the launch resume skips its upload).
    static func isCancelledMessage(_ messageId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entries.values.contains { $0.cancelled && $0.mid == messageId }
    }

    /// The send is about to write message `messageId` in `cid`.
    static func noteMessage(_ clientId: String, cid: String, messageId: String) {
        lock.lock(); defer { lock.unlock() }
        var e = entries[clientId] ?? Entry(at: Date().timeIntervalSince1970)
        e.cid = cid
        e.mid = messageId
        entries[clientId] = e
        save()
    }

    /// The message is whole and not cancelled: nothing left to take down.
    static func delivered(_ clientId: String) {
        lock.lock(); defer { lock.unlock() }
        landedFiles[clientId] = nil
        guard let e = entries[clientId], !e.cancelled else { return }
        entries[clientId] = nil
        save()
    }

    static func noteLanded(_ clientId: String, _ url: String) {
        lock.lock(); defer { lock.unlock() }
        landedFiles[clientId, default: []].append(url)
    }

    static func landed(_ clientId: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return landedFiles[clientId] ?? []
    }

    /// Messages cancelled sends had written that may still be on the server.
    static func writtenByCancelled() -> [(clientId: String, cid: String, mid: String)] {
        lock.lock(); defer { lock.unlock() }
        var out: [(clientId: String, cid: String, mid: String)] = []
        for (k, e) in entries where e.cancelled {
            if let cid = e.cid, let mid = e.mid { out.append((clientId: k, cid: cid, mid: mid)) }
        }
        return out
    }

    /// Its message was taken down. Stays cancelled.
    static func takenDown(_ clientId: String) {
        lock.lock(); defer { lock.unlock() }
        landedFiles[clientId] = nil
        guard entries[clientId]?.mid != nil else { return }
        entries[clientId]?.mid = nil
        save()
    }

    /// Sign-out: the next account starts with none.
    static func removeAll() {
        lock.lock(); defer { lock.unlock() }
        entries = [:]
        landedFiles = [:]
        UserDefaults.standard.removeObject(forKey: key)
    }
}
