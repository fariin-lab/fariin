import XCTest
@testable import Kulan

// News stage 3, lane D3 (newsfeed SPEC 6.4, 6.7, 7.6, 10): For you merge (refresh vs load more,
// gone, hidden sets, rec update, fresh keys, the interests block), the open refresh rule, the fresh
// "seen" rule, the disk snapshot, reading the server's answers, error reasons, vote coalescing, the
// outbox batch plan and backoff, read-metric visibility and search maths. No Firebase call.
@MainActor
final class NewsForYouTests: XCTestCase {

    // MARK: - Helpers

    private func post(_ cid: String, _ mid: String, _ ms: Int64, text: String? = nil, rec: String? = nil,
                      title: String? = nil) -> NewsPost {
        NewsPost(id: "post-\(cid)-\(mid)", pos: NewsPosition(ms: ms, cid: cid, mid: mid), postSeq: 0,
                 channel: NewsChannelRef(cid: cid, title: title ?? cid, photoRef: nil, photoUrl: nil, verified: false,
                                         colorIndex: nil),
                 type: .text, text: text ?? mid, truncated: false, links: [], summary: "", media: [], card: nil,
                 forwardedFrom: nil, views: 0, edited: false, rec: rec.map { NewsRec(recId: $0, rank: 0) })
    }

    private func ids(_ items: [NewsItem]) -> [String] {
        items.map {
            switch $0 {
            case .post(let p): return p.pos.mid
            case .interests: return "I"
            case .status: return "S"
            case .hidden(let h): return "H-" + h.post.pos.mid
            }
        }
    }

    private func merge(_ existing: [NewsItem], _ batch: [NewsItem], refresh: Bool, gone: Set<String> = [],
                       hiddenChannels: Set<String> = [], hiddenPostKeys: Set<String> = [],
                       interests: Bool = false) -> NewsForYouMerge.Outcome {
        NewsForYouMerge.merge(existing: existing, batch: batch, gone: gone, hiddenChannels: hiddenChannels,
                              hiddenPostKeys: hiddenPostKeys, refresh: refresh, interestsAllowed: interests)
    }

    // MARK: - Merge

    func testRefreshPutsNewPostsOnTopAndUpdatesRec() {
        let a = post("x", "a", 10, rec: "r1"), b = post("x", "b", 9, rec: "r1")
        let c = post("y", "c", 20, rec: "r2"), a2 = post("x", "a", 10, rec: "r2"), d = post("y", "d", 5, rec: "r2")
        let out = merge([.post(a), .post(b)], [.post(c), .post(a2), .post(d)], refresh: true)
        XCTAssertEqual(ids(out.items), ["c", "d", "a", "b"])
        XCTAssertEqual(out.added, 2)
        XCTAssertEqual(out.fresh, [c.pk], "fresh stops at the first known post")
        guard case .post(let got) = out.items[2] else { return XCTFail("a moved") }
        XCTAssertEqual(got.rec?.recId, "r2", "a post already shown takes the new rec")
    }

    func testLoadMoreAppendsAndDedupes() {
        let a = post("x", "a", 10), b = post("x", "b", 9), c = post("y", "c", 8)
        let out = merge([.post(a)], [.post(b), .post(a), .post(b), .post(c)], refresh: false)
        XCTAssertEqual(ids(out.items), ["a", "b", "c"])
        XCTAssertEqual(out.added, 2)
        XCTAssertEqual(out.fresh, [])
    }

    func testGoneAndHiddenAreDroppedFromRowsAndBatch() {
        let a = post("x", "a", 10), b = post("y", "b", 9), c = post("z", "c", 8), d = post("w", "d", 7)
        let out = merge([.post(a), .post(b), .status(.caughtUp)], [.post(c), .post(d)], refresh: false,
                        gone: [b.pk], hiddenChannels: ["z"], hiddenPostKeys: [d.pk])
        XCTAssertEqual(ids(out.items), ["a"])
        XCTAssertEqual(out.added, 0, "an all-filtered batch adds nothing (load more then counts as exhausted)")
    }

    func testHiddenPanelStaysAndItsPostIsNotAddedAgain() {
        let a = post("x", "a", 10), b = post("x", "b", 9)
        let panel = NewsItem.hidden(NewsHiddenState(post: a, phase: .asking))
        let out = merge([panel, .post(b)], [.post(a)], refresh: true)
        XCTAssertEqual(ids(out.items), ["H-a", "b"])
        XCTAssertEqual(out.added, 0)
    }

    func testInterestsBlockRules() {
        let a = post("x", "a", 10), b = post("x", "b", 9), c = post("y", "c", 20), d = post("y", "d", 19)
        // A refresh batch's block goes just after its new posts.
        XCTAssertEqual(ids(merge([.post(a)], [.post(c), .interests, .post(d)], refresh: true, interests: true).items),
                       ["c", "d", "I", "a"])
        // A refresh never moves an existing block.
        XCTAssertEqual(ids(merge([.post(a), .interests, .post(b)], [.post(c), .interests], refresh: true,
                                 interests: true).items), ["c", "a", "I", "b"])
        // A load-more batch's block replaces the old one.
        XCTAssertEqual(ids(merge([.post(a), .interests, .post(b)], [.post(c), .interests, .post(d)], refresh: false,
                                 interests: true).items), ["a", "b", "c", "I", "d"])
        // None from the server: none drawn (the phone never places a block of its own).
        XCTAssertEqual(ids(merge([.post(a)], [.post(b)], refresh: false, interests: true).items), ["a", "b"])
        // 3+ interests picked: an old block goes unless the batch sent one.
        XCTAssertEqual(ids(NewsForYouMerge.merge(existing: [.interests, .post(a)], batch: [.post(c)], gone: [],
                                                 hiddenChannels: [], hiddenPostKeys: [], refresh: true,
                                                 interestsAllowed: true, dropOldBlock: true).items), ["c", "a"])
        // Never added while it may not be drawn.
        XCTAssertEqual(ids(merge([.post(a)], [.post(c), .interests], refresh: true, interests: false).items), ["c", "a"])
    }

    // MARK: - Open rule and fresh posts

    func testOpenRefreshRule() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        typealias M = NewsForYouMerge
        XCTAssertEqual(M.openAction(snapshotRead: false, postCount: 5, refreshing: false, lastRefreshAt: nil, now: now), .wait)
        XCTAssertEqual(M.openAction(snapshotRead: true, postCount: 0, refreshing: false, lastRefreshAt: now, now: now), .firstLoad)
        XCTAssertEqual(M.openAction(snapshotRead: true, postCount: 5, refreshing: true, lastRefreshAt: nil, now: now), .skip)
        XCTAssertEqual(M.openAction(snapshotRead: true, postCount: 5, refreshing: false, lastRefreshAt: nil, now: now), .refresh)
        XCTAssertEqual(M.openAction(snapshotRead: true, postCount: 5, refreshing: false,
                                    lastRefreshAt: now.addingTimeInterval(-599), now: now), .skip)
        XCTAssertEqual(M.openAction(snapshotRead: true, postCount: 5, refreshing: false,
                                    lastRefreshAt: now.addingTimeInterval(-600), now: now), .refresh)
        // A clock that went back (last refresh "in the future") does not block the refresh.
        XCTAssertEqual(M.openAction(snapshotRead: true, postCount: 5, refreshing: false,
                                    lastRefreshAt: now.addingTimeInterval(60), now: now), .refresh)
    }

    func testFreshSeenRule() {
        let vp = CGRect(x: 0, y: 100, width: 390, height: 600)
        let rows: [(pk: String, frame: CGRect)] = [
            ("p0", CGRect(x: 0, y: -100, width: 390, height: 150)),   // cut at the top
            ("p1", CGRect(x: 0, y: 50, width: 390, height: 100)),     // cut at the top
            ("p2", CGRect(x: 0, y: 150, width: 390, height: 100)),    // topmost wholly visible
            ("p3", CGRect(x: 0, y: 250, width: 390, height: 100)),
        ]
        XCTAssertEqual(NewsForYouMerge.seen(fresh: ["p0", "p1", "p2", "p3"], rows: rows, viewport: vp), ["p2", "p3"])
        // The first row's top on screen: all seen.
        let atTop = rows.map { (pk: $0.pk, frame: $0.frame.offsetBy(dx: 0, dy: 200)) }
        XCTAssertEqual(NewsForYouMerge.seen(fresh: ["p0", "p1"], rows: atTop, viewport: vp), ["p0", "p1"])
    }

    // MARK: - Disk snapshot

    func testSnapshotKeepsPostsAndBlockAndDropsHidden() throws {
        let a = post("x", "a", 10), b = post("y", "b", 9), c = post("z", "c", 8)
        let items: [NewsItem] = [.post(a), .interests, .hidden(NewsHiddenState(post: b, phase: .asking)), .post(b),
                                 .post(c), .status(.caughtUp)]
        let snap = NewsForYouSnapshot.make(items: items, hiddenChannels: ["z"], hiddenPostKeys: [b.pk], nowMs: 1)
        XCTAssertEqual(snap.posts.map(\.pos.mid), ["a"])
        XCTAssertEqual(snap.interestsAt, 1)
        let back = try JSONDecoder().decode(NewsForYouSnapshot.self, from: JSONEncoder().encode(snap))
        XCTAssertEqual(back, snap)
        XCTAssertEqual(ids(back.items(hiddenChannels: [], hiddenPostKeys: [])), ["a", "I"])
        // A channel hidden after the write is dropped on read.
        XCTAssertEqual(ids(back.items(hiddenChannels: ["x"], hiddenPostKeys: [])), ["I"])
    }

    func testSnapshotCapsAt300() {
        let items: [NewsItem] = (0..<350).map { .post(post("x", "m\($0)", Int64(1000 - $0))) }
        XCTAssertEqual(NewsForYouSnapshot.make(items: items, hiddenChannels: [], hiddenPostKeys: [], nowMs: 1).posts.count, 300)
    }

    // MARK: - Wire

    func testWirePostParsing() {
        let raw: [String: Any] = [
            "cid": "chan1", "mid": "m1", "t": NSNumber(value: 1_700_000_000_123 as Int64),
            "pk": "1700000000123!chan1!m1", "s": 42, "text": "Hello world", "tl": true,
            "links": [[6, 5, "https://example.com"] as [Any], [8, 50, "https://too.long"] as [Any], ["x"] as [Any]] as [Any],
            "mt": "image", "summary": "", "views": 7, "edited": false, "fw": "Origin",
            "card": ["k": "poll", "q": "Yes?"] as [String: Any],
            "channel": ["cid": "chan1", "title": "Chan", "photoRef": "r2:chat/chan1/p.jpg", "verified": true,
                        "color": 3] as [String: Any],
            "media": [["ref": "r2:chat/chan1/m1-a.jpg", "url": "https://cdn/x", "exp": 99, "w": 10, "h": 20,
                       "kind": "photo"] as [String: Any],
                      ["ref": "r2:chat/chan1/m1-b.mp4", "kind": "video", "dur": 12] as [String: Any],
                      ["kind": "photo"] as [String: Any]] as [Any],
        ]
        guard let p = NewsWire.post(raw, recId: "rec9", rank: 4) else { return XCTFail("not parsed") }
        XCTAssertEqual(p.id, "post-chan1-m1")
        XCTAssertEqual(p.pk, "1700000000123!chan1!m1")
        XCTAssertEqual(p.postSeq, 42)
        XCTAssertEqual(p.type, .photo, "the server's image is a photo")
        XCTAssertTrue(p.truncated)
        XCTAssertEqual(p.links, [NewsLink(location: 6, length: 5, url: "https://example.com")])
        XCTAssertEqual(p.card, .poll(question: "Yes?"))
        XCTAssertEqual(p.forwardedFrom, "Origin")
        XCTAssertEqual(p.views, 7)
        XCTAssertEqual(p.channel.title, "Chan")
        XCTAssertTrue(p.channel.verified)
        XCTAssertEqual(p.channel.colorIndex, 3)
        XCTAssertEqual(p.media.count, 2)
        XCTAssertEqual(p.media[0].url?.absoluteString, "https://cdn/x")
        XCTAssertEqual(p.media[0].exp, 99)
        XCTAssertEqual(p.media[1].kind, .video)
        XCTAssertEqual(p.media[1].durationSec, 12)
        XCTAssertEqual(p.rec, NewsRec(recId: "rec9", rank: 4))
    }

    /// 2026-12-03: the quote, forward source and reply fields; a row without them is unchanged.
    func testWirePostQuoteForwardReply() {
        let raw: [String: Any] = [
            "cid": "c1", "mid": "m1", "t": 5, "text": "My take", "fw": "Origin", "fwc": "src", "fwm": "p9",
            "q": ["cid": "qc", "mid": "qm", "t": "Quoted", "u": "qname", "ph": "https://x/p.jpg",
                  "x": "Their words", "img": "http://not-https/i.jpg", "v": true] as [String: Any],
            "rp": ["x": "first line\nsecond"] as [String: Any],
        ]
        guard let p = NewsWire.post(raw, recId: nil, rank: nil) else { return XCTFail("not parsed") }
        XCTAssertEqual(p.quote?.cid, "qc")
        XCTAssertEqual(p.quote?.mid, "qm")
        XCTAssertEqual(p.quote?.title, "Quoted")
        XCTAssertEqual(p.quote?.photo, "https://x/p.jpg")
        XCTAssertNil(p.quote?.image, "only https or a channel's R2 file")
        XCTAssertEqual(p.quote?.verified, true)
        XCTAssertEqual(p.forwardRef, NewsPostRef(cid: "src", mid: "p9"))
        XCTAssertEqual(p.replyText, "first line second")

        let old = NewsWire.post(["cid": "c1", "mid": "m1", "t": 5, "text": "Plain"] as [String: Any], recId: nil, rank: nil)
        XCTAssertNil(old?.quote)
        XCTAssertNil(old?.forwardRef)
        XCTAssertNil(old?.replyText)
        // A source without the "Forwarded from" title is no door; a quote without ids is none.
        let bad = NewsWire.post(["cid": "c1", "mid": "m1", "t": 5, "fwc": "s", "fwm": "p",
                                 "q": ["t": "No ids"] as [String: Any]] as [String: Any], recId: nil, rank: nil)
        XCTAssertNil(bad?.forwardRef)
        XCTAssertNil(bad?.quote)
    }

    /// 2026-12-03 (design 3): `fwp`, the forward source channel's photo, rides only beside a kept
    /// source; other forms are dropped; a disk copy written before the field still decodes.
    func testWirePostForwardPhoto() throws {
        let base: [String: Any] = ["cid": "c1", "mid": "m1", "t": 5, "text": "x", "fw": "Origin", "fwc": "src", "fwm": "p9"]
        func post(_ extra: [String: Any]) -> NewsPost? {
            NewsWire.post(base.merging(extra) { _, new in new }, recId: nil, rank: nil)
        }
        XCTAssertEqual(post(["fwp": "fariin-photo://src/face.jpg"])?.forwardPhoto, "fariin-photo://src/face.jpg")
        XCTAssertEqual(post(["fwp": "https://x/face.jpg"])?.forwardPhoto, "https://x/face.jpg")
        XCTAssertNil(post([:])?.forwardPhoto, "an older server sends none")
        XCTAssertNil(post(["fwp": "http://x/face.jpg"])?.forwardPhoto)
        XCTAssertNil(post(["fwp": 7])?.forwardPhoto)
        XCTAssertNil(post(["fwp": "https://" + String(repeating: "a", count: 2048)])?.forwardPhoto)
        // No source (the server dropped it): no photo either.
        let noSource = NewsWire.post(["cid": "c1", "mid": "m1", "t": 5, "fw": "Origin", "fwp": "https://x/f.jpg"] as [String: Any],
                                     recId: nil, rank: nil)
        XCTAssertNil(noSource?.forwardRef)
        XCTAssertNil(noSource?.forwardPhoto)

        // An older disk copy (no forwardPhoto key) decodes; a new one round-trips.
        let p = try XCTUnwrap(post(["fwp": "https://x/face.jpg"]))
        let data = try JSONEncoder().encode(p)
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let removed = obj.removeValue(forKey: "forwardPhoto")
        XCTAssertNotNil(removed)
        let old = try JSONDecoder().decode(NewsPost.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertNil(old.forwardPhoto)
        XCTAssertEqual(old.forwardRef, NewsPostRef(cid: "src", mid: "p9"))
        XCTAssertEqual(try JSONDecoder().decode(NewsPost.self, from: data).forwardPhoto, "https://x/face.jpg")
    }

    func testWirePostRefusesBadIds() {
        XCTAssertNil(NewsWire.post(["cid": "a!b", "mid": "m", "t": 1] as [String: Any], recId: nil, rank: nil))
        XCTAssertNil(NewsWire.post(["cid": "a", "mid": "m"], recId: nil, rank: nil), "no time")
        // A pk that does not match cid/mid falls back to t.
        let p = NewsWire.post(["cid": "a", "mid": "m", "t": 5, "pk": "0000000000009!b!m"] as [String: Any], recId: nil, rank: nil)
        XCTAssertEqual(p?.pk, "0000000000005!a!m")
    }

    func testWirePage() {
        let raw: [String: Any] = [
            "recId": "R", "exhausted": false, "caughtUp": true, "serverNow": 77, "gone": ["g1", 5] as [Any],
            "items": [["kind": "post", "rank": 0, "post": ["cid": "a", "mid": "m1", "t": 3] as [String: Any]] as [String: Any],
                      ["kind": "interests"] as [String: Any],
                      ["kind": "post", "post": ["cid": "a", "mid": "m2", "t": 2] as [String: Any]] as [String: Any],
                      ["kind": "other"] as [String: Any]] as [Any],
        ]
        let page = NewsWire.forYouPage(raw)
        XCTAssertEqual(page.recId, "R")
        XCTAssertTrue(page.caughtUp)
        XCTAssertFalse(page.exhausted)
        XCTAssertEqual(page.serverNow, 77)
        XCTAssertEqual(page.gone, ["g1"])
        XCTAssertEqual(ids(page.items), ["m1", "I", "m2"])
        XCTAssertEqual(page.posts.first?.rec?.recId, "R")
    }

    func testWireInterestsAndSign() {
        let list: [Any] = [["id": 1, "title": "News", "emoji": "N"] as [String: Any],
                           ["id": 2, "title": "Sport"] as [String: Any], ["title": "x"] as [String: Any]]
        let a = NewsWire.interests(["v": 2, "ready": true, "selected": [1, 9] as [Any], "list": list])
        XCTAssertEqual(a.list.map(\.id), [1, 2])
        XCTAssertEqual(a.selected, [1], "unknown ids are dropped")
        XCTAssertTrue(a.ready)
        let urls: [Any] = [["ref": "r1", "url": "https://u", "exp": 5] as [String: Any],
                           ["ref": "r2", "url": NSNull()] as [String: Any]]
        let s = NewsWire.signed(["urls": urls])
        XCTAssertEqual(s, [NewsSignedURL(ref: "r1", url: URL(string: "https://u"), exp: 5),
                           NewsSignedURL(ref: "r2", url: nil, exp: nil)])
    }

    func testCardParsing() {
        XCTAssertEqual(NewsWire.card(["k": "file", "name": "a.pdf", "size": 10] as [String: Any]), .file(name: "a.pdf", size: 10))
        XCTAssertEqual(NewsWire.card(["kind": "voice", "durationSec": 9] as [String: Any]), .voice(durationSec: 9))
        XCTAssertEqual(NewsWire.card(["k": "article", "title": "T", "cover": "r2:x"]), .article(title: "T", coverRef: "r2:x"))
        XCTAssertEqual(NewsWire.card(["k": "article", "title": "T", "mins": 4] as [String: Any]),
                       .article(title: "T", coverRef: nil, mins: 4))
        XCTAssertEqual(NewsWire.card(["k": "article", "title": "T", "mins": 0] as [String: Any]),
                       .article(title: "T", coverRef: nil, mins: nil))
        XCTAssertNil(NewsWire.card(["k": "nope"]))
        XCTAssertNil(NewsWire.card(nil))
    }

    // MARK: - Errors

    func testErrorReasons() {
        XCTAssertEqual(NewsError.reason(server: "NEWS_OFF"), .off)
        XCTAssertEqual(NewsError.reason(server: "NEWS_RETRY"), .retry)
        XCTAssertNil(NewsError.reason(server: "CATEGORY_ID_INVALID"))
        XCTAssertNil(NewsError.reason(server: "SOMETHING"))
        // FunctionsErrorCode raw values: 3 invalid-argument, 8 resource-exhausted, 14 unavailable.
        XCTAssertEqual(NewsError.reason(codeRaw: 14), .network)
        XCTAssertEqual(NewsError.reason(codeRaw: 3), .retry)
        XCTAssertEqual(NewsError.reason(codeRaw: 8), .rate)
        XCTAssertEqual(NewsError.reason(codeRaw: 999), .retry)
        XCTAssertTrue(NewsError(reason: .network).isRetryable)
        XCTAssertTrue(NewsError(reason: .retry, server: "NEWS_RETRY", code: 9).isRetryable)
        XCTAssertTrue(NewsError(reason: .retry, server: "NEWS_RETRY", code: 9).isServerRetry)
        // Any other refusal is not retried by itself.
        XCTAssertFalse(NewsError(reason: .retry, server: nil, code: 3).isRetryable)
        XCTAssertTrue(NewsError(reason: .retry, server: nil, code: 3).isBadRequest)
        XCTAssertTrue(NewsError(reason: .retry, server: "NEWS_BAD_ARGS", code: 3).isBadRequest)
        XCTAssertFalse(NewsError(reason: .retry, server: "CATEGORY_ID_INVALID", code: 3).isBadRequest)
        XCTAssertTrue(NewsError(reason: .retry, server: "CATEGORY_ID_INVALID", code: 3).isCategoryInvalid)
        // Queues keep trying through a rate limit or a callable not deployed yet.
        XCTAssertTrue(NewsError(reason: .rate).isTransient)
        XCTAssertTrue(NewsError(reason: .gone, server: nil, code: 5).isTransient)
        XCTAssertFalse(NewsError(reason: .gone, server: "NEWS_GONE", code: 5).isTransient)
        XCTAssertFalse(NewsError(reason: .off, server: "NEWS_OFF", code: 7).isTransient)
        XCTAssertEqual(NewsError(NSError(domain: NSURLErrorDomain, code: -1009)).reason, .network)
    }

    // MARK: - Vote queue

    private func job(_ cid: String, _ mid: String, _ a: NewsVoteAction, _ rid: String) -> NewsVoteJob {
        NewsVoteJob(cid: cid, mid: mid, action: a, rid: rid, at: 0)
    }

    func testVoteCoalescing() {
        let like = job("c", "m", .like, "1")
        // Undo of a waiting like: neither goes.
        XCTAssertEqual(NewsVoteQueue.coalesce([like], adding: job("c", "m", .undo, "2"), inFlightRid: nil), [])
        // The like already on its way: the undo must follow it.
        XCTAssertEqual(NewsVoteQueue.coalesce([like], adding: job("c", "m", .undo, "2"), inFlightRid: "1").map(\.rid), ["1", "2"])
        // Undo of another post of the same channel does not cancel this one.
        XCTAssertEqual(NewsVoteQueue.coalesce([like], adding: job("c", "m2", .undo, "2"), inFlightRid: nil).map(\.rid), ["1", "2"])
        // Hide then unhide of a channel: neither goes.
        let hide = job("c", "m", .hide_channel, "3")
        XCTAssertEqual(NewsVoteQueue.coalesce([like, hide], adding: job("c", "", .unhide_channel, "4"), inFlightRid: nil), [like])
        // Switching sides (store sends undo, then the new vote): a waiting like is dropped and only the
        // dislike goes; a like already sent is undone first.
        var q = NewsVoteQueue.coalesce([like], adding: job("c", "m", .undo, "5"), inFlightRid: nil)
        q = NewsVoteQueue.coalesce(q, adding: job("c", "m", .dislike, "6"), inFlightRid: nil)
        XCTAssertEqual(q.map(\.rid), ["6"])
        var sent = NewsVoteQueue.coalesce([like], adding: job("c", "m", .undo, "5"), inFlightRid: "1")
        sent = NewsVoteQueue.coalesce(sent, adding: job("c", "m", .dislike, "6"), inFlightRid: "1")
        XCTAssertEqual(sent.map(\.rid), ["1", "5", "6"])
        XCTAssertEqual(NewsVoteQueue.backoff(1), 2)
        XCTAssertEqual(NewsVoteQueue.backoff(3), 8)
        XCTAssertEqual(NewsVoteQueue.backoff(20), 256)
    }

    // MARK: - Outbox

    func testOutboxPlanAndBackoff() {
        XCTAssertEqual(NewsEvents.plan(events: 250, reads: 250, limit: 200).events, 100)
        XCTAssertEqual(NewsEvents.plan(events: 250, reads: 250, limit: 200).reads, 100)
        // Halved: events first.
        XCTAssertEqual(NewsEvents.plan(events: 80, reads: 80, limit: 100).events, 80)
        XCTAssertEqual(NewsEvents.plan(events: 80, reads: 80, limit: 100).reads, 20)
        XCTAssertEqual(NewsEvents.plan(events: 0, reads: 5, limit: 1).reads, 1)
        XCTAssertEqual(NewsEvents.plan(events: 3, reads: 5, limit: 1).events, 1)
        XCTAssertEqual(NewsEvents.plan(events: 3, reads: 5, limit: 1).reads, 0)
        XCTAssertEqual(NewsEvents.backoff(1), 2)
        XCTAssertEqual(NewsEvents.backoff(8), 256)
        XCTAssertEqual(NewsEvents.backoff(9), 256)
    }

    func testEventEncodingLeavesOutMissingFields() throws {
        let e = NewsEvent(cid: "c", mid: "m", action: .open_post, surface: .feed, kind: nil, recId: "r", rank: 2,
                          role: nil, durationMs: nil, t: 5, rid: "x")
        let obj = NewsWire.plain([e]) as? [[String: Any]]
        XCTAssertEqual(obj?.first?["action"] as? String, "open_post")
        XCTAssertEqual(obj?.first?["surface"] as? String, "feed")
        XCTAssertEqual(obj?.first?["recId"] as? String, "r")
        XCTAssertNil(obj?.first?["kind"])
    }

    // MARK: - Read metrics

    func testReadVisibility() {
        let vp = CGRect(x: 0, y: 0, width: 390, height: 800)
        let half = NewsReadMetrics.inView(frame: CGRect(x: 0, y: 700, width: 390, height: 200), viewport: vp)
        XCTAssertTrue(half.inView)
        XCTAssertEqual(half.seenPm, 500)
        XCTAssertEqual(half.heightPm, 250)
        XCTAssertFalse(NewsReadMetrics.inView(frame: CGRect(x: 0, y: 750, width: 390, height: 200), viewport: vp).inView)
        // A post taller than the screen: in view once it fills half the viewport.
        let tall = NewsReadMetrics.inView(frame: CGRect(x: 0, y: 350, width: 390, height: 2000), viewport: vp)
        XCTAssertTrue(tall.inView)
        XCTAssertEqual(tall.seenPm, 225)
        XCTAssertFalse(NewsReadMetrics.inView(frame: CGRect(x: 0, y: 900, width: 390, height: 100), viewport: vp).inView)
        XCTAssertFalse(NewsReadMetrics.inView(frame: .zero, viewport: vp).inView)
        // The seen part of a tall post, as fractions of its height (unioned across frames by the reader).
        let span = NewsReadMetrics.seenSpan(frame: CGRect(x: 0, y: -500, width: 390, height: 2000), viewport: vp)
        XCTAssertEqual(span?.top ?? -1, 0.25, accuracy: 0.0001)
        XCTAssertNil(NewsReadMetrics.seenSpan(frame: CGRect(x: 0, y: 900, width: 390, height: 100), viewport: vp))
    }

    // MARK: - Search

    func testSearchTokensAndMatch() {
        XCTAssertEqual(NewsSearch.tokens("  Café, 2026!  "), ["cafe", "2026"])
        XCTAssertEqual(NewsSearch.tokens(" ,.;"), [])
        let p = post("x", "m", 1, text: "Wararka Muqdisho maanta", title: "Hiiraan Online")
        XCTAssertTrue(NewsSearch.matches(p, tokens: ["muq", "hii"]))
        XCTAssertFalse(NewsSearch.matches(p, tokens: ["disho"]), "a token matches the start of a word only")
        XCTAssertFalse(NewsSearch.matches(p, tokens: []))
    }

    func testSearchSnippetAndHighlights() {
        let short = NewsSearch.snippet("Hello World", tokens: ["wor"])
        XCTAssertEqual(short.text, "Hello World")
        XCTAssertEqual(short.ranges, [NSRange(location: 6, length: 3)])
        let long = "This sentence is rather long before the Match appears"
        let s = NewsSearch.snippet(long, tokens: ["match"])
        XCTAssertEqual(s.text, "\u{2026}Match appears")
        XCTAssertEqual(s.ranges, [NSRange(location: 1, length: 5)])
        XCTAssertEqual(NewsSearch.snippet("nothing here", tokens: ["zz"]).ranges, [])
    }

    func testSearchCacheAnswersSameAndNarrowedQueries() {
        let a = post("x", "a", 3), b = post("x", "b", 2)
        let cache: [String: [NewsPost]] = ["mu": [a, b]]
        XCTAssertEqual(NewsSearch.cached(cache, tokens: ["mu"], limit: 20)?.count, 2)
        // A query that only extends a complete answer is filtered from it, no call.
        let narrowed = NewsSearch.cached(cache, tokens: ["muqdisho"], limit: 20)
        XCTAssertNotNil(narrowed)
        XCTAssertEqual(narrowed?.count, NewsSearch.local([a, b], tokens: ["muqdisho"]).count)
        // An answer that filled the limit may have left rows out: ask.
        XCTAssertNil(NewsSearch.cached(cache, tokens: ["muq"], limit: 2))
        // Not an extension: ask.
        XCTAssertNil(NewsSearch.cached(cache, tokens: ["ka"], limit: 20))
    }

    func testSearchMergeServerFirstThenLocalNewest() {
        let a = post("x", "a", 1), b = post("x", "b", 3), c = post("y", "c", 2)
        let out = NewsSearch.merge(server: [a, b], local: [c, b, post("z", "d", 9)])
        XCTAssertEqual(out.map(\.pos.mid), ["a", "b", "d", "c"])
    }

    // Review fix: the server refuses a query over 100 UTF-16 units; the app cuts it at a whole character.
    func testServerQueryCap() {
        XCTAssertEqual(NewsSearchStore.serverQuery("abc"), "abc")
        let long = String(repeating: "a", count: 99) + "\u{1F600}" + "bbb"
        XCTAssertEqual(NewsSearchStore.serverQuery(long), String(repeating: "a", count: 99))
        XCTAssertEqual(NewsSearchStore.serverQuery(String(repeating: "x", count: 300)).utf16.count, 100)
    }

    // Review fix: an album's full size rides on `mediaCount` (the server keeps 2 media).
    func testWireReadsMediaCount() {
        let raw: [String: Any] = [
            "cid": "a", "mid": "m", "t": 5, "mt": "album",
            "media": [["ref": "r1", "kind": "photo"] as [String: Any],
                      ["ref": "r2", "kind": "photo"] as [String: Any]] as [Any],
            "mediaCount": 7,
        ]
        let p = NewsWire.post(raw, recId: nil, rank: nil)
        XCTAssertEqual(p?.mediaCount, 7)
        XCTAssertEqual(p?.totalMedia, 7)
        let plain = NewsWire.post(["cid": "a", "mid": "m", "t": 5] as [String: Any], recId: nil, rank: nil)
        XCTAssertNil(plain?.mediaCount)
        XCTAssertEqual(plain?.totalMedia, 0)
    }
}
