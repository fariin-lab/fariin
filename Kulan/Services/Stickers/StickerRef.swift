import Foundation

// ⛔ STICKER SETS, ONE NAME PER STICKER — owner 2026-12-01 ("when long press sticker show new feature
// add to set; when create, that sticker set becomes a tab"). A set never copies art: it keeps one
// short string per sticker, the same in both apps and on the server (vsticker SETS-SPEC 1.1):
//   b:<packId>/<stickerId>   a pack sticker (built in or from the admin panel)
//   m:<stickerId>            a sticker I made or kept (image or video, SEAM V1)
//   p:<sha256 hex>           a public sticker (SEAM V2; never "b:pub/<sha>")
// Unknown kinds (a newer app) are kept and passed through, never drawn. One copy of the patterns,
// shared by the sets store, the keyboard and the tests.

enum StickerRef {
    static let mineKind = "m"
    static let packKind = "b"
    static let pubKind = "p"

    /// The longest ref the server keeps for an unknown kind.
    static let maxUnknownLength = 140

    private static func isPackId(_ s: Substring) -> Bool {
        guard let f = s.first, s.count <= 64, f.isASCII, f.isLowercase || f.isNumber else { return false }
        return s.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    private static func isPackStickerId(_ s: Substring) -> Bool {
        !s.isEmpty && s.count <= 128 && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    static func isMineId(_ s: Substring) -> Bool {
        !s.isEmpty && s.count <= 64 && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    static func isSha(_ s: Substring) -> Bool {
        s.count == 64 && s.allSatisfy { $0.isASCII && ($0.isNumber || ($0 >= "a" && $0 <= "f")) }
    }

    /// The ref for a sticker, or nil when it cannot be named in a set (an id outside the patterns).
    static func ref(for s: Sticker) -> String? {
        switch s.source {
        case .mine:
            return isMineId(Substring(s.stickerId)) ? "m:" + s.stickerId : nil
        case .bundled:
            if s.isPublic { return isSha(Substring(s.stickerId)) ? "p:" + s.stickerId : nil }
            guard isPackId(Substring(s.packId)), isPackStickerId(Substring(s.stickerId)) else { return nil }
            return "b:\(s.packId)/\(s.stickerId)"
        }
    }

    /// A ref the server keeps as it is: one of the three kinds, or an unknown `x:` kind.
    static func isValid(_ ref: String) -> Bool {
        if let body = body(ref, kind: mineKind) { return isMineId(body) }
        if let body = body(ref, kind: pubKind) { return isSha(body) }
        if let body = body(ref, kind: packKind) {
            guard let slash = body.firstIndex(of: "/") else { return false }
            return isPackId(body[..<slash]) && isPackStickerId(body[body.index(after: slash)...])
        }
        return isUnknownKind(ref)
    }

    /// `^[a-z]{1,8}:` and not one of ours: kept, not drawn.
    static func isUnknownKind(_ ref: String) -> Bool {
        guard ref.count <= maxUnknownLength, let colon = ref.firstIndex(of: ":") else { return false }
        let kind = ref[..<colon]
        guard (1...8).contains(kind.count), kind.allSatisfy({ $0.isASCII && $0.isLowercase }) else { return false }
        return kind != mineKind && kind != packKind && kind != pubKind
    }

    private static func body(_ ref: String, kind: String) -> Substring? {
        let prefix = kind + ":"
        guard ref.hasPrefix(prefix) else { return nil }
        return ref.dropFirst(prefix.count)
    }

    /// The made sticker's id in an `m:` ref.
    static func mineId(_ ref: String) -> String? {
        guard let b = body(ref, kind: mineKind), isMineId(b) else { return nil }
        return String(b)
    }

    /// A sticker to draw and send for a ref. `known` is this phone's own copy of the full sticker
    /// (kept when it was added here), `item` the set's few fields for one added on another phone.
    /// nil for an unknown kind (kept in the set, not drawn).
    @MainActor static func sticker(for item: StickerSetItem, known: Sticker?) -> Sticker? {
        if let known, ref(for: known) == item.r { return known }
        let kind: StickerKind? = item.k.flatMap(StickerKind.init(rawValue:))
        if let id = mineId(item.r) {
            let store = StickerStore.shared
            if let f = store.favorites.first(where: { $0.source == .mine && $0.stickerId == id }) { return f }
            var s = Sticker(source: .mine, packId: StickerPackIds.mine, stickerId: id, emoji: item.e, animated: false)
            if let kind { s = s.with(kind: kind) }
            return s
        }
        if let b = body(item.r, kind: pubKind), isSha(b) {
            let sha = String(b)
            var s = Sticker(source: .bundled, packId: StickerPackIds.pub, stickerId: sha, emoji: item.e, animated: false)
                .with(sha: sha, origin: .popular)
            if let kind { s = s.with(kind: kind) }
            return s
        }
        if let b = body(item.r, kind: packKind), let slash = b.firstIndex(of: "/") {
            let pack = String(b[..<slash]), id = String(b[b.index(after: slash)...])
            return StickerStore.shared.sticker(packId: pack, stickerId: id)
                ?? Sticker(source: .bundled, packId: pack, stickerId: id, emoji: item.e, animated: item.a)
        }
        return nil
    }

    /// The set item for a sticker (the fields a phone needs to draw it before anything else loads).
    static func item(for s: Sticker) -> StickerSetItem? {
        guard let r = ref(for: s) else { return nil }
        var e = s.emoji
        if e.utf16.count > 32 { e = "" }
        return StickerSetItem(r: r, e: e, a: s.animated, k: s.kind == StickerKind.video.rawValue ? "video" : (s.kind == nil ? nil : "image"))
    }
}
