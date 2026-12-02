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

    var pk: String { pos.pk }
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
