import Foundation
import Observation
import FirebaseAuth
import FirebaseFirestore

// ⛔ MY STICKERS ON OUR SERVER — video stickers, owner 2026-12-01 ("both image and video stickers must
// be saved on my server"; vsticker SPEC D6, 1.3, 2.4, 2.5).
//
// Every sticker I make (photo or video) is sealed ONCE with its own key and uploaded ONCE to the
// sticker library (`users/{uid}/stickerLib/{sid}` + sealed files on the sticker host). Sending it later
// uploads nothing (StickerSend wraps the key for the chat). This class keeps, per made sticker:
//   • a RECORD (`StickerLibRecord`): upload state, the sealed parts staged on disk, the signed links,
//     and once committed the R2 keys + nonces. Saved in `Stickers/library.json` (the store's folder,
//     so sign-out removes it with everything else);
//   • the SYNC with my other phones: a listener on `stickerLib` brings stickers made elsewhere (files
//     fetched and opened with the key sealed to my identity) and drops ones deleted elsewhere;
//   • the quota mirror (`stickerQuota/{uid}`, read only) for "Space used";
//   • the one-time MIGRATION of the old favorites (origin "legacy", SPEC 2.5);
//   • the POPULAR COPY: one copy sent only when the server asked for it (no user Share to Popular,
//     SPEC 17), its ticket, and the maker's "Don't show in Popular".
// The upload work itself is `StickerOutbox`.
//
// Upload and sharing state are kept HERE, never on `Sticker` (a value that changes while it is drawn
// would make one sticker two different items in the keyboard's diffing).

enum StickerUploadState: String, Codable {
    case local        // on this phone only, waiting for its turn (or for the server to name a host)
    case uploading    // the outbox is on it
    case done         // in my server library
    case failed       // 5 tries failed, or the quota is full: "!" badge, Retry; sends use the old path
}

/// Where a committed sticker's sealed files are (R2 keys) and the nonce of each (one key, R36).
struct StickerLibFiles: Codable, Equatable {
    var main: String
    var poster: String?
    var thumb: String?
    var n: String
    var npos: String?
    var nthumb: String?
    var nmeta: String?

    /// The still the message's `imageUrl` names: the poster of a video, the PNG of an image sticker.
    var stillKey: String { poster ?? main }
    var stillNonce: String { npos ?? n }
}

struct StickerLibRecord: Codable, Equatable {
    var sid: String
    var upload: StickerUploadState = .local
    var tries = 0
    var nextTry: Double? = nil
    var lastReason: String? = nil
    // Sealed once, staged in `Stickers/outbox/` until committed (a retry re-sends the same bytes).
    var staged = false
    var n: String? = nil
    var npos: String? = nil
    var nthumb: String? = nil
    var meta: String? = nil
    var nmeta: String? = nil
    var sha: String? = nil
    // The signed upload (reused for 12 min).
    var signedSid: String? = nil
    var signedAt: Double? = nil
    var puts: [String: String]? = nil
    var putHeaders: [String: [String: String]]? = nil
    var keys: [String: String]? = nil
    // Committed.
    var lib: StickerLibFiles? = nil
    var wrappedKey: String? = nil
    // Popular (SPEC 17): the server picks a sticker from real use (`askedAt`); the phone then sends
    // one copy for the owner's approval queue, unless the maker said "Don't show in Popular".
    var pubState: String? = nil      // pending | live | review | unlisted | removed
    var pubSha: String? = nil
    var ticket: String? = nil
    var askedAt: Double? = nil       // server: picked for the owner's queue
    var askSent: Double? = nil       // server: a copy is on its way
    var noPopular: Bool? = nil       // the maker's "Don't show in Popular"
    var askTriedAt: Double? = nil    // this phone: last try to send the picked copy
    var sentOnce = false
    /// Shown in my stickers at once, the upload waits for its hidden search words (StickerAutoTerms
    /// runs after the tile is in, 2026-12-03); `release` lets it go. Never saved past a relaunch.
    var hold: Bool? = nil
}

extension Sticker {
    /// Where this sticker stands with the server library (nil = not a library sticker).
    @MainActor var uploadState: StickerUploadState? {
        guard isMine else { return nil }
        return StickerLibrary.shared.record(for: stickerId)?.upload
    }
    /// Its public state when shared to Popular ("pending", "live", "review", "unlisted", "removed").
    @MainActor var pubState: String? {
        guard isMine else { return nil }
        return StickerLibrary.shared.record(for: stickerId)?.pubState
    }
}

@MainActor
@Observable
final class StickerLibrary {
    static let shared = StickerLibrary()
    private init() { load() }

    /// By the sticker's id (the local id until the server renames it, then the server sid).
    private(set) var records: [String: StickerLibRecord] = [:]
    /// "12 of 300 stickers, 4.1 MB of 120 MB" (server numbers; nil until read).
    private(set) var quota: (count: Int, bytes: Int)?

    /// Old id -> new id, for a send that started before the server renamed the sticker.
    @ObservationIgnored private var aliases: [String: String] = [:]
    @ObservationIgnored private var uid: String?
    @ObservationIgnored private var libListener: ListenerRegistration?
    @ObservationIgnored private var quotaListener: ListenerRegistration?
    @ObservationIgnored private var ticketListeners: [String: ListenerRegistration] = [:]
    @ObservationIgnored private var sawServerSnapshot = false
    @ObservationIgnored private var importing: Set<String> = []
    @ObservationIgnored private var pendingDeletes: Set<String> = []
    @ObservationIgnored private var configObserver: NSObjectProtocol?
    @ObservationIgnored private var restoreObserver: NSObjectProtocol?

    func record(for id: String) -> StickerLibRecord? { records[aliases[id] ?? id] }

    /// The id a sticker has NOW (after a server rename).
    func currentId(_ id: String) -> String { aliases[id] ?? id }

    // MARK: Start / stop (StickerStore's sign-in listener)

    func start(uid: String) {
        guard self.uid != uid else { return }
        stopListeners()
        self.uid = uid
        sawServerSnapshot = false
        // Before the listener: a sticker deleted here and not yet gone on the server must not be
        // imported back by the first snapshot (deep check M4).
        loadPendingDeletes(uid: uid)
        migrateIfNeeded(uid: uid)
        listen(uid: uid)
        for (id, r) in records where r.ticket != nil && r.pubState == "pending" { watchTicket(r.ticket!, stickerId: id) }
        retryPendingDeletes()
        StickerOutbox.shared.kick()
        if configObserver == nil {
            // The host may arrive after launch: a sticker made before that starts uploading then.
            configObserver = NotificationCenter.default.addObserver(
                forName: StickerConfig.changed, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { StickerOutbox.shared.kick() }
            }
            // The account copy (StickerBackup) can bring old made stickers back after the migration
            // ran: they get a record too, so they reach the library like every other one.
            restoreObserver = NotificationCenter.default.addObserver(
                forName: StickerStore.packsChanged, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    guard StickerLibrary.shared.uid != nil else { return }
                    StickerLibrary.shared.adoptUnrecorded()
                    StickerOutbox.shared.kick()
                }
            }
        }
    }

    private func stopListeners() {
        FirestoreHub.drop([libListener, quotaListener] + ticketListeners.values.map { Optional($0) })
        libListener = nil; quotaListener = nil; ticketListeners = [:]
    }

    /// Sign-out (StickerStore.wipe): records, aliases, the staged files (in the store's folder, which
    /// the store removes) and every sticker key this phone kept.
    func wipe() {
        stopListeners()
        for id in records.keys { StickerSeal.deleteKey(sid: id) }
        records = [:]
        aliases = [:]
        quota = nil
        uid = nil
        // The account's unfinished deletes stay saved under its uid (deep check M4): signing back in
        // tries them again, and nothing they name is imported back meanwhile.
        pendingDeletes = []
        importing = []
        StickerOutbox.shared.reset()
        save()   // after any queued write, so a late one cannot bring the old records back
    }

    // MARK: Made stickers in and out

    /// A new made sticker: a record, then the outbox. Without a sticker host it waits as `.local`.
    /// `hold`: the tile is in my stickers now, the upload starts at `release` (its search words are
    /// still being made, and they are sealed into the upload).
    func enqueue(_ s: Sticker, hold: Bool = false) {
        guard s.source == .mine else { return }
        if records[s.stickerId] == nil {
            var r = StickerLibRecord(sid: s.stickerId)
            if hold { r.hold = true }
            records[s.stickerId] = r
        }
        save()
        StickerOutbox.shared.kick()
    }

    /// True while a new sticker's upload waits for `release`.
    func isHeld(_ id: String) -> Bool { record(for: id)?.hold == true }

    /// The held upload goes into the queue.
    func release(_ id: String) {
        let id = currentId(id)
        guard records[id]?.hold == true else { return }
        records[id]?.hold = nil
        save()
        StickerOutbox.shared.kick()
    }

    /// Retry after "!" (the badge's Retry).
    func retry(_ s: Sticker) {
        let id = currentId(s.stickerId)
        guard var r = records[id], r.upload == .failed else { return }
        r.upload = .local; r.tries = 0; r.nextTry = nil; r.lastReason = nil
        records[id] = r
        save()
        StickerOutbox.shared.kick()
    }

    /// Deleted from my stickers (StickerStore.removeFavorites): the server copy goes too (SPEC 2.4: a
    /// never-sent one 48 h later, a sent one is kept for old chats; the server decides).
    func didDelete(_ s: Sticker) {
        let id = currentId(s.stickerId)
        let r = records.removeValue(forKey: id)
        StickerSeal.deleteKey(sid: id)
        StickerOutbox.shared.forget(id)
        save()
        guard r?.upload == .done || r?.signedSid != nil else { return }
        let sid = r?.lib != nil ? id : (r?.signedSid ?? id)
        if r?.pubState == "live" || r?.pubState == "pending" || r?.pubState == "review" {
            Task { try? await StickerService.unpublish(sid: sid) }
        }
        pendingDeletes.insert(sid)
        savePendingDeletes()
        Task { @MainActor in
            do {
                try await StickerService.libDelete(sid: sid)
                self.pendingDeletes.remove(sid)
                self.savePendingDeletes()
            } catch {
                // Kept in `pendingDeletes`; tried again at the next sign-in.
            }
        }
    }

    private func retryPendingDeletes() {
        for sid in pendingDeletes {
            Task { @MainActor in
                if (try? await StickerService.libDelete(sid: sid)) != nil {
                    self.pendingDeletes.remove(sid)
                    self.savePendingDeletes()
                }
            }
        }
    }

    /// Called when a message with this sticker is queued (SPEC 2.4, R12): marks it sent on the server
    /// once, so deleting it later never takes a file a queued message needs.
    func noteQueuedSend(_ s: Sticker) {
        let id = currentId(s.stickerId)
        guard var r = records[id], r.upload == .done, !r.sentOnce else { return }
        r.sentOnce = true
        records[id] = r
        save()
        Task { await StickerService.libMarkSent(sid: id) }
    }

    /// Waits (at most `timeout` s) for a sticker's upload to finish; returns its record then. Used by a
    /// send of a sticker still uploading (SPEC 10 #11): it then goes without an upload, or, if the
    /// upload failed / timed out, through the old per-message path.
    func settled(_ s: Sticker, timeout: Double = 25) async -> StickerLibRecord? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard let r = record(for: s.stickerId) else { return nil }
            if r.upload == .done || r.upload == .failed { return r }
            if r.upload == .local && !StickerFeatures.library { return r }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return record(for: s.stickerId)
    }

    // MARK: Outbox hooks (StickerOutbox writes through these)

    func update(_ id: String, _ change: (inout StickerLibRecord) -> Void) {
        guard var r = records[id] else { return }
        change(&r)
        records[id] = r
        save()
    }

    /// The server named the sticker `newId` (it did not take the phone's id): files, key and record
    /// move; the store's lists follow.
    func rename(_ oldId: String, to newId: String) {
        guard oldId != newId, var r = records.removeValue(forKey: oldId) else { return }
        if let k = StickerSeal.key(sid: oldId) { StickerSeal.storeKey(k, sid: newId); StickerSeal.deleteKey(sid: oldId) }
        r.sid = newId
        records[newId] = r
        aliases[oldId] = newId
        StickerStore.shared.rekeyMine(from: oldId, to: newId)
        save()
    }

    // MARK: Popular (SPEC 17: owner-approved only, picked by real use)

    // ⛔ NO USER PUBLISH PATH (owner 2026-12-01). There is no "Share to Popular" switch or menu item.
    // The server's rank job marks a sticker that many different people sent (`askedAt`); only then
    // does this phone send one copy, with no screen, into the owner's approval queue. Nothing shows
    // in Popular or public search until the owner approves it. The maker can say "Don't show in
    // Popular" at any time (`setNoPopular`).

    @ObservationIgnored private var askInFlight: Set<String> = []

    /// Sends the picked copy when the server asked for one and nothing stops it. Quiet: a failure is
    /// tried again after 6 hours (the server keeps asking until a copy arrived).
    func sendPickedCopyIfAsked(_ id: String) {
        guard StickerFeatures.publish, let r = records[id], r.upload == .done, r.lib != nil,
              r.askedAt != nil, r.askSent == nil, r.noPopular != true, r.pubSha == nil,
              r.ticket == nil, !askInFlight.contains(id) else { return }
        let now = Date().timeIntervalSince1970
        if let t = r.askTriedAt, now - t < 6 * 3600 { return }
        guard let cur = StickerStore.shared.mineSticker(id), cur.originValue == .made else { return }
        askInFlight.insert(id)
        update(id) { $0.askTriedAt = now }
        Task { @MainActor in
            defer { self.askInFlight.remove(id) }
            let kind: StickerKind = cur.isVideo ? .video : .image
            let file = kind == .video ? StickerStore.mp4File(id) : StickerStore.pngFile(id)
            guard let bytes = try? Data(contentsOf: file) else { return }
            let lang = Locale.current.language.languageCode?.identifier ?? "en"
            do {
                let signed = try await StickerService.publishSign(sid: id, kind: kind, bytes: bytes.count)
                try await StickerService.put(bytes, to: signed.put,
                                             contentType: kind == .video ? "video/mp4" : "image/png",
                                             headers: signed.headers)
                // The on-device words go only with a picked copy (they help the owner's search).
                let ticket = try await StickerService.publish(uploadId: signed.uploadId, sid: id,
                                                              emojis: cur.emojis ?? [cur.emoji],
                                                              tags: cur.keywords ?? [], caption: "", lang: lang)
                self.update(id) { $0.pubState = "pending"; $0.ticket = ticket; $0.askSent = now }
                self.watchTicket(ticket, stickerId: id)
            } catch {
                // Kept for the next try (askTriedAt).
            }
        }
    }

    /// "Don't show in Popular" (off = true) or back (off = false) on a sticker I made. A copy already
    /// in Popular leaves it at once (the server unlists it).
    func setNoPopular(_ s: Sticker, off: Bool) async throws {
        let id = currentId(s.stickerId)
        try await StickerService.noPopular(sid: id, off: off)
        update(id) {
            $0.noPopular = off ? true : nil
            if off, $0.pubState == "live" || $0.pubState == "pending" || $0.pubState == "review" {
                $0.pubState = "unlisted"
                $0.ticket = nil
            }
        }
    }

    private func watchTicket(_ ticket: String, stickerId: String) {
        guard ticketListeners[ticket] == nil, !ticket.isEmpty, !ticket.contains("/") else { return }
        ticketListeners[ticket] = FirestoreHub.db.collection("stickerTickets").document(ticket)
            .addSnapshotListener { [weak self] snap, _ in
                guard let d = snap?.data(), let state = d["state"] as? String else { return }
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let sha = (d["sha"] as? String).flatMap { PublicSticker.isSha($0) ? $0 : nil }
                    switch state {
                    case "live", "pending":
                        self.update(stickerId) { $0.pubState = state; if let sha { $0.pubSha = sha } }
                        if state == "pending" { return }
                    case "duplicate":
                        self.update(stickerId) { $0.pubState = nil; $0.pubSha = sha }
                    case "rejected":
                        self.update(stickerId) { $0.pubState = nil }
                    default:
                        return   // "checking": wait
                    }
                    self.update(stickerId) { $0.ticket = nil }
                    if let l = self.ticketListeners.removeValue(forKey: ticket) { FirestoreHub.drop([l]) }
                }
            }
    }

    // MARK: Sync with my other phones (SPEC 10 #19, #20)

    private func listen(uid: String) {
        let userRef = FirestoreHub.db.collection("users").document(uid)
        libListener = userRef.collection("stickerLib").addSnapshotListener { [weak self] snap, _ in
            guard let snap else { return }
            let fromServer = !snap.metadata.isFromCache
            let changes = snap.documentChanges.map { ($0.type, $0.document.documentID, $0.document.data()) }
            MainActor.assumeIsolated {
                guard let self, self.uid == uid else { return }
                if fromServer { self.sawServerSnapshot = true }
                for (type, sid, data) in changes { self.apply(type: type, sid: sid, data: data) }
            }
        }
        quotaListener = FirestoreHub.db.collection("stickerQuota").document(uid).addSnapshotListener { [weak self] snap, _ in
            guard let d = snap?.data() else { return }
            let count = (d["count"] as? NSNumber)?.intValue ?? 0
            let bytes = (d["bytes"] as? NSNumber)?.intValue ?? 0
            MainActor.assumeIsolated { self?.quota = (count, bytes) }
        }
    }

    private func apply(type: DocumentChangeType, sid: String, data: [String: Any]) {
        let deleted = type == .removed || (data["deletedAt"] != nil && !(data["deletedAt"] is NSNull))
        if deleted {
            // Only a sticker this phone knows to be on the server, and only on a server answer (a
            // cache snapshot can be missing documents that still exist).
            guard sawServerSnapshot, let r = records[sid], r.upload == .done else { return }
            records.removeValue(forKey: sid)
            StickerSeal.deleteKey(sid: sid)
            save()
            StickerStore.shared.dropDeletedElsewhere(sid)
            return
        }
        guard let lib = Self.parseLib(data["lib"]) else { return }
        // Deleted on this phone, the server's delete not through yet: not mine any more.
        if pendingDeletes.contains(sid) { return }
        if var r = records[sid] {
            // Mine already: keep the server's view of the files and the public state.
            r.lib = lib
            r.upload = .done
            if let w = data["wrappedKey"] as? String { r.wrappedKey = w }
            if let sha = data["pubSha"] as? String, PublicSticker.isSha(sha) { r.pubSha = sha }
            Self.readPopular(data, into: &r)
            if r != records[sid] { records[sid] = r; save() }
            sendPickedCopyIfAsked(sid)
            return
        }
        importSticker(sid: sid, lib: lib, data: data)
    }

    /// The server's Popular fields on a `stickerLib` doc (SPEC 17).
    private static func readPopular(_ data: [String: Any], into r: inout StickerLibRecord) {
        func ms(_ v: Any?) -> Double? {
            if let n = v as? NSNumber { return n.doubleValue }
            if let t = v as? Timestamp { return t.dateValue().timeIntervalSince1970 * 1000 }
            return nil
        }
        r.askedAt = ms(data["askedAt"])
        r.askSent = ms(data["askSent"])
        r.noPopular = (data["noPopular"] as? Bool) == true ? true : nil
    }

    static func parseLib(_ raw: Any?) -> StickerLibFiles? {
        guard let d = raw as? [String: Any], let main = d["main"] as? String, StickerURLs.isSafeKey(main),
              let n = d["n"] as? String, !n.isEmpty else { return nil }
        func key(_ k: String) -> String? { (d[k] as? String).flatMap { StickerURLs.isSafeKey($0) ? $0 : nil } }
        return StickerLibFiles(main: main, poster: key("poster"), thumb: key("thumb"), n: n,
                               npos: d["npos"] as? String, nthumb: d["nthumb"] as? String, nmeta: d["nmeta"] as? String)
    }

    /// A sticker made on another phone of this account: its files fetched from the sticker host,
    /// opened with the key sealed to my identity, written where the store keeps made stickers, then
    /// added to Favorites. A phone without that identity key leaves it out (it cannot open it).
    private func importSticker(sid: String, lib: StickerLibFiles, data: [String: Any]) {
        guard !importing.contains(sid), StickerStore.isSafeId(sid),
              let wrapped = data["wrappedKey"] as? String else { return }
        importing.insert(sid)
        let kind: StickerKind = (data["kind"] as? String) == StickerKind.video.rawValue ? .video : .image
        let emoji0 = (data["emoji0"] as? String) ?? "🙂"
        let durMs = (data["durMs"] as? NSNumber)?.intValue
        let origin = (data["origin"] as? String).flatMap(StickerOrigin.init(rawValue:)) ?? .legacy
        let sourceSid = data["sourceSid"] as? String
        let metaB64 = data["meta"] as? String
        let created = (data["createdAt"] as? Timestamp)?.dateValue().timeIntervalSince1970
        Task { @MainActor in
            defer { self.importing.remove(sid) }
            guard let key = await StickerSeal.key(sid: sid, wrapped: wrapped) else { return }
            func fetch(_ k: String?, _ nonce: String?) async -> Data? {
                guard let k, let nonce, let s = StickerURLs.url(forKey: k), let u = URL(string: s) else { return nil }
                guard let cipher = try? await MediaSession.fieldData(u.absoluteString) else { return nil }
                return StickerSeal.open(cipher, key: key, nonce: nonce)
            }
            guard let main = await fetch(lib.main, lib.n) else { return }
            var poster: Data?
            var thumb: Data?
            if kind == .video {
                poster = await fetch(lib.poster, lib.npos)
                if poster == nil { return }
                thumb = await fetch(lib.thumb, lib.nthumb)
            }
            var meta: StickerSeal.Meta?
            if let metaB64, let nm = lib.nmeta { meta = StickerSeal.openMeta(metaB64, key: key, nonce: nm) }
            guard self.uid != nil else { return }   // signed out meanwhile
            guard !self.pendingDeletes.contains(sid) else { return }   // deleted here meanwhile (M4)
            do {
                try FileManager.default.createDirectory(at: StickerStore.mineDir, withIntermediateDirectories: true)
                if kind == .video {
                    try main.write(to: StickerStore.mp4File(sid), options: .atomic)
                    try poster?.write(to: StickerStore.posterFile(sid), options: .atomic)
                    try thumb?.write(to: StickerStore.thumbFile(sid), options: .atomic)
                } else {
                    try main.write(to: StickerStore.pngFile(sid), options: .atomic)
                }
            } catch { return }
            var r = StickerLibRecord(sid: sid)
            r.upload = .done
            r.lib = lib
            r.wrappedKey = wrapped
            if let sha = data["pubSha"] as? String, PublicSticker.isSha(sha) { r.pubSha = sha }
            Self.readPopular(data, into: &r)
            self.records[sid] = r
            self.save()
            let s = Sticker(source: .mine, packId: StickerPackIds.mine, stickerId: sid, emoji: emoji0, animated: false)
                .with(kind: kind, durMs: durMs, bytes: main.count, mini: meta?.mini, emojis: meta?.emojis,
                      keywords: meta?.keywords, origin: origin, sourceSid: sourceSid, createdAt: created)
            StickerStore.shared.adoptFromLibrary(s)
        }
    }

    // MARK: Migration (SPEC 2.5)

    /// Once per account on this phone: every made or kept sticker from before the library gets origin
    /// "legacy" (made and kept-from-chat cannot be told apart) and is queued for the server library.
    private func migrateIfNeeded(uid: String) {
        let key = "stickerLib.migrated.v1.\(uid)"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        adoptUnrecorded()
        UserDefaults.standard.set(true, forKey: key)
    }

    /// Every made / kept sticker on this phone without a record (from before the library, or brought
    /// back by the account copy) gets one, origin "legacy" when it has none.
    func adoptUnrecorded() {
        let store = StickerStore.shared
        var added = false
        for s in store.favorites where s.source == .mine && record(for: s.stickerId) == nil {
            if s.origin == nil {
                var m = s
                m.origin = StickerOrigin.legacy.rawValue
                if m.kind == nil { m.kind = StickerKind.image.rawValue }
                store.update(m)
            }
            records[s.stickerId] = StickerLibRecord(sid: s.stickerId)
            added = true
        }
        if added { save() }
    }

    // MARK: Persistence

    private struct Saved: Codable {
        var records: [String: StickerLibRecord]
        var aliases: [String: String]
    }

    private static var fileURL: URL { StickerStore.rootDir.appendingPathComponent("library.json") }
    private static let saveQueue = DispatchQueue(label: "StickerLibrary.save", qos: .utility)
    /// v1 was one list for the phone, cleared at sign-out (a delete made offline then came back).
    /// v2 is per account and survives sign-out.
    private static let pendingDeletesKeyV1 = "stickerLib.pendingDeletes.v1"
    private static func pendingDeletesKey(_ uid: String) -> String { "stickerLib.pendingDeletes.v2.\(uid)" }

    private func load() {
        if let data = try? Data(contentsOf: Self.fileURL), let s = try? JSONDecoder().decode(Saved.self, from: data) {
            records = s.records
            aliases = s.aliases
            // A run killed mid-upload: back in line.
            for (id, r) in records where r.upload == .uploading { records[id]?.upload = .local }
            // Killed before its search words were done: it uploads without them.
            for (id, r) in records where r.hold == true { records[id]?.hold = nil }
        }
    }

    /// This account's unfinished deletes. A v1 list (from before sign-out kept them) belongs to the
    /// account signed in when it was written, which is this one: no sign-out cleared it since.
    private func loadPendingDeletes(uid: String) {
        let d = UserDefaults.standard
        var set = Set(d.stringArray(forKey: Self.pendingDeletesKey(uid)) ?? [])
        if let old = d.stringArray(forKey: Self.pendingDeletesKeyV1) {
            set.formUnion(old)
            d.removeObject(forKey: Self.pendingDeletesKeyV1)
        }
        pendingDeletes = set
        savePendingDeletes()
    }

    private func save() {
        let s = Saved(records: records, aliases: aliases)
        let url = Self.fileURL, dir = StickerStore.rootDir
        Self.saveQueue.async {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try JSONEncoder().encode(s).write(to: url, options: .atomic)
            } catch {}
        }
    }

    private func savePendingDeletes() {
        guard let uid else { return }
        let d = UserDefaults.standard
        if pendingDeletes.isEmpty { d.removeObject(forKey: Self.pendingDeletesKey(uid)) }
        else { d.set(Array(pendingDeletes), forKey: Self.pendingDeletesKey(uid)) }
    }
}
