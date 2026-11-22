import Foundation
import UIKit
import FirebaseAuth
import FirebaseFirestore

// Durable outgoing-TEXT queue (a durable job queue, minimal form). A text send is
// persisted to disk BEFORE the network call and removed only once it succeeds — so a message you
// composed then killed/backgrounded the app on still gets sent on the next launch, instead of
// silently vanishing with the in-memory optimistic bubble.
//
// Scope: TEXT only (the common case; media payloads are large and already have retry affordances).
// Duplicate-safe: re-driving on launch first checks Firestore for a doc with the same clientId and
// skips it if the original actually landed before the app died.
enum SendQueue {
    struct Entry: Codable {
        let clientId: String
        let cid: String
        let text: String
        let mentions: [String]
        let replyId: String?
        let replyAuthor: String?
        let replyText: String?
        let createdAt: Double
        /// ⛔ VOICE NOTES RIDE THIS QUEUE TOO NOW. It was text only, on the reasoning that "media
        /// payloads are large and already have retry affordances" — but the affordance was a red
        /// bubble you had to notice and tap, while a text message that failed on the same weak
        /// signal quietly resent itself. The one that took effort to record was the one that did not.
        ///
        /// The AUDIO ITSELF IS NOT STORED HERE. UserDefaults is no place for megabytes, and it
        /// already lives in a file — `AudioRecorder.parkInFlight` writes it and keys it by clientId,
        /// so this only has to remember that the file is waiting and what to send it as.
        var audioDuration: Double? = nil
        var audioWaveform: [Int]? = nil
        /// 2026-09-24 feature-audit: a one-time voice note stays one-time when it is re-driven.
        /// Optional so entries saved by an older build still decode (absent = an ordinary note).
        var audioViewOnce: Bool? = nil
        /// 2026-09-24 decision D-composer-2: the server refused this send (a rule said no), so no
        /// automatic path sends it again. The entry is kept only so the chat can still draw it as a
        /// failed bubble with Resend / Delete; a Resend re-adds it without this flag.
        var refused: Bool? = nil
        /// Owner, 2026-10-08: when it was refused and how many times. A refusal inside an outage
        /// (codes 7/16) is cleared once on recovery and retried; a second refusal is final.
        var refusedAt: Double? = nil
        var refusedCount: Int? = nil
        /// 2026-09-24 fix-all #220: the link card's text rides the entry, so a Retry or a re-drive
        /// after a kill sends the card again instead of bare text. Its image is not stored here; it
        /// is the composer's draft copy in DiskImageCache under `previewImageKey(clientId)`.
        var previewUrl: String? = nil
        var previewTitle: String? = nil
        var previewDesc: String? = nil
        /// My bubble style as it was when the message was written, so a retry sends the same one.
        /// nil on entries from older builds: the style is read at send time then.
        var style: BubbleStyles.Snapshot? = nil
        /// Bold spans of `text`, [location, length] (channel posts); nil = plain.
        var bold: [[Int]]? = nil
        /// Linked words of `text` (Format > Link, owner 2026-11-16); nil = none.
        var links: [TextLink]? = nil
        /// The quoted channel post's id (audit Q10: a resend killed mid-way came back without its
        /// quote, and a quote with no words as nothing). nil on entries from older builds.
        var quote: String? = nil
        /// The send effect picked by holding Send (owner 2026-11-19, `SendEffect`); nil = none.
        var fx: String? = nil
    }

    /// Where the composer parks a link card's image for this send (see `Entry.previewUrl`).
    static func previewImageKey(_ clientId: String) -> String { "lp-draft-\(clientId)" }

    /// 2026-09-24 fix-all #220: the link card a queued send carries, image included when the
    /// composer's parked copy is still on disk (the card goes without it otherwise).
    static func outgoingPreview(for e: Entry) async -> ChatService.OutgoingLinkPreview? {
        guard let url = e.previewUrl, !url.isEmpty else { return nil }
        let image = await DiskImageCache.shared.image(for: previewImageKey(e.clientId))
        return ChatService.OutgoingLinkPreview(url: url, title: e.previewTitle ?? "", desc: e.previewDesc ?? "",
                                               imageJPEG: image?.jpegData(compressionQuality: 0.75))
    }

    /// 2026-09-24 fix-all #220: the stored entry, so a retry can reuse its mentions and link card.
    static func entry(clientId: String) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        return load()[clientId]
    }

    /// 2026-09-24 decision D-composer-2: a refusal that waiting cannot fix, told apart from
    /// "offline". Same wire numbers `StoriesService.isPermanentPostFailure` uses (3 invalidArgument ·
    /// 7 permissionDenied · 9 failedPrecondition · 16 unauthenticated).
    static func isPermanentRefusal(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == FirestoreErrorDomain && [3, 7, 9, 16].contains(ns.code)
    }

    static func isRefused(clientId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return load()[clientId]?.refused == true
    }

    /// Keeps the entry but takes it out of every automatic retry (see `Entry.refused`).
    static func markRefused(clientId: String) {
        lock.lock(); defer { lock.unlock() }
        var map = load()
        guard var entry = map[clientId] else { return }
        entry.refused = true
        entry.refusedAt = Date().timeIntervalSince1970
        entry.refusedCount = (entry.refusedCount ?? 0) + 1
        map[clientId] = entry
        save(map)
        // owner 2026-10-21: the rules said no, perhaps on a Message Requests switch this phone had
        // stale. Read it (and the recipient) once more so the next attempt and the bars use the truth.
        let cid = entry.cid
        Task { await MsgPolicy.shared.refreshAfterRefusal(cid: cid) }
    }

    /// Owner, 2026-10-08: a send refused while the session was bad (not a real rule) was never
    /// retried. On recovery, un-refuse entries refused in the last 30 minutes that were refused only
    /// once, then drain. drainAll's alreadySent check stops any duplicate; a second refusal stays final.
    private static let recoveryObserver: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: SessionRecovery.recovered, object: nil, queue: .main) { _ in
        let cutoff = Date().timeIntervalSince1970 - 30 * 60
        // The chat on screen is not drained here (ThreadView owns it), so its refused bubble keeps
        // its Resend/Delete instead of sitting "pending" until the chat is left (check, 2026-10-08).
        let open = MainActor.assumeIsolated { AppRouter.shared.activeChatId }
        lock.lock()
        var map = load()
        var cleared = 0
        for (k, e) in map where e.refused == true && e.cid != open
            && (e.refusedCount ?? 1) < 2 && (e.refusedAt ?? 0) >= cutoff {
            map[k]?.refused = nil
            cleared += 1
        }
        if cleared > 0 { save(map) }
        lock.unlock()
        debugLog("[Recovery] send queue: cleared \(cleared) refused sends after recovery")
        if cleared > 0 { Task { @MainActor in await drainAll() } }
    }

    /// 2026-10-20 (owner): the Firestore client froze and `FirestoreHub` swapped in a fresh one. A send
    /// waiting on the stuck client never comes back, so its `beginSending` claim would turn away every
    /// retry for the rest of the process. The claims go and the queue drains on the fresh client.
    /// No double message: a text is written at `messages/{clientId}` (the replay from the old cache on
    /// the next launch names the same document), and `alreadySent` is asked first.
    private static let swapObserver: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: FirestoreHub.swapped, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated {
            releaseClaimsAfterSwap()
            ChatService.releaseAfterSwap()
        }
        Task { @MainActor in await drainAll() }
    }

    /// The generation whose stuck claims were already let go (ThreadView also calls this before it
    /// drains the open chat, whichever observer runs first).
    @MainActor private static var releasedGeneration = 0

    /// Lets go of every `beginSending` claim made on the stuck client. Once per swap.
    @MainActor static func releaseClaimsAfterSwap() {
        guard releasedGeneration != FirestoreHub.generation else { return }
        releasedGeneration = FirestoreHub.generation
        lock.lock()
        let n = inFlight.count
        inFlight.removeAll()
        lock.unlock()
        debugLog("[Recovery] send queue: released \(n) send claim(s) held by the old Firestore client")
    }

    private static let key = "sendQueue.v1"
    private static let lock = NSLock()

    /// ⛔ ONE SEND PER clientId AT A TIME, in this process (2026-09-24 audit). An offline send does
    /// not fail, it SUSPENDS: the Firestore await returns only when the server answers. Meanwhile the
    /// stuck-send sweep marks the bubble failed after 5s, and a Retry tap, a reopen of the chat
    /// (a new view, a new drain) or the launch drain each started a SECOND send of the same entry.
    /// `alreadySent` cannot see a message that is not even written yet, so on reconnect both went
    /// out and the other person got the text twice. Every sender claims the id first.
    private static var inFlight = Set<String>()

    /// False when this clientId is already being sent; the caller must not send it again.
    static func beginSending(_ clientId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return inFlight.insert(clientId).inserted
    }

    static func endSending(_ clientId: String) {
        lock.lock(); defer { lock.unlock() }
        inFlight.remove(clientId)
    }

    private static func load() -> [String: Entry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let map = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [:] }
        return map
    }
    private static func save(_ map: [String: Entry]) {
        if let data = try? JSONEncoder().encode(map) { UserDefaults.standard.set(data, forKey: key) }
    }

    static func add(clientId: String, cid: String, text: String, mentions: [String], reply: ReplyRef?, ts: Double,
                    preview: (url: String, title: String, desc: String)? = nil,
                    style: BubbleStyles.Snapshot? = nil, bold: [[Int]]? = nil, quote: String? = nil,
                    links: [TextLink]? = nil, fx: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        var map = load()
        var e = Entry(clientId: clientId, cid: cid, text: text, mentions: mentions,
                      replyId: reply?.id, replyAuthor: reply?.authorId, replyText: reply?.text,
                      createdAt: ts)
        // 2026-09-24 fix-all #220: keep the link card's text with the queued send.
        e.previewUrl = preview?.url; e.previewTitle = preview?.title; e.previewDesc = preview?.desc
        e.style = style
        e.bold = bold
        e.links = links
        e.quote = quote
        e.fx = fx
        map[clientId] = e
        save(map)
    }

    /// 2026-10-23: a link card fetched after Send joins its queued text (only while it is still
    /// queued), so a retry or a re-drive after a kill still attaches it.
    static func setPreview(clientId: String, url: String, title: String, desc: String) {
        lock.lock(); defer { lock.unlock() }
        var map = load()
        guard var e = map[clientId], e.previewUrl == nil else { return }
        e.previewUrl = url; e.previewTitle = title; e.previewDesc = desc
        map[clientId] = e
        save(map)
    }

    /// Queues a voice note whose send failed. The bytes are already parked on disk by the recorder;
    /// this is the note that they are owed a retry.
    static func addAudio(clientId: String, cid: String, duration: Double, waveform: [Int],
                         reply: ReplyRef?, ts: Double, viewOnce: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        var map = load()
        var e = Entry(clientId: clientId, cid: cid, text: "", mentions: [],
                      replyId: reply?.id, replyAuthor: reply?.authorId, replyText: reply?.text,
                      createdAt: ts, audioDuration: duration, audioWaveform: viewOnce ? [] : waveform)
        // 2026-09-24 feature-audit: remembered, so the re-drive below sends it one-time again.
        if viewOnce { e.audioViewOnce = true }
        map[clientId] = e
        save(map)
    }

    /// How many messages are still waiting to go out. Log Out warns when this is not zero.
    static var pendingCount: Int {
        lock.lock(); defer { lock.unlock() }
        return load().count
    }

    /// Sign-out/delete: unsent plaintext from the old account must not be re-driven
    /// (or readable) under the next account.
    static func removeAll() {
        lock.lock(); defer { lock.unlock() }
        UserDefaults.standard.removeObject(forKey: key)
    }

    static func remove(clientId: String) {
        lock.lock(); defer { lock.unlock() }
        var map = load()
        guard map[clientId] != nil else { return }
        map.removeValue(forKey: clientId)
        save(map)
    }

    static func pending(for cid: String) -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        return load().values.filter { $0.cid == cid }.sorted { $0.createdAt < $1.createdAt }
    }

    /// Re-drive EVERY queued send, whatever chat it belongs to. The header above promises a message
    /// survives an app kill and goes out "on the next launch", but the only drain was per-chat, on
    /// chat open — so a message actually sat unsent until the user happened to reopen that exact
    /// conversation, with no visual trace (the optimistic bubble is memory-only), meaning they had
    /// no reason to (audit). Called once at launch, after sign-in.
    ///
    /// Skips the chat currently on screen: ThreadView drains that one itself, with its optimistic
    /// bubble. `alreadySent` still guards against re-sending anything that landed before the kill.
    @MainActor
    static func drainAll() async {
        _ = recoveryObserver  // installs the one-time recovery observer (lazy static)
        _ = swapObserver      // 2026-10-20 (owner): and the one for a Firestore client swap
        let open = AppRouter.shared.activeChatId
        // A refused send kept 30 days and never answered goes, with its voice file: its chat may be
        // a group I left for good, where nobody can resend or delete it (audit 2026-10-20).
        let monthAgo = Date().timeIntervalSince1970 - 30 * 86400
        for e in allPending() where e.refused == true {
            // From when it was refused (seconds); an old send refused today keeps its month.
            let at = e.refusedAt ?? e.createdAt
            let secs = at > 1e11 ? at / 1000 : at   // createdAt is stored in ms
            guard secs < monthAgo else { continue }
            remove(clientId: e.clientId)
            AudioRecorder.dropInFlight(clientId: e.clientId)
        }
        // 2026-09-24 decision D-composer-2: a refused send is never re-driven automatically.
        let entries = allPending().filter { $0.cid != open && $0.refused != true }
        for e in entries {
            // Cancelled or deleted while it waited (owner 2026-11-22): never sent.
            if SendCancel.isCancelled(e.clientId) {
                remove(clientId: e.clientId)
                AudioRecorder.dropInFlight(clientId: e.clientId)
                continue
            }
            // The chat may have been opened since this loop started; its own drain then owns it.
            guard beginSending(e.clientId) else { continue }
            defer { endSending(e.clientId) }
            let sent = await alreadySent(cid: e.cid, clientId: e.clientId)
            if sent == true { remove(clientId: e.clientId); continue }
            if sent == nil { continue }   // H-98: still in the SDK's queue
            let reply: ReplyRef? = e.replyId.map {
                ReplyRef(id: $0, authorId: e.replyAuthor ?? "", text: e.replyText ?? "")
            }
            do {
                if let dur = e.audioDuration {
                    // The bytes are in the file the recorder parked. If that file is gone there is
                    // nothing left to send, so the entry is dropped rather than retried forever
                    // against a payload that no longer exists.
                    guard let data = AudioRecorder.inFlightData(clientId: e.clientId) else {
                        remove(clientId: e.clientId); continue
                    }
                    // 2026-09-24 feature-audit: a one-time note is re-driven one-time (it went out
                    // as an ordinary, replayable note with a waveform).
                    let once = e.audioViewOnce == true
                    try await ChatService.sendAudio(cid: e.cid, data: data, duration: dur,
                                                    waveform: once ? [] : (e.audioWaveform ?? []), replyTo: reply,
                                                    clientId: e.clientId, group: nil, viewOnce: once)
                    AudioRecorder.dropInFlight(clientId: e.clientId)
                } else {
                    // group: nil → sendText resolves members from the conversation doc itself.
                    // 2026-09-24 fix-all #220: with its link card, not bare text.
                    try await ChatService.sendText(cid: e.cid, text: e.text, replyTo: reply,
                                                   clientId: e.clientId, group: nil, mentions: e.mentions,
                                                   preview: await outgoingPreview(for: e), quote: e.quote,
                                                   style: e.style, bold: TextFormat.ranges(e.bold),
                                                   links: e.links ?? [], fx: e.fx)
                }
                remove(clientId: e.clientId)
            } catch {
                // Still offline: leave it queued for the next launch. 2026-09-24 decision
                // D-composer-2: a rule refusal is flagged instead, so it stops being retried for ever
                // and the chat shows it as failed.
                // Owner, 2026-10-08: and either way tell the recovery net. A refused (or unreachable)
                // send used to fail on its own and never woke it. The entry stays queued/flagged as
                // before, so nothing is dropped or sent twice.
                SessionRecovery.noteRefusal(error, "send")
                if isPermanentRefusal(error) { markRefused(clientId: e.clientId) }
            }
        }
    }

    private static func allPending() -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        return load().values.sorted { $0.createdAt < $1.createdAt }
    }

    /// True if a message with this clientId already exists on the server (the send DID land before the
    /// app died) — so we must NOT re-send it.
    /// ⛔ nil = only this phone's write queue has it (bug hunt H-98): the SDK is still sending it and
    /// the server may yet refuse it, so the entry stays (dropping it lost the message with no Resend)
    /// and nothing is sent again now (same `messages/{clientId}` address, see `textMessageRef`).
    static func alreadySent(cid: String, clientId: String) async -> Bool? {
        let db = FirestoreHub.db
        var q: Query = db.collection("conversations").document(cid).collection("messages")
            .whereField("clientId", isEqualTo: clientId)
        // F-2: in a group that hides its history from me the read must say it asks for my own rows.
        if HistoryCut.start(cid) != nil, let me = Auth.auth().currentUser?.uid {
            q = q.whereField("authorId", isEqualTo: me)
        }
        guard let snap = try? await q.limit(to: 1).getDocuments() else { return false }
        if snap.documents.contains(where: { !$0.metadata.hasPendingWrites }) { return true }
        return snap.documents.isEmpty ? false : nil
    }
}
