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
    case article(title: String, coverRef: String?)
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
    /// Stage 2 review fix: the post's reaction counts as read (positive counts only, at most 200
    /// keys), so the list can lay my own fresh pick over them (`ChannelFollows.displayCounts`) and
    /// pick the top one again. Optional with a default for the same reasons as `topReaction`.
    var reactionCounts: [String: Int]? = nil
    /// Review fix: how many pictures the whole album holds (the server keeps at most 2 in
    /// `media`, an album may hold 10), for the "+N" on the last tile. nil = `media.count`.
    var mediaCount: Int? = nil

    /// The album's full size: never less than the media we hold.
    var totalMedia: Int { max(media.count, mediaCount ?? 0) }

    var pk: String { pos.pk }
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

enum NewsStatus: Hashable { case loadingSkeleton, emptyForYou, emptyAdded, caughtUp, error, loadMoreFailed }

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
