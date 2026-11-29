import CryptoKit
import Foundation

/// ⛔ CUSTOM EMOJI IN NOTIFICATIONS (owner 2026-11-29: "when someone sends a custom emoji, show the
/// actual custom emoji in the notification banner instead of a star").
///
/// A banner's words cannot hold a picture, so two things together:
/// 1. THE PICTURE: the first custom emoji of the message is hung on the banner as its attachment
///    (the picture at the banner's right edge, big when the banner is opened). The extension cannot
///    play a .tgs (no rlottie there, and ~24 MB of memory), so the APP draws a still of every custom
///    emoji once and leaves it as a PNG in the App Group (`stillFile`, Kulan/Services/NotifEmojiStills.swift);
///    the extension only copies that file. No file yet = no picture, the words still go.
/// 2. THE WORDS: every ⭐ that `fmt` marks as a custom emoji becomes a stand-in (`standIn`): the
///    built-in letter and number emoji read as their own character ("Д", "8"), a few with an
///    obvious meaning as the matching emoji (a heart, fire), the rest as one neutral emoji. A ⭐ the
///    person typed is never touched: only a position `fmt` names, and only when the character there
///    really is the alt emoji.
///
/// The extension learns which ⭐ are custom from `cf`, the message's sealed `fmt` that the server
/// puts next to `ct` when it fits (functions pushPayload.js). Without `cf` the banner keeps the ⭐.
///
/// THE CHAT LIST: when the newest message is not on this phone yet, the row only has the
/// words. The extension leaves what it learned here (`rememberLast`), so the row can draw the
/// pictures (or the stand-ins) for exactly those words (`last`).
///
/// Foundation and CryptoKit only: compiled into the app and the notification extension.
enum NotifEmoji {
    /// `CustomEmojiText.alt`, the one UTF-16 unit the words carry where a custom emoji sits.
    static let alt: unichar = 0x2B50
    /// For a custom emoji with no character of its own.
    static let neutral = "\u{2728}"   // sparkles

    struct Span: Equatable {
        let location: Int
        let key: String
    }

    // MARK: Keys

    /// The same keys `CustomReaction.isCustom` accepts: "ce_1" ... "ce_181" shipped in the app, and
    /// "cu_" + 10 lowercase letters or digits uploaded in the admin panel.
    static func isKey(_ k: String) -> Bool {
        if k.hasPrefix("cu_") {
            return k.count == 13 && k.dropFirst(3).allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
        }
        guard k.hasPrefix("ce_"), let n = Int(k.dropFirst(3)), String(n) == String(k.dropFirst(3)) else { return false }
        return n >= 1 && n <= builtInCount
    }

    static let builtInCount = 181

    // MARK: Stand-ins

    /// ce_1 ... ce_45 are a lettering set: the animation's own name says which character it draws
    /// (read from each file's "nm", e.g. "Font vector emoji Д").
    private static let lettering = Array("ДЕГАВБЁЖЗИЙКЛМНОПРСТУФЦХЧШЪЬЫЭЯЮ.0Щ12345679*8")

    /// Built-in ones whose name and layers say plainly what they show. Everything else is `neutral`.
    private static let pictured: [Int: String] = [
        46: "💬", 47: "💬", 48: "💬", 49: "😂", 53: "😢", 55: "😍", 56: "💌", 57: "❤️", 58: "🦋",
        59: "💕", 60: "❤️", 62: "❤️", 64: "🧡", 65: "❤️", 67: "💯", 68: "💯", 69: "💯", 70: "❤️",
        72: "💋", 73: "🔥", 75: "🔥", 76: "🌟", 78: "🌟", 81: "⚡", 83: "🚀", 84: "🚀", 85: "⚡",
        90: "🔗", 91: "🔗", 106: "👻", 113: "🕷️", 114: "👛", 115: "🐱", 116: "🪬", 118: "🐱",
        124: "🏠", 125: "🍀", 126: "🌼", 127: "🚕", 134: "💡", 136: "💭", 137: "🧢", 144: "⚠️",
        145: "✉️", 148: "🎲", 149: "😂", 150: "✈️", 152: "💧", 155: "🌟", 165: "✉️", 166: "💌",
        169: "➡️", 170: "⬅️", 171: "✅", 172: "✅", 173: "❌", 174: "🚀", 175: "🚗", 176: "🍃",
        178: "♀️",
    ]

    /// The words to show in place of one custom emoji.
    static func standIn(_ key: String) -> String {
        guard key.hasPrefix("ce_"), let n = Int(key.dropFirst(3)), n >= 1, n <= builtInCount else { return neutral }
        if n <= lettering.count { return String(lettering[n - 1]) }
        return pictured[n] ?? neutral
    }

    // MARK: Reading fmt

    /// The custom emoji `fmt` (its clear JSON: `[[location, length, "e", key], ...]`, UTF-16 units of
    /// `text`) names in `text`. Only entries over exactly one alt emoji that is really there, a known
    /// key, sorted, no two on one spot. Anything malformed is dropped, never guessed at.
    static func spans(fmt: String, text: String) -> [Span] {
        guard fmt.contains("\"e\""), fmt.utf8.count <= 40_000, let d = fmt.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: d)) as? [Any] else { return [] }
        let ns = text as NSString
        var seen = Set<Int>()
        var out: [Span] = []
        for case let e as [Any] in arr.prefix(1000) where e.count >= 4 {
            guard e[2] as? String == "e", let loc = (e[0] as? NSNumber)?.intValue,
                  let len = (e[1] as? NSNumber)?.intValue, len == 1, let key = e[3] as? String, isKey(key),
                  loc >= 0, loc < ns.length, ns.character(at: loc) == alt, seen.insert(loc).inserted
            else { continue }
            out.append(Span(location: loc, key: key))
        }
        return out.sorted { $0.location < $1.location }
    }

    /// `text` with each custom emoji's alt emoji replaced by its stand-in. The alt emoji at other
    /// places (one the person typed) stays.
    static func replacing(_ text: String, spans: [Span]) -> String {
        guard !spans.isEmpty else { return text }
        let out = NSMutableString(string: text)
        for s in spans.sorted(by: { $0.location > $1.location })
        where s.location < out.length && out.character(at: s.location) == alt {
            out.replaceCharacters(in: NSRange(location: s.location, length: 1), with: standIn(s.key))
        }
        return out as String
    }

    // MARK: Stills (the app writes, the extension reads)

    static let stillFolder = "NotifEmojiStills"
    /// Pixels on a side. The banner's thumbnail is small; the opened banner shows it larger.
    static let stillSide = 200

    static func stillFile(_ key: String) -> URL? {
        guard isKey(key), let dir = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: NotifShared.appGroup) else { return nil }
        return dir.appendingPathComponent(stillFolder, isDirectory: true).appendingPathComponent(key + ".png")
    }

    // MARK: The chat list's copy (the extension writes, the app reads)

    /// Removed on sign-out by `NotifShared.clearAccount` (spelled out there).
    static let lastKey = "notif.lastEmoji.v1"
    private static let lastCap = 40

    /// Never the words themselves in the App Group: a hash, enough to tell that the row shows the
    /// same words the banner had.
    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// What the newest banner of a chat learned: a hash of its words and where its custom emoji sit.
    static func rememberLast(cid: String, text: String, spans: [Span]) {
        guard let d = NotifShared.defaults, !cid.isEmpty else { return }
        var all = d.dictionary(forKey: lastKey) as? [String: [String: Any]] ?? [:]
        if spans.isEmpty {
            guard all[cid] != nil else { return }
            all[cid] = nil
        } else {
            all[cid] = ["t": digest(text), "e": spans.map { [$0.location, $0.key] as [Any] },
                        "at": Date().timeIntervalSince1970]
            if all.count > lastCap {
                let oldest = all.sorted { (($0.value["at"] as? Double) ?? 0) < (($1.value["at"] as? Double) ?? 0) }
                for (k, _) in oldest.prefix(all.count - lastCap) { all[k] = nil }
            }
        }
        d.set(all, forKey: lastKey)
    }

    /// The chat list asks while it scrolls: one App Group defaults object, and each words' hash
    /// kept (a small table, emptied when full) instead of hashed again on every call.
    private static let lastDefaults = NotifShared.defaults
    private static let memoLock = NSLock()
    nonisolated(unsafe) private static var digestMemo: [String: String] = [:]
    private static func memoDigest(_ text: String) -> String {
        if let d = memoLock.withLock({ digestMemo[text] }) { return d }
        let d = digest(text)
        memoLock.withLock {
            if digestMemo.count >= 64 { digestMemo.removeAll(keepingCapacity: true) }
            digestMemo[text] = d
        }
        return d
    }

    /// The custom emoji of `text` in chat `cid`, when the newest banner had exactly these words.
    static func last(cid: String, text: String) -> [Span] {
        guard let rec = (lastDefaults?.dictionary(forKey: lastKey) as? [String: [String: Any]])?[cid],
              rec["t"] as? String == memoDigest(text), let raw = rec["e"] as? [[Any]] else { return [] }
        let ns = text as NSString
        return raw.compactMap { e -> Span? in
            guard e.count == 2, let loc = (e[0] as? NSNumber)?.intValue, let key = e[1] as? String, isKey(key),
                  loc >= 0, loc < ns.length, ns.character(at: loc) == alt else { return nil }
            return Span(location: loc, key: key)
        }
    }
}
