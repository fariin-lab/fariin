import Foundation
import FirebaseFirestore
import FirebaseFunctions

// CHANNEL ARTICLES, THE SERVER SIDE OF THE APP (SPEC.md 3.2, 4.1).
//
// Every article WRITE is a callable in functions-groups (me-central1, the channel callables' region);
// Firestore rules deny clients every article write. READS of a published body are one `getDocument`
// of `conversations/{cid}/articles/{aid}` (never a snapshot listener): Firestore's own persistent
// cache is the ONLY body cache (R42), and a cached body is shown only when the card is live and its
// `rev` matches. Drafts are read through callables only (no rule lets a client read them, R35).
//
// Idempotency: each write carries an id made per ATTEMPT (`saveId` / `opId`, `ArticleService.newOpId`)
// that the caller reuses on every retry of that attempt; the server answers a repeat with the first
// answer. This file never retries by itself: the draft store owns retries and their ids.

/// A callable or read failure, in the server's terms.
struct ArticleError: Error, LocalizedError {
    /// The server's `details.reason`, when it gave one this build knows.
    var reason: ArticleReason?
    /// The raw reason string (also when this build does not know it).
    var reasonCode: String?
    var code: FunctionsErrorCode?
    /// `details` as sent (ART_STALE carries drev/savedAt/savedBy/savedByName/dev, and so on).
    var details: [String: Any] = [:]
    /// No connection, or the server could not be reached: the caller keeps the work and tries later.
    var offline = false

    init(reason: ArticleReason?, details: [String: Any] = [:]) {
        self.reason = reason
        self.reasonCode = reason?.rawValue
        self.details = details
    }

    init(_ error: Error) {
        if let e = error as? ArticleError { self = e; return }
        let ns = error as NSError
        if ns.domain == FunctionsErrorDomain {
            let c = FunctionsErrorCode(rawValue: ns.code)
            code = c
            let d = ns.userInfo[FunctionsErrorDetailsKey] as? [String: Any] ?? [:]
            details = d
            reasonCode = d["reason"] as? String
            reason = reasonCode.flatMap(ArticleReason.init(rawValue:))
            offline = reason == nil && (c == .unavailable || c == .deadlineExceeded)
        } else if ns.domain == NSURLErrorDomain {
            offline = true
        } else if ns.domain == FirestoreErrorDomain {
            if ns.code == FirestoreErrorCode.unavailable.rawValue || ns.code == FirestoreErrorCode.deadlineExceeded.rawValue {
                offline = true
            } else if ns.code == FirestoreErrorCode.permissionDenied.rawValue {
                reason = .noAccess
                reasonCode = ArticleReason.noAccess.rawValue
            } else if ns.code == FirestoreErrorCode.notFound.rawValue {
                reason = .gone
                reasonCode = ArticleReason.gone.rawValue
            }
        }
    }

    /// The sentence to show (4.5); names come from `details` where the reason has one.
    var errorDescription: String? { text }

    var text: String {
        guard let reason else {
            return offline ? "You're offline. Your draft is saved on this phone." : ArticleReason.fallbackText
        }
        let name = (details["savedByName"] as? String) ?? (details["byName"] as? String) ?? (details["ebName"] as? String)
        return reason.text(name: name, host: details["host"] as? String)
    }

    /// The block the problem is in (validator reasons), for "Show".
    var blockId: String? { details["blockId"] as? String }
}

/// What a body fetch gave back.
struct ArticleBodyResult {
    let doc: ArticleDoc
    /// Drawn from Firestore's cache (the card's rev matched).
    let fromCache: Bool
    /// Offline and only an OLDER revision was on the phone: shown with a "may be out of date" note.
    let stale: Bool
}

/// `articleEditStart`'s two answers.
enum ArticleEditStart {
    case draft(drev: Int, draft: ArticleDraft)
    case editingBy(uid: String, name: String?, savedAt: Date?)
}

enum ArticleService {
    private static var fn: Functions { Functions.functions(region: "me-central1") }

    /// A fresh id for one attempt of a write (`saveId`, `opId`, `localId`).
    static func newOpId() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

    /// Publish and Update wait at most this long: the sheet's spinner never turns forever. A call
    /// that runs out comes back as deadline-exceeded; a retry reuses its opId (R12), so an answer
    /// that was lost on the way is not a second post.
    static let sendTimeout: TimeInterval = 40

    private static func call(_ name: String, _ data: [String: Any], timeout: TimeInterval? = nil) async throws -> Any? {
        do {
            let callable = fn.httpsCallable(name)
            if let timeout { callable.timeoutInterval = timeout }
            return try await callable.call(data).data
        } catch {
            let e = ArticleError(error)
            DiagLog.add("ARTICLE# \(name) failed reason=\(e.reasonCode ?? "-") code=\(e.code?.rawValue ?? -1) offline=\(e.offline)")
            throw e
        }
    }

    private static func map(_ any: Any?) throws -> [String: Any] {
        guard let d = any as? [String: Any] else { throw ArticleError(reason: nil) }
        return d
    }

    // MARK: Drafts

    /// Starts a draft (idempotent on `localId`): the server picks the aid (= the future post id).
    static func draftCreate(cid: String, localId: String) async throws -> (aid: String, drev: Int) {
        let d = try map(try await call("articleDraftCreate", ["cid": cid, "localId": localId]))
        guard let aid = d["aid"] as? String, !aid.isEmpty else { throw ArticleError(reason: nil) }
        let drev = ArticleCoding.int(d["drev"], in: 0...Int(Int32.max)) ?? 1
        DiagLog.add("ARTICLE# draftCreate cid=\(cid.suffix(5)) aid=\(aid.suffix(5))")
        return (aid, drev)
    }

    /// Saves the whole draft. `doc` = `ArticleCodec.wireDoc(_, forPublish: false)`.
    static func draftSave(cid: String, aid: String, drev: Int, saveId: String, dev: String,
                          doc: [String: Any]) async throws -> (drev: Int, savedAt: Date?, stats: ArticleStats?) {
        let d = try map(try await call("articleDraftSave", [
            "cid": cid, "aid": aid, "drev": drev, "saveId": saveId, "dev": String(dev.prefix(40)), "doc": doc,
        ]))
        let newRev = ArticleCoding.int(d["drev"], in: 0...Int(Int32.max)) ?? drev + 1
        return (newRev, ArticleTime.date(d["savedAt"]), ArticleCodec.decodeStats(d["stats"]))
    }

    /// The channel's drafts and working copies, newest first (admins).
    static func draftList(cid: String) async throws -> [ArticleDraftSummary] {
        let raw = try await call("articleDraftList", ["cid": cid])
        let rows = (raw as? [Any]) ?? ((raw as? [String: Any])?["drafts"] as? [Any]) ?? []
        return rows.compactMap { any -> ArticleDraftSummary? in
            guard let r = any as? [String: Any], let aid = r["aid"] as? String else { return nil }
            return ArticleDraftSummary(
                aid: aid,
                mode: (r["mode"] as? String).flatMap(ArticleDraftMode.init(rawValue:)) ?? .new,
                title: ArticleCodec.oneLine(r["title"], max: 120),
                first: ArticleCodec.oneLine(r["first"], max: 80),
                by: r["by"] as? String, byName: r["byName"] as? String,
                savedAt: ArticleTime.date(r["savedAt"]),
                imgs: ArticleCoding.int(r["imgs"], in: 0...1_000) ?? 0,
                chars: ArticleCoding.int(r["chars"], in: 0...10_000_000) ?? 0,
                coverK: r["coverK"] as? String, editingBy: r["editingBy"] as? String)
        }
    }

    /// One draft in full (any admin; `canWrite` false = read only, "Duplicate to edit").
    static func draftGet(cid: String, aid: String) async throws -> (draft: ArticleDraft, canWrite: Bool) {
        let d = try map(try await call("articleDraftGet", ["cid": cid, "aid": aid]))
        guard let raw = d["draft"] as? [String: Any] else { throw ArticleError(reason: .gone) }
        return (decodeDraft(raw, cid: cid, aid: aid), ArticleCoding.bool(d["canWrite"]) ?? false)
    }

    static func draftDelete(cid: String, aid: String, opId: String) async throws {
        _ = try await call("articleDraftDelete", ["cid": cid, "aid": aid, "opId": opId])
        DiagLog.add("ARTICLE# draftDelete cid=\(cid.suffix(5)) aid=\(aid.suffix(5))")
    }

    /// Copies a draft (or our own `doc`) into a NEW draft with server-side copies of every picture.
    /// `missing` = block ids whose file was already gone; re-upload those from the kept JPEGs.
    static func draftDuplicate(cid: String, fromAid: String, localId: String, opId: String,
                               doc: [String: Any]?) async throws -> (aid: String, drev: Int, doc: ArticleDoc, missing: [String]) {
        var data: [String: Any] = ["cid": cid, "fromAid": fromAid, "localId": localId, "opId": opId]
        if let doc { data["doc"] = doc }
        let d = try map(try await call("articleDraftDuplicate", data))
        guard let aid = d["aid"] as? String, !aid.isEmpty else { throw ArticleError(reason: nil) }
        let drev = ArticleCoding.int(d["drev"], in: 0...Int(Int32.max)) ?? 1
        let body = ArticleCodec.decodeDoc((d["doc"] as? [String: Any]) ?? [:], context: .init(cid: cid, aid: aid))
        let missing = ((d["missing"] as? [Any]) ?? []).compactMap { $0 as? String }
        DiagLog.add("ARTICLE# duplicate cid=\(cid.suffix(5)) from=\(fromAid.suffix(5)) to=\(aid.suffix(5)) missing=\(missing.count)")
        return (aid, drev, body, missing)
    }

    /// The next file name for a picture (`a`) or cover (`c`), issued to me.
    static func mediaSlot(cid: String, aid: String, cover: Bool) async throws -> (n: Int, name: String, path: String) {
        let d = try map(try await call("articleMediaSlot", ["cid": cid, "aid": aid, "kind": cover ? "c" : "a"]))
        guard let name = d["name"] as? String, let path = d["path"] as? String,
              path == "chat/\(cid)/\(name)", name.hasPrefix(aid + "-") else { throw ArticleError(reason: nil) }
        return (ArticleCoding.int(d["n"], in: 1...399) ?? 0, name, path)
    }

    // MARK: Publish, edit, delete

    /// Publishes a NEW draft. Sends the document ON SCREEN (`doc`), not the last save (R10).
    static func publish(cid: String, aid: String, drev: Int, opId: String, doc: [String: Any],
                        silent: Bool) async throws -> Int {
        let d = try map(try await call("articlePublish", [
            "cid": cid, "aid": aid, "drev": drev, "opId": opId, "doc": doc, "silent": silent,
        ], timeout: sendTimeout))
        let rev = ArticleCoding.int(d["rev"], in: 1...1_000_000) ?? 1
        DiagLog.add("ARTICLE# publish cid=\(cid.suffix(5)) aid=\(aid.suffix(5)) rev=\(rev)")
        return rev
    }

    /// Opens (or takes over) the working copy of a published article.
    static func editStart(cid: String, aid: String, takeOver: Bool = false) async throws -> ArticleEditStart {
        var data: [String: Any] = ["cid": cid, "aid": aid]
        if takeOver { data["takeOver"] = true }
        let d = try map(try await call("articleEditStart", data))
        if let uid = d["editingBy"] as? String {
            return .editingBy(uid: uid, name: d["editingByName"] as? String, savedAt: ArticleTime.date(d["savedAt"]))
        }
        guard let raw = d["draft"] as? [String: Any] else { throw ArticleError(reason: nil) }
        var draft = decodeDraft(raw, cid: cid, aid: aid)
        if let drev = ArticleCoding.int(d["drev"], in: 0...Int(Int32.max)) { draft.drev = drev }
        return .draft(drev: draft.drev, draft: draft)
    }

    /// Swaps the working copy in as `rev + 1`. `force` only after "Replace their changes?".
    static func update(cid: String, aid: String, drev: Int, opId: String, doc: [String: Any],
                       force: Bool = false) async throws -> Int {
        var data: [String: Any] = ["cid": cid, "aid": aid, "drev": drev, "opId": opId, "doc": doc]
        if force { data["force"] = true }
        let d = try map(try await call("articleUpdate", data, timeout: sendTimeout))
        let rev = ArticleCoding.int(d["rev"], in: 1...1_000_000) ?? 1
        DiagLog.add("ARTICLE# update cid=\(cid.suffix(5)) aid=\(aid.suffix(5)) rev=\(rev) force=\(force)")
        return rev
    }

    /// Deletes a published article (the card becomes the normal tombstone; the server cleans up).
    static func delete(cid: String, aid: String, opId: String) async throws {
        _ = try await call("articleDelete", ["cid": cid, "aid": aid, "opId": opId])
        DiagLog.add("ARTICLE# delete cid=\(cid.suffix(5)) aid=\(aid.suffix(5))")
    }

    // MARK: Reading

    /// Published articles of a channel, newest first. `before` = the last row's publish time.
    static func list(cid: String, before: Date? = nil, limit: Int = 20) async throws -> [ArticleListItem] {
        var data: [String: Any] = ["cid": cid, "limit": min(max(limit, 1), 20)]
        if let before { data["before"] = ArticleTime.millis(before) }
        let raw = try await call("articleList", data)
        let rows = (raw as? [Any]) ?? ((raw as? [String: Any])?["articles"] as? [Any]) ?? []
        return rows.compactMap { any -> ArticleListItem? in
            guard let r = any as? [String: Any], let aid = r["aid"] as? String else { return nil }
            return ArticleListItem(aid: aid, title: ArticleCodec.oneLine(r["title"], max: 120),
                                   sum: ArticleCodec.oneLine(r["sum"], max: 280),
                                   mins: ArticleCoding.int(r["mins"], in: 1...250) ?? 1,
                                   coverK: r["coverK"] as? String, coverBh: ArticleCoding.blurhash(r["coverBh"]),
                                   publishedAt: ArticleTime.date(r["publishedAt"]),
                                   edited: ArticleCoding.bool(r["edited"]) ?? false)
        }
    }

    /// Kept versions of an article (channel admins).
    static func history(cid: String, aid: String) async throws -> [ArticleHistoryEntry] {
        let raw = try await call("articleHistory", ["cid": cid, "aid": aid])
        let rows = (raw as? [Any]) ?? ((raw as? [String: Any])?["versions"] as? [Any]) ?? []
        return rows.compactMap { any -> ArticleHistoryEntry? in
            guard let r = any as? [String: Any], let rev = ArticleCoding.int(r["rev"], in: 1...1_000_000) else { return nil }
            return ArticleHistoryEntry(rev: rev, savedAt: ArticleTime.date(r["savedAt"]), eb: r["eb"] as? String,
                                       why: r["why"] as? String ?? "edit")
        }
    }

    /// One kept version's body.
    static func historyBody(cid: String, aid: String, rev: Int) async throws -> ArticleDoc {
        let d = try map(try await call("articleHistory", ["cid": cid, "aid": aid, "rev": rev]))
        let body = (d["body"] as? [String: Any]) ?? d
        return ArticleCodec.decodeDoc(body, context: .init(cid: cid, aid: aid))
    }

    /// The live body for a card. Cache first when the cached copy is the card's revision; otherwise one
    /// read (server, falling back to the cache when offline). `card` must be the LIVE card: a deleted
    /// post has none, and then nothing is shown.
    static func fetchBody(cid: String, aid: String, card: ArticleCard) async throws -> ArticleBodyResult {
        let ref = FirestoreHub.db.collection("conversations").document(cid).collection("articles").document(aid)
        let ctx = ArticleCodec.Context(cid: cid, aid: aid)
        var cached: ArticleDoc?
        if let snap = try? await ref.getDocument(source: .cache), snap.exists, let data = snap.data() {
            let doc = ArticleCodec.decodeDoc(data, context: ctx)
            if doc.rev == card.rev { return ArticleBodyResult(doc: doc, fromCache: true, stale: false) }
            cached = doc
        }
        do {
            let snap = try await ref.getDocument(source: .default)
            guard snap.exists, let data = snap.data() else { throw ArticleError(reason: .gone) }
            let doc = ArticleCodec.decodeDoc(data, context: ctx)
            DiagLog.add("ARTICLE# body cid=\(cid.suffix(5)) aid=\(aid.suffix(5)) rev=\(doc.rev ?? 0) cache=\(snap.metadata.isFromCache)")
            let stale = snap.metadata.isFromCache && (doc.rev ?? 0) < card.rev
            return ArticleBodyResult(doc: doc, fromCache: snap.metadata.isFromCache, stale: stale)
        } catch {
            let e = ArticleError(error)
            if e.offline, let cached { return ArticleBodyResult(doc: cached, fromCache: true, stale: true) }
            throw e
        }
    }

    /// Fetches the body into Firestore's cache only (prefetch on Wi-Fi, 4.2.8). Errors are ignored.
    static func prefetchBody(cid: String, aid: String, card: ArticleCard) async {
        _ = try? await fetchBody(cid: cid, aid: aid, card: card)
    }

    /// Counts one view of the card's post when the reader opens it and the post was never on screen.
    static func noteOpened(cid: String, aid: String) {
        ChannelViewQueue.shared.note(cid: cid, ids: [aid])
    }

    // MARK: Decoding a draft reply

    static func decodeDraft(_ raw: [String: Any], cid: String, aid: String) -> ArticleDraft {
        let doc = ArticleCodec.decodeDoc(raw, context: .init(cid: cid, aid: aid))
        return ArticleDraft(
            aid: aid,
            mode: (raw["mode"] as? String).flatMap(ArticleDraftMode.init(rawValue:)) ?? .new,
            baseRev: ArticleCoding.int(raw["baseRev"], in: 1...1_000_000),
            drev: ArticleCoding.int(raw["drev"], in: 0...Int(Int32.max)) ?? 1,
            doc: doc,
            by: raw["by"] as? String,
            localId: raw["localId"] as? String,
            savedAt: ArticleTime.date(raw["savedAt"]),
            savedBy: raw["savedBy"] as? String,
            dev: raw["dev"] as? String,
            takenFrom: raw["takenFrom"] as? String,
            takenAt: ArticleTime.date(raw["takenAt"]))
    }
}
