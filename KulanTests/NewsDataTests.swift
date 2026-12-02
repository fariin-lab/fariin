import XCTest
@testable import Kulan

// News stage 1, lane L1 (newsfeed SPEC 10): positions, the gate, the shared post filter fixture,
// the row builder, channel heads, the lazy cursor merge (with fake channels: order, laziness,
// exhaustion, refusals, the same-millisecond boundary, caps) and the disk snapshot. No Firebase.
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
        XCTAssertEqual(f.calls["busy"], 9)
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
}
