import UIKit

// ⛔ STICKER SEARCH, THE PHONE HALF — owner 2026-12-01 ("a search bar so users can search any sticker
// they want"; vsticker SPEC 5.1 + 5.3).
//
// • `StickerSearchText.analyze` is the ONE normalizer. It must give exactly the words and emojis of the
//   server's lib/stk/normalize.js; the shared golden file (stk-normalize.golden.json) pins both. Steps,
//   in order: NFKC; per grapheme an emoji is its own token (U+FE0F and skin tones dropped); other
//   graphemes lowercased, accents stripped, apostrophes join; letters and digits make words, the rest
//   splits; per word a letter repeated 3+ times is cut to two, then aa/ee/ii/oo/uu fold to one; then
//   the English plural strip on a-z words of 4+ letters ("-es" after s, x, z, ch, sh; else "-s" not "-ss").
// • `StickerLocalSearch` matches MY stickers (Favorites, Recently Used, added packs) at once, no wait.
// • `StickerSearchRecents`: the last 8 searches, per account, on this phone only.

struct StickerSearchTerms: Equatable {
    var words: [String] = []
    var emojis: [String] = []
    var isEmpty: Bool { words.isEmpty && emojis.isEmpty }
    /// The query as one key (cache, recents): words then emojis, space separated.
    var key: String { (words + emojis).joined(separator: " ") }
}

enum StickerSearchText {
    static func analyze(_ text: String) -> StickerSearchTerms {
        var out = StickerSearchTerms()
        guard !text.isEmpty else { return out }
        let src = text.precomposedStringWithCompatibilityMapping   // NFKC
        var cur = ""
        func flush() {
            if !cur.isEmpty {
                let f = fold(cur)
                if !f.isEmpty, !out.words.contains(f) { out.words.append(f) }
            }
            cur = ""
        }
        for g in src {
            if isEmoji(g) {
                flush()
                let e = emojiKey(g)
                if !e.isEmpty, !out.emojis.contains(e) { out.emojis.append(e) }
                continue
            }
            if isApostrophe(g) { continue }   // joins, never splits
            let base = stripMarks(String(g).lowercased())
            if !base.isEmpty, isLettersOrDigits(base) { cur += base } else { flush() }
        }
        flush()
        return out
    }

    /// One emoji as a search key: no variation selectors, no skin tone.
    static func emojiKey(_ g: Character) -> String {
        var s = String.UnicodeScalarView()
        for u in g.unicodeScalars {
            if u.value == 0xFE0E || u.value == 0xFE0F { continue }
            if (0x1F3FB...0x1F3FF).contains(u.value) { continue }
            s.append(u)
        }
        return String(s)
    }

    /// The server's `\p{Extended_Pictographic}|\p{Regional_Indicator}|U+20E3` test, per grapheme.
    /// Swift has no Extended_Pictographic property; `isEmoji` outside ASCII is the same set for every
    /// emoji a keyboard types (ASCII digits, # and * carry `isEmoji` too, so they are left out).
    static func isEmoji(_ g: Character) -> Bool {
        for u in g.unicodeScalars {
            if u.value == 0x20E3 { return true }
            if (0x1F1E6...0x1F1FF).contains(u.value) { return true }
            if u.value > 0x7F, u.properties.isEmoji, !(0x1F3FB...0x1F3FF).contains(u.value) {
                // A letter-like symbol with an emoji form only when asked (e.g. ™ ©) still counts, as
                // Extended_Pictographic includes them.
                return true
            }
        }
        return false
    }

    private static func isApostrophe(_ g: Character) -> Bool {
        let marks: [Character] = ["'", "\u{2019}", "\u{02BC}", "\u{2018}", "`", "\u{00B4}"]
        return marks.contains(g)
    }

    /// NFD, combining marks dropped.
    private static func stripMarks(_ s: String) -> String {
        var v = String.UnicodeScalarView()
        for u in s.decomposedStringWithCanonicalMapping.unicodeScalars {
            switch u.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark: continue
            default: v.append(u)
            }
        }
        return String(v)
    }

    /// `^[\p{L}\p{N}]+$`
    private static func isLettersOrDigits(_ s: String) -> Bool {
        for u in s.unicodeScalars {
            switch u.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber:
                continue
            default:
                return false
            }
        }
        return true
    }

    /// Repeats cut to two, Somali double vowels folded, English plural stripped.
    static func fold(_ w: String) -> String {
        var cut = ""
        var last: Character?
        var run = 0
        for c in w {
            if c == last { run += 1 } else { last = c; run = 1 }
            if run <= 2 { cut.append(c) }
        }
        var s = cut
        for pair in ["aa", "ee", "ii", "oo", "uu"] {
            s = s.replacingOccurrences(of: pair, with: String(pair.prefix(1)))
        }
        let ascii = !s.isEmpty && s.unicodeScalars.allSatisfy { $0.value >= 0x61 && $0.value <= 0x7A }
        if ascii, s.count >= 4 {
            let stem = String(s.dropLast(2))
            let esAfter = stem.hasSuffix("s") || stem.hasSuffix("x") || stem.hasSuffix("z")
                || stem.hasSuffix("ch") || stem.hasSuffix("sh")
            if s.hasSuffix("es"), esAfter {
                s = stem
            } else if s.hasSuffix("s"), !s.hasSuffix("ss") {
                s = String(s.dropLast())
            }
        }
        return s
    }
}

/// My own stickers matched by the same normalizer, on this phone, at once.
@MainActor
enum StickerLocalSearch {
    /// Every word must be a word or the start of a word the sticker carries; any one query emoji
    /// matching is enough. Order (SPEC 5.3): Favorites, Recently Used, then added packs; video before
    /// image inside each group. Deduped by id.
    static func search(_ q: StickerSearchTerms, limit: Int = 120) -> [Sticker] {
        guard !q.isEmpty else { return [] }
        let store = StickerStore.shared
        var seen = Set<String>()
        var out: [Sticker] = []
        func run(_ list: [Sticker]) {
            var hits: [Sticker] = []
            for s in list where !seen.contains(s.id) && matches(s, q) {
                seen.insert(s.id)
                hits.append(s)
            }
            out += hits.filter(\.isVideo) + hits.filter { !$0.isVideo }
        }
        run(store.favoritesShown)
        run(store.recentsShown)
        for p in store.packs where store.isAdded(p.id) { run(p.stickers) }
        return Array(out.prefix(limit))
    }

    static func matches(_ s: Sticker, _ q: StickerSearchTerms) -> Bool {
        let t = terms(of: s)
        if !q.emojis.isEmpty, q.words.isEmpty {
            return q.emojis.contains { t.emojis.contains($0) }
        }
        guard !q.words.isEmpty else { return false }
        let wordsOK = q.words.allSatisfy { w in t.words.contains { $0 == w || $0.hasPrefix(w) } }
        guard wordsOK else { return false }
        return q.emojis.isEmpty || q.emojis.contains { t.emojis.contains($0) }
    }

    private static var cache: [String: StickerSearchTerms] = [:]

    /// The sticker's emoji(s) and keywords, normalized once per session.
    static func terms(of s: Sticker) -> StickerSearchTerms {
        let k = s.id + "#" + (s.keywords ?? []).joined(separator: ",") + "#" + (s.emojis ?? []).joined()
        if let t = cache[k] { return t }
        var text = s.emoji
        if let e = s.emojis { text += " " + e.joined(separator: " ") }
        if let kw = s.keywords { text += " " + kw.joined(separator: " ") }
        let t = StickerSearchText.analyze(text)
        if cache.count > 4000 { cache.removeAll() }
        cache[k] = t
        return t
    }
}

/// The last 8 searches, per account, this phone only (SPEC 5.3 step 1).
@MainActor
enum StickerSearchRecents {
    private static var key: String { "stickerSearch.recents." + ChatService.uid }

    static var all: [String] {
        UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    static func note(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 64, !StickerSearchText.analyze(t).isEmpty else { return }
        var list = all.filter { $0.caseInsensitiveCompare(t) != .orderedSame }
        list.insert(t, at: 0)
        UserDefaults.standard.set(Array(list.prefix(8)), forKey: key)
    }

    static func remove(_ text: String) {
        UserDefaults.standard.set(all.filter { $0 != text }, forKey: key)
    }
}

/// Server answers per normalized query, 24 h (SPEC 5.3 step 3): a repeat shows at once, then is
/// asked again. A network error never clears what is shown.
@MainActor
enum StickerSearchCache {
    struct Entry { let items: [PublicSticker]; let next: String?; let correctedTo: String?; let at: Date }
    private static var entries: [String: Entry] = [:]

    static func get(_ key: String) -> Entry? {
        guard let e = entries[key] else { return nil }
        if Date().timeIntervalSince(e.at) > 24 * 3600 { entries[key] = nil; return nil }
        return e
    }

    static func put(_ key: String, _ e: Entry) {
        if entries.count > 200 { entries.removeAll() }
        entries[key] = e
    }
}
