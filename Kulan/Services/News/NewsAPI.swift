import Foundation
import FirebaseAuth
import FirebaseFunctions

/// A refused or failed News call, mapped from the server's `details.reason` (newsfeed SPEC 5).
/// `Reason` keeps its seven cases (the channel bar switches over them); the raw server reason and the
/// callable's code ride along for the For you callers (retry, bad request, interests refetch).
struct NewsError: Error, Equatable {
    enum Reason: String, Equatable {
        case off, `private`, banned, gone, rate, retry, network
    }
    let reason: Reason
    /// The server's `details.reason` as sent; nil when it sent none.
    var server: String? = nil
    /// The callable's error code (FunctionsErrorCode raw value); nil for any other failure.
    var code: Int? = nil

    init(reason: Reason) { self.reason = reason }

    init(reason: Reason, server: String?, code: Int?) {
        self.reason = reason
        self.server = server
        self.code = code
    }

    /// NEWS_RETRY: no pool yet and its build is busy (the app asks once more after 2 s).
    var isServerRetry: Bool { server == "NEWS_RETRY" }
    /// NEWS_FAILED (`internal`): the server hit an unexpected error on this request. Worth a few
    /// more tries, but a job that always crashes it must not block a queue (review fix).
    var isServerFailure: Bool { server == "NEWS_FAILED" }
    /// Network trouble or a busy server: worth trying again later.
    var isRetryable: Bool { reason == .network || isServerRetry }
    /// `invalid-argument` / NEWS_BAD_ARGS: the request itself is wrong (the outbox halves its batch).
    var isBadRequest: Bool {
        server == "NEWS_BAD_ARGS" || (server == nil && (code == 3 || code == 11))
    }
    /// Worth sending again later from a queue: network trouble, a busy server, the rate limit, or the
    /// callable not there yet (`not-found` with no reason: an app ahead of its server deploy).
    var isTransient: Bool {
        isRetryable || reason == .rate || (reason == .gone && server == nil)
    }
    /// CATEGORY_ID_INVALID: the interests list changed on the server (refetch it).
    var isCategoryInvalid: Bool { server == "CATEGORY_ID_INVALID" }

    /// The reason for the server's `details.reason`, when it names one of the seven.
    static func reason(server: String?) -> Reason? {
        switch server {
        case "NEWS_OFF"?: return .off
        case "NEWS_PRIVATE"?: return .private
        case "NEWS_BANNED"?: return .banned
        case "NEWS_GONE"?: return .gone
        case "NEWS_RATE"?: return .rate
        case "NEWS_RETRY"?: return .retry
        default: return nil
        }
    }

    /// The reason for a callable's error code when the server named none of the seven. Any other
    /// refusal is `.retry` (the channel bar's "Try again"), but not `isRetryable`.
    static func reason(code: FunctionsErrorCode?) -> Reason {
        switch code {
        case .unavailable?, .deadlineExceeded?, .internal?, .unknown?, .aborted?, .cancelled?: return .network
        case .resourceExhausted?: return .rate
        case .permissionDenied?, .unauthenticated?: return .off
        case .notFound?: return .gone
        default: return .retry
        }
    }

    /// The same by the code's raw value (tests: the test target does not import FirebaseFunctions).
    static func reason(codeRaw: Int) -> Reason {
        reason(code: FunctionsErrorCode(rawValue: codeRaw))
    }

    init(_ error: Error) {
        if let e = error as? NewsError {
            self.init(reason: e.reason, server: e.server, code: e.code)
            return
        }
        let ns = error as NSError
        if ns.domain == FunctionsErrorDomain {
            let details = ns.userInfo[FunctionsErrorDetailsKey] as? [String: Any]
            let server = details?["reason"] as? String
            let r = NewsError.reason(server: server) ?? NewsError.reason(code: FunctionsErrorCode(rawValue: ns.code))
            self.init(reason: r, server: server, code: ns.code)
        } else if ns.domain == NSURLErrorDomain {
            self.init(reason: .network)
        } else {
            self.init(reason: .retry)
        }
    }
}

/// One For you answer (SPEC 5.3), already turned into feed items.
struct NewsForYouPage {
    var recId: String
    /// `.post` (with `rec`) and `.interests` only, in server order.
    var items: [NewsItem]
    /// Cached posts (by pk) the client must drop.
    var gone: [String]
    var exhausted: Bool
    var caughtUp: Bool
    var serverNow: Int64?
    /// The topic the server filtered by (2026-12-03); nil = All (no topic asked, or the rollout is off
    /// for this account, in which case the server ignored the one asked for).
    var topic: NewsTopicKey? = nil

    var posts: [NewsPost] {
        items.compactMap { if case .post(let p) = $0 { return p } else { return nil } }
    }
}

/// `newsVote` actions (SPEC 5.4).
enum NewsVoteAction: String, Codable {
    case like, dislike, undo, hide_channel, unhide_channel
}

/// A post's vote as this phone knows it.
enum NewsVoteState: String, Codable {
    case liked, disliked
    /// No vote ("none" on the wire; not named `none` so it cannot be read as Optional.none).
    case cleared = "none"
}

/// `newsInterests` answer (SPEC 5.6).
struct NewsInterestsAnswer: Codable, Equatable {
    var v: Int
    var list: [NewsCategory]
    var selected: [Int]
    var ready: Bool
    /// The server's hidden channels (newsInterests without `set`, oldest first, ids only), nil when
    /// the answer has none. Seeds the Hidden Channels page after a reinstall or on another phone.
    var hidden: [String]? = nil
    /// The For you topic chips in order (2026-12-03); nil from a server or a disk copy before them.
    var topics: [NewsTopic]? = nil
    /// The server's rollout answer for the chips (`newsTopics`); nil when it did not say.
    var topicsOn: Bool? = nil
    /// The topics this account turned off on Filter Topics (2026-12-03, `excluded`); nil from a
    /// server or a disk copy before them (= none off).
    var excluded: [NewsTopicKey]? = nil
}

/// One `newsSign` answer row (SPEC 5.7).
struct NewsSignedURL: Equatable {
    let ref: String
    let url: URL?
    let exp: Int64?
}

/// Reading the server's answers. Pure (no Firebase call), so the tests run it on fake answers.
enum NewsWire {
    static func string(_ v: Any?) -> String? {
        guard let s = v as? String, !s.isEmpty else { return nil }
        return s
    }

    static func int(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        guard d.isFinite, abs(d) < 9e15 else { return nil }
        return Int(d)
    }

    static func url(_ v: Any?) -> URL? {
        guard let s = string(v), s.hasPrefix("https://") else { return nil }
        return URL(string: s)
    }

    /// An id usable inside a pk (no "!", no "/").
    private static func idOK(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 128 && !s.contains("!") && !s.contains("/")
    }

    /// A WirePost (SPEC 5.3) as a row; nil when it lacks an id or a time.
    static func post(_ d: [String: Any], recId: String?, rank: Int?) -> NewsPost? {
        guard let cid = string(d["cid"]), let mid = string(d["mid"]), idOK(cid), idOK(mid) else { return nil }
        let pos: NewsPosition
        if let pk = string(d["pk"]), let p = NewsPosition(pk: pk), p.cid == cid, p.mid == mid {
            pos = p
        } else if let ms = NewsTime.ms(d["t"]) {
            pos = NewsPosition(ms: ms, cid: cid, mid: mid)
        } else {
            return nil
        }
        let text = d["text"] as? String ?? ""
        let utf16 = text.utf16.count
        var links: [NewsLink] = []
        for case let row as [Any] in (d["links"] as? [Any] ?? []) {
            guard row.count >= 3, let a = int(row[0]), let len = int(row[1]), let u = string(row[2]),
                  a >= 0, len > 0, a + len <= utf16 else { continue }
            links.append(NewsLink(location: a, length: len, url: u))
        }
        let mt = (d["mt"] as? String) ?? (d["type"] as? String) ?? "text"
        let type: NewsPostType = mt == "image" ? .photo : (NewsPostType(rawValue: mt) ?? .text)
        let ch = d["channel"] as? [String: Any] ?? [:]
        let channel = NewsChannelRef(cid: cid, title: string(ch["title"]) ?? "Channel",
                                     photoRef: string(ch["photoRef"]), photoUrl: url(ch["photoUrl"]),
                                     verified: NewsPostFilter.flag(ch["verified"]),
                                     colorIndex: int(ch["color"]) ?? int(ch["colorIndex"]))
        var media: [NewsMedia] = []
        for case let m as [String: Any] in (d["media"] as? [Any] ?? []) {
            guard media.count < NewsPostBuilder.mediaMax, let ref = string(m["ref"]) else { continue }
            let kind: NewsMediaKind
            switch m["kind"] as? String ?? "photo" {
            case "video": kind = .video
            case "gif": kind = .gif
            default: kind = .photo
            }
            media.append(NewsMedia(ref: ref, url: url(m["url"]), exp: int(m["exp"]).map { Int64($0) },
                                   thumbRef: string(m["thumbRef"]), thumbUrl: url(m["thumbUrl"]),
                                   w: max(0, int(m["w"]) ?? 0), h: max(0, int(m["h"]) ?? 0), kind: kind,
                                   durationSec: int(m["dur"]) ?? int(m["durationSec"])))
        }
        let rec: NewsRec? = recId.map { NewsRec(recId: $0, rank: rank ?? 0) }
        var out = NewsPost(id: "post-\(cid)-\(mid)", pos: pos, postSeq: max(0, int(d["s"]) ?? 0), channel: channel,
                            type: type, text: text, truncated: NewsPostFilter.flag(d["tl"]), links: links,
                            summary: d["summary"] as? String ?? "", media: media, card: card(d["card"]),
                            forwardedFrom: string(d["fw"]), views: max(0, int(d["views"]) ?? 0),
                            edited: NewsPostFilter.flag(d["edited"]), rec: rec)
        if let n = int(d["mediaCount"]), n > media.count { out.mediaCount = min(n, 100) }
        // Quote, forward source and reply (2026-12-03). All optional: older rows carry none.
        out.quote = quote(d["q"])
        if out.forwardedFrom != nil, let fc = string(d["fwc"]), let fm = string(d["fwm"]) {
            out.forwardRef = NewsPostRef(cid: fc, mid: fm)
            // The source channel's photo (`fwp`), only beside a source the server kept.
            if out.forwardRef != nil { out.forwardPhoto = forwardPhoto(d["fwp"]) }
        }
        if let rp = d["rp"] as? [String: Any] { out.replyText = NewsReplyText.clean(string(rp["x"])) }
        // A sticker's art (`st`, 2026-12-03); older servers send none and the row says "Sticker".
        if type == .sticker, let st = d["st"] as? [String: Any] { out.sticker = NewsSticker(wire: st) }
        return out
    }

    /// `fwp`: the forward source channel's photo, an https link or a `fariin-photo://` name (the
    /// server's quote `ph` form); a message's own forward copy may also hold the channel's R2 file
    /// (`QuoteCard.isMediaRef`). Anything else, or past 2048 characters: nil.
    static func forwardPhoto(_ v: Any?) -> String? {
        guard let s = v as? String, !s.isEmpty, s.count <= 2048,
              s.hasPrefix("https://") || s.hasPrefix("fariin-photo://") || QuoteCard.isMediaRef(s) else { return nil }
        return s
    }

    /// `q`: `{cid, mid, t, u?, ph?, x?, img?, v?}`, the quoted post. nil when it lacks its ids.
    static func quote(_ v: Any?) -> NewsQuote? {
        guard let q = v as? [String: Any], let cid = string(q["cid"]), let mid = string(q["mid"]) else { return nil }
        return NewsQuote(cid: cid, mid: mid, title: string(q["t"]) ?? "", username: string(q["u"]),
                         photo: string(q["ph"]), text: q["x"] as? String ?? "", image: string(q["img"]),
                         verified: NewsPostFilter.flag(q["v"]))
    }

    /// `card`: `{k: "poll", q}` | `{k: "file", name, size?}` | `{k: "voice", d}` | `{k: "article", title, cover?, mins?}`
    /// (the long names `kind` / `question` / `durationSec` / `coverRef` are read too).
    static func card(_ v: Any?) -> NewsCard? {
        guard let c = v as? [String: Any] else { return nil }
        switch (c["k"] as? String) ?? (c["kind"] as? String) ?? "" {
        case "poll":
            return .poll(question: (c["q"] as? String) ?? (c["question"] as? String) ?? "")
        case "file":
            return .file(name: string(c["name"]) ?? "File", size: int(c["size"]).map { Int64($0) })
        case "voice":
            return .voice(durationSec: max(0, int(c["d"]) ?? int(c["durationSec"]) ?? 0))
        case "article":
            let mins = (int(c["mins"]) ?? int(c["mn"])).flatMap { (1...250).contains($0) ? $0 : nil }
            return .article(title: string(c["title"]) ?? "New article",
                            coverRef: string(c["cover"]) ?? string(c["coverRef"]), mins: mins)
        default:
            return nil
        }
    }

    static func forYouPage(_ d: [String: Any]) -> NewsForYouPage {
        let recId = string(d["recId"]) ?? ""
        var items: [NewsItem] = []
        var rankFallback = 0
        for case let it as [String: Any] in (d["items"] as? [Any] ?? []) {
            switch it["kind"] as? String {
            case "interests"?:
                items.append(.interests)
            case "post"?:
                guard let raw = it["post"] as? [String: Any] else { continue }
                let rank = int(it["rank"]) ?? rankFallback
                rankFallback += 1
                if let p = post(raw, recId: recId.isEmpty ? nil : recId, rank: rank) { items.append(.post(p)) }
            default:
                continue
            }
        }
        let gone = (d["gone"] as? [Any] ?? []).compactMap { $0 as? String }
        return NewsForYouPage(recId: recId, items: items, gone: gone,
                              exhausted: NewsPostFilter.flag(d["exhausted"]),
                              caughtUp: NewsPostFilter.flag(d["caughtUp"]),
                              serverNow: int(d["serverNow"]).map { Int64($0) },
                              topic: NewsTopicKey(wire: d["topic"]))
    }

    static func interests(_ d: [String: Any]) -> NewsInterestsAnswer {
        var list: [NewsCategory] = []
        for case let c as [String: Any] in (d["list"] as? [Any] ?? []) {
            guard let id = int(c["id"]), let title = string(c["title"]) else { continue }
            list.append(NewsCategory(id: id, title: title, emoji: c["emoji"] as? String ?? ""))
        }
        let known = Set(list.map(\.id))
        let selected = (d["selected"] as? [Any] ?? []).compactMap { int($0) }.filter { known.contains($0) }
        // `hidden: [{cid}]` (S2 review fix 12); absent = nil, so older answers compare as before.
        let hidden: [String]? = (d["hidden"] as? [Any]).map { rows in
            rows.compactMap { row -> String? in
                guard let r = row as? [String: Any], let cid = string(r["cid"]), !cid.isEmpty else { return nil }
                return cid
            }
        }
        // `topics: [{id: Int | "video", title}]` (2026-12-03); absent = nil.
        let topics: [NewsTopic]? = (d["topics"] as? [Any]).map { rows in
            var seen = Set<NewsTopicKey>()
            return rows.compactMap { row -> NewsTopic? in
                guard let r = row as? [String: Any], let key = NewsTopicKey(wire: r["id"]), let title = string(r["title"]),
                      seen.insert(key).inserted else { return nil }
                return NewsTopic(key: key, title: title)
            }
        }
        let topicsOn: Bool? = d["topicsOn"] == nil ? nil : NewsPostFilter.flag(d["topicsOn"])
        // `excluded: [Int | "video"]` (Filter Topics with many, 2026-12-03); absent = nil.
        let excluded: [NewsTopicKey]? = (d["excluded"] as? [Any]).map { rows in
            var seen = Set<NewsTopicKey>()
            return rows.compactMap { NewsTopicKey(wire: $0) }.filter { seen.insert($0).inserted }
        }
        return NewsInterestsAnswer(v: int(d["v"]) ?? 0, list: list, selected: selected,
                                   ready: NewsPostFilter.flag(d["ready"]), hidden: hidden, topics: topics, topicsOn: topicsOn,
                                   excluded: excluded)
    }

    /// The signed links of article covers in a `newsForYou` answer (`card.coverUrl` / `card.exp` next
    /// to `coverRef`), which `NewsCard.article` has no room for.
    static func coverLinks(_ d: [String: Any]) -> [NewsSignedURL] {
        var out: [NewsSignedURL] = []
        for case let it as [String: Any] in (d["items"] as? [Any] ?? []) {
            guard let p = it["post"] as? [String: Any], let c = p["card"] as? [String: Any],
                  let ref = string(c["coverRef"]) ?? string(c["cover"]), let link = url(c["coverUrl"]) else { continue }
            out.append(NewsSignedURL(ref: ref, url: link, exp: int(c["exp"]).map { Int64($0) }))
        }
        return out
    }

    static func signed(_ d: [String: Any]) -> [NewsSignedURL] {
        (d["urls"] as? [Any] ?? []).compactMap { any in
            guard let u = any as? [String: Any], let ref = string(u["ref"]) else { return nil }
            return NewsSignedURL(ref: ref, url: url(u["url"]), exp: int(u["exp"]).map { Int64($0) })
        }
    }

    /// An Encodable value as the plain JSON objects a callable takes.
    static func plain<T: Encodable>(_ value: T) -> Any? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }
}

/// Async wrappers for the News callables (newsfeed SPEC 5), all in the `groups` codebase (me-central1).
/// Every one throws `NewsError`. They do not retry: the stores and queues own retries.
@MainActor enum NewsAPI {
    private static var warmed = false

    private static func call(_ name: String, _ data: [String: Any], timeout: TimeInterval = 30) async throws
        -> [String: Any] {
        let callable = Functions.functions(region: "me-central1").httpsCallable(name)
        callable.timeoutInterval = timeout
        do {
            let res = try await callable.call(data)
            return res.data as? [String: Any] ?? [:]
        } catch {
            throw NewsError(error)
        }
    }

    /// Wakes the callables' instances ahead of the first real call (once a launch, owner only).
    static func warm() {
        guard !warmed, NewsFeature.isOn, Auth.auth().currentUser != nil else { return }
        warmed = true
        Task { @MainActor in
            _ = try? await NewsAPI.call("newsForYou", ["warm": true], timeout: 20)
        }
    }

    /// `newsForYou` (SPEC 5.3). `query` = post search (refresh / restore ignored, limit <= 50).
    /// Feed calls carry the phone's 2-letter region for the server's country bonus.
    /// `topic`: a topic chip's feed (2026-12-03); the answer's `topic` says whether the server used it.
    static func forYou(refresh: Bool, restore: Bool, query: String? = nil, limit: Int,
                       topic: NewsTopicKey? = nil, timeout: TimeInterval = 60) async throws -> NewsForYouPage {
        var data: [String: Any] = [:]
        if let query {
            data["query"] = query
            data["limit"] = min(max(limit, 1), 50)
        } else {
            data["limit"] = min(max(limit, 1), 100)
            if refresh { data["refresh"] = true }
            if restore { data["restore"] = true }
            if let topic { data["topic"] = topic.wire }
            if let region = Locale.current.region?.identifier, region.count == 2 { data["country"] = region }
        }
        let d = try await call("newsForYou", data, timeout: timeout)
        NewsCoverLinks.note(NewsWire.coverLinks(d))
        return NewsWire.forYouPage(d)
    }

    /// `newsVote` (SPEC 5.4); idempotent by `rid`. An empty `mid` is left out (hide / unhide of a
    /// channel need none; the server refuses an empty one).
    static func vote(cid: String, mid: String, action: NewsVoteAction, rid: String) async throws -> NewsVoteState {
        var data: [String: Any] = ["cid": cid, "action": action.rawValue, "rid": rid]
        if !mid.isEmpty { data["mid"] = mid }
        let d = try await call("newsVote", data)
        return (d["state"] as? String).flatMap(NewsVoteState.init(rawValue:)) ?? .cleared
    }

    /// `newsReport` (SPEC 5.5); a repeated `bid` is skipped by the server. Answers `accepted`.
    static func report(events: [NewsEvent], reads: [NewsRead], bid: String) async throws -> Int {
        let ev = NewsWire.plain(events) as? [Any] ?? []
        let rd = NewsWire.plain(reads) as? [Any] ?? []
        let d = try await call("newsReport", ["events": ev, "reads": rd, "bid": bid])
        return NewsWire.int(d["accepted"]) ?? 0
    }

    /// `newsInterests` (SPEC 5.6): nil reads the list, else replaces the selection. `exclude`
    /// (2026-12-03): replaces the topics turned off on Filter Topics (the whole list, [] = all on).
    static func interests(set: [Int]?, exclude: [NewsTopicKey]? = nil) async throws -> NewsInterestsAnswer {
        var data: [String: Any] = [:]
        if let set { data["set"] = set }
        if let exclude { data["exclude"] = NewsTopicFilter.wireExcluded(exclude) }
        return NewsWire.interests(try await call("newsInterests", data))
    }

    /// `newsSign` (SPEC 5.7): at most 50 refs a call.
    static func sign(items: [(cid: String, mid: String, ref: String)]) async throws -> [NewsSignedURL] {
        let rows: [[String: Any]] = items.prefix(50).map { ["cid": $0.cid, "mid": $0.mid, "ref": $0.ref] }
        guard !rows.isEmpty else { return [] }
        return NewsWire.signed(try await call("newsSign", ["items": rows]))
    }
}

/// Signed article-cover links from For you answers, by cover ref (newsfeed SPEC 5.3, 5.7). A card
/// keeps only the ref, so `NewsMediaLoader` looks the link up here while it is fresh instead of asking
/// `mediaSign` (which may refuse a stranger). Memory only, at most 300; wiped with the account.
@MainActor enum NewsCoverLinks {
    static let cap = 300
    private static var links: [String: NewsSignedURL] = [:]
    private static var order: [String] = []

    static func note(_ list: [NewsSignedURL]) {
        for l in list where l.url != nil {
            if links.updateValue(l, forKey: l.ref) == nil { order.append(l.ref) }
        }
        if order.count > cap {
            let drop = order.prefix(order.count - cap)
            for k in drop { links[k] = nil }
            order.removeFirst(drop.count)
        }
    }

    /// The link for `ref` while it has more than a minute left (a link with no expiry is kept as is).
    static func fresh(_ ref: String) -> URL? {
        guard let l = links[ref], let u = l.url else { return nil }
        if let exp = l.exp, exp <= NewsTime.nowMs() + 60_000 { return nil }
        return u
    }

    static func reset() {
        links = [:]
        order = []
    }
}
