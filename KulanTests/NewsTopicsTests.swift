import XCTest
import UIKit
@testable import Kulan

// For you topics (owner 2026-12-03): the wire (`newsForYou.topic`, `newsInterests.topics` /
// `topicsOn`), the disk copy of the interests answer, the empty-topic status row, the filter sheet's
// rows and the topic pill. Pure logic only.
final class NewsTopicsTests: XCTestCase {

    // MARK: Wire

    func testTopicKeyReadsAnIdOrVideoOnly() {
        XCTAssertEqual(NewsTopicKey(wire: 15), .category(15))
        XCTAssertEqual(NewsTopicKey(wire: NSNumber(value: 4)), .category(4))
        XCTAssertEqual(NewsTopicKey(wire: "video"), .video)
        XCTAssertNil(NewsTopicKey(wire: "Video"))
        XCTAssertNil(NewsTopicKey(wire: "15"))
        XCTAssertNil(NewsTopicKey(wire: 0))
        XCTAssertNil(NewsTopicKey(wire: 100))
        XCTAssertNil(NewsTopicKey(wire: true))
        XCTAssertNil(NewsTopicKey(wire: nil))
        XCTAssertEqual(NewsTopicKey.category(15).wire as? Int, 15)
        XCTAssertEqual(NewsTopicKey.video.wire as? String, "video")
        XCTAssertNotEqual(NewsTopicKey.category(1).key, NewsTopicKey.video.key)
    }

    func testInterestsAnswerCarriesTheChipsInOrder() {
        let list: [Any] = [["id": 15, "title": "Artificial Intelligence", "emoji": ""] as [String: Any]]
        let topics: [Any] = [["id": 15, "title": "AI"] as [String: Any], ["id": "video", "title": "Videos"] as [String: Any],
                             ["id": 15, "title": "Again"] as [String: Any], ["id": 0, "title": "Bad"] as [String: Any],
                             ["id": 3] as [String: Any], "junk"]
        let raw: [String: Any] = ["v": 2, "list": list, "selected": [Any](), "ready": true, "topics": topics, "topicsOn": true]
        let a = NewsWire.interests(raw)
        XCTAssertEqual(a.topics, [NewsTopic(key: .category(15), title: "AI"), NewsTopic(key: .video, title: "Videos")])
        XCTAssertEqual(a.topicsOn, true)
        // An answer from before the chips: nothing, not an empty row.
        let oldRaw: [String: Any] = ["v": 1, "list": [Any](), "selected": [Any](), "ready": false]
        let old = NewsWire.interests(oldRaw)
        XCTAssertNil(old.topics)
        XCTAssertNil(old.topicsOn)
    }

    func testForYouPageSaysWhichTopicTheServerUsed() {
        func page(_ topic: Any?) -> NewsForYouPage {
            var d: [String: Any] = ["recId": "a", "items": [Any]()]
            if let topic { d["topic"] = topic }
            return NewsWire.forYouPage(d)
        }
        XCTAssertEqual(page(18).topic, .category(18))
        XCTAssertEqual(page("video").topic, .video)
        // Rollout off (or a server before the chips): null / absent = All.
        XCTAssertNil(page(NSNull()).topic)
        XCTAssertNil(page(nil).topic)
    }

    func testInterestsDiskCopyKeepsTheChipsAndOldCopiesStillRead() throws {
        let a = NewsInterestsAnswer(v: 2, list: [NewsCategory(id: 2, title: "Sport", emoji: "")], selected: [2], ready: true,
                                    topics: [NewsTopic(key: .category(2), title: "Sports"), NewsTopic(key: .video, title: "Videos")])
        let data = try JSONEncoder().encode(NewsInterestsSnapshot(answer: a))
        let back = try JSONDecoder().decode(NewsInterestsSnapshot.self, from: data)
        XCTAssertEqual(back.answer, a)
        let old = #"{"v":1,"answer":{"v":1,"list":[],"selected":[],"ready":false}}"#.data(using: .utf8)!
        let oldBack = try JSONDecoder().decode(NewsInterestsSnapshot.self, from: old)
        XCTAssertNil(oldBack.answer.topics)
    }

    // MARK: Empty topic

    func testEmptyTopicRowOffersAll() {
        XCTAssertEqual(NewsStatusMetrics.text(.emptyTopic), "No posts on this topic yet")
        XCTAssertEqual(NewsStatusMetrics.button(.emptyTopic), "Show All")
        XCTAssertNil(NewsStatusMetrics.secondButton(.emptyTopic))
        let w: CGFloat = 393
        XCTAssertEqual(NewsStatusMetrics.height(.emptyTopic, width: w),
                       32 + NewsStatusMetrics.textHeight("No posts on this topic yet", width: w) + 12 + 22 + 32)
    }

    // MARK: Filter sheet and pill

    func testSheetRowsStartWithAllThenTheServersOrder() {
        let topics = [NewsTopic(key: .category(15), title: "AI"), NewsTopic(key: .video, title: "Videos")]
        let rows = NewsTopicFilter.rows(topics)
        XCTAssertEqual(rows.map(\.title), ["All topics", "AI", "Videos"])
        XCTAssertEqual(rows.map(\.key), [nil, .category(15), .video])
        XCTAssertEqual(Set(rows.map(\.id)).count, 3)
        XCTAssertEqual(NewsTopicFilter.rows([]).map(\.title), ["All topics"])
    }

    func testPillShowsOnlyForATopic() {
        let topics = [NewsTopic(key: .category(2), title: "Crypto"), NewsTopic(key: .video, title: "Videos")]
        XCTAssertNil(NewsTopicFilter.pillTitle(selected: nil, topics: topics))
        XCTAssertEqual(NewsTopicFilter.pillTitle(selected: .category(2), topics: topics), "Crypto")
        XCTAssertEqual(NewsTopicFilter.pillTitle(selected: .video, topics: topics), "Videos")
        // A topic the latest list dropped still gets a pill, so it can be cleared.
        XCTAssertEqual(NewsTopicFilter.pillTitle(selected: .category(9), topics: topics), "Topic")
    }

    func testPillMatchesTheApprovedMockup() {
        let m = NewsTopicPillMetrics.self
        XCTAssertEqual(m.height, 32)
        XCTAssertEqual(m.corner, 16)
        XCTAssertEqual(m.side, 16)
        XCTAssertEqual(m.fontSize, 15)
        XCTAssertEqual(m.tintOpacity, 0.15)
        XCTAssertEqual(m.rowHeight, 44)
    }

    // MARK: Many at once (owner 2026-12-03: all ticked by default, unticked = left out)

    private let three = [NewsTopic(key: .category(15), title: "AI"), NewsTopic(key: .category(16), title: "Crypto"),
                         NewsTopic(key: .video, title: "Videos")]

    func testEveryRowIsTickedByDefault() {
        for row in NewsTopicFilter.rows(three) {
            XCTAssertTrue(NewsTopicFilter.isTicked(row.key, topics: three, excluded: []), row.title)
        }
        // One off: its row and "All topics" lose the tick, the others keep it.
        let off: [NewsTopicKey] = [.category(16)]
        XCTAssertFalse(NewsTopicFilter.isTicked(nil, topics: three, excluded: off))
        XCTAssertFalse(NewsTopicFilter.isTicked(.category(16), topics: three, excluded: off))
        XCTAssertTrue(NewsTopicFilter.isTicked(.category(15), topics: three, excluded: off))
        // A key the latest list no longer has does not untick "All topics".
        XCTAssertTrue(NewsTopicFilter.isTicked(nil, topics: three, excluded: [.category(40)]))
    }

    func testATapTurnsOneOffOrOnAndAllTurnsThemAllOn() {
        var x: [NewsTopicKey] = []
        x = NewsTopicFilter.toggled(.category(16), topics: three, excluded: x) ?? x
        XCTAssertEqual(x, [.category(16)])
        x = NewsTopicFilter.toggled(.video, topics: three, excluded: x) ?? x
        XCTAssertEqual(x, [.category(16), .video])
        x = NewsTopicFilter.toggled(.category(16), topics: three, excluded: x) ?? x
        XCTAssertEqual(x, [.video])
        XCTAssertEqual(NewsTopicFilter.toggled(nil, topics: three, excluded: x), [])
        // "All topics" while all are on already changes nothing.
        XCTAssertNil(NewsTopicFilter.toggled(nil, topics: three, excluded: []))
        // A key not on the sheet cannot be turned off.
        XCTAssertNil(NewsTopicFilter.toggled(.category(40), topics: three, excluded: []))
    }

    func testTheLastTopicOnStaysOn() {
        let x: [NewsTopicKey] = [.category(15), .category(16)]
        XCTAssertTrue(NewsTopicFilter.isLastOn(.video, topics: three, excluded: x))
        XCTAssertNil(NewsTopicFilter.toggled(.video, topics: three, excluded: x))
        XCTAssertFalse(NewsTopicFilter.isLastOn(.category(15), topics: three, excluded: x))
        XCTAssertFalse(NewsTopicFilter.isLastOn(.video, topics: three, excluded: []))
        // Turning one of the others back on is always fine.
        XCTAssertEqual(NewsTopicFilter.toggled(.category(15), topics: three, excluded: x), [.category(16)])
    }

    func testExcludedOnTheWireBothWays() {
        let sent = NewsTopicFilter.wireExcluded([.category(15), .video, .category(15)])
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0] as? Int, 15)
        XCTAssertEqual(sent[1] as? String, "video")
        XCTAssertEqual(NewsTopicFilter.wireExcluded((1...30).map { NewsTopicKey.category($0) }).count, NewsTopicFilter.excludedMax)
        let raw: [String: Any] = ["v": 2, "list": [Any](), "selected": [Any](), "ready": true,
                                  "excluded": [15, "video", 15, "Video", 0] as [Any]]
        XCTAssertEqual(NewsWire.interests(raw).excluded, [.category(15), .video])
        // A server before the list: nil (= none off).
        XCTAssertNil(NewsWire.interests(["v": 2, "list": [Any](), "selected": [Any](), "ready": true]).excluded)
    }

    func testDiskCopyKeepsTheTopicsOffAndOldCopiesRead() throws {
        let a = NewsInterestsAnswer(v: 2, list: [], selected: [], ready: true,
                                    topics: [NewsTopic(key: .video, title: "Videos")], excluded: [.video, .category(3)])
        let data = try JSONEncoder().encode(NewsInterestsSnapshot(answer: a, excludedDirty: true))
        let back = try JSONDecoder().decode(NewsInterestsSnapshot.self, from: data)
        XCTAssertEqual(back.answer.excluded, [.video, .category(3)])
        XCTAssertEqual(back.excludedDirty, true)
        let old = #"{"v":1,"answer":{"v":2,"list":[],"selected":[],"ready":true,"topics":[{"key":15,"title":"AI"}]}}"#
        let oldBack = try JSONDecoder().decode(NewsInterestsSnapshot.self, from: old.data(using: .utf8)!)
        XCTAssertNil(oldBack.answer.excluded)
        XCTAssertNil(oldBack.excludedDirty)
    }
}
