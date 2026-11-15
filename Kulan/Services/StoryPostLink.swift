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

    struct Ref: Equatable, Hashable, Codable {
        var cid: String
        var mid: String
        var asData: [String: Any] { ["cid": cid, "mid": mid] }
    }

    /// Plain string, so this stays usable off the main actor (the app's `linkHost` lives on the
    /// main-actor `KulanApp`). Must match it.
    private static let host = "fariin.com"

    /// One path piece that may be a channel or post id here: 1-64 of A-Z, a-z, 0-9, "_" and "-".
    static func segmentOK(_ s: String) -> Bool {
        s.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil
    }

    /// The pill's url for a post, or nil for ids that cannot be a path piece.
    static func url(cid: String, mid: String) -> String? {
        guard segmentOK(cid), segmentOK(mid) else { return nil }
        return "https://\(host)/c/\(cid)/\(mid)"
    }

    /// The post a link names, only for the id form (`/c/<cid>/<mid>`, mid not a post number).
    static func ref(fromURL s: String) -> Ref? {
        guard let u = URL(string: s), u.scheme?.lowercased() == "https" else { return nil }
        let h = (u.host ?? "").lowercased()
        guard h == host || h == "www." + host else { return nil }
        let parts = u.pathComponents.filter { $0 != "/" }
        guard parts.count == 3, parts[0] == "c", segmentOK(parts[1]), segmentOK(parts[2]),
              parts[2].range(of: "^[0-9]+$", options: .regularExpression) == nil else { return nil }
        return Ref(cid: parts[1], mid: parts[2])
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
        return Ref(cid: c, mid: i)
    }
}
