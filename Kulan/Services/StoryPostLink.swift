import Foundation

/// ⛔ A STORY MADE FROM A CHANNEL POST, AND THE WAY BACK TO THAT POST (owner 2026-11-15, "Repost to
/// Story"). The story itself is rendered media (`PostStoryCard`), so every viewer and every older
/// build sees the card. Two things travel beside it:
///
///   • a Link tap target (`StoryTapTarget`) over the baked "View post" pill, whose url is the post's
///     own link in its id form, `https://fariin.com/c/<cid>/<mid>`. Older builds already lay a tap
///     area over any sticker, so the pill works there too.
///   • `post: {cid, mid}` on the story document, read into `Story.post`.
///
/// ⚠️ THE FIELD IS DERIVED FROM THE TAP TARGET AT WRITE TIME (`ref(in:)`), NOT CARRIED AS ITS OWN
/// ARGUMENT. Stickers already ride every post path, both outboxes and every resume; a new argument
/// would have to be threaded through all of them, and one missed path posts a story with the pill
/// and without the field. A sticker that is a channel post link in its id form IS a link to that
/// post, whoever made it, so the field is true for it either way.
///
/// ⚠️ RULES (checked 2026-11-15 in the repo's firestore.rules): `stories/{id}` create and update
/// name no key list, so `post` is accepted there. The PUBLIC MIRROR (`users/{uid}/publicStories`)
/// is a `hasOnly` list without `post`, so the mirror never gets it (`writePublicMirror` builds its
/// own fields and is left alone); a stranger's viewer still has the tap target.
enum StoryPostLink {
    /// Writes `post` on the story document. False leaves the field off; the pill keeps working
    /// through its tap target.
    static let enabled = true
    /// 2 (owner 2026-11-15): the card picture holds only the card; the pill and "Shared from" are
    /// drawn by the viewer. Written as `post.v`; the stories rules have no key list.
    static let chromeVersion = 2

    struct Ref: Equatable, Hashable, Codable {
        var cid: String
        var mid: String
        /// `chromeVersion` on a story this build writes; nil on one an older build wrote (its pill and
        /// "Shared from" are baked into the picture, so the viewer draws nothing extra).
        var v: Int? = nil
        /// What is written: always the current `chromeVersion`.
        var asData: [String: Any] {
            var d: [String: Any] = ["cid": cid, "mid": mid, "v": StoryPostLink.chromeVersion]
            if let name, !name.isEmpty { d["name"] = name }
            return d
        }
        /// The viewer draws the "View post" pill and "Shared from" live.
        var liveChrome: Bool { (v ?? 0) >= 2 }
        /// The channel's name as it was when the story was made, for the viewer's "Shared from" (the
        /// link's `n`); nil when unknown.
        var name: String? = nil
    }

    /// Plain string, so this stays usable off the main actor (the app's `linkHost` lives on the
    /// main-actor `KulanApp`). Must match it.
    private static let host = "fariin.com"

    /// One path piece that may be a channel or post id here: 1-64 of A-Z, a-z, 0-9, "_" and "-".
    static func segmentOK(_ s: String) -> Bool {
        s.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil
    }

    /// The pill's url for a post, or nil for ids that cannot be a path piece.
    /// `name`: the channel's name, carried as `?n=` so the story document can say "Shared from" it
    /// (`Ref.name`) without another lookup; the app's link parser reads the path only.
    static func url(cid: String, mid: String, name: String? = nil) -> String? {
        guard segmentOK(cid), segmentOK(mid) else { return nil }
        let base = "https://\(host)/c/\(cid)/\(mid)"
        guard let n = cleanName(name), var c = URLComponents(string: base) else { return base }
        c.queryItems = [URLQueryItem(name: "n", value: n)]
        return c.url?.absoluteString ?? base
    }

    /// A channel name fit to travel: trimmed, one line, at most 64 characters; nil when empty.
    static func cleanName(_ s: String?) -> String? {
        guard let s else { return nil }
        let one = s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return one.isEmpty ? nil : String(one.prefix(64))
    }

    /// The post a link names, only for the id form (`/c/<cid>/<mid>`, mid not a post number).
    static func ref(fromURL s: String) -> Ref? {
        guard let u = URL(string: s), u.scheme?.lowercased() == "https" else { return nil }
        let h = (u.host ?? "").lowercased()
        guard h == host || h == "www." + host else { return nil }
        let parts = u.pathComponents.filter { $0 != "/" }
        guard parts.count == 3, parts[0] == "c", segmentOK(parts[1]), segmentOK(parts[2]),
              parts[2].range(of: "^[0-9]+$", options: .regularExpression) == nil else { return nil }
        let n = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "n" }?.value
        return Ref(cid: parts[1], mid: parts[2], name: cleanName(n))
    }

    static func ref(in stickers: [StoryTapTarget]) -> Ref? {
        for t in stickers { if let r = ref(fromURL: t.url) { return r } }
        return nil
    }

    /// Read from a story document. Nil for every story that is not a post's.
    static func from(_ raw: Any?) -> Ref? {
        guard let m = raw as? [String: Any],
              let c = m["cid"] as? String, let i = m["mid"] as? String,
              segmentOK(c), segmentOK(i) else { return nil }
        return Ref(cid: c, mid: i, v: (m["v"] as? NSNumber)?.intValue, name: cleanName(m["name"] as? String))
    }
}
