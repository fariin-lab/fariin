import Foundation

// ⛔ LIBRARY STICKER FILES ARE SHARED BY MANY MESSAGES — video stickers, owner 2026-12-01 (vsticker
// SPEC 2.1, R3, check 13.8). A sticker I keep is ONE sealed file on the sticker host that every message
// sending it points at. So NO message-delete path may ever delete it: delete-for-everyone of one
// sticker message must leave the same sticker playing in every other chat. Every delete path asks
// `isLibraryStickerUrl` first and skips a match. The server sweeps (`stkSweepDeleted`) own those files.
enum StickerURLs {
    /// R2 key prefixes of sticker files (`stk/u/{libId}/{sid}.m|.p|.t`, `stk/pub/{sha}.*`, `stk/l/*`).
    static let keyPrefix = "stk/"

    /// True for any file on the sticker host, or any https path under `stk/`. Never delete these.
    static func isLibraryStickerUrl(_ url: String?) -> Bool {
        guard let url, let u = URL(string: url), u.scheme?.lowercased() == "https" else { return false }
        if let host = StickerConfig.shared.host, u.host?.lowercased() == host { return true }
        return u.path.hasPrefix("/" + keyPrefix)
    }

    /// A private video sticker's MP4 link from a MESSAGE (deep check M2): fetched on delivery without
    /// a tap, so only places we run are taken. Our sticker host (exactly that host), or this chat's
    /// own file (`r2:chat/{cid}/...` or our Storage under `chat/{cid}/`). Anything else (a sender's
    /// own server) is never fetched: it would learn the reader's address and when the message arrived.
    static func isTrustedPrivateVideoLink(_ link: String, cid: String) -> Bool {
        if let path = ChatService.originPath(ofDownloadURL: link) {
            return path.hasPrefix("chat/\(cid)/")
        }
        guard let u = URL(string: link), u.scheme?.lowercased() == "https",
              let host = StickerConfig.shared.host, u.host?.lowercased() == host else { return false }
        return u.path.hasPrefix("/" + keyPrefix + "u/")
    }

    /// The https link of an R2 key on the sticker host. nil = no host named yet.
    static func url(forKey key: String) -> String? {
        guard let host = StickerConfig.shared.host, isSafeKey(key) else { return nil }
        return "https://\(host)/\(key)"
    }

    /// The R2 key of a sticker host link (the inverse of `url(forKey:)`).
    static func key(of url: String) -> String? {
        guard isLibraryStickerUrl(url), let u = URL(string: url) else { return nil }
        let k = String(u.path.dropFirst())
        return isSafeKey(k) ? k : nil
    }

    /// The Popular list snapshot and the removed list (SPEC 2.1 `stk/l/`).
    static func listURL(_ list: String, page: Int) -> URL? {
        url(forKey: "stk/l/\(list)_\(page).json").flatMap(URL.init(string:))
    }
    static var removedURL: URL? { url(forKey: "stk/l/removed.json").flatMap(URL.init(string:)) }

    /// A public sticker's files, content-addressed by sha (SPEC 2.1): video `{sha}.mp4` + `{sha}.p.jpg`
    /// + `{sha}.t.jpg`, image `{sha}.webp` + `{sha}.p.webp` + `{sha}.t.png`. nil = no host yet.
    static func publicMain(sha: String, kind: StickerKind) -> String? {
        url(forKey: "stk/pub/\(sha).\(kind == .video ? "mp4" : "webp")")
    }
    static func publicPoster(sha: String, kind: StickerKind) -> String? {
        url(forKey: "stk/pub/\(sha).p.\(kind == .video ? "jpg" : "webp")")
    }
    static func publicThumb(sha: String, kind: StickerKind) -> String? {
        url(forKey: "stk/pub/\(sha).t.\(kind == .video ? "jpg" : "png")")
    }

    /// A key we would write ourselves: `stk/` + letters, digits, `/ . _ -`, no `..`.
    static func isSafeKey(_ k: String) -> Bool {
        guard k.hasPrefix(keyPrefix), k.count <= 200, !k.contains("..") else { return false }
        return k.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || "/._-".contains($0) }
    }
}
