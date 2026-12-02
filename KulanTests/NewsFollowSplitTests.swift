import XCTest
@testable import Kulan

// News stage 4 (newsfeed SPEC 6.8, M36/M37/M45): which follows are chat-list rows and which get one of
// the 300 live documents, with News on and off. Pure (`NewsFollowFilter`), no Firebase.
final class NewsFollowSplitTests: XCTestCase {

    func testChatListLeavesNewsOnlyOutOnlyWhileOn() {
        let entries = ["a": false, "b": true, "c": false]
        XCTAssertEqual(NewsFollowFilter.chatListIds(entries: entries, newsOn: true), ["a", "c"])
        // Off (kill switch, or my uid off the list): nothing is stranded, the light follow is a row again.
        XCTAssertEqual(NewsFollowFilter.chatListIds(entries: entries, newsOn: false), ["a", "b", "c"])
        XCTAssertTrue(NewsFollowFilter.inChats(news: false, newsOn: true))
        XCTAssertFalse(NewsFollowFilter.inChats(news: true, newsOn: true))
        XCTAssertTrue(NewsFollowFilter.inChats(news: true, newsOn: false))
    }

    /// SPEC 6.8's test: 350 entries where the 100 newest are News only -> all 250 normal follows are live.
    func testLiveSlotsGoToNormalFollowsFirst() {
        var entries: [String: NewsFollowFilter.LiveCandidate] = [:]
        var at: [String: Double] = [:]
        for i in 0..<350 {
            let cid = "c\(i)"
            entries[cid] = .init(pinned: false, news: i >= 250)   // c250...c349 are the newest
            at[cid] = Double(i)
        }
        let normal = Set((0..<250).map { "c\($0)" })
        let on = NewsFollowFilter.liveIds(entries, followedAt: at, newsOn: true, max: 300)
        XCTAssertEqual(on, normal)                        // News-only: no slot at all while On
        let off = NewsFollowFilter.liveIds(entries, followedAt: at, newsOn: false, max: 300)
        XCTAssertEqual(off.count, 300)
        XCTAssertTrue(normal.isSubset(of: off))           // normal follows first, then the newest light ones
        XCTAssertTrue(off.contains("c349"))
        XCTAssertFalse(off.contains("c250"))
    }

    func testPinnedFirstThenNewest() {
        let entries: [String: NewsFollowFilter.LiveCandidate] = [
            "old-pinned": .init(pinned: true, news: false),
            "new": .init(pinned: false, news: false),
            "mid": .init(pinned: false, news: false),
        ]
        let at = ["old-pinned": 1.0, "new": 3.0, "mid": 2.0]
        XCTAssertEqual(NewsFollowFilter.liveIds(entries, followedAt: at, newsOn: true, max: 2), ["old-pinned", "new"])
        XCTAssertEqual(NewsFollowFilter.liveIds(entries, followedAt: at, newsOn: true, max: 0), [])
    }

    func testPinnedNewsOnlyGetsNoSlotWhileOn() {
        let entries: [String: NewsFollowFilter.LiveCandidate] = [
            "light": .init(pinned: true, news: true),
            "chat": .init(pinned: false, news: false),
        ]
        XCTAssertEqual(NewsFollowFilter.liveIds(entries, followedAt: [:], newsOn: true, max: 300), ["chat"])
        XCTAssertEqual(NewsFollowFilter.liveIds(entries, followedAt: [:], newsOn: false, max: 300), ["light", "chat"])
    }
}
