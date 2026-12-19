import Foundation
import FirebaseFirestore

// The News post filter and the post builder (newsfeed SPEC 3.3, 3.4). Pure: a message document as
// Firestore hands it ([String: Any]) in, a keep/drop answer or a `NewsPost` out. No Firebase call,
// no main actor, so pages are filtered off the main thread and the unit tests run the same code
// against the shared fixture (KulanTests/Fixtures/news/news-post-fixture.json), which the server's
// For you filter (lib/news/pool.js newsPostOut) must answer the same way.

/// Times as they come out of a document: a Firestore Timestamp, a Date, a number of ms, or the
/// JSON form of a Timestamp (`{"_seconds": s, "_nanoseconds": n}`, what the admin SDK and the
/// shared fixture write).
enum NewsTime {
    /// Milliseconds, floored (a createdAt carries microseconds). nil when missing or not a time.
    static func ms(_ v: Any?) -> Int64? {
        switch v {
        case let t as Timestamp:
            return floorMs(seconds: t.seconds, nanos: Int64(t.nanoseconds))
        case let d as Date:
            let x = (d.timeIntervalSince1970 * 1000).rounded(.down)
            return x.isFinite && abs(x) < 9e15 ? Int64(x) : nil
        case let n as NSNumber:
            // A Bool is an NSNumber too: never a time.
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            let x = n.doubleValue.rounded(.down)
            return x.isFinite && abs(x) < 9e15 ? Int64(x) : nil
        case let m as [String: Any]:
            guard let s = (m["_seconds"] as? NSNumber)?.int64Value ?? (m["seconds"] as? NSNumber)?.int64Value else { return nil }
            let n = (m["_nanoseconds"] as? NSNumber)?.int64Value ?? (m["nanoseconds"] as? NSNumber)?.int64Value ?? 0
            return floorMs(seconds: s, nanos: n)
        default:
            return nil
        }
    }

    private static func floorMs(seconds: Int64, nanos: Int64) -> Int64? {
        guard abs(seconds) < 9_000_000_000_000 else { return nil }
        return seconds * 1000 + nanos / 1_000_000
    }

    /// The Timestamp at exactly `ms` (for `createdAt` query bounds).
    static func timestamp(ms: Int64) -> Timestamp {
        var s = ms / 1000
        var r = ms % 1000
        if r < 0 { r += 1000; s -= 1 }
        return Timestamp(seconds: s, nanoseconds: Int32(r * 1_000_000))
    }

    static func nowMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) }
}

/// Which channel messages are News posts (SPEC 3.3). Coded twice (here and the server's
/// `newsPostOut`), proven the same by the shared fixture.
enum NewsPostFilter {
    /// Marker texts that ARE posts, drawn as a summary (publicpost MARKER_KINDS). Any other
    /// "fariin-<word>:" marker (a pin notice, a kind this build does not know) is not a post.
    static let markerKinds: [String: String] = [
        "poll": "poll", "contact": "contact", "location": "location", "live": "location", "sticker": "sticker",
    ]

    /// The marker word of a "fariin-<word>:" text, nil for ordinary words.
    static func markerWord(_ text: String) -> String? {
        guard text.hasPrefix("fariin-") else { return nil }
        let rest = text.dropFirst("fariin-".count)
        guard let colon = rest.firstIndex(of: ":") else { return nil }
        let word = rest[rest.startIndex..<colon]
        guard !word.isEmpty, word.allSatisfy({ $0 >= "a" && $0 <= "z" }) else { return nil }
        return String(word)
    }

    /// publicpost's `isSealed`: a map whose `v` is not the number 0 (a missing `v` counts as sealed,
    /// `Number(undefined)` is NaN in the server's test).
    static func isSealed(_ e: Any?) -> Bool {
        guard let m = e as? [String: Any] else { return false }
        switch m["v"] {
        case nil: return true
        case is NSNull: return false
        case let n as NSNumber: return n.doubleValue != 0
        case let s as String:
            let t = s.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { return false }
            return (Double(t) ?? .nan) != 0
        default: return true
        }
    }

    /// Sealed words ("enc1:...", publicpost's /^enc[a-z0-9]*:/i).
    static func isSealedText(_ text: String) -> Bool {
        guard text.count >= 4, text.prefix(3).lowercased() == "enc" else { return false }
        for ch in text.dropFirst(3) {
            if ch == ":" { return true }
            guard ch.isASCII, ch.isLetter || ch.isNumber else { return false }
        }
        return false
    }

    /// A real `true` (the server's `=== true`): a number 1 or a string is not one.
    static func flag(_ v: Any?) -> Bool {
        guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return false }
        return n.boolValue
    }

    /// Why a message is not a News post, nil when it is one. `forYouChannelPlain` adds the For you
    /// rule: pass whether the channel doc says `e2ee == false` (false drops every post). Added
    /// passes nil (followed and run channels are read under the member/follower rules).
    static func dropReason(_ d: [String: Any], nowMs: Int64, forYouChannelPlain: Bool? = nil) -> String? {
        if flag(d["deleted"]) { return "deleted" }
        if flag(d["held"]) { return "held" }
        if flag(d["viewOnce"]) { return "viewOnce" }
        if let s = d["scratch"], !(s is NSNull) { return "scratch" }
        if flag(d["uploading"]) { return "uploading" }
        guard NewsTime.ms(d["createdAt"]) != nil else { return "noCreatedAt" }
        if let exp = NewsTime.ms(d["expiresAt"]), exp > 0, exp <= nowMs { return "expired" }
        let type = d["type"] as? String ?? ""
        if type == "system" || type == "call" { return "notice" }
        if let nc = d["nc"] as? NSNumber, CFGetTypeID(nc) != CFBooleanGetTypeID(), nc.doubleValue == 1 { return "notice" }   // `nc === 1`
        let text = d["text"] as? String ?? ""
        if text.hasPrefix("fariin-pinned:") { return "notice" }
        if let word = markerWord(text), markerKinds[word] == nil { return "marker" }
        if isSealedText(text) { return "sealed" }
        if isSealed(d["enc"]) || isSealed(d["imageEnc"]) || isSealed(d["videoEnc"]) || isSealed(d["thumbEnc"]) {
            return "sealed"
        }
        if let album = d["album"] as? [Any], album.contains(where: { isSealed(($0 as? [String: Any])?["enc"]) }) {
            return "sealed"
        }
        // For you only: the album/media fallback reads need a channel that says e2ee == false.
        if let plain = forYouChannelPlain, !plain { return "e2ee" }
        return nil
    }

    static func keep(_ d: [String: Any], nowMs: Int64) -> Bool { dropReason(d, nowMs: nowMs) == nil }
}

/// A News row from a message document (SPEC 3.4). Added builds every row here from the doc it read.
enum NewsPostBuilder {
    /// Added keeps the whole text up to this many characters (SPEC 3.4).
    static let textMax = 4096
    /// The gallery holds at most this many items.
    static let mediaMax = 10

    /// nil when the filter drops the message or it has no usable position.
    static func build(cid: String, mid: String, data d: [String: Any], channel: NewsChannelRef,
                      nowMs: Int64) -> NewsPost? {
        guard NewsPostFilter.keep(d, nowMs: nowMs), let ms = NewsTime.ms(d["createdAt"]),
              !cid.isEmpty, !mid.isEmpty, !cid.contains("!"), !mid.contains("!") else { return nil }
        let pos = NewsPosition(ms: ms, cid: cid, mid: mid)
        let rawType = d["type"] as? String ?? ""
        let rawText = d["text"] as? String ?? ""
        let marker = NewsPostFilter.markerWord(rawText).flatMap { NewsPostFilter.markerKinds[$0] }

        var type: NewsPostType = .text
        var media: [NewsMedia] = []
        var card: NewsCard? = nil
        var text = marker == nil ? rawText : ""
        var summary = ""

        let width = Int(SafeNum.double(d["width"], in: 0...100_000) ?? 0)
        let height = Int(SafeNum.double(d["height"], in: 0...100_000) ?? 0)
        let seconds = SafeNum.double(d["duration"], in: 0...1_000_000).map { Int($0.rounded()) }

        if let article = d["article"] as? [String: Any] {
            let title = ((article["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let hasCover = article["cv"] is [String: Any]   // ArticleCard(map:): a cover is a `cv` map
            let cover = hasCover ? nonEmpty(d["imageUrl"]) : nil
            type = .article
            card = .article(title: title.isEmpty ? "New article" : title, coverRef: cover,
                            mins: ArticleCoding.int(article["mins"], in: 1...250))
            summary = "Article: " + (title.isEmpty ? "New article" : title)
            // The card's old-app fallback words are not the post's text.
            text = ""
        } else if let marker {
            switch marker {
            case "poll":
                type = .poll
                let q = PollCard.parse(rawText)?.question ?? ""
                card = .poll(question: q)
                summary = q.isEmpty ? "Poll" : "Poll: " + q
            case "sticker":
                type = .sticker; summary = "Sticker"
            case "contact":
                summary = "Contact"
            default:
                summary = "Location"
            }
        } else {
            switch rawType {
            case "image":
                if let ref = nonEmpty(d["imageUrl"]) {
                    type = .photo
                    media = [NewsMedia(ref: ref, url: nil, exp: nil, thumbRef: nonEmpty(d["thumbUrl"]), thumbUrl: nil,
                                       w: width, h: height, kind: .photo, durationSec: nil)]
                }
                summary = "Photo"
            case "video":
                type = .video
                if let ref = nonEmpty(d["videoUrl"]) {
                    media = [NewsMedia(ref: ref, url: nil, exp: nil, thumbRef: nonEmpty(d["thumbUrl"]), thumbUrl: nil,
                                       w: width, h: height, kind: .video, durationSec: seconds)]
                }
                summary = "Video"
            case "gif":
                type = .gif
                if let ref = nonEmpty(d["videoUrl"]) ?? nonEmpty(d["imageUrl"]) {
                    media = [NewsMedia(ref: ref, url: nil, exp: nil,
                                       thumbRef: nonEmpty(d["thumbUrl"]) ?? (nonEmpty(d["videoUrl"]) != nil ? nonEmpty(d["imageUrl"]) : nil),
                                       thumbUrl: nil, w: width, h: height, kind: .gif, durationSec: nil)]
                }
                summary = "GIF"
            case "album":
                type = .album
                media = albumMedia(d["album"])
                summary = "Album"
            case "audio":
                type = .voice
                card = .voice(durationSec: seconds ?? 0)
                summary = "Voice message"
            case "file":
                type = .file
                let name = ((d["fileName"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let size = SafeNum.double(d["fileSize"], in: 0...1e13).map { Int64($0) }
                card = .file(name: name.isEmpty ? "File" : name, size: size)
                summary = "File"
            case "sticker":
                type = .sticker
                summary = "Sticker"
            default:
                type = .text
            }
        }

        // Too long for a row: cut at a character boundary, links past the cut dropped.
        var truncated = false
        if text.count > textMax {
            text = String(text.prefix(textMax))
            truncated = true
        }
        let links = marker == nil && d["article"] == nil ? self.links(fmt: d["fmt"], text: text) : []
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            text = ""
            if summary.isEmpty, d["quote"] is [String: Any] { summary = "Quoted post" }
        } else if type == .text {
            summary = ""
        }
        let forwardSource: ForwardSource? = {
            guard NewsPostFilter.flag(d["forwarded"]), let f = d["fwd"] as? [String: Any] else { return nil }
            return ForwardSource(map: f)
        }()
        let forwardedFrom = forwardSource?.title
        let edited = NewsPostFilter.flag(d["edited"]) || NewsTime.ms(d["editedAt"]) != nil
        var post = NewsPost(id: "post-\(cid)-\(mid)", pos: pos,
                            postSeq: SafeNum.count(d["postSeq"]) ?? 0, channel: channel, type: type, text: text,
                            truncated: truncated, links: links, summary: summary, media: media, card: card,
                            forwardedFrom: forwardedFrom, views: SafeNum.count(d["views"]) ?? 0, edited: edited, rec: nil,
                            topReaction: topReaction(d["reactionCounts"]),
                            reactionCounts: reactionCounts(d["reactionCounts"]))
        // Quote, forward source and reply (2026-12-03), from the message itself, the way the chat
        // reads them. A forward opens only a channel's post (a group's may not be mine to open).
        post.quote = quote(d["quote"])
        if let c = CollabLink(d["collab"]), c.accepted {
            post.collabWith = c.title; post.collabWithFirst = false; post.collabKey = "\(cid)/\(mid)"
        } else if let o = CollabLink(d["collabOf"]) {
            post.collabWith = o.title; post.collabWithFirst = true
            if let om = o.mid { post.collabKey = "\(o.cid)/\(om)" }
        }
        if let f = forwardSource, f.isChannel {
            post.forwardRef = NewsPostRef(cid: f.cid, mid: f.mid)
            // The source's photo as it was at forward time (the chat's fallback too); the row
            // prefers the copy the app holds now (`NewsChannelFace.forwardPhoto`).
            if post.forwardRef != nil { post.forwardPhoto = NewsWire.forwardPhoto(f.photo) }
        }
        post.replyText = reply(d["replyTo"])
        if type == .sticker { post.sticker = NewsSticker(message: d) }
        return post
    }

    /// The quote copy a message carries (`QuoteCard(embedded:)`, the chat's own reader). Never
    /// sealed: the copy is the sender's word. Text hidden when the sender sent it media only.
    static func quote(_ raw: Any?) -> NewsQuote? {
        guard let qd = raw as? [String: Any], let c = QuoteCard(embedded: qd) else { return nil }
        let mediaOnly = qd["mediaOnly"] as? Bool == true
        return NewsQuote(cid: c.cid, mid: c.mid, title: c.title, username: c.username,
                         photo: c.photoUrl, text: mediaOnly ? "" : c.text,
                         image: c.image.isEmpty ? c.images?.first : c.image, verified: false)
    }

    /// A reply's words from the message's `replyTo` (plain in a channel; a sealed snippet or a
    /// story reply shows nothing).
    static func reply(_ raw: Any?) -> String? {
        guard let r = raw as? [String: Any], r["isStatus"] as? Bool != true,
              let t = r["text"] as? String, !NewsPostFilter.isSealedText(t) else { return nil }
        return NewsReplyText.clean(t)
    }

    /// Stage 2 views line: the post's `reactionCounts` (counts only, as the server keeps them on
    /// a channel post), clamped like the chat's own parse.
    static func topReaction(_ raw: Any?) -> NewsTopReaction? {
        reactionCounts(raw).flatMap { NewsTopReaction.from($0) }
    }

    /// The counts kept on the row: positive counts only, keys of 1...64 characters, at most 200
    /// keys. nil when none is left.
    static func reactionCounts(_ raw: Any?) -> [String: Int]? {
        guard let map = raw as? [String: Any], !map.isEmpty else { return nil }
        var counts: [String: Int] = [:]
        for (k, v) in map.prefix(200) where !k.isEmpty && k.count <= 64 {
            if let n = SafeNum.count(v), n > 0 { counts[k] = n }
        }
        return counts.isEmpty ? nil : counts
    }

    /// Gallery items of an album: photos and videos, audio items (a playlist) skipped, at most 10.
    static func albumMedia(_ raw: Any?) -> [NewsMedia] {
        guard let items = raw as? [Any] else { return [] }
        var out: [NewsMedia] = []
        for case let it as [String: Any] in items {
            let kind = it["kind"] as? String ?? "image"
            let w = Int(SafeNum.double(it["width"], in: 0...100_000) ?? 0)
            let h = Int(SafeNum.double(it["height"], in: 0...100_000) ?? 0)
            if kind == "video" {
                guard let ref = nonEmpty(it["videoUrl"]) ?? nonEmpty(it["imageUrl"]) else { continue }
                let secs = SafeNum.double(it["duration"], in: 0...1_000_000).map { Int($0.rounded()) }
                out.append(NewsMedia(ref: ref, url: nil, exp: nil, thumbRef: nonEmpty(it["imageUrl"]) ?? nonEmpty(it["thumbUrl"]),
                                     thumbUrl: nil, w: w, h: h, kind: .video, durationSec: secs))
            } else if kind == "image" {
                guard let ref = nonEmpty(it["imageUrl"]) else { continue }
                out.append(NewsMedia(ref: ref, url: nil, exp: nil, thumbRef: nonEmpty(it["thumbUrl"]), thumbUrl: nil,
                                     w: w, h: h, kind: .photo, durationSec: nil))
            }
            if out.count >= mediaMax { break }
        }
        return out
    }

    /// The named links of a plain `fmt` (`[start, length, "l", url]`, UTF-16 units), clamped to the
    /// text, overlaps dropped. Bold and custom emoji entries are not links.
    static func links(fmt: Any?, text: String) -> [NewsLink] {
        guard let s = fmt as? String, s.contains("\"l\""), s.utf8.count <= 40_000, let data = s.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return [] }
        let length = (text as NSString).length
        var found: [NewsLink] = []
        for case let e as [Any] in arr.prefix(1000) where e.count >= 4 {
            guard e[2] as? String == "l", let l = (e[0] as? NSNumber)?.intValue, let n = (e[1] as? NSNumber)?.intValue,
                  let raw = e[3] as? String, let url = TextLink.cleanURL(raw) else { continue }
            found.append(NewsLink(location: l, length: n, url: url))
        }
        var out: [NewsLink] = []
        for k in found.sorted(by: { $0.location < $1.location }) {
            guard k.location >= 0, k.length > 0, k.location < length else { continue }
            let len = min(k.length, length - k.location)
            if let last = out.last, k.location < last.location + last.length { continue }
            out.append(NewsLink(location: k.location, length: len, url: k.url))
        }
        return out
    }

    private static func nonEmpty(_ v: Any?) -> String? {
        guard let s = v as? String, !s.isEmpty, s.count <= 4096 else { return nil }
        return s
    }
}
