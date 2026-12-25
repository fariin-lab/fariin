import XCTest
@testable import Kulan

// News stages 1 and 2, lane L1 (newsfeed SPEC 10): positions, the gate, the shared post filter fixture,
// the row builder, channel heads, the lazy cursor merge (with fake channels: order, laziness,
// exhaustion, refusals, the same-millisecond boundary, caps) and the disk snapshot; stage 2: the read
// mark (window around it, opening row, pill counts, forward-only 5 s queue, first-answer rules), the
// views line, expanded body data and copy protection. No Firebase.
final class NewsDataTests: XCTestCase {

    // MARK: - Helpers

    private func ref(_ cid: String) -> NewsChannelRef {
        NewsChannelRef(cid: cid, title: cid, photoRef: nil, photoUrl: nil, verified: false, colorIndex: nil)
    }

    private func post(_ cid: String, _ mid: String, _ ms: Int64) -> NewsPost {
        NewsPost(id: "post-\(cid)-\(mid)", pos: NewsPosition(ms: ms, cid: cid, mid: mid), postSeq: 0, channel: ref(cid),
                 type: .text, text: mid, truncated: false, links: [], summary: "", media: [], card: nil,
                 forwardedFrom: nil, views: 0, edited: false, rec: nil)
    }

    /// A fake channel's document: its position, its order inside a millisecond (Firestore orders by
    /// the microsecond createdAt, which the pk does not see) and whether the filter keeps it.
    private struct Doc {
        let mid: String
        let ms: Int64
        var micro: Int = 0
        var keep = true
    }

    /// Answers like `NewsFirestorePageFetcher`: the loose ms bound, then the pk test on kept rows.
    private final class FakeFetcher: NewsPageFetching, @unchecked Sendable {
        let channels: [String: [Doc]]
        var refused: Set<String> = []
        var offline: Set<String> = []
        private let lock = NSLock()
        private var _calls: [String: Int] = [:]
        var calls: [String: Int] { lock.lock(); defer { lock.unlock() }; return _calls }

        init(_ channels: [String: [Doc]]) { self.channels = channels }

        func page(cid: String, direction: NewsMergeDirection, boundary: NewsPosition?, limit: Int) async
            -> Result<NewsChannelPage, NewsPageFailure> {
            lock.lock(); _calls[cid, default: 0] += 1; lock.unlock()
            if refused.contains(cid) { return .failure(.blocked) }
            if offline.contains(cid) { return .failure(.network) }
            let all = channels[cid] ?? []
            let picked: [Doc]
            switch direction {
            case .older:
                picked = Array(all.filter { d in boundary.map { d.ms < $0.ms + 1 } ?? true }
                    .sorted { ($0.ms, $0.micro) > ($1.ms, $1.micro) }.prefix(limit))
            case .newer:
                guard let b = boundary else { return .success(NewsChannelPage(posts: [], rawCount: 0, lastRaw: nil)) }
                picked = Array(all.filter { $0.ms >= b.ms }.sorted { ($0.ms, $0.micro) < ($1.ms, $1.micro) }.prefix(limit))
            }
            var posts: [NewsPost] = []
            for d in picked where d.keep {
                let p = NewsPosition(ms: d.ms, cid: cid, mid: d.mid)
                switch direction {
                case .older: if let b = boundary, !(p < b) { continue }
                case .newer: if let b = boundary, !(b < p) { continue }
                }
                posts.append(NewsPost(id: "post-\(cid)-\(d.mid)", pos: p, postSeq: 0,
                                      channel: NewsChannelRef(cid: cid, title: cid, photoRef: nil, photoUrl: nil,
                                                              verified: false, colorIndex: nil),
                                      type: .text, text: d.mid, truncated: false, links: [], summary: "", media: [],
                                      card: nil, forwardedFrom: nil, views: 0, edited: false, rec: nil))
            }
            let last = picked.last.map { NewsPosition(ms: $0.ms, cid: cid, mid: $0.mid) }
            return .success(NewsChannelPage(posts: posts, rawCount: picked.count, lastRaw: last))
        }
    }

    private func top(_ cid: String, _ docs: [Doc]) -> NewsMergeSource {
        let t = docs.max { ($0.ms, $0.micro) < ($1.ms, $1.micro) }
        return NewsMergeSource(cid: cid, top: t.map { NewsPosition(ms: $0.ms, cid: cid, mid: $0.mid) })
    }

    /// Every kept post of every channel, newest first (what a perfect merge hands out).
    private func truth(_ ch: [String: [Doc]]) -> [String] {
        ch.flatMap { cid, docs in docs.filter(\.keep).map { NewsPosition(ms: $0.ms, cid: cid, mid: $0.mid) } }
            .sorted { $1 < $0 }.map(\.pk)
    }

    // MARK: - Position and gate

    func testPositionKeyRoundTripAndOrder() {
        let p = NewsPosition(ms: 1_764_600_000_123, cid: "abc", mid: "m1")
        XCTAssertEqual(p.pk, "1764600000123!abc!m1")
        XCTAssertEqual(NewsPosition(pk: p.pk), p)
        XCTAssertNil(NewsPosition(pk: "123!a!b"))
        XCTAssertNil(NewsPosition(pk: "1764600000123!a"))
        XCTAssertNil(NewsPosition(pk: "1764600000123!!b"))
        // A cid that is a prefix of another: "!" sorts below every id character, so string order is
        // tuple order.
        let a = NewsPosition(ms: 5, cid: "ab", mid: "z")
        let b = NewsPosition(ms: 5, cid: "ab-", mid: "a")
        let c = NewsPosition(ms: 5, cid: "abc", mid: "a")
        XCTAssertTrue(a < b)
        XCTAssertTrue(b < c)
        XCTAssertTrue(NewsPosition(ms: 4, cid: "zz", mid: "zz") < a)
    }

    func testGate() {
        let owner = "SVf0zxDVZzO8oLbGvM150QWgIWd2"
        XCTAssertTrue(NewsFeature.isOn(uid: owner, users: [owner], off: false))
        XCTAssertFalse(NewsFeature.isOn(uid: owner, users: [owner], off: true))
        XCTAssertFalse(NewsFeature.isOn(uid: "someone", users: [owner], off: false))
        XCTAssertFalse(NewsFeature.isOn(uid: nil, users: [owner], off: false))
        XCTAssertFalse(NewsFeature.isOn(uid: owner, users: [], off: false))
    }

    // MARK: - Shared filter fixture

    private func fixtureData() throws -> Data {
        if let url = Bundle(for: NewsDataTests.self).url(forResource: "news-post-fixture", withExtension: "json") {
            return try Data(contentsOf: url)
        }
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        return try Data(contentsOf: here.appendingPathComponent("Fixtures/news/news-post-fixture.json"))
    }

    func testSharedPostFixture() throws {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: try fixtureData()) as? [String: Any])
        let now = try XCTUnwrap((root["nowMs"] as? NSNumber)?.int64Value)
        let cases = try XCTUnwrap(root["cases"] as? [[String: Any]])
        XCTAssertGreaterThan(cases.count, 20)
        for (i, c) in cases.enumerated() {
            let name = c["name"] as? String ?? "case \(i)"
            let doc = try XCTUnwrap(c["doc"] as? [String: Any], name)
            let keep = try XCTUnwrap(c["keep"] as? Bool, name)
            XCTAssertEqual(NewsPostFilter.keep(doc, nowMs: now), keep, name)
            if let plain = c["forYouPlain"] as? Bool, let keepForYou = c["keepForYou"] as? Bool {
                XCTAssertEqual(NewsPostFilter.dropReason(doc, nowMs: now, forYouChannelPlain: plain) == nil, keepForYou, name)
            }
            let built = NewsPostBuilder.build(cid: "c1", mid: "m\(i)", data: doc, channel: ref("c1"), nowMs: now)
            XCTAssertEqual(built != nil, keep, name)
            guard let built else { continue }
            if let type = c["type"] as? String { XCTAssertEqual(built.type.rawValue, type, name) }
            if let summary = c["summary"] as? String { XCTAssertEqual(built.summary, summary, name) }
            if let n = c["media"] as? Int { XCTAssertEqual(built.media.count, n, name) }
            XCTAssertEqual(built.id, "post-c1-m\(i)", name)
        }
    }

    // MARK: - Builder details

    func testCreatedAtKeepsTheMillisecondFloor() {
        XCTAssertEqual(NewsTime.ms(["_seconds": 1_764_600_000, "_nanoseconds": 999_999]), 1_764_600_000_000)
        XCTAssertEqual(NewsTime.ms(["_seconds": 1_764_600_000, "_nanoseconds": 1_999_999]), 1_764_600_000_001)
        XCTAssertNil(NewsTime.ms(true))
        XCTAssertNil(NewsTime.ms("1764600000000"))
    }

    func testLinksComeFromFmtAndStayInsideTheText() {
        let fmt = #"[[0,5,"b"],[6,5,"l","https://fariin.com"],[9,40,"l","https://example.com"],[2,3,"e","ce_1"]]"#
        let links = NewsPostBuilder.links(fmt: fmt, text: "Hello world")
        XCTAssertEqual(links, [NewsLink(location: 6, length: 5, url: "https://fariin.com")])
        XCTAssertEqual(NewsPostBuilder.links(fmt: nil, text: "x"), [])
    }

    func testForwardAndLongText() {
        let long = String(repeating: "a", count: NewsPostBuilder.textMax + 10)
        let doc: [String: Any] = ["type": "text", "text": long, "createdAt": 1_764_600_000_000 as NSNumber,
                                  "forwarded": true, "fwd": ["cid": "c9", "mid": "m9", "t": "Weather Now"]]
        let p = try? XCTUnwrap(NewsPostBuilder.build(cid: "c1", mid: "m1", data: doc, channel: ref("c1"), nowMs: 1_764_700_000_000))
        XCTAssertEqual(p?.text.count, NewsPostBuilder.textMax)
        XCTAssertEqual(p?.truncated, true)
        XCTAssertEqual(p?.forwardedFrom, "Weather Now")
        XCTAssertNil(NewsPostBuilder.build(cid: "c!1", mid: "m1", data: doc, channel: ref("c1"), nowMs: 1))
    }

    /// 2026-12-03 (design 3): a channel forward keeps the photo its message copied at forward
    /// time; a person's forward, or an unusable photo, keeps none.
    func testForwardPhotoFromMessage() {
        func built(_ fwd: [String: Any]) -> NewsPost? {
            let doc: [String: Any] = ["type": "text", "text": "x", "createdAt": 1_764_600_000_000 as NSNumber,
                                      "forwarded": true, "fwd": fwd]
            return NewsPostBuilder.build(cid: "c1", mid: "m1", data: doc, channel: ref("c1"), nowMs: 1_764_700_000_000)
        }
        let ch: [String: Any] = ["cid": "c9", "mid": "m9", "t": "Weather Now", "ch": true, "pub": true]
        XCTAssertEqual(built(ch.merging(["p": "https://x/w.jpg"]) { _, n in n })?.forwardPhoto, "https://x/w.jpg")
        XCTAssertEqual(built(ch.merging(["p": "r2:chat/c9/face.jpg"]) { _, n in n })?.forwardPhoto, "r2:chat/c9/face.jpg")
        XCTAssertNil(built(ch.merging(["p": "file:///etc/x"]) { _, n in n })?.forwardPhoto)
        XCTAssertNil(built(ch)?.forwardPhoto)
        let person = built(["cid": "c9", "mid": "m9", "t": "Ali", "p": "https://x/a.jpg"])
        XCTAssertEqual(person?.forwardedFrom, "Ali")
        XCTAssertNil(person?.forwardRef)
        XCTAssertNil(person?.forwardPhoto)
    }

    func testChannelHeadFromPostPreview() {
        let data: [String: Any] = [
            "title": "Weather", "avatarUrl": "r2:chat/c1/p.jpg", "verified": true,
            "postPreview": ["mid": "m7", "at": ["_seconds": 1_764_600_000, "_nanoseconds": 5_000_000] as [String: Any],
                            "text": "x"] as [String: Any],
            "deletedPostSeqs": [3, 4] as [Any], "postCount": 9,
        ]
        let h = NewsChannelHead.parse(cid: "c1", data: data)
        XCTAssertEqual(h.top, NewsPosition(ms: 1_764_600_000_005, cid: "c1", mid: "m7"))
        XCTAssertEqual(h.deletedPostSeqs, [3, 4])
        XCTAssertTrue(h.verified)
        XCTAssertEqual(h.ref.title, "Weather")
        var labelled = data
        labelled["mod"] = ["label": "scam"]
        XCTAssertFalse(NewsChannelHead.parse(cid: "c1", data: labelled).verified)
        XCTAssertNil(NewsChannelHead.parse(cid: "c2", data: ["title": "Empty"]).top)
        XCTAssertFalse(NewsChannelHead.parse(cid: "c2", data: ["title": "Empty"]).topUnknown)
        // Posts but no preview (not posted since previews began): unknown, read like a missing head.
        let old = NewsChannelHead.parse(cid: "c3", data: ["title": "Old", "postCount": 5])
        XCTAssertNil(old.top)
        XCTAssertTrue(old.topUnknown)
        XCTAssertFalse(h.topUnknown)
    }

    // MARK: - Merge

    func testOlderMergeIsNewestFirstAcrossChannels() async {
        var ch: [String: [Doc]] = [:]
        ch["a"] = (0..<12).map { Doc(mid: "a\($0)", ms: 1000 + Int64($0) * 10) }
        ch["b"] = (0..<12).map { Doc(mid: "b\($0)", ms: 1003 + Int64($0) * 7) }
        ch["c"] = (0..<3).map { Doc(mid: "c\($0)", ms: 1001 + Int64($0) * 50) }
        let f = FakeFetcher(ch)
        let out = await ChannelCursorMerge.run(direction: .older, boundary: nil, limit: 10,
                                               sources: ch.map { top($0.key, $0.value) }, fetcher: f)
        XCTAssertFalse(out.failed)
        XCTAssertEqual(out.posts.map(\.pk), Array(truth(ch).prefix(10)))
        XCTAssertTrue(out.moreRemain)
        // Next page from the last row continues without a gap or a repeat.
        let next = await ChannelCursorMerge.run(direction: .older, boundary: out.posts.last?.pos, limit: 100,
                                                sources: ch.map { top($0.key, $0.value) }, fetcher: f)
        XCTAssertEqual((out.posts + next.posts).map(\.pk), truth(ch))
        XCTAssertFalse(next.moreRemain)
        XCTAssertEqual(next.exhausted, ["a", "b", "c"])
    }

    func testOlderMergeIsLazy() async {
        // "old"'s head is below everything "new" hands out: it is never asked.
        let ch: [String: [Doc]] = [
            "new": (0..<20).map { Doc(mid: "n\($0)", ms: 5000 + Int64($0)) },
            "old": (0..<20).map { Doc(mid: "o\($0)", ms: 100 + Int64($0)) },
        ]
        let f = FakeFetcher(ch)
        let sources = ch.map { top($0.key, $0.value) }
        let out = await ChannelCursorMerge.run(direction: .older, boundary: nil, limit: 5, sources: sources, fetcher: f)
        XCTAssertEqual(out.posts.map(\.pos.mid), ["n19", "n18", "n17", "n16", "n15"])
        XCTAssertNil(f.calls["old"])
        XCTAssertEqual(out.reads, 5)
        // Ten rows: "new" refilled once, still newest first.
        let g = FakeFetcher(ch)
        let ten = await ChannelCursorMerge.run(direction: .older, boundary: nil, limit: 10, sources: sources, fetcher: g)
        XCTAssertEqual(ten.posts.count, 10)
        XCTAssertEqual(ten.posts.last?.pos.mid, "n10")
    }

    func testUnknownHeadIsAlwaysAsked() async {
        let ch: [String: [Doc]] = ["x": [Doc(mid: "x1", ms: 50)], "y": [Doc(mid: "y1", ms: 60)]]
        let f = FakeFetcher(ch)
        let out = await ChannelCursorMerge.run(direction: .older, boundary: nil, limit: 10,
                                               sources: [NewsMergeSource(cid: "x", top: nil), top("y", ch["y"]!)],
                                               fetcher: f)
        XCTAssertEqual(out.posts.map(\.pos.mid), ["y1", "x1"])
    }

    func testSameMillisecondAcrossChannelsAtAPageBoundary() async {
        // Three posts in one millisecond across two channels; pages of 2 then the rest.
        let ch: [String: [Doc]] = [
            "p": [Doc(mid: "m1", ms: 777, micro: 1), Doc(mid: "m2", ms: 777, micro: 3)],
            "q": [Doc(mid: "m3", ms: 777, micro: 2), Doc(mid: "old", ms: 500)],
        ]
        let f = FakeFetcher(ch)
        let sources = ch.map { top($0.key, $0.value) }
        let first = await ChannelCursorMerge.run(direction: .older, boundary: nil, limit: 2, sources: sources, fetcher: f)
        let rest = await ChannelCursorMerge.run(direction: .older, boundary: first.posts.last?.pos, limit: 10,
                                                sources: sources, fetcher: f)
        XCTAssertEqual((first.posts + rest.posts).map(\.pk), truth(ch))
        XCTAssertEqual(Set((first.posts + rest.posts).map(\.pk)).count, 4)
    }

    func testFilteredPostsDoNotCountWhileThePageIsEmpty() async {
        // A channel whose newest 40 posts are all filtered out: while nothing is picked those reads do
        // not use up its refills, so the page still reaches what is below (no empty first page).
        var docs = (0..<40).map { Doc(mid: "f\($0)", ms: 9000 + Int64($0), keep: false) }
        docs.append(Doc(mid: "keep", ms: 10))
        let ch: [String: [Doc]] = ["busy": docs, "calm": [Doc(mid: "c1", ms: 20)]]
        let f = FakeFetcher(ch)
        let out = await ChannelCursorMerge.run(direction: .older, boundary: nil, limit: 10,
                                               sources: ch.map { top($0.key, $0.value) }, fetcher: f)
        XCTAssertFalse(out.failed)
        XCTAssertFalse(out.capped)
        XCTAssertEqual(out.posts.map(\.pos.mid), ["c1", "keep"])
        // Each request includes the boundary millisecond to preserve tied
        // posts. Five rows then nine batches of four new rows take us to
        // "keep". A last read sees just the boundary and proves exhaustion.
        XCTAssertEqual(f.calls["busy"], 11)
        XCTAssertFalse(out.moreRemain)
    }

    func testFilteredRunStopsAtTheReadBudget() async {
        // 400 filtered posts in a row: the read budget ends the page (not a loop), with more left.
        var docs = (0..<400).map { Doc(mid: "f\($0)", ms: 9000 + Int64($0), keep: false) }
        docs.append(Doc(mid: "keep", ms: 10))
        let ch: [String: [Doc]] = ["busy": docs]
        let f = FakeFetcher(ch)
        let out = await ChannelCursorMerge.run(direction: .older, boundary: nil, limit: 10,
                                               sources: ch.map { top($0.key, $0.value) }, fetcher: f)
        XCTAssertFalse(out.failed)
        XCTAssertTrue(out.capped)
        XCTAssertTrue(out.moreRemain)
        XCTAssertTrue(out.posts.isEmpty)
        XCTAssertEqual(out.reads, ChannelCursorMerge.readBudget)
    }

    func testRefillsAreCappedOnceSomethingIsPicked() async {
        // "a" has a kept post on top, then 40 filtered: once a row is picked the refills count again
        // and the page stops at the cap instead of letting "b"'s older post jump ahead.
        var docs = [Doc(mid: "a-top", ms: 20_000)]
        docs += (0..<40).map { Doc(mid: "f\($0)", ms: 9000 + Int64($0), keep: false) }
        let ch: [String: [Doc]] = ["a": docs, "b": [Doc(mid: "b1", ms: 20)]]
        let f = FakeFetcher(ch)
        let out = await ChannelCursorMerge.run(direction: .older, boundary: nil, limit: 10,
                                               sources: ch.map { top($0.key, $0.value) }, fetcher: f)
        XCTAssertTrue(out.capped)
        XCTAssertTrue(out.moreRemain)
        XCTAssertEqual(out.posts.map(\.pos.mid), ["a-top"])
        XCTAssertLessThanOrEqual(f.calls["a"] ?? 0, ChannelCursorMerge.maxFetchesPerChannel + 1)
    }

    func testRefusedChannelIsSkippedAndNetworkFailsThePage() async {
        let ch: [String: [Doc]] = ["ok": [Doc(mid: "k1", ms: 30)], "no": [Doc(mid: "n1", ms: 40)]]
        let f = FakeFetcher(ch)
        f.refused = ["no"]
        let out = await ChannelCursorMerge.run(direction: .older, boundary: nil, limit: 10,
                                               sources: ch.map { top($0.key, $0.value) }, fetcher: f)
        XCTAssertFalse(out.failed)
        XCTAssertEqual(out.blocked, ["no"])
        XCTAssertEqual(out.posts.map(\.pos.mid), ["k1"])

        let g = FakeFetcher(ch)
        g.refused = ["ok", "no"]
        let all = await ChannelCursorMerge.run(direction: .older, boundary: nil, limit: 10,
                                               sources: ch.map { top($0.key, $0.value) }, fetcher: g)
        XCTAssertTrue(all.failed, "every channel touched was refused")

        let h = FakeFetcher(ch)
        h.offline = ["ok"]
        let down = await ChannelCursorMerge.run(direction: .older, boundary: nil, limit: 10,
                                                sources: ch.map { top($0.key, $0.value) }, fetcher: h)
        XCTAssertTrue(down.failed)
    }

    func testNewerMergeFillsAboveTheTopRowOldestFirst() async {
        let ch: [String: [Doc]] = [
            "a": (0..<8).map { Doc(mid: "a\($0)", ms: 100 + Int64($0) * 10) },
            "b": (0..<8).map { Doc(mid: "b\($0)", ms: 105 + Int64($0) * 10) },
            "quiet": [Doc(mid: "q0", ms: 50)],
        ]
        let f = FakeFetcher(ch)
        let boundary = NewsPosition(ms: 130, cid: "a", mid: "a3")
        let sources = ch.map { top($0.key, $0.value) }
        let out = await ChannelCursorMerge.run(direction: .newer, boundary: boundary, limit: 4, sources: sources, fetcher: f)
        let above = truth(ch).filter { boundary < NewsPosition(pk: $0)! }
        // The 4 just above the boundary, shown newest first.
        XCTAssertEqual(out.posts.map(\.pk), Array(above.suffix(4)))
        XCTAssertTrue(out.moreRemain)
        XCTAssertNil(f.calls["quiet"], "a head below the boundary is not asked")
        let all = await ChannelCursorMerge.run(direction: .newer, boundary: boundary, limit: 40, sources: sources, fetcher: f)
        XCTAssertEqual(all.posts.map(\.pk), above)
        XCTAssertFalse(all.moreRemain)
        XCTAssertEqual(all.exhausted, ["a", "b"])
    }

    func testNewerWithNothingNewMarksTheChannelChecked() async {
        // A head whose only post past the boundary is filtered (an uploading placeholder): the read
        // comes back exhausted, so the store can stop showing "New posts" for it (checkedTop).
        let ch: [String: [Doc]] = ["a": [Doc(mid: "old", ms: 10), Doc(mid: "up", ms: 20, keep: false)]]
        let f = FakeFetcher(ch)
        let out = await ChannelCursorMerge.run(direction: .newer, boundary: NewsPosition(ms: 10, cid: "a", mid: "old"),
                                               limit: 40, sources: [top("a", ch["a"]!)], fetcher: f)
        XCTAssertTrue(out.posts.isEmpty)
        XCTAssertEqual(out.exhausted, ["a"])
        XCTAssertFalse(out.failed)
    }

    // MARK: - Store helpers and disk snapshot

    func testSortedUniqueKeepsNewestFirstOnce() {
        let rows = [post("a", "1", 10), post("b", "2", 30), post("a", "1", 10), post("c", "3", 20)]
        XCTAssertEqual(NewsAddedStore.sortedUnique(rows).map(\.pos.mid), ["2", "3", "1"])
    }

    func testSnapshotRoundTrip() throws {
        var p = post("a", "1", 10)
        p.rec = nil
        let snap = NewsAddedSnapshot(entries: [p], readPk: nil, windowReadPk: nil, savedAt: 5, hasOlder: true)
        let data = try JSONEncoder().encode(snap)
        let back = try JSONDecoder().decode(NewsAddedSnapshot.self, from: data)
        XCTAssertEqual(back, snap)
        XCTAssertEqual(back.v, NewsAddedSnapshot.version)
    }

    // MARK: - Stage 2: read mark (SPEC 4.4, 6.2, 6.3)

    private func pos(_ cid: String, _ mid: String, _ ms: Int64) -> NewsPosition {
        NewsPosition(ms: ms, cid: cid, mid: mid)
    }

    /// Newest first, ms 100 down to 10.
    private func window() -> [NewsPost] {
        (1...10).reversed().map { post("c", "m\($0)", Int64($0) * 10) }
    }

    func testSuccessorKeepsTheMarkRowInTheOlderHalf() async {
        let ch: [String: [Doc]] = [
            "a": (0..<6).map { Doc(mid: "a\($0)", ms: 100 + Int64($0) * 10) },
            "b": (0..<6).map { Doc(mid: "b\($0)", ms: 105 + Int64($0) * 10) },
        ]
        let mark = pos("a", "a2", 120)
        let succ = NewsReadMarkMath.successor(mark)
        XCTAssertTrue(mark < succ)
        // No real id sorts between the mark and its successor ("a2" < "a2\0" < "a20").
        XCTAssertTrue(succ < pos("a", "a20", 120))
        XCTAssertTrue(succ < pos("a", "a3", 120))
        let sources = ch.map { top($0.key, $0.value) }
        let older = await ChannelCursorMerge.run(direction: .older, boundary: succ, limit: 50, sources: sources,
                                                 fetcher: FakeFetcher(ch))
        XCTAssertEqual(older.posts.first?.pos, mark)
        let newer = await ChannelCursorMerge.run(direction: .newer, boundary: mark, limit: 50, sources: sources,
                                                 fetcher: FakeFetcher(ch))
        XCTAssertFalse(newer.posts.contains { $0.pos == mark })
        let all = NewsAddedStore.sortedUnique(newer.posts + older.posts).map(\.pk)
        XCTAssertEqual(all, truth(ch))
    }

    func testOpeningIndexIsTheOldestUnreadRow() {
        let rows = window()
        // No mark: top [m3].
        XCTAssertNil(NewsReadMarkMath.firstUnreadIndex(entries: rows, windowReadMark: nil, readMark: nil))
        // Mark at ms 70: rows 100, 90, 80 unread; the oldest of them is index 2.
        let m = pos("c", "m7", 70)
        XCTAssertEqual(NewsReadMarkMath.firstUnreadIndex(entries: rows, windowReadMark: m, readMark: m), 2)
        // The frozen window mark decides, not the live one.
        let live = pos("c", "m10", 100)
        XCTAssertEqual(NewsReadMarkMath.firstUnreadIndex(entries: rows, windowReadMark: m, readMark: live), 2)
        // Everything read: top.
        XCTAssertNil(NewsReadMarkMath.firstUnreadIndex(entries: rows, windowReadMark: live, readMark: live))
        // After a jump (window mark cleared) the list opens at the top.
        XCTAssertNil(NewsReadMarkMath.firstUnreadIndex(entries: rows, windowReadMark: nil, readMark: m))
    }

    func testPillCountsUnreadAboveTheFirstVisibleRow() {
        let rows = window()
        let m = pos("c", "m6", 60)
        XCTAssertEqual(NewsReadMarkMath.unreadAbove(entries: rows, index: 3, readMark: m), 3)
        XCTAssertEqual(NewsReadMarkMath.unreadAbove(entries: rows, index: 9, readMark: m), 4)
        XCTAssertEqual(NewsReadMarkMath.unreadAbove(entries: rows, index: 0, readMark: m), 0)
        XCTAssertEqual(NewsReadMarkMath.unreadAbove(entries: rows, index: 99, readMark: m), 4)
        XCTAssertEqual(NewsReadMarkMath.unreadAbove(entries: rows, index: 5, readMark: nil), 0)
        XCTAssertEqual(NewsReadMarkMath.pill(entries: rows, readMark: m, hasNewer: false, firstVisibleIndex: 3), .count(3))
        XCTAssertEqual(NewsReadMarkMath.pill(entries: rows, readMark: m, hasNewer: true, firstVisibleIndex: 3), .newPosts)
        XCTAssertEqual(NewsReadMarkMath.pill(entries: rows, readMark: m, hasNewer: false, firstVisibleIndex: 0), .hidden)
        XCTAssertEqual(NewsReadMarkMath.pill(entries: rows, readMark: m, hasNewer: false, firstVisibleIndex: nil), .hidden)
        // Counts down as the mark moves up.
        XCTAssertEqual(NewsReadMarkMath.pill(entries: rows, readMark: pos("c", "m9", 90), hasNewer: false,
                                             firstVisibleIndex: 3), .count(1))
    }

    func testOnlyWhollyVisibleRowsMoveTheMark() {
        let rows = window()
        let viewport = CGRect(x: 0, y: 100, width: 390, height: 300)
        let visible = [
            NewsVisibleRow(post: rows[0], frame: CGRect(x: 0, y: 60, width: 390, height: 98), role: "card"),     // cut at the top
            NewsVisibleRow(post: rows[1], frame: CGRect(x: 0, y: 99.6, width: 390, height: 98), role: "card"),   // inside by the slack
            NewsVisibleRow(post: rows[2], frame: CGRect(x: 0, y: 198, width: 390, height: 98), role: "card"),
            NewsVisibleRow(post: rows[3], frame: CGRect(x: 0, y: 380, width: 390, height: 98), role: "card"),    // cut at the bottom
        ]
        XCTAssertEqual(NewsReadMarkMath.newestFullyVisible(rows: visible, viewport: viewport), rows[1].pos)
        XCTAssertNil(NewsReadMarkMath.newestFullyVisible(rows: [visible[0], visible[3]], viewport: viewport))
        XCTAssertNil(NewsReadMarkMath.newestFullyVisible(rows: visible, viewport: .zero))
    }

    func testMarkQueueIsForwardOnlyAndDebounced() {
        var q = NewsMarkQueue()
        let t0 = Date(timeIntervalSince1970: 1_000)
        let a = pos("c", "m1", 10).pk, b = pos("c", "m2", 20).pk, c = pos("c", "m3", 30).pk
        XCTAssertTrue(q.mark(a, now: t0))
        XCTAssertTrue(q.mark(b, now: t0.addingTimeInterval(1)))
        XCTAssertFalse(q.mark(a, now: t0.addingTimeInterval(2)))       // backwards
        XCTAssertFalse(q.mark(b, now: t0.addingTimeInterval(2)))       // equal
        // One-shot 5 s from the first mark: not before, then the newest pk.
        XCTAssertNil(q.take(now: t0.addingTimeInterval(4.9), force: false))
        XCTAssertEqual(q.take(now: t0.addingTimeInterval(5), force: false), b)
        // One write in flight: a flush waits and asks again after.
        XCTAssertTrue(q.mark(c, now: t0.addingTimeInterval(6)))
        XCTAssertNil(q.take(now: t0.addingTimeInterval(6), force: true))
        q.sent(b)
        XCTAssertTrue(q.takeAgain())
        XCTAssertEqual(q.take(now: t0.addingTimeInterval(6), force: true), c)
        q.sent(c)
        XCTAssertEqual(q.acked, c)
        XCTAssertNil(q.pending)
        // Equal pk after an ack: nothing to send (no equal-pk loop).
        XCTAssertFalse(q.mark(c, now: t0.addingTimeInterval(7)))
        XCTAssertNil(q.take(now: t0.addingTimeInterval(20), force: true))
    }

    func testMarkQueueRefusalDropsAndServerMovesWin() {
        var q = NewsMarkQueue()
        let t0 = Date(timeIntervalSince1970: 1_000)
        let a = pos("c", "m1", 10).pk, b = pos("c", "m2", 20).pk, z = pos("c", "m9", 90).pk
        q.mark(b, now: t0)
        XCTAssertEqual(q.take(now: t0, force: true), b)
        q.failed(b, refused: true)
        XCTAssertNil(q.pending)
        XCTAssertNil(q.take(now: t0, force: true))               // never retried
        // A network failure keeps it for the next flush.
        q.mark(z, now: t0)
        XCTAssertEqual(q.take(now: t0, force: true), z)
        q.failed(z, refused: false)
        XCTAssertEqual(q.pending, z)
        // Another device wrote further: the pending one is dropped, older marks refused.
        q.serverSays(pos("c", "m99", 990).pk)
        XCTAssertNil(q.pending)
        XCTAssertFalse(q.mark(a, now: t0))
    }

    func testFirstServerAnswerRules() {
        let rows = window()                                  // ms 100 ... 10
        let cached = pos("c", "m5", 50)
        // Same mark, inside the window: nothing moves.
        var r = NewsReadMarkMath.firstArrival(server: cached, local: cached, entries: rows, windowMark: cached)
        XCTAssertEqual(r, NewsMarkArrival(readMark: cached, resend: false, reload: false))
        // Another device read further: adopt, and reload around it [M18].
        let further = pos("c", "m8", 80)
        r = NewsReadMarkMath.firstArrival(server: further, local: cached, entries: rows, windowMark: cached)
        XCTAssertEqual(r.readMark, further)
        XCTAssertTrue(r.reload)
        XCTAssertFalse(r.resend)
        // This phone is ahead (its write never went out): keep it, send it once, no reload.
        r = NewsReadMarkMath.firstArrival(server: pos("c", "m2", 20), local: cached, entries: rows, windowMark: cached)
        XCTAssertEqual(r.readMark, cached)
        XCTAssertTrue(r.resend)
        XCTAssertFalse(r.reload)
        // No document yet but a local mark: send it.
        r = NewsReadMarkMath.firstArrival(server: nil, local: cached, entries: rows, windowMark: cached)
        XCTAssertTrue(r.resend)
        XCTAssertFalse(r.reload)
        // Same mark, but the window does not hold it (newer than the top row): reload.
        let past = pos("c", "m11", 110)
        r = NewsReadMarkMath.firstArrival(server: past, local: past, entries: rows, windowMark: past)
        XCTAssertTrue(r.reload)
        // A window built from the newest (no mark then) and a mark arriving: reload around it.
        r = NewsReadMarkMath.firstArrival(server: cached, local: nil, entries: rows, windowMark: nil)
        XCTAssertTrue(r.reload)
        XCTAssertEqual(r.readMark, cached)
        // Nothing on screen yet: the first load uses the mark itself.
        r = NewsReadMarkMath.firstArrival(server: cached, local: nil, entries: [], windowMark: nil)
        XCTAssertFalse(r.reload)
        // No mark anywhere: open at the top, nothing to send.
        r = NewsReadMarkMath.firstArrival(server: nil, local: nil, entries: rows, windowMark: nil)
        XCTAssertEqual(r, NewsMarkArrival(readMark: nil, resend: false, reload: false))
    }

    /// Review fix: marks read off a window from the newest before the server answered are
    /// provisional. The store passes the mark from BEFORE them as `local`, so the server's mark
    /// wins and the list reloads around it; passed as local they would have overwritten it.
    func testProvisionalMarkNeverBeatsTheServer() {
        let rows = window()                                  // ms 100 ... 10, built with no mark
        let server = pos("c", "m5", 50)
        let provisional = rows[0].pos                        // the newest row, seen on screen
        let wrong = NewsReadMarkMath.firstArrival(server: server, local: provisional, entries: rows, windowMark: nil)
        XCTAssertEqual(wrong.readMark, provisional)          // what the store must not do
        XCTAssertTrue(wrong.resend)
        let r = NewsReadMarkMath.firstArrival(server: server, local: nil, entries: rows, windowMark: nil)
        XCTAssertEqual(r.readMark, server)
        XCTAssertTrue(r.reload)
        XCTAssertFalse(r.resend)
        // No document on the server: what was read here becomes the mark and is sent.
        let none = NewsReadMarkMath.firstArrival(server: nil, local: provisional, entries: rows, windowMark: nil)
        XCTAssertEqual(none.readMark, provisional)
        XCTAssertTrue(none.resend)
        XCTAssertFalse(none.reload)
    }

    func testUnreadDotAndWritableMarks() {
        let m = pos("c", "m5", 50)
        XCTAssertFalse(NewsReadMarkMath.hasUnread(newest: pos("c", "m6", 60), readMark: m, markKnown: false))
        XCTAssertTrue(NewsReadMarkMath.hasUnread(newest: pos("c", "m6", 60), readMark: m, markKnown: true))
        XCTAssertFalse(NewsReadMarkMath.hasUnread(newest: m, readMark: m, markKnown: true))
        XCTAssertTrue(NewsReadMarkMath.hasUnread(newest: m, readMark: nil, markKnown: true))
        XCTAssertFalse(NewsReadMarkMath.hasUnread(newest: nil, readMark: nil, markKnown: true))
        XCTAssertTrue(NewsReadMarkMath.writable(pos("AbC_-9", "Zz0-_", 1_764_600_000_000)))
        XCTAssertFalse(NewsReadMarkMath.writable(pos("a.b", "m", 1)))
        XCTAssertFalse(NewsReadMarkMath.writable(NewsReadMarkMath.successor(pos("a", "m", 1))))
        XCTAssertFalse(NewsReadMarkMath.writable(pos(String(repeating: "a", count: 129), "m", 1)))
        XCTAssertTrue(NewsReadMarkMath.windowContains(window(), pos("c", "m5", 50)))
        XCTAssertTrue(NewsReadMarkMath.windowContains(window(), pos("d", "x", 55)))
        XCTAssertFalse(NewsReadMarkMath.windowContains(window(), pos("c", "m0", 5)))
        XCTAssertFalse(NewsReadMarkMath.windowContains([], pos("c", "m0", 5)))
        XCTAssertEqual(NewsReadMarkDoc.parse(["pk": "1764600000123!c1!m1"]), pos("c1", "m1", 1_764_600_000_123))
        XCTAssertNil(NewsReadMarkDoc.parse(["pk": "1764600000123|c1|m1"]))
        XCTAssertNil(NewsReadMarkDoc.parse(nil))
    }

    // MARK: - Stage 2: row data (views line, expanded body, protection)

    func testViewsAndTopReactionComeFromThePostDoc() throws {
        let doc: [String: Any] = ["type": "text", "text": "Hi", "createdAt": 1_764_600_000_000 as NSNumber,
                                  "views": 12_345,
                                  "reactionCounts": ["\u{2764}\u{FE0F}": 4, "\u{2764}": 3, "\u{1F525}": 6, "\u{1F44D}": 0,
                                                     "bad": "x"] as [String: Any]]
        let p = try XCTUnwrap(NewsPostBuilder.build(cid: "c1", mid: "m1", data: doc, channel: ref("c1"), nowMs: 1_764_700_000_000))
        XCTAssertEqual(p.views, 12_345)
        // The two hearts fold into one (7) and beat the fire (6).
        XCTAssertEqual(p.topReaction?.count, 7)
        XCTAssertEqual(p.topReaction?.emoji, "\u{2764}\u{FE0F}")
        XCTAssertEqual(p.topReaction?.total, 13)
        // The raw counts stay on the row (positive, well-formed only) for the list's own overlay.
        XCTAssertEqual(p.reactionCounts, ["\u{2764}\u{FE0F}": 4, "\u{2764}": 3, "\u{1F525}": 6])
        var plain = doc
        plain["reactionCounts"] = nil
        XCTAssertNil(NewsPostBuilder.build(cid: "c1", mid: "m1", data: plain, channel: ref("c1"), nowMs: 1_764_700_000_000)?.topReaction)
        XCTAssertNil(NewsPostBuilder.build(cid: "c1", mid: "m1", data: plain, channel: ref("c1"), nowMs: 1_764_700_000_000)?.reactionCounts)
        XCTAssertNil(NewsTopReaction.from(["\u{1F525}": 0]))
        // Custom reactions are animations, never drawn as text: skipped for the top one, still in
        // the total.
        let custom = NewsTopReaction.from(["\u{1F525}": 5, "ce_1": 9, "cu_abcdefghij": 12])
        XCTAssertEqual(custom?.emoji, "\u{1F525}")
        XCTAssertEqual(custom?.count, 5)
        XCTAssertEqual(custom?.total, 26)
        XCTAssertNil(NewsTopReaction.from(["ce_1": 9]))
        XCTAssertTrue(NewsTopReaction.customKey("ce_7"))
        XCTAssertFalse(NewsTopReaction.customKey("\u{1F525}"))
        // Ties go to the greater key, like the chat's chips.
        XCTAssertEqual(NewsTopReaction.from(["a": 2, "b": 2])?.emoji, "b")
    }

    func testOldDiskRowsStillDecode() throws {
        var p = post("a", "1", 10)
        p.topReaction = NewsTopReaction(emoji: "\u{1F525}", count: 2, total: 3)
        let back = try JSONDecoder().decode(NewsPost.self, from: try JSONEncoder().encode(p))
        XCTAssertEqual(back, p)
        // A stage 1 row (no topReaction key) decodes with none.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: try JSONEncoder().encode(p)) as? [String: Any])
        json["topReaction"] = nil
        let old = try JSONDecoder().decode(NewsPost.self, from: try JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.topReaction)
    }

    func testExpandedBodyData() {
        let wide = NewsMedia(ref: "r2:x", url: nil, exp: nil, thumbRef: nil, thumbUrl: nil, w: 1600, h: 900, kind: .photo, durationSec: nil)
        XCTAssertEqual(wide.aspect, 1600.0 / 900.0, accuracy: 0.0001)
        let unknown = NewsMedia(ref: "r2:x", url: nil, exp: nil, thumbRef: nil, thumbUrl: nil, w: 0, h: 900, kind: .photo, durationSec: nil)
        XCTAssertEqual(unknown.aspect, 1)
        let strip = NewsMedia(ref: "r2:x", url: nil, exp: nil, thumbRef: nil, thumbUrl: nil, w: 10_000, h: 10, kind: .photo, durationSec: nil)
        XCTAssertEqual(strip.aspect, 5)
        // A channel keeps one colour slot, the chat's sender arithmetic.
        let i = NewsChannelRef.paletteIndex(for: "chanA")
        XCTAssertEqual(i, NewsChannelRef.paletteIndex(for: "chanA"))
        XCTAssertTrue((0..<BubblePalette.senderPalette.count).contains(i))
        XCTAssertEqual(ref("chanA").nameColor, BubblePalette.senderColor("chanA"))
        let head = NewsChannelHead.parse(cid: "chanA", data: ["title": "A"])
        XCTAssertEqual(head.ref.colorIndex, i)
        // Album: photos and videos in the gallery, audio left out.
        let album: [String: Any] = ["type": "album", "text": "", "createdAt": 1_764_600_000_000 as NSNumber,
                                    "album": [["kind": "image", "imageUrl": "r2:a", "width": 400, "height": 300],
                                              ["kind": "audio", "audioUrl": "r2:b"],
                                              ["kind": "video", "videoUrl": "r2:c", "imageUrl": "r2:cp", "duration": 12]] as [Any]]
        let p = NewsPostBuilder.build(cid: "c1", mid: "m1", data: album, channel: ref("c1"), nowMs: 1_764_700_000_000)
        XCTAssertEqual(p?.gallery.map(\.kind), [.photo, .video])
        XCTAssertEqual(p?.mediaSummary, "2 items")
        XCTAssertEqual(p?.gallery.first?.aspect ?? 0, 4.0 / 3.0, accuracy: 0.0001)
    }

    func testCopyProtectionFromTheChannelDoc() {
        XCTAssertEqual(NewsRestrictions.parse(doc: [:]), .unrestricted)
        let on = NewsRestrictions.parse(doc: ["noForwarding": true, "noSaving": true, "noScreenshots": true])
        XCTAssertFalse(on.canShare)
        XCTAssertFalse(on.canCopy)
        XCTAssertFalse(on.canSaveMedia)
        XCTAssertTrue(on.captureProtected)
        // Any one person's switch restricts everything (the chat's rule).
        let by = NewsRestrictions.parse(doc: ["restrictedBy": ["u1": true, "u2": false]])
        XCTAssertTrue(by.noForwarding && by.noSaving && by.noScreenshots)
        XCTAssertEqual(NewsRestrictions.parse(doc: ["restrictedBy": ["u1": false]]), .unrestricted)
        // A string is not a switch.
        XCTAssertEqual(NewsRestrictions.parse(doc: ["noForwarding": "true"]), .unrestricted)
        let head = NewsChannelHead.parse(cid: "c1", data: ["title": "A", "noSaving": true])
        XCTAssertTrue(head.restrictions.noSaving)
        XCTAssertFalse(head.restrictions.noForwarding)
    }
}
