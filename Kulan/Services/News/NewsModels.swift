import Foundation
import UIKit

// The News feed's shared model (newsfeed SPEC 3 and 6.1). Lane L1 owns this file; it may add members
// but must not rename these, the other lanes code against them.

/// A post's place in the feed: (createdAt ms, cid, mid), newest first in lists. Compared by `pk`,
/// the same string the rules and the server compare (SPEC 3.1).
struct NewsPosition: Comparable, Hashable, Codable {
    let ms: Int64
    let cid: String
    let mid: String

    init(ms: Int64, cid: String, mid: String) {
        self.ms = ms
        self.cid = cid
        self.mid = mid
    }

    /// Parses "<13 digit ms>!<cid>!<mid>"; nil for anything else.
    init?(pk: String) {
        let parts = pk.split(separator: "!", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 13, let ms = Int64(parts[0]),
              !parts[1].isEmpty, !parts[2].isEmpty else { return nil }
        self.init(ms: ms, cid: String(parts[1]), mid: String(parts[2]))
    }

    /// `!` sorts below every id character, so string order == tuple order.
    var pk: String { String(format: "%013lld", ms) + "!" + cid + "!" + mid }

    static func < (a: NewsPosition, b: NewsPosition) -> Bool { a.pk < b.pk }
}

enum NewsPostType: String, Codable { case text, photo, video, gif, album, voice, file, poll, article, sticker }

enum NewsMediaKind: String, Codable { case photo, video, gif }

struct NewsMedia: Codable, Hashable {
    let ref: String
    var url: URL?
    var exp: Int64?
    let thumbRef: String?
    var thumbUrl: URL?
    let w: Int
    let h: Int
    let kind: NewsMediaKind
    let durationSec: Int?
}

/// A link in the post text: range in UTF-16 units of `NewsPost.text`.
struct NewsLink: Codable, Hashable {
    let location: Int
    let length: Int
    let url: String
}

enum NewsCard: Codable, Hashable {
    case poll(question: String)
    case file(name: String, size: Int64?)
    case voice(durationSec: Int)
    /// `mins`: the reading time when the row knows it (Added: the message's `article.mins`; For you:
    /// the wire's `mins`, which the server does not send yet). nil = unknown, the card says "Article".
    /// Optional with a default, so older disk copies and the two-value calls still work.
    case article(title: String, coverRef: String?, mins: Int? = nil)
}

struct NewsChannelRef: Codable, Hashable {
    let cid: String
    let title: String
    let photoRef: String?
    let photoUrl: URL?
    let verified: Bool
    let colorIndex: Int?
}

struct NewsRec: Codable, Hashable {
    let recId: String
    let rank: Int
}

/// One feed item == one channel message (an album is one message). Identity "post-<cid>-<mid>".
struct NewsPost: Codable, Hashable, Identifiable {
    let id: String
    let pos: NewsPosition
    let postSeq: Int
    let channel: NewsChannelRef
    let type: NewsPostType
    let text: String
    let truncated: Bool
    let links: [NewsLink]
    let summary: String
    let media: [NewsMedia]
    let card: NewsCard?
    let forwardedFrom: String?
    let views: Int
    let edited: Bool
    var rec: NewsRec?
    /// Stage 2 (L1): the post's most picked reaction and its count, for the views line under the
    /// text (owner's "Views C": eye + views, then this emoji + count). From the `reactionCounts`
    /// of the message doc already read (no extra read). nil = no reactions. Optional with a
    /// default, so older disk copies still decode and the memberwise init keeps its old shape.
    var topReaction: NewsTopReaction? = nil
    /// Collab posts (owner 2026-12-19): the OTHER channel of a shared post, so the row reads
    /// "Kasim & Tech Daily". nil = an ordinary post (and every older disk copy).
    var collabWith: String? = nil
    /// True when `collabWith` is the original's channel (its name goes first).
    var collabWithFirst: Bool? = nil
    /// "<cid>/<mid>" of the ORIGINAL post on both copies of a collab post, so a feed holding both
    /// shows it once (NewsAddedStore.sortedUnique). nil = an ordinary post.
    var collabKey: String? = nil
    /// Stage 2 review fix: the post's reaction counts as read (positive counts only, at most 200
    /// keys), so the list can lay my own fresh pick over them (`ChannelFollows.displayCounts`) and
    /// pick the top one again. Optional with a default for the same reasons as `topReaction`.
    var reactionCounts: [String: Int]? = nil
    /// Review fix: how many pictures the whole album holds (the server keeps at most 2 in
    /// `media`, an album may hold 10), for the "+N" on the last tile. nil = `media.count`.
    var mediaCount: Int? = nil
    /// The channel post this one quotes (owner 2026-12-03: a quote post showed only its comment).
    /// From the wire's `q`, or for Added from the message's own `quote` copy. nil = not a quote, or
    /// an older row / server. Optional with a default, so older disk copies still decode.
    var quote: NewsQuote? = nil
    /// Where a forwarded post first appeared (wire `fwc` / `fwm`, or the message's `fwd`), so
    /// "Forwarded from X" opens it. nil = the line is not a door (older rows, a person's forward).
    var forwardRef: NewsPostRef? = nil
    /// The forward source channel's photo (wire `fwp`, 2026-12-03: owner's design 3, a small photo
    /// on the "Forwarded from" line), or for Added the message's `fwd.p`: an https link, a
    /// `fariin-photo://` name or a channel's R2 file (`NewsWire.forwardPhoto`). nil = none sent (older server, no photo, a source the reader may not open);
    /// the row then asks the chat list's copy of that channel (`NewsChannelFace.forwardPhoto`).
    /// Optional with a default, so older disk copies still decode.
    var forwardPhoto: String? = nil
    /// The post replies to another post: the replied post's words, at most 120 characters (wire
    /// `rp.x`, or the message's `replyTo`). nil = not a reply. Drawn as the chat's reply strip.
    var replyText: String? = nil
    /// A sticker post's art (owner's sticker design 2, 2026-12-03: the sticker itself in Full rows).
    /// Added: from the message's own sticker fields; For you: the wire's `st` (the server does not
    /// send it yet). nil = not a sticker, or not known: the row shows the word "Sticker". Optional
    /// with a default, so older disk copies still decode.
    var sticker: NewsSticker? = nil

    /// The album's full size: never less than the media we hold.
    var totalMedia: Int { max(media.count, mediaCount ?? 0) }

    var pk: String { pos.pk }
}

/// A sticker post's art, the same fields the chat draws a sticker from (`Message.sticker`): the pack
/// and file, and `url` + `enc` = the message's `imageUrl` / `enc` (a still picture, a video sticker's
/// poster; a group that keeps files in the clear has a plain `enc`).
struct NewsSticker: Codable, Hashable {
    let pack: String
    let id: String
    var emoji: String?
    var animated: Bool
    var url: String?
    var enc: EncMeta?
    var video: Bool

    /// The chat's sticker value for `RowStickerView` (as `Message.sticker` builds it).
    var art: Sticker {
        var s = Sticker(source: pack == StickerPackIds.mine ? .mine : .bundled, packId: pack, stickerId: id,
                        emoji: emoji ?? "", animated: animated)
        if video { s.kind = StickerKind.video.rawValue }
        if pack == StickerPackIds.pub { s.sha = id }
        return s
    }

    /// From a message's fields (`stickerPack`, `stickerId`, `emoji`, `animated`, `imageUrl`, `enc`,
    /// `stickerKind`), or the For you wire's short names (`p`, `i`, `e`, `a`, `u`, `enc`, `vid`).
    /// nil without a pack and a file.
    init?(message d: [String: Any]) {
        guard let p = d["stickerPack"] as? String, !p.isEmpty, p.count <= 64,
              let i = d["stickerId"] as? String, !i.isEmpty, i.count <= 128 else { return nil }
        pack = p
        id = i
        emoji = (d["emoji"] as? String).flatMap { $0.isEmpty || $0.count > 8 ? nil : $0 }
        animated = d["animated"] as? Bool ?? false
        url = (d["imageUrl"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        enc = (d["enc"] as? [String: Any]).flatMap(EncMeta.init(map:))
        video = StickerWire(data: d, pack: p)?.isVideo == true
        if video { animated = false }
    }

    init?(wire d: [String: Any]) {
        guard let p = d["p"] as? String, !p.isEmpty, p.count <= 64,
              let i = d["i"] as? String, !i.isEmpty, i.count <= 128 else { return nil }
        pack = p
        id = i
        emoji = (d["e"] as? String).flatMap { $0.isEmpty || $0.count > 8 ? nil : $0 }
        video = d["vid"] as? Bool ?? false
        animated = !video && (d["a"] as? Bool ?? false)
        url = (d["u"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        enc = (d["enc"] as? [String: Any]).flatMap(EncMeta.init(map:))
    }
}

/// A channel post by id (a forward's source).
struct NewsPostRef: Codable, Hashable {
    let cid: String
    let mid: String

    /// nil unless both ids fit a pk (no "!" or "/", 1...128 characters).
    init?(cid: String, mid: String) {
        func ok(_ s: String) -> Bool { !s.isEmpty && s.count <= 128 && !s.contains("!") && !s.contains("/") }
        guard ok(cid), ok(mid) else { return nil }
        self.cid = cid
        self.mid = mid
    }
}

/// A quoted channel post as a News row shows it (owner 2026-12-03): the source channel's name,
/// @name, photo and seal, up to 300 characters of its words, and its first picture. Drawn with the
/// chat's own quote card (`NewsQuoteParts`).
struct NewsQuote: Codable, Hashable {
    let cid: String
    let mid: String
    let title: String
    let username: String?
    /// The channel's photo: an https link or a channel's R2 file (`QuoteCard.isMediaRef`).
    let photo: String?
    let text: String
    /// The post's first picture (same forms as `photo`).
    let image: String?
    /// Only the server's word: a copy a message carries never wears the seal (F-40).
    let verified: Bool

    static let textMax = 300

    /// nil when the ids are unusable. Pictures that are not https or a channel's R2 file are dropped.
    init?(cid: String, mid: String, title: String, username: String?, photo: String?, text: String,
          image: String?, verified: Bool) {
        guard let ref = NewsPostRef(cid: cid, mid: mid) else { return nil }
        func pic(_ s: String?) -> String? {
            guard let s, !s.isEmpty, s.count <= 2048 else { return nil }
            return s.hasPrefix("https://") || QuoteCard.isMediaRef(s) ? s : nil
        }
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cid = ref.cid
        self.mid = ref.mid
        self.title = String((t.isEmpty ? "Channel" : t).prefix(256))
        self.username = username.flatMap { $0.isEmpty ? nil : String($0.prefix(64)) }
        self.photo = pic(photo)
        self.text = text.count > Self.textMax ? String(text.prefix(Self.textMax)) : text
        self.image = pic(image)
        self.verified = verified
    }

    /// The chat's card model for it, so the card's words are the chat's (a poll's marker reads
    /// "Poll: ...", an article "Article: ...", any other feature marker "Post").
    var card: QuoteCard {
        var c = QuoteCard(state: .ok)
        c.cid = cid
        c.mid = mid
        c.title = title
        c.username = username ?? ""
        c.photoUrl = photo ?? ""
        c.text = text
        c.image = image ?? ""
        c.kind = image != nil ? "photo" : "text"
        c.verified = verified
        return c
    }
}

/// A reply's words as a strip shows them: one line, markers named, at most 120 characters. nil
/// for nothing left to show.
enum NewsReplyText {
    static let limit = 120

    static func clean(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var s = raw
        if let poll = PollCard.parse(s) {
            s = "Poll: " + poll.question
        } else if s.range(of: Message.featureMarkerPattern, options: .regularExpression) != nil {
            s = "Post"
        }
        s = s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        return s.count > limit ? String(s.prefix(limit)) : s
    }
}

/// A post's most picked reaction (stage 2 views line). `emoji` is always a plain emoji the views
/// line can draw as text: custom reactions (`ce_` / `cu_` keys) are skipped.
struct NewsTopReaction: Codable, Hashable {
    let emoji: String
    let count: Int
    /// Every reaction on the post together (the top one included).
    let total: Int

    /// The top one of a post's counts: same emoji written with or without the variation selector
    /// folded into one (as the chat's chips do), custom reactions left out (they are animations,
    /// not text), then the highest count; a tie goes to the greater key (the chips' order). nil
    /// when nothing counts. `total` counts every reaction, custom ones included.
    static func from(_ counts: [String: Int]) -> NewsTopReaction? {
        let merged = ChannelEmoji.merged(counts.filter { $0.value > 0 }, mine: nil, held: nil)
        let drawable = merged.filter { !$0.key.isEmpty && !customKey($0.key) }
        guard let best = drawable.max(by: { a, b in a.value != b.value ? a.value < b.value : a.key < b.key }),
              best.value > 0 else { return nil }
        let total = merged.values.reduce(0) { min(SafeNum.countCap, $0 + $1) }
        return NewsTopReaction(emoji: best.key, count: best.value, total: total)
    }

    /// A custom reaction's key (built-in `ce_N` or uploaded `cu_...`), never drawn as text. Any
    /// `ce_` / `cu_` key counts, known or not, so an unknown one is never shown as raw letters.
    static func customKey(_ key: String) -> Bool {
        key.hasPrefix("ce_") || key.hasPrefix("cu_") || CustomReaction.isCustom(key)
    }
}

// MARK: - Stage 2 (L1): expanded body data

extension NewsMedia {
    /// Width / height for the gallery (8.3). Unknown sizes count as square; extreme ratios are held
    /// to 1:5 .. 5:1 so a broken size never draws a hairline or a wall.
    var aspect: CGFloat {
        guard w > 0, h > 0 else { return 1 }
        return min(5, max(0.2, CGFloat(w) / CGFloat(h)))
    }
}

extension NewsChannelRef {
    /// A channel's colour slot: Fariin channels carry no colour of their own, so it comes from the
    /// cid with the same arithmetic the chat uses for a sender's name (sum of the scalars into the
    /// fixed palette), so a channel keeps one colour everywhere.
    static func paletteIndex(for cid: String) -> Int {
        let n = BubblePalette.senderPalette.count
        guard n > 0 else { return 0 }
        // A cid is at most 128 characters (the pk rule), so the plain sum cannot overflow.
        return cid.unicodeScalars.prefix(4096).reduce(0) { $0 + Int($1.value) } % n
    }

    /// The expanded row's channel name colour (8.3, 8.9).
    var nameColor: UIColor {
        let palette = BubblePalette.senderPalette
        guard !palette.isEmpty else { return .label }
        let i = colorIndex ?? Self.paletteIndex(for: cid)
        return palette[((i % palette.count) + palette.count) % palette.count]
    }
}

extension NewsPost {
    /// The expanded gallery: photo, video and GIF items only (the builder already skipped audio and
    /// files), at most 10.
    var gallery: [NewsMedia] { media }

    /// For VoiceOver (8.11): "3 photos", "Video", nil when there is no gallery.
    var mediaSummary: String? {
        guard !media.isEmpty else { return nil }
        if media.count == 1 {
            switch media[0].kind {
            case .photo: return "Photo"
            case .video: return "Video"
            case .gif: return "GIF"
            }
        }
        let photos = media.filter { $0.kind == .photo }.count
        if photos == media.count { return "\(photos) photos" }
        return "\(media.count) items"
    }
}

/// `emptyTopic`: a topic chip's feed with nothing in it (2026-12-03).
enum NewsStatus: Hashable { case loadingSkeleton, emptyForYou, emptyAdded, caughtUp, error, loadMoreFailed, emptyTopic }

struct NewsHiddenState: Hashable {
    enum Phase: Hashable { case asking, channelHidden, postHidden }
    let post: NewsPost
    var phase: Phase
}

enum NewsItem: Hashable, Identifiable {
    case post(NewsPost)
    case interests
    case status(NewsStatus)
    case hidden(NewsHiddenState)

    var id: String {
        switch self {
        case .post(let p): return p.id
        case .interests: return "interests"
        case .status(let s): return "status-\(s)"
        case .hidden(let h): return "hidden-\(h.post.id)"
        }
    }
}

/// UserDefaults "news.segment.v1".
enum NewsSegment: Int, Codable { case forYou = 0, added = 1 }

/// UserDefaults "news.displayMode.v1", default `.compact`.
enum NewsDisplayMode: String, Codable { case compact, expanded }

enum NewsSurface: String, Codable { case feed, added, search }

enum NewsAnchor: Hashable { case readMark, top }

enum NewsRefreshReason: String { case open, pull, reload }

enum NewsPullOutcome: Equatable { case posts(Int), nothing, failed }

struct NewsCategory: Codable, Hashable, Identifiable {
    let id: Int
    let title: String
    let emoji: String
}

/// WHICH TOPIC CHIP (owner 2026-12-03): a category id (the server's `newsCategory`, 1-99), or every
/// post with a video. On the wire (`newsForYou.topic`, `newsInterests.topics[].id`) an Int or "video".
enum NewsTopicKey: Hashable, Codable {
    case category(Int)
    case video

    static let videoWire = "video"

    /// The wire value read leniently: nil for anything else.
    init?(wire v: Any?) {
        if let s = v as? String {
            guard s == NewsTopicKey.videoWire else { return nil }
            self = .video
            return
        }
        guard let n = NewsWire.int(v), n > 0, n < 100 else { return nil }
        self = .category(n)
    }

    /// The value sent to the server.
    var wire: Any {
        switch self {
        case .category(let n): return n
        case .video: return NewsTopicKey.videoWire
        }
    }

    /// A stable text key (anchors, identities).
    var key: String {
        switch self {
        case .category(let n): return "c\(n)"
        case .video: return NewsTopicKey.videoWire
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let n = try? c.decode(Int.self), n > 0, n < 100 {
            self = .category(n)
        } else if let s = try? c.decode(String.self), s == NewsTopicKey.videoWire {
            self = .video
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "not a topic")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .category(let n): try c.encode(n)
        case .video: try c.encode(NewsTopicKey.videoWire)
        }
    }
}

/// One chip of the For you topic row, in the server's order (config/newsCategories.topics).
struct NewsTopic: Codable, Hashable, Identifiable {
    let key: NewsTopicKey
    let title: String
    var id: String { key.key }
}

enum NewsEventAction: String, Codable {
    case open_post, open_channel, forward, open_link, open_media, open_article, expand
}

struct NewsEvent: Codable {
    let cid: String
    let mid: String
    let action: NewsEventAction
    let surface: NewsSurface
    var kind: String?
    var recId: String?
    var rank: Int?
    var role: String?
    var durationMs: Int?
    let t: Int64
    let rid: String
}

struct NewsRead: Codable {
    let cid, mid: String
    let timeMs, activeMs, heightPm, seenPm: Int
    /// card | cut | whole
    let role: String
    let surface: NewsSurface
    var recId: String?
    var rank: Int?
    let t: Int64
}

/// A row on screen, handed by the list (L2) to the read mark and read metrics (L1).
struct NewsVisibleRow {
    let post: NewsPost
    let frame: CGRect
    let role: String
}
