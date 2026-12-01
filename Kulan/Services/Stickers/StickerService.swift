import Foundation
import CryptoKit
import FirebaseFunctions

// ⛔ THE STICKER SERVER CALLS — video stickers, owner 2026-12-01 ("both image and video stickers
// must be saved on my server"; vsticker SPEC 3.1, 3.2). One place for every callable the sticker
// library, Popular and search use, the signed PUT of a sealed file, and the server's refusal reasons
// turned into plain words. No screen calls `httpsCallable` for stickers itself.
//
// All callables are functions-groups (me-central1), capped at 15 s (the SDK's 70 s is a stuck
// spinner). A refusal carries `details.reason` (SPEC 3.2); `StickerServiceError.message` is what the
// phone shows. Results are parsed field by field: a reply missing a field is an error, never a guess.
enum StickerService {
    private static var fns: Functions { Functions.functions(region: "me-central1") }

    // MARK: Errors -> words (SPEC 3.2)

    struct StickerServiceError: LocalizedError {
        /// The server's reason ("quota-count", "rate", ...) or a local one ("offline", "bad-reply").
        let reason: String
        var message: String { StickerService.words(for: reason) }
        var errorDescription: String? { message }
    }

    static func words(for reason: String) -> String {
        switch reason {
        case "quota-count": return "You have \(StickerLimits.library) stickers. Delete some to make room."
        case "quota-bytes": return "Your sticker space is full. Delete some stickers you made to make room."
        case "rate": return "You're making stickers very fast. Try again in a few minutes."
        case "gate-age": return "You can share stickers to Popular 7 days after you join."
        case "gate-off": return "Sharing to Popular is turned off for your account."
        case "not-own": return "You can share stickers made from your own videos and photos."
        case "too-big", "bad-file": return "Couldn't make this sticker. Try a shorter part or another video."
        case "duplicate": return "This sticker is already in Popular. We added it to your stickers."
        case "rejected": return "We couldn't share this one to Popular. It's still in your stickers."
        case "unavailable": return "This sticker is not available."
        case "offline": return "You're offline. Showing your stickers."
        default: return "Something went wrong. Try again in a moment."
        }
    }

    /// The reason inside a callable error (`details.reason`), or a local one.
    static func reason(of error: Error) -> String {
        if let e = error as? StickerServiceError { return e.reason }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return "offline" }
        guard ns.domain == FunctionsErrorDomain else { return "error" }
        // The literal "details" (see ChatPin.lockDeadline: no Mac here to prove the SDK's constant).
        if let d = ns.userInfo["details"] as? [String: Any], let r = d["reason"] as? String, !r.isEmpty { return r }
        switch FunctionsErrorCode(rawValue: ns.code) {
        case .resourceExhausted?: return "rate"
        case .unavailable?, .deadlineExceeded?: return "offline"
        case .notFound?: return "unavailable"
        default: return "error"
        }
    }

    private static func call(_ name: String, _ args: [String: Any], timeout: TimeInterval = 15) async throws -> [String: Any] {
        let callable = fns.httpsCallable(name)
        callable.timeoutInterval = timeout
        do {
            let res = try await callable.call(FirestorePayload.callable(args, "sticker.\(name)"))
            return res.data as? [String: Any] ?? [:]
        } catch {
            throw StickerServiceError(reason: reason(of: error))
        }
    }

    private static var badReply: StickerServiceError { StickerServiceError(reason: "bad-reply") }

    // MARK: Library: sign, put, commit (SPEC 3.1)

    struct LibSign {
        let sid: String
        /// Signed create-only PUT links, by part ("m" main, "p" poster, "t" thumb).
        let puts: [String: URL]
        /// The headers each link was signed with, by part. The PUT must send exactly these
        /// (Content-Type, Cache-Control, If-None-Match), or storage refuses the signature.
        let headers: [String: [String: String]]
        /// The R2 keys those links write, by part.
        let keys: [String: String]
    }

    /// One signed PUT from the server: `{url, headers}` (or a bare https string from an older server).
    static func signedPut(_ v: Any?) -> (url: URL, headers: [String: String])? {
        if let s = v as? String, let u = URL(string: s), u.scheme == "https" { return (u, [:]) }
        guard let m = v as? [String: Any], let s = m["url"] as? String, let u = URL(string: s), u.scheme == "https" else {
            return nil
        }
        var h: [String: String] = [:]
        for (k, x) in (m["headers"] as? [String: Any]) ?? [:] { if let x = x as? String { h[k] = x } }
        return (u, h)
    }

    /// Quota check + signed PUT links for one new library sticker. Sizes = sealed byte counts.
    /// `clientSid` = this phone's id for it (a random lowercased UUID); the server keeps it as the sid
    /// when it is free and well formed, else answers its own (the phone then renames the sticker).
    static func libSign(kind: StickerKind, mainBytes: Int, posterBytes: Int?, thumbBytes: Int?,
                        origin: StickerOrigin, sourceSid: String?, clientSid: String? = nil) async throws -> LibSign {
        var a: [String: Any] = ["kind": kind.rawValue, "mainBytes": mainBytes, "origin": origin.rawValue]
        if let clientSid { a["clientSid"] = clientSid }
        if let posterBytes { a["posterBytes"] = posterBytes }
        if let thumbBytes { a["thumbBytes"] = thumbBytes }
        if let sourceSid { a["sourceSid"] = sourceSid }
        let d = try await call("stkLibSign", a)
        guard let sid = d["sid"] as? String, !sid.isEmpty,
              let putsRaw = d["puts"] as? [String: Any], let keysRaw = d["keys"] as? [String: Any] else { throw badReply }
        var puts: [String: URL] = [:], headers: [String: [String: String]] = [:], keys: [String: String] = [:]
        for (k, v) in putsRaw { if let p = signedPut(v) { puts[k] = p.url; headers[k] = p.headers } }
        for (k, v) in keysRaw { if let s = v as? String, StickerURLs.isSafeKey(s) { keys[k] = s } }
        guard puts["m"] != nil, keys["m"] != nil else { throw badReply }
        return LibSign(sid: sid, puts: puts, headers: headers, keys: keys)
    }

    /// One sealed file to its signed link. Create-only: a retry after a put that landed answers 412 /
    /// 409, which counts as done only when the stored length matches (the server HEADs it at commit).
    /// `headers` = the ones the link was signed with; they win over `contentType`.
    static func put(_ bytes: Data, to url: URL, contentType: String = "application/octet-stream",
                    headers: [String: String] = [:]) async throws {
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        for (k, v) in headers where k.lowercased() != "content-length" && k.lowercased() != "host" {
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.timeoutInterval = 60
        let (_, response) = try await URLSession.shared.upload(for: req, from: bytes)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(code) || code == 412 || code == 409 { return }
        throw StickerServiceError(reason: code == 0 ? "offline" : "put-\(code)")
    }

    struct LibCommit {
        let sid: String
        let kind: StickerKind
        let sha: String          // sha256 hex of the plaintext main file
        let durMs: Int?
        let emoji0: String
        let meta: String         // StickerSeal.sealMeta b64
        let n: String            // main nonce
        let npos: String?
        let nthumb: String?
        let nmeta: String
        let wrappedKey: String   // Crypto.sealKeyToSelf
        let origin: StickerOrigin
        let sourceSid: String?
    }

    /// Writes `stickerLib/{sid}` after the PUTs. Returns the server's `lib` keys as it stored them.
    @discardableResult
    static func libCommit(_ c: LibCommit) async throws -> [String: Any] {
        var a: [String: Any] = ["sid": c.sid, "kind": c.kind.rawValue, "sha": c.sha, "emoji0": c.emoji0,
                                "meta": c.meta, "n": c.n, "nmeta": c.nmeta, "wrappedKey": c.wrappedKey,
                                "origin": c.origin.rawValue]
        if let v = c.durMs { a["durMs"] = v }
        if let v = c.npos { a["npos"] = v }
        if let v = c.nthumb { a["nthumb"] = v }
        if let v = c.sourceSid { a["sourceSid"] = v }
        let d = try await call("stkLibCommit", a)
        guard d["ok"] as? Bool == true else { throw badReply }
        return d["sticker"] as? [String: Any] ?? [:]
    }

    /// Called when a message with this sticker is QUEUED (before the send), so a delete never takes
    /// a file a queued message still needs (SPEC 2.4, R12). Idempotent; best effort.
    static func libMarkSent(sid: String) async {
        _ = try? await call("stkLibMarkSent", ["sid": sid])
    }

    static func libDelete(sid: String) async throws {
        _ = try await call("stkDelete", ["sid": sid])
    }

    /// My library from the server, a page at a time (the listener on `stickerLib` is the usual path).
    static func mine(cursor: String?) async throws -> (items: [[String: Any]], next: String?) {
        var a: [String: Any] = [:]
        if let cursor { a["cursor"] = cursor }
        let d = try await call("stkMine", a)
        return (d["items"] as? [[String: Any]] ?? [], d["next"] as? String)
    }

    // MARK: Share to Popular

    /// `termsAt` = when this account agreed to the sharing rules (nil = never; publishing refuses
    /// `gate-terms` until `confirmTerms()` ran).
    struct Gate { let canPublish: Bool; let reason: String?; var termsAt: Double? = nil }

    private static var gateCache: (at: Date, uid: String, gate: Gate)?
    /// May I share to Popular now (cached 1 h per account, SPEC 3.1).
    @MainActor static func gate(force: Bool = false) async -> Gate {
        let uid = ChatService.uid
        guard StickerFeatures.publish else { return Gate(canPublish: false, reason: "gate-off") }
        if !force, let c = gateCache, c.uid == uid, Date().timeIntervalSince(c.at) < 3600 { return c.gate }
        do {
            let d = try await call("stkGate", [:])
            let terms = (d["termsAt"] as? NSNumber)?.doubleValue
            let g = Gate(canPublish: d["canPublish"] as? Bool ?? false, reason: d["reason"] as? String,
                         termsAt: (terms ?? 0) > 0 ? terms : nil)
            gateCache = (Date(), uid, g)
            return g
        } catch {
            return Gate(canPublish: false, reason: reason(of: error))
        }
    }

    /// The person agreed to the sharing rules (the first-time "Agree" alert). Sets `termsAt`.
    @MainActor static func confirmTerms() async throws {
        _ = try await call("stkConfirm", ["what": "terms"])
        if let c = gateCache, c.uid == ChatService.uid {
            var g = c.gate
            g.termsAt = Date().timeIntervalSince1970 * 1000
            gateCache = (c.at, c.uid, g)
        }
    }

    /// "I made it" on a migrated (legacy) sticker, so the server lets it be shared.
    static func confirmMade(sid: String) async throws {
        _ = try await call("stkConfirm", ["what": "made", "sid": sid])
    }

    /// Signed PUT into the quarantine for the public copy (plain bytes; the server re-encodes).
    static func publishSign(sid: String, kind: StickerKind, bytes: Int) async throws
        -> (put: URL, headers: [String: String], uploadId: String) {
        let d = try await call("stkPublishSign", ["sid": sid, "kind": kind.rawValue, "bytes": bytes])
        guard let p = signedPut(d["put"]),
              let id = d["uploadId"] as? String, !id.isEmpty else { throw badReply }
        return (p.url, p.headers, id)
    }

    /// Starts the server check; the answer arrives on `stickerTickets/{ticket}`.
    static func publish(uploadId: String, sid: String, emojis: [String], tags: [String],
                        caption: String, lang: String) async throws -> String {
        let d = try await call("stkPublish", ["uploadId": uploadId, "sid": sid,
                                              "emojis": Array(emojis.prefix(VideoStickerSpec.maxEmojis)),
                                              "tags": Array(tags.prefix(VideoStickerSpec.maxKeywords)),
                                              "caption": String(caption.prefix(60)), "lang": lang])
        guard let t = d["ticket"] as? String, !t.isEmpty else { throw badReply }
        return t
    }

    static func unpublish(sid: String) async throws {
        _ = try await call("stkUnpublish", ["sid": sid])
    }

    /// The maker's "Don't show in Popular" (`off` true) on a sticker of their own, or back (SPEC 17).
    static func noPopular(sid: String, off: Bool) async throws {
        _ = try await call("stkNoPopular", ["sid": sid, "off": off])
    }

    /// Adds a public sticker to my stickers (no file copy).
    static func save(sha: String) async throws -> PublicSticker? {
        let d = try await call("stkSave", ["sha": sha])
        return (d["sticker"] as? [String: Any]).flatMap(PublicSticker.init)
    }

    static func hideMaker(sha: String) async throws {
        _ = try await call("stkHideMaker", ["sha": sha])
    }

    /// A report on a public sticker through the one report callable (kind "sticker", SPEC 3.1).
    static func report(sha: String, category: String, note: String?) async throws {
        // The report callable has no "no_permission" category: "Shows me or someone without permission"
        // rides bullying + sub "me", which the server counts as without-permission (R9).
        var a: [String: Any] = ["kind": "sticker", "id": sha, "category": category, "platform": "ios"]
        if category == "no_permission" { a["category"] = "bullying"; a["sub"] = "me" }
        if let note, !note.isEmpty { a["note"] = String(note.prefix(500)) }
        _ = try await call("reportContent", a)
    }

    /// States of public stickers I hold, asked ONLY for shas `removed.json` names (SPEC R21).
    static func states(_ shas: [String]) async throws -> [String: String] {
        guard !shas.isEmpty else { return [:] }
        let d = try await call("stkState", ["shas": Array(shas.prefix(100))])
        var out: [String: String] = [:]
        for (k, v) in d { if let s = v as? String { out[k] = s } }
        return out
    }

    // MARK: Popular (SPEC 4: CDN JSON first, the callable when it fails)

    enum PopularList: String, CaseIterable { case top, trend, new }

    struct PopularPage {
        let gen: Int
        let items: [PublicSticker]
    }

    static func popular(_ list: PopularList, page: Int) async throws -> PopularPage {
        let page = min(max(page, 0), 4)
        if let url = StickerURLs.listURL(list.rawValue, page: page), let data = await fetchJSON(url),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let p = parsePage(obj) {
            return p
        }
        let d = try await call("stkPopular", ["list": list.rawValue, "page": page])
        guard let p = parsePage(d) else { throw badReply }
        return p
    }

    private static func parsePage(_ d: [String: Any]) -> PopularPage? {
        guard let raw = d["items"] as? [[String: Any]] else { return nil }
        let gen = (d["gen"] as? NSNumber)?.intValue ?? 0
        return PopularPage(gen: gen, items: raw.compactMap(PublicSticker.init))
    }

    /// `stk/l/removed.json`: `{gen, shas}` removed or unlisted in the last 90 days. nil = unreachable.
    static func removedList() async -> (gen: Int, shas: Set<String>)? {
        guard let url = StickerURLs.removedURL, let data = await fetchJSON(url),
              let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let shas = (d["shas"] as? [Any] ?? []).compactMap { $0 as? String }.filter(PublicSticker.isSha)
        return ((d["gen"] as? NSNumber)?.intValue ?? 0, Set(shas))
    }

    // MARK: Search (SPEC 5.3; the 250 ms debounce and the local half live in the search pane)

    struct SearchResult {
        let items: [PublicSticker]
        let next: String?
        let correctedTo: String?
        let gen: Int
    }

    /// One server search. Throws on refusal; the caller keeps the grid it has (a network error never
    /// clears a grid). Cancelling the Task cancels the wait.
    static func search(_ q: String, lang: String, cursor: String? = nil) async throws -> SearchResult {
        let query = String(q.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        guard !query.isEmpty else { return SearchResult(items: [], next: nil, correctedTo: nil, gen: 0) }
        guard StickerFeatures.search else { throw StickerServiceError(reason: "search-off") }
        var a: [String: Any] = ["q": query, "lang": lang]
        if let cursor { a["cursor"] = cursor }
        let d = try await call("stkSearch", a, timeout: 10)
        try Task.checkCancellation()
        guard let raw = d["items"] as? [[String: Any]] else { throw badReply }
        return SearchResult(items: raw.compactMap(PublicSticker.init), next: d["next"] as? String,
                            correctedTo: d["correctedTo"] as? String, gen: (d["gen"] as? NSNumber)?.intValue ?? 0)
    }

    // MARK: Helpers

    /// A small JSON file from the sticker host: the bytes of a 200, else nil (never an error page).
    private static func fetchJSON(_ url: URL) async -> Data? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        let data: Data, resp: URLResponse
        do { (data, resp) = try await MediaSession.shared.data(for: req) } catch { return nil }
        guard (resp as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty, data.count <= 2_000_000 else { return nil }
        return data
    }

    /// sha256 hex of a file's bytes (the library `sha`, and the public content address).
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// One public sticker as Popular, search and `stkSave` list it (SPEC 1.3 `stickerLists` items).
struct PublicSticker: Hashable, Identifiable {
    let sha: String
    let kind: StickerKind
    let mainUrl: String
    let posterUrl: String
    let thumbUrl: String?
    let mini: String?
    let emoji: String
    let durMs: Int?

    var id: String { sha }

    static func isSha(_ s: String) -> Bool {
        s.count == 64 && s.allSatisfy { $0.isHexDigit && ($0.isNumber || $0.isLowercase) }
    }

    init?(_ d: [String: Any]) {
        guard let sha = d["sha"] as? String, Self.isSha(sha),
              let main = d["mainUrl"] as? String, main.hasPrefix("https://"),
              let poster = d["posterUrl"] as? String, poster.hasPrefix("https://") else { return nil }
        self.sha = sha
        self.kind = (d["kind"] as? String) == StickerKind.video.rawValue ? .video : .image
        self.mainUrl = main
        self.posterUrl = poster
        let thumb = d["thumbUrl"] as? String
        self.thumbUrl = (thumb?.hasPrefix("https://") == true) ? thumb : nil
        let mini = d["mini"] as? String
        self.mini = (mini.map { !$0.isEmpty && $0.count <= VideoStickerSpec.maxMiniChars } == true) ? mini : nil
        self.emoji = (d["emoji0"] as? String) ?? ((d["emoji"] as? [String])?.first ?? "")
        self.durMs = (d["durMs"] as? NSNumber)?.intValue
    }

    /// The keyboard / send model of it: pack "pub", id = sha, never animated (a video plays as video).
    var sticker: Sticker {
        Sticker(source: .bundled, packId: StickerPackIds.pub, stickerId: sha, emoji: emoji, animated: false)
            .with(kind: kind, durMs: durMs, sha: sha, mini: mini, origin: .popular)
    }
}
