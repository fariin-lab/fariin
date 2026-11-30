import Foundation
import UIKit
import FirebaseAuth

// SCRATCH CARD PHOTOS (owner 2026-11-29, fariin-plans/FEATURES.md "Scratch Card photos").
//
// A photo sent under a scratch-off cover: the friend rubs the cover away with a finger to see it.
// The message carries `scratch: {v: 1, cover: "<id>"}` next to the usual image fields. The photo is
// sealed and uploaded exactly as any other photo; the cover is only drawn on the phone, so nothing
// about the picture leaves the device in a different form.
//
// SENDING one is the Fariin Plus feature `scratchCard` (2026-11-29, plusConfig, set in the panel):
// off = no button, plus = members only (others see the button with the Plus star, a tap opens the
// gate), free = everyone who can see Plus. It replaced a remote flag of the same name, as no other
// Plus feature has one. RECEIVING and scratching one stays free for everyone. Android and older iOS
// builds do not know the field yet and show the photo open, so the panel keeps it off until Android
// draws the cover.

/// The covers a sender can pick. The raw value is the wire id (shared with Android).
enum ScratchCover: String, CaseIterable, Identifiable {
    /// `gift` (owner 2026-11-30): not rubbed. Red wrapping paper and a gold ribbon the friend pulls
    /// down to unwrap (`GiftWrap`). A build that does not know "gift" draws it as Plain (`parse`).
    case plain, like, dislike, love, fire, party, poop, gift

    var id: String { rawValue }

    var title: String {
        switch self {
        case .plain: return "Plain"
        case .like: return "Like"
        case .dislike: return "Dislike"
        case .love: return "Love"
        case .fire: return "Fire"
        case .party: return "Party"
        case .poop: return "Poop"
        case .gift: return "Gift"
        }
    }

    /// The theme's stickers (none on Plain).
    var emoji: [String] {
        switch self {
        case .plain: return []
        case .like: return ["👍", "👌", "🤝"]
        case .dislike: return ["👎", "🚫", "⛔️", "❌"]
        case .love: return ["💗", "💖", "💕", "💘", "❤️", "🥰", "😍", "😘"]
        case .fire: return ["🔥", "💥", "⚡"]
        case .party: return ["🎉", "🎊", "🎁", "🎈"]
        case .poop: return ["💩", "🤡", "🤮"]
        case .gift: return []   // wrapping paper, no stickers
        }
    }

    /// Plain has no colour, no stickers and no tilt: only the blurred photo under its spoiler dust (`ScratchDust`).
    /// Gift is not themed either: it draws its own opaque wrapping paper (`GiftWrap`), no tint.
    var themed: Bool { self != .plain && self != .gift }

    /// Unwrapped by pulling the ribbon down, not rubbed.
    var isGift: Bool { self == .gift }

    /// Three soft stops for the diagonal gradient (top-left, middle, bottom-right): the approved
    /// demo's values exactly (fariin-plans/scratch-card-demo.html), so both apps draw the same card.
    var gradient: [UIColor] {
        func c(_ hex: UInt32) -> UIColor {
            UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        switch self {
        case .plain: return []
        case .like: return [c(0xD6EAFF), c(0xA6CCF7), c(0xCFE4FF)]
        case .dislike: return [c(0xE8E9EF), c(0xC2C6D3), c(0xDCDFE8)]
        case .love: return [c(0xFFE1EB), c(0xFFB0C7), c(0xFFD2DF)]
        case .fire: return [c(0xFFE7B2), c(0xFFAE88), c(0xFFD29C)]
        case .party: return [c(0xE9DCFF), c(0xC8E5FF), c(0xFFF0C4)]
        case .poop: return [c(0xF5E8D6), c(0xDBBD99), c(0xEFDCC4)]
        case .gift: return [c(0xE8344E), c(0xD52A44), c(0xC21F3A)]   // the wrapping paper
        }
    }

    /// What the tile in the picker shows: the first sticker (Plain: none). Also the editor tool's label.
    var tileEmoji: String? { self == .gift ? "🎁" : emoji.first }
}

enum ScratchCard {
    /// The wire version this build writes and reads.
    static let version = 1

    /// The map written on the message.
    static func wire(_ cover: ScratchCover) -> [String: Any] { ["v": version, "cover": cover.rawValue] }
    /// The same map for a stored cover id, kept as it came (a cover a later build added included).
    static func wire(id: String) -> [String: Any] { ["v": version, "cover": keptId(id)] }

    /// The cover id read from a message's `scratch` value, nil when there is none. A cover this build
    /// does not know (a later theme) still covers the photo, drawn as Plain: hiding is the promise.
    /// So is any other shape a writer might send: a bare cover id ("fire") is that cover, and any
    /// other value that is there (`true`, a number, a map with no cover) covers as Plain. Only no
    /// value, null or an explicit `false` leaves the photo open.
    ///
    /// ⛔ AN UNKNOWN COVER ID IS KEPT AS IT CAME (2026-11-30 audit), and drawn as Plain only by
    /// `cover(_:)`. Stored as "plain", it went back out as Plain in a backup and stayed Plain after
    /// an update that knows the cover. Only a well-formed id is kept (`keptId`).
    static func parse(_ raw: Any?) -> String? {
        guard let raw, !(raw is NSNull) else { return nil }
        if let d = raw as? [String: Any] {
            return keptId(d["cover"] as? String ?? "")
        }
        if let c = raw as? String {
            return keptId(c)
        }
        if let b = raw as? Bool, b == false { return nil }
        return ScratchCover.plain.rawValue
    }

    /// A cover id as stored: a known one, or any short id of lowercase letters, digits and `_` (a
    /// cover a later build added). Anything else is Plain.
    static func keptId(_ raw: String) -> String {
        let c = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if ScratchCover(rawValue: c) != nil { return c }
        let ok = !c.isEmpty && c.count <= 32 && c.unicodeScalars.allSatisfy { idChars.contains($0) }
        return ok ? c : ScratchCover.plain.rawValue
    }
    private static let idChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_")

    /// The cover for a stored id (unknown → Plain).
    static func cover(_ id: String?) -> ScratchCover? {
        guard let id else { return nil }
        return ScratchCover(rawValue: id) ?? .plain
    }

    /// What this account may do with the Scratch Card button (Plus feature `scratchCard`): `.off`
    /// hides it, `.locked` shows it with the Plus star and opens the gate, `.on` sends. Plus hidden
    /// for this account reads `.off` (PlusStore.state).
    @MainActor static var sendState: PlusStore.State { PlusStore.shared.state(plusFeature) }
    /// The Plus feature id (plusConfig features, the panel's row, PlusGate and the previews).
    static let plusFeature = "scratchCard"

    /// The bubble draws the cover: a scratch photo of mine (always, I need no scratching), or one I
    /// received and have not revealed on this phone yet.
    static func showsCover(_ m: Message, cid: String, me: String) -> Bool {
        guard m.scratch != nil, !m.deleted else { return false }
        return m.authorId == me || !ScratchReveal.isRevealed(cid: cid, mid: m.id)
    }

    /// The photo is still hidden from ME: received, not revealed here. Its picture must not open in
    /// a viewer, a gallery, a reply thumbnail or a save until the cover has been scratched away.
    static func hidesPhoto(_ m: Message, cid: String, me: String) -> Bool {
        guard m.scratch != nil, !m.deleted else { return false }
        return m.authorId != me && !ScratchReveal.isRevealed(cid: cid, mid: m.id)
    }

    /// The same, for callers that do not hold the signed-in uid.
    /// Every ordinary photo returns at once: the uid (a hop onto the auth queue) is read only for a
    /// message that is a Scratch Card at all.
    static func hidesPhoto(_ m: Message, cid: String) -> Bool {
        guard m.scratch != nil, !m.deleted else { return false }
        return hidesPhoto(m, cid: cid, me: Auth.auth().currentUser?.uid ?? "")
    }
}

/// Which received scratch photos each ACCOUNT revealed on this phone, keyed "<cid>|<mid>".
/// A reveal belongs to the account (owner 2026-11-30: signing out and back in to the same account
/// covered his photos again). So the list is kept per uid under "scratch.revealed.v2.<uid>" and is
/// NOT wiped at sign-out: it holds only ids, no picture or text. Another account on this phone reads
/// its own key and never sees these reveals. Not synced: a reveal on another phone is not known here.
/// Bounded, newest kept. Locked: the row builders may ask off main.
/// The cap is high (an entry is ~60 bytes, 12000 is under 1 MB) so a busy account, or one with many
/// disappearing cards, does not push out a card it still has and make it scratch a second time.
enum ScratchReveal {
    /// The old phone-wide list. It was cleared at every sign-out, so what is left in it belongs to
    /// the signed-in account: moved into that account's own list on its first read, then removed.
    private static let legacyKey = "scratch.revealed.v1"
    private static let keyPrefix = "scratch.revealed.v2."
    private static let cap = 12000
    private static let lock = NSLock()
    private static var mirror: Set<String>?
    private static var mirrorUid: String?

    private static func k(_ cid: String, _ mid: String) -> String { "\(cid)|\(mid)" }
    private static func storeKey(_ uid: String) -> String { keyPrefix + uid }
    private static var currentUid: String { Auth.auth().currentUser?.uid ?? "" }

    /// The account's stored list, with the old phone-wide list folded in once. Call under `lock`.
    private static func loadIds(_ uid: String) -> [String] {
        let d = UserDefaults.standard
        var ids = d.stringArray(forKey: storeKey(uid)) ?? []
        if let old = d.stringArray(forKey: legacyKey) {
            let have = Set(ids)
            ids = old.filter { !have.contains($0) } + ids
            if ids.count > cap { ids.removeFirst(ids.count - cap) }
            d.set(ids, forKey: storeKey(uid))
            d.removeObject(forKey: legacyKey)
        }
        return ids
    }

    static func isRevealed(cid: String, mid: String) -> Bool {
        let uid = currentUid
        guard !uid.isEmpty else { return false }
        return lock.withLock {
            if mirrorUid == uid, let m = mirror { return m.contains(k(cid, mid)) }
            let m = Set(loadIds(uid))
            mirror = m
            mirrorUid = uid
            return m.contains(k(cid, mid))
        }
    }

    static func mark(cid: String, mid: String) {
        let uid = currentUid
        guard !uid.isEmpty else { return }
        lock.withLock {
            var ids = loadIds(uid)
            let id = k(cid, mid)
            guard !ids.contains(id) else { return }
            ids.append(id)
            if ids.count > cap { ids.removeFirst(ids.count - cap) }
            UserDefaults.standard.set(ids, forKey: storeKey(uid))
            mirror = Set(ids)
            mirrorUid = uid
        }
    }

    /// Chat backup / phone-to-phone transfer (A23, 2026-11-30): the account's reveals as
    /// cid -> [mid], read for the backup writer (which keeps only the ids of rows it backs up).
    /// Takes the uid the backup is for; empty for no uid.
    static func revealedByChat(uid: String) -> [String: Set<String>] {
        guard !uid.isEmpty else { return [:] }
        let ids = lock.withLock { loadIds(uid) }
        var out: [String: Set<String>] = [:]
        for id in ids {
            guard let bar = id.firstIndex(of: "|") else { continue }
            let cid = String(id[..<bar]), mid = String(id[id.index(after: bar)...])
            guard !cid.isEmpty, !mid.isEmpty else { continue }
            out[cid, default: []].insert(mid)
        }
        return out
    }

    /// Restore / transfer: fold the backup's reveals into the account's list in one write. Only
    /// for the signed-in account (another uid's list is never written from here). Restored ids
    /// go in front (older), so the cap drops them before a reveal made on this phone.
    static func markMany(uid: String, byChat: [String: [String]]) {
        guard !uid.isEmpty, uid == currentUid, !byChat.isEmpty else { return }
        lock.withLock {
            var ids = loadIds(uid)
            let have = Set(ids)
            var add: [String] = []
            var seen = Set<String>()
            for (cid, mids) in byChat where !cid.isEmpty && !cid.contains("|") && cid.count <= 200 {
                for mid in mids where !mid.isEmpty && !mid.contains("|") && mid.count <= 200 {
                    let id = k(cid, mid)
                    if !have.contains(id), seen.insert(id).inserted { add.append(id) }
                }
            }
            guard !add.isEmpty else { return }
            ids = add + ids
            if ids.count > cap { ids.removeFirst(ids.count - cap) }
            UserDefaults.standard.set(ids, forKey: storeKey(uid))
            mirror = Set(ids)
            mirrorUid = uid
        }
    }

    /// Sign-out: forget only the in-memory copy. The stored per-account list stays, so the same
    /// account signing in again keeps its reveals; the next read loads whichever account is in.
    ///
    /// ⛔ The old phone-wide list goes at every sign-out (2026-11-30 audit). It is folded into the
    /// first account that reads reveals; one still here now was never read by the account leaving,
    /// and left in place it would be folded into the NEXT account on this phone, which would then
    /// see the leaving account's cards open. The wipe runs after Auth's sign-out, so there is no
    /// uid to fold it into here: it is dropped.
    static func clear() {
        lock.withLock {
            UserDefaults.standard.removeObject(forKey: legacyKey)
            mirror = nil
            mirrorUid = nil
        }
    }
}
