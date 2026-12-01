import Foundation

// ⛔ THE CHAT STICKER KEYBOARD — owner 2026-10-17 ("go build"). Shared types between the keyboard
// (StickerStore, StickerKeyboardView, StickerPlayer) and the message side (sending, the sticker row,
// StickerCreator). Art: Fariin's own, drawn for the app (packs in Resources/Stickers/packs).
//
// ⛔ VIDEO STICKERS AND THE SERVER LIBRARY — owner 2026-12-01 (vsticker SPEC.md 1.2). A sticker I make
// can now be a short square video, and every sticker I make is kept on our own server once (sealed),
// not uploaded again for each send. Every new field below is OPTIONAL with a nil default, so:
//   • the old `index.json` (and the account copy in Storage `userStickers/{uid}/index.json`) still
//     decodes here, and an OLD build still decodes a list this build wrote (it ignores keys it does
//     not know);
//   • every existing `Sticker(source:packId:stickerId:emoji:animated:)` call still compiles.
// `Source` stays two cases on purpose: an old build that meets a third case would fail to decode the
// WHOLE favorites list. A public sticker is `.bundled` with `packId == "pub"` (an old build then draws
// its https poster, verified in StickerRowView). Upload and sharing state are NOT stored here (they
// change while the sticker is shown, and would make one sticker two different values): they live in
// `StickerLibrary` records, read through `uploadState` / `pubState` below.

/// One sticker. A bundled one is drawn by every phone from its own copy of the pack, so a message
/// carries only `packId` + `stickerId`; a sticker I made is a transparent PNG (or, since 2026-12-01, a
/// square MP4 with a still poster) that travels through the encrypted media path like a photo.
struct Sticker: Codable, Hashable, Identifiable {
    enum Source: String, Codable { case bundled, mine }

    let source: Source
    let packId: String          // bundled pack id, "mine" (made / saved), or "pub" (public, by sha)
    let stickerId: String       // file stem inside the pack, a UUID / sid for mine, the sha for pub
    let emoji: String           // the emoji it stands for (search, reply label, push text)
    let animated: Bool          // false for a video sticker (old builds must not animate its poster)

    // MARK: 2026-12-01 video stickers + library (all optional; see the note at the top)

    /// "image" or "video". nil = image (every sticker made before 2026-12-01).
    var kind: String? = nil
    /// Video length in ms, 500...3000.
    var durMs: Int? = nil
    /// Main file size in bytes (the MP4 or the PNG), for the quota line.
    var bytes: Int? = nil
    /// The public sticker's sha (hex 64) when it was shared to Popular or saved from it.
    var sha: String? = nil
    /// 24 x 24 JPEG, base64 (<= 1200 chars): the first thing a tile draws. Kept on this phone only for
    /// a private sticker; plain on the server only for a public one.
    var mini: String? = nil
    /// 1-3 emoji, the first one == `emoji`.
    var emojis: [String]? = nil
    /// 0-10 search words, already normalized.
    var keywords: [String]? = nil
    /// "made" | "chat" | "saved" | "popular" | "legacy" (`StickerOrigin`). Only "made" (and a
    /// confirmed "legacy") may ever be shared to Popular.
    var origin: String? = nil
    /// On an edited sticker: the id it replaced (its origin is copied, never chosen).
    var sourceSid: String? = nil
    /// Seconds since 1970 when it was made or saved.
    var createdAt: Double? = nil

    var id: String { "\(packId)/\(stickerId)" }
}

extension Sticker {
    /// A square video sticker (MP4 + still poster).
    var isVideo: Bool { kind == StickerKind.video.rawValue }
    /// A public sticker, named by its sha.
    var isPublic: Bool { packId == StickerPackIds.pub }
    /// Made or kept by me (it has a file of its own on this phone).
    var isMine: Bool { source == .mine }
    var originValue: StickerOrigin? { origin.flatMap(StickerOrigin.init(rawValue:)) }
    /// Origin that may ever reach Popular (SPEC 6: chat / saved / popular never do). Since SPEC 17
    /// the phone sends only `.made` copies, and only when the server picked one.
    var mayPublish: Bool {
        guard isMine else { return false }
        switch originValue {
        case .made, .legacy: return true
        default: return false
        }
    }

    /// The same sticker with the new fields filled (the stored lets cannot be set one by one).
    func with(kind: StickerKind? = nil, durMs: Int? = nil, bytes: Int? = nil, sha: String? = nil,
              mini: String? = nil, emojis: [String]? = nil, keywords: [String]? = nil,
              origin: StickerOrigin? = nil, sourceSid: String? = nil, createdAt: Double? = nil) -> Sticker {
        var s = self
        if let kind { s.kind = kind.rawValue }
        if let durMs { s.durMs = durMs }
        if let bytes { s.bytes = bytes }
        if let sha { s.sha = sha }
        if let mini { s.mini = mini }
        if let emojis { s.emojis = emojis }
        if let keywords { s.keywords = keywords }
        if let origin { s.origin = origin.rawValue }
        if let sourceSid { s.sourceSid = sourceSid }
        if let createdAt { s.createdAt = createdAt }
        return s
    }
}

enum StickerKind: String, Codable {
    case image, video
}

enum StickerOrigin: String, Codable {
    case made       // made in the maker on this account
    case chat       // kept from a chat before 2026-12-01 build (the old "Save to Favorites")
    case saved      // "Add to my stickers" on somebody's private sticker (re-sealed with my key)
    case popular    // saved from Popular / search (points at the public file, no copy)
    case legacy     // migrated from the old index.json: made or kept, cannot tell (SPEC 2.5)
}

enum StickerPackIds {
    static let mine = "mine"
    static let pub = "pub"
}

/// The video sticker file (SPEC D1). One place for every number the maker, the player, the cache and
/// the send check against; the server re-checks all of them.
enum VideoStickerSpec {
    static let side = 512
    static let fps: Int32 = 30
    static let minDuration: Double = 0.5
    static let maxDuration: Double = 3.0
    static let minDurMs = 500
    static let maxDurMs = 3000
    /// The size the encoder aims for, and the hard cap (one re-encode in between).
    static let targetBytes = 300 * 1024
    static let maxBytes = 400 * 1024
    /// Image sticker main file cap.
    static let maxImageBytes = 512 * 1024
    static let maxPosterBytes = 80 * 1024
    static let maxThumbBytes = 20 * 1024
    static let maxMiniChars = 1200
    /// The rounded mask on a video sticker, as a share of its side (SPEC D2).
    static let cornerFraction: CGFloat = 0.22
    static let maxEmojis = 3
    static let maxKeywords = 10
}

/// A pack as the keyboard lists it.
struct StickerPack: Identifiable, Hashable {
    let id: String
    let title: String
    let stickers: [Sticker]
}

/// Recently used, as both references keep it: newest first, no duplicates, capped.
enum StickerLimits {
    static let recents = 20
    /// The private library (SPEC 2.2; the server's own numbers win, these only word the hint early).
    static let library = 300
    static let libraryBytes = 120 * 1024 * 1024
}

/// THE VIDEO / LIBRARY FIELDS OF A STICKER MESSAGE (SPEC 1.4, 2026-12-01). On the wire they are
/// `stickerKind`, `stkVideoUrl`, `stkVideoEnc {n}`, `stkDurMs`, `stkMini`, `stkMetaEnc`. New names on
/// purpose: `videoUrl`, `thumbUrl`, `duration`, `durMs` and `mini` are NEVER put on a sticker message,
/// because old and new builds read `videoUrl` on chat videos (media tab, auto-download, Save to
/// Photos, delete-for-everyone clean-up). `imageUrl` (+ `enc`) stays the still poster, so an old build
/// draws a picture. Message keeps all of it in one optional value (`Message.stickerWire`).
struct StickerWire: Codable, Equatable, Hashable {
    var kind: String? = nil        // "video"; nil = image
    var videoUrl: String? = nil    // https MP4 (sealed for a private sticker)
    var videoNonce: String? = nil  // private only: the MP4's secretbox nonce; its key is the one `enc` wraps
    var durMs: Int? = nil
    var mini: String? = nil        // public only: 24 px JPEG base64
    var metaEnc: String? = nil     // private only: secretbox(JSON{mini}) under the sticker key

    var isVideo: Bool { kind == StickerKind.video.rawValue }
    var isEmpty: Bool {
        kind == nil && videoUrl == nil && videoNonce == nil && durMs == nil && mini == nil && metaEnc == nil
    }

    /// Read from a message document. Anything malformed is dropped field by field, never trusted:
    /// the rules check the same shapes, this guards an old cache or a hand-made document.
    init?(data: [String: Any], pack: String?) {
        var w = StickerWire()
        if let k = data["stickerKind"] as? String, k == StickerKind.video.rawValue { w.kind = k }
        // https (the sticker host, or a per-message upload on Storage), or a per-message group upload
        // on R2 ("r2:chat/...", read through a signed link like any chat file).
        if let u = data["stkVideoUrl"] as? String, u.count <= 512,
           (u.hasPrefix("https://") && URL(string: u) != nil) || u.hasPrefix("r2:chat/") {
            w.videoUrl = u
        }
        if let e = data["stkVideoEnc"] as? [String: Any], let n = e["n"] as? String,
           let raw = Data(base64Encoded: n), raw.count == 24 {
            w.videoNonce = n
        }
        if let d = (data["stkDurMs"] as? NSNumber)?.doubleValue, d.isFinite {
            w.durMs = Int(min(max(d, Double(VideoStickerSpec.minDurMs)), 3100))
        }
        if pack != StickerPackIds.mine, let m = data["stkMini"] as? String,
           !m.isEmpty, m.count <= VideoStickerSpec.maxMiniChars {
            w.mini = m
        }
        if let m = data["stkMetaEnc"] as? String, !m.isEmpty, m.count <= 2000 { w.metaEnc = m }
        // A video sticker without its MP4 is drawn as its poster; the kind stays so it is labelled right.
        guard !w.isEmpty else { return nil }
        self = w
    }

    init(kind: String? = nil, videoUrl: String? = nil, videoNonce: String? = nil, durMs: Int? = nil,
         mini: String? = nil, metaEnc: String? = nil) {
        self.kind = kind; self.videoUrl = videoUrl; self.videoNonce = videoNonce
        self.durMs = durMs; self.mini = mini; self.metaEnc = metaEnc
    }

    /// The message fields to write (and the chat backup's, WireBody).
    var wire: [String: Any] {
        var d: [String: Any] = [:]
        if let kind { d["stickerKind"] = kind }
        if let videoUrl { d["stkVideoUrl"] = videoUrl }
        if let videoNonce { d["stkVideoEnc"] = ["n": videoNonce] }
        if let durMs { d["stkDurMs"] = durMs }
        if let mini { d["stkMini"] = mini }
        if let metaEnc { d["stkMetaEnc"] = metaEnc }
        return d
    }

    /// The MP4's EncMeta: the poster's `enc` (same wrapped key) with the MP4's own nonce. nil for a
    /// public sticker (no `enc`) or when the nonce is missing.
    func videoMeta(from enc: EncMeta?) -> EncMeta? {
        guard let enc, !enc.isPlain, let videoNonce else { return nil }
        var m = EncMeta(v: enc.v, n: videoNonce, k: enc.k, kn: enc.kn, w: enc.w, a: enc.a)
        m.fk = enc.fk   // a row restored from a chat backup carries its open key (L-4)
        return m
    }
}
