import Foundation
import CoreGraphics
import FirebaseFirestore

// CHANNEL ARTICLES, contract v1 (owner 2026-12-01; build spec scratchpad articles/SPEC.md, section 1).
//
// An article is two objects: the BODY (`conversations/{cid}/articles/{aid}`, written only by the server)
// and a light CARD on the channel post (`messages/{aid}.article`). Old apps never see the body; they draw
// the card post's plain `text`. These are the value types both the reader and the editor work on. The
// wire format (keys, limits, read rules) lives in ArticleCodec.swift; nothing here parses JSON.
//
// Units: span positions are UTF-16 code units (`String.utf16`), limits count Unicode scalars
// (`String.unicodeScalars`). Never `String.count` (grapheme clusters) for either.

// MARK: - Contract constants

enum ArticleContract {
    /// The body major version this build reads and writes.
    static let version = 1
    /// Block ids: made by the app (8 characters), kept forever across edits.
    static let blockIdPattern = "^[A-Za-z0-9]{6,12}$"
    static let blockIdLength = 8
    /// Fixed by the contract, not by `config/limits`.
    static let maxSpansPerBlock = 200
    static let maxSoftBreaksPerBlock = 50
    static let maxFormatCharsInARow = 10
    static let maxListLevel = 2
    static let maxListStart = 9_999
    static let maxImageSide = 10_000
    static let maxBodyPictureNumber = 399
    static let maxCoverNumber = 99
    static let maxLinkLength = 2_048
    static let maxByLength = 120
    static let maxCaptionLength = 300
    static let maxCreditLength = 120
    static let maxAltLength = 300
    /// Read caps (1.8): a reader stops here whatever the server's own limits say.
    static let readMaxBlocks = 1_000
    static let readMaxScalars = 50_000
    static let readMaxPictures = 30
    static let readMaxBytes = 524_288
    /// The editor uses U+2028 for a soft line break inside a paragraph; the wire uses "\n".
    /// Both are one UTF-16 unit, so span offsets never move when one is swapped for the other.
    static let softBreak: Character = "\u{2028}"
    /// Pasteboard type for blocks copied inside the editor (4.3.9).
    static let pasteboardType = "app.fariin.article-blocks"

    /// A fresh block id: 8 characters of [A-Za-z0-9].
    static func newBlockId() -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        var out = ""
        out.reserveCapacity(blockIdLength)
        for _ in 0..<blockIdLength { out.append(chars[Int.random(in: 0..<chars.count)]) }
        return out
    }

    static func isBlockId(_ s: String) -> Bool {
        s.range(of: blockIdPattern, options: .regularExpression) != nil
    }
}

// MARK: - Spans

/// One inline mark over a block's text: `[start, len, kind]` or `[start, len, "l", url]` on the wire.
struct ArticleSpan: Equatable, Hashable, Codable {
    enum Kind: String, Codable, CaseIterable {
        case bold = "b", italic = "i", underline = "u", strike = "st", code = "c", link = "l"
        /// Canonical order of kinds at the same start (1.4).
        var order: Int {
            switch self {
            case .bold: return 0
            case .italic: return 1
            case .underline: return 2
            case .strike: return 3
            case .code: return 4
            case .link: return 5
            }
        }
    }
    var start: Int   // UTF-16 units
    var len: Int     // UTF-16 units
    var kind: Kind
    var url: String? = nil   // only for `.link`

    var end: Int { start + len }
    var range: NSRange { NSRange(location: start, length: len) }
}

// MARK: - Blocks

/// A picture inside the body (`t: "img"`).
struct ArticleImage: Equatable, Hashable, Codable {
    /// `r2:chat/{cid}/{aid}-a{N}.enc`. While a picture is still on this phone the editor keeps
    /// `local:<uuid>` here (`ArticleImage.localPrefix`); such a block is never sent to the server.
    var k: String
    var w: Int
    var h: Int
    var bh: String? = nil
    var cap: String? = nil
    var cr: String? = nil
    var alt: String? = nil
    var wide: Bool = false

    static let localPrefix = "local:"
    var isLocal: Bool { k.hasPrefix(Self.localPrefix) }
    var localKey: String? { isLocal ? String(k.dropFirst(Self.localPrefix.count)) : nil }
    var aspect: CGFloat { w > 0 && h > 0 ? CGFloat(h) / CGFloat(w) : 0.6 }
}

/// A block of a type (or shape) this build does not know. Kept whole so an editor that opens it can
/// send it back untouched; the reader draws one quiet "needs a newer Fariin" row per run of them.
struct ArticleUnknownBlock: Equatable, Hashable {
    let type: String
    /// The block exactly as it came, JSON (sorted keys). Empty when it could not be re-encoded.
    let raw: Data
}

struct ArticleBlock: Equatable, Hashable, Identifiable {
    enum Kind: Equatable, Hashable {
        case paragraph
        case heading           // h1
        case subheading        // h2
        case quote(by: String?)
        case pull
        case bullet(level: Int)
        case numbered(level: Int, start: Int?)
        case code
        case image(ArticleImage)
        case divider
        case unknown(ArticleUnknownBlock)
    }

    var id: String
    var kind: Kind
    /// `x`: the block's text with "\n" soft breaks (wire form). Empty for image, divider, unknown.
    var text: String = ""
    /// Canonical, already checked against `text`. Always empty for kinds that take no spans.
    var spans: [ArticleSpan] = []

    /// Wire `t`.
    var type: String {
        switch kind {
        case .paragraph: return "p"
        case .heading: return "h1"
        case .subheading: return "h2"
        case .quote: return "quote"
        case .pull: return "pull"
        case .bullet: return "ul"
        case .numbered: return "ol"
        case .code: return "code"
        case .image: return "img"
        case .divider: return "hr"
        case .unknown(let u): return u.type
        }
    }

    var isText: Bool {
        switch kind {
        case .image, .divider, .unknown: return false
        default: return true
        }
    }
    var isObject: Bool { !isText }
    var takesSpans: Bool {
        switch kind {
        case .paragraph, .quote, .bullet, .numbered: return true
        default: return false
        }
    }
    /// "\n" allowed inside the text (1.3).
    var takesSoftBreaks: Bool {
        switch kind {
        case .paragraph, .quote, .code: return true
        default: return false
        }
    }
    var isList: Bool {
        switch kind {
        case .bullet, .numbered: return true
        default: return false
        }
    }
    var listLevel: Int {
        switch kind {
        case .bullet(let l), .numbered(let l, _): return l
        default: return 0
        }
    }
    var image: ArticleImage? {
        if case .image(let i) = kind { return i }
        return nil
    }
    var isUnknown: Bool {
        if case .unknown = kind { return true }
        return false
    }
    /// The most scalars `x` may hold (1.3), nil for blocks without text.
    var textLimit: Int? {
        switch kind {
        case .paragraph, .code: return 5_000
        case .heading, .subheading: return 200
        case .quote, .bullet, .numbered: return 2_000
        case .pull: return 280
        case .image, .divider, .unknown: return nil
        }
    }

    static func paragraph(_ text: String = "", id: String = ArticleContract.newBlockId()) -> ArticleBlock {
        ArticleBlock(id: id, kind: .paragraph, text: text)
    }
}

// MARK: - Cover, stats, document

struct ArticleCover: Equatable, Hashable, Codable {
    /// `r2:chat/{cid}/{aid}-c{N}.enc` or the Storage download URL of `chat/{cid}/{aid}-c{N}.enc`
    /// (the backend a normal channel photo uses, `R2Media.takes`). `local:<uuid>` while uploading.
    var k: String
    var w: Int
    var h: Int
    var bh: String? = nil
    var fx: Double? = nil
    var fy: Double? = nil
    var tint: String? = nil
    var cap: String? = nil
    var cr: String? = nil
    var alt: String? = nil

    var isLocal: Bool { k.hasPrefix(ArticleImage.localPrefix) }
    var localKey: String? { isLocal ? String(k.dropFirst(ArticleImage.localPrefix.count)) : nil }
    var focus: CGPoint { CGPoint(x: fx ?? 0.5, y: fy ?? 0.5) }
}

/// Server-made counts (1.9). The app shows them; it never sends them.
struct ArticleStats: Equatable, Hashable, Codable {
    var chars: Int = 0
    var words: Int = 0
    var imgs: Int = 0
    var mins: Int = 1
}

enum ArticleDirection: String, Codable {
    case ltr, rtl
}

/// A body (live or draft). Draft-only bookkeeping (drev, mode, ...) lives in `ArticleDraft`.
struct ArticleDoc: Equatable {
    var v: Int = ArticleContract.version
    var rev: Int? = nil
    var title: String = ""
    var sum: String = ""
    var sumAuto: Bool = false
    var cover: ArticleCover? = nil
    var blocks: [ArticleBlock] = []
    var dir: ArticleDirection? = nil
    var stats: ArticleStats? = nil
    var files: [String] = []
    var by: String? = nil
    var eb: String? = nil
    var publishedAt: Date? = nil
    var editedAt: Date? = nil

    /// Read side only: the body's `v` is newer than this build. Nothing but the header is shown.
    var needsNewerApp: Bool = false
    /// Read side only: a read cap (1.8) stopped the decode; the reader ends with
    /// "Part of this article could not be shown."
    var cutOff: Bool = false

    var isEmpty: Bool {
        title.isEmpty && sum.isEmpty && cover == nil
            && blocks.allSatisfy { $0.isText && $0.text.isEmpty }
    }
    var pictureCount: Int { blocks.reduce(0) { $0 + ($1.image != nil ? 1 : 0) } }
    var pendingLocalPictures: Int {
        blocks.reduce(0) { $0 + (($1.image?.isLocal ?? false) ? 1 : 0) } + ((cover?.isLocal ?? false) ? 1 : 0)
    }
}

// MARK: - The card on the channel post (`messages/{aid}.article`, 2.2)

/// Decoded from the message's `article` map. Old builds ignore the key and draw `text`; this build
/// draws the card instead (draw order: tombstone, then card, then type; 2.2).
struct ArticleCard: Equatable, Codable, Hashable {
    var v: Int
    var rev: Int
    var title: String
    var sum: String
    var mins: Int
    var words: Int
    var imgs: Int
    var dir: ArticleDirection
    /// Cover focus and tint (`cv`); nil = the post has no cover. The cover file itself is the
    /// post's own `imageUrl` / `width` / `height` / `blurhash` (a normal photo post's fields).
    var coverFocusX: Double?
    var coverFocusY: Double?
    var coverTint: String?
    var hasCover: Bool
    /// Last edit time (`ed`), nil until edited.
    var editedAt: Date?

    /// A card from a newer contract is still drawn from the fields that are understood (1.8).
    var isNewerContract: Bool { v > ArticleContract.version }

    private enum CodingKeys: String, CodingKey {
        case v, rev, title, sum, mins, words, imgs, dir
        case coverFocusX, coverFocusY, coverTint, hasCover, editedAt
    }

    /// The message caches (`ThreadMessageCache` decodes a chat's whole array at once) hold this
    /// card inside `Message`. A strict decode would turn one changed or missing field, after an app
    /// update, into a whole chat's cache thrown away, so every field falls back like `init(map:)`.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = (try? c.decodeIfPresent(Int.self, forKey: .v)) ?? 1
        rev = (try? c.decodeIfPresent(Int.self, forKey: .rev)) ?? 1
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        sum = (try? c.decodeIfPresent(String.self, forKey: .sum)) ?? ""
        mins = (try? c.decodeIfPresent(Int.self, forKey: .mins)) ?? 1
        words = (try? c.decodeIfPresent(Int.self, forKey: .words)) ?? 0
        imgs = (try? c.decodeIfPresent(Int.self, forKey: .imgs)) ?? 0
        dir = (try? c.decodeIfPresent(String.self, forKey: .dir))
            .flatMap(ArticleDirection.init(rawValue:)) ?? .ltr
        coverFocusX = (try? c.decodeIfPresent(Double.self, forKey: .coverFocusX))
        coverFocusY = (try? c.decodeIfPresent(Double.self, forKey: .coverFocusY))
        coverTint = (try? c.decodeIfPresent(String.self, forKey: .coverTint))
        hasCover = (try? c.decodeIfPresent(Bool.self, forKey: .hasCover)) ?? false
        editedAt = (try? c.decodeIfPresent(Date.self, forKey: .editedAt))
    }

    /// Total: anything malformed in a known field falls back to a safe value; only a map that has
    /// no title at all is not a card (nil).
    init?(map: [String: Any]) {
        guard let t = map["title"] as? String else { return nil }
        v = ArticleCoding.int(map["v"], in: 1...1_000) ?? 1
        rev = ArticleCoding.int(map["rev"], in: 1...1_000_000) ?? 1
        title = String(String.UnicodeScalarView(t.unicodeScalars.prefix(120)))
        let s = map["sum"] as? String ?? ""
        sum = String(String.UnicodeScalarView(s.unicodeScalars.prefix(280)))
        mins = ArticleCoding.int(map["mins"], in: 1...250) ?? 1
        words = ArticleCoding.int(map["words"], in: 0...1_000_000) ?? 0
        imgs = ArticleCoding.int(map["imgs"], in: 0...1_000) ?? 0
        dir = (map["dir"] as? String).flatMap(ArticleDirection.init(rawValue:)) ?? .ltr
        if let cv = map["cv"] as? [String: Any] {
            hasCover = true
            coverFocusX = ArticleCoding.unit(cv["fx"])
            coverFocusY = ArticleCoding.unit(cv["fy"])
            coverTint = ArticleCoding.tint(cv["tint"])
        } else {
            hasCover = false
            coverFocusX = nil
            coverFocusY = nil
            coverTint = nil
        }
        editedAt = ArticleTime.date(map["ed"])
    }
}

// MARK: - Drafts (callables only; 3.2)

enum ArticleDraftMode: String, Codable {
    case new, edit
}

/// A draft or working copy as the callables return it.
struct ArticleDraft: Equatable {
    var aid: String
    var mode: ArticleDraftMode
    var baseRev: Int?
    var drev: Int
    var doc: ArticleDoc
    var by: String?
    var localId: String?
    var savedAt: Date?
    var savedBy: String?
    var dev: String?
    var takenFrom: String?
    var takenAt: Date?
}

/// One row of `articleDraftList`.
struct ArticleDraftSummary: Equatable, Identifiable {
    var aid: String
    var mode: ArticleDraftMode
    var title: String
    var first: String
    var by: String?
    var byName: String?
    var savedAt: Date?
    var imgs: Int
    var chars: Int
    var coverK: String?
    var editingBy: String?
    var id: String { aid }
}

/// One row of `articleList` (published articles of a channel).
struct ArticleListItem: Equatable, Identifiable {
    var aid: String
    var title: String
    var sum: String
    var mins: Int
    var coverK: String?
    var coverBh: String?
    var publishedAt: Date?
    var edited: Bool
    var id: String { aid }
}

/// One row of `articleHistory` without `rev`.
struct ArticleHistoryEntry: Equatable, Identifiable {
    var rev: Int
    var savedAt: Date?
    var eb: String?
    var why: String
    var id: Int { rev }
}

// MARK: - Limits (1.7)

/// The editor's limits: `config/limits` through `ConfigClient` (same key names), clamped to the
/// contract. A server may LOWER a limit; it can never raise one past what readers accept.
enum ArticleLimits {
    static var charsMax: Int { ConfigClient.int(ConfigClient.K.artCharsMax) }
    static var blocksMax: Int { ConfigClient.int(ConfigClient.K.artBlocksMax) }
    static var imgsMax: Int { ConfigClient.int(ConfigClient.K.artImgsMax) }
    static var bytesMax: Int { ConfigClient.int(ConfigClient.K.artBytesMax) }
    static var titleMax: Int { ConfigClient.int(ConfigClient.K.artTitleMax) }
    static var sumMax: Int { ConfigClient.int(ConfigClient.K.artSumMax) }
    static var spansMax: Int { ConfigClient.int(ConfigClient.K.artSpansMax) }
    static var imgBytesMax: Int { ConfigClient.int(ConfigClient.K.artImgBytesMax) }
    static var draftsPerChannel: Int { ConfigClient.int(ConfigClient.K.artDraftsChannel) }
    /// The "4,812 left" chip shows from here on (4.3.5): 90% of the cap.
    static var charsWarnAt: Int { charsMax * 9 / 10 }
}

// MARK: - Server reasons -> the words people see (4.5)

enum ArticleReason: String, CaseIterable {
    // validator
    case badDoc = "ART_BAD_DOC", badBlock = "ART_BAD_BLOCK", badSpan = "ART_BAD_SPAN", badLink = "ART_BAD_LINK"
    case badText = "ART_BAD_TEXT", tooLong = "ART_TOO_LONG", tooBig = "ART_TOO_BIG"
    case tooManyBlocks = "ART_TOO_MANY_BLOCKS", tooManyImgs = "ART_TOO_MANY_IMGS", title = "ART_TITLE"
    case empty = "ART_EMPTY", badFile = "ART_BAD_FILE"
    // flow
    case stale = "ART_STALE", staleLive = "ART_STALE_LIVE", takenOver = "ART_TAKEN_OVER", gone = "ART_GONE"
    case notWriter = "ART_NOT_WRITER", notEditor = "ART_NOT_EDITOR", off = "ART_OFF"
    case draftCap = "ART_DRAFT_CAP", filesCap = "ART_FILES_CAP", imgMissing = "ART_IMG_MISSING"
    case noAccess = "ART_NO_ACCESS"
    // gate
    case notAdmin = "ART_NOT_ADMIN", channelBlocked = "ART_CHANNEL_BLOCKED", account = "ART_ACCOUNT"
    case rate = "ART_RATE"

    /// The sentence for this reason. `name` fills "<name>" (taken over / updated by), `host` the
    /// bad link's host. Plain words, no em-dashes (owner rule).
    func text(name: String? = nil, host: String? = nil) -> String {
        switch self {
        case .notAdmin: return "You're no longer an admin of this channel."
        case .notWriter: return "Only the person who started this draft or the channel owner can change it."
        case .notEditor: return "Only the author or the channel owner can edit this article."
        case .stale: return "This draft changed on another device."
        case .takenOver:
            return "\(Self.who(name)) took over editing this article. Your text is kept on this phone."
        case .staleLive: return "This article was updated by \(Self.who(name)) while you were editing."
        case .tooLong: return "This article is longer than \(ArticleLimits.charsMax.formatted()) characters."
        case .tooManyImgs: return "An article can have up to \(ArticleLimits.imgsMax) pictures."
        case .tooManyBlocks, .tooBig: return "This article is at its limit."
        case .title: return "Add a title first."
        case .empty: return "Write something first."
        case .badLink:
            if let host, !host.isEmpty { return "One of the links can't be used: \(host)." }
            return "One of the links can't be used."
        case .badBlock, .badSpan, .badText, .badDoc: return "Part of this article can't be saved."
        case .imgMissing, .badFile: return "A picture didn't finish uploading. Try again."
        case .rate: return "You've published a lot today. Try again later."
        case .draftCap:
            return "You have \(ArticleLimits.draftsPerChannel) drafts here. Delete one to start another."
        case .filesCap: return "This article can't take more pictures."
        case .channelBlocked: return "This channel can't post right now."
        case .gone: return "This article was deleted."
        case .noAccess: return "Follow the channel to read this article."
        case .off: return "Articles aren't available right now."
        case .account: return Self.fallbackText
        }
    }

    /// Reasons whose message has a "Show" action that jumps to the block (4.5).
    var jumpsToBlock: Bool {
        switch self {
        case .badLink, .badBlock, .badSpan, .badText: return true
        default: return false
        }
    }

    static let fallbackText = "Something went wrong. Your draft is safe."

    private static func who(_ name: String?) -> String {
        let n = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? "Another admin" : n
    }
}

// MARK: - Small shared decoders (total: wrong type = nil, never a crash)

enum ArticleCoding {
    /// An integer from any JSON / Firestore number, only when it is whole and in range.
    static func int(_ any: Any?, in range: ClosedRange<Int>) -> Int? {
        guard let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        guard d.isFinite, d.rounded() == d, d >= Double(range.lowerBound), d <= Double(range.upperBound) else { return nil }
        return Int(d)
    }

    /// A strict integer (no bool, whole number), any size that fits an Int.
    static func strictInt(_ any: Any?) -> Int? {
        int(any, in: Int(Int32.min)...Int(Int32.max))
    }

    static func bool(_ any: Any?) -> Bool? {
        guard let n = any as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    /// A number 0...1 (focus point).
    static func unit(_ any: Any?) -> Double? {
        guard let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite && d >= 0 && d <= 1 ? d : nil
    }

    /// `#RRGGBB` upper case, or nil.
    static func tint(_ any: Any?) -> String? {
        guard let s = any as? String, s.range(of: "^#[0-9A-F]{6}$", options: .regularExpression) != nil else { return nil }
        return s
    }

    static let blurhashPattern = "^[0-9A-Za-z#$%*+,\\-.:;=?@\\[\\]^_{|}~]{6,40}$"
    static func blurhash(_ any: Any?) -> String? {
        guard let s = any as? String, s.range(of: blurhashPattern, options: .regularExpression) != nil else { return nil }
        return s
    }
}

/// Times as they arrive: a Firestore `Timestamp` (document reads), `{_seconds, _nanoseconds}` or
/// `{seconds, nanoseconds}` (a Timestamp a callable returned as JSON), milliseconds, or ISO 8601.
enum ArticleTime {
    static func date(_ any: Any?) -> Date? {
        switch any {
        case let t as Timestamp:
            return t.dateValue()
        case let d as Date:
            return d
        case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID():
            let ms = n.doubleValue
            return ms.isFinite && ms > 0 ? Date(timeIntervalSince1970: ms / 1000) : nil
        case let m as [String: Any]:
            let s = (m["_seconds"] as? NSNumber) ?? (m["seconds"] as? NSNumber)
            let ns = (m["_nanoseconds"] as? NSNumber) ?? (m["nanoseconds"] as? NSNumber)
            guard let s else { return nil }
            return Date(timeIntervalSince1970: s.doubleValue + (ns?.doubleValue ?? 0) / 1e9)
        case let s as String:
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f.date(from: s) { return d }
            f.formatOptions = [.withInternetDateTime]
            return f.date(from: s)
        default:
            return nil
        }
    }

    static func millis(_ date: Date) -> Double { (date.timeIntervalSince1970 * 1000).rounded() }
}
