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
    case plain, like, dislike, love, fire, party, poop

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
        }
    }

    /// Plain has no colour, no stickers and no tilt: only the blurred photo under a light veil.
    var themed: Bool { self != .plain }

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
        }
    }

    /// What the tile in the picker shows: the first sticker (Plain: none).
    var tileEmoji: String? { emoji.first }
}

enum ScratchCard {
    /// The wire version this build writes and reads.
    static let version = 1

    /// The map written on the message.
    static func wire(_ cover: ScratchCover) -> [String: Any] { ["v": version, "cover": cover.rawValue] }

    /// The cover id read from a message's `scratch` value, nil when there is none. A cover this build
    /// does not know (a later theme) still covers the photo, drawn as Plain: hiding is the promise.
    /// So is any other shape a writer might send: a bare cover id ("fire") is that cover, and any
    /// other value that is there (`true`, a number, a map with no cover) covers as Plain. Only no
    /// value, null or an explicit `false` leaves the photo open.
    static func parse(_ raw: Any?) -> String? {
        guard let raw, !(raw is NSNull) else { return nil }
        if let d = raw as? [String: Any] {
            let c = d["cover"] as? String ?? ""
            return (ScratchCover(rawValue: c) ?? .plain).rawValue
        }
        if let c = raw as? String {
            return (ScratchCover(rawValue: c) ?? .plain).rawValue
        }
        if let b = raw as? Bool, b == false { return nil }
        return ScratchCover.plain.rawValue
    }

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

/// Which received scratch photos were revealed ON THIS PHONE, keyed "<cid>|<mid>". Cleared at
/// sign-out (`SessionWipe`). Bounded, newest kept. Locked: the row builders may ask off main.
/// The cap is high (an entry is ~60 bytes, 12000 is under 1 MB) so a busy account, or one with many
/// disappearing cards, does not push out a card it still has and make it scratch a second time.
enum ScratchReveal {
    private static let key = "scratch.revealed.v1"
    private static let cap = 12000
    private static let lock = NSLock()
    private static var mirror: Set<String>?

    private static func k(_ cid: String, _ mid: String) -> String { "\(cid)|\(mid)" }

    static func isRevealed(cid: String, mid: String) -> Bool {
        lock.withLock {
            if let m = mirror { return m.contains(k(cid, mid)) }
            let m = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
            mirror = m
            return m.contains(k(cid, mid))
        }
    }

    static func mark(cid: String, mid: String) {
        lock.withLock {
            var ids = UserDefaults.standard.stringArray(forKey: key) ?? []
            let id = k(cid, mid)
            guard !ids.contains(id) else { return }
            ids.append(id)
            if ids.count > cap { ids.removeFirst(ids.count - cap) }
            UserDefaults.standard.set(ids, forKey: key)
            mirror = Set(ids)
        }
    }

    static func clear() {
        lock.withLock {
            UserDefaults.standard.removeObject(forKey: key)
            mirror = []
        }
    }
}
