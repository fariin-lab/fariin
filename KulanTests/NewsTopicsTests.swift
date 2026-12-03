import XCTest
import UIKit
@testable import Kulan

// For you topic chips (owner 2026-12-03): the wire (`newsForYou.topic`, `newsInterests.topics` /
// `topicsOn`), the disk copy of the interests answer, the empty-topic status row and the chip row's
// geometry. Pure logic only.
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

    // MARK: Chip row geometry

    func testChipWidthIsTheTextPlusItsInsets() {
        let text = ceil(("Crypto" as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 15, weight: .medium)]).width)
        XCTAssertEqual(NewsTopicChipMetrics.width("Crypto"), text + 28)
        XCTAssertGreaterThan(NewsTopicChipMetrics.width("Entertainment"), NewsTopicChipMetrics.width("AI"))
        XCTAssertEqual(NewsTopicChipMetrics.height, 32)
        XCTAssertEqual(NewsTopicChipMetrics.rowHeight, 44)
    }

    func testContentWidthCountsAllFirstSidesAndGaps() {
        let m = NewsTopicChipMetrics.self
        XCTAssertEqual(m.contentWidth([]), 2 * 16 + m.width("All"))
        XCTAssertEqual(m.contentWidth(["AI", "Videos"]), 2 * 16 + m.width("All") + m.width("AI") + m.width("Videos") + 2 * 8)
        // The owner's 13 chips never fit a phone's width: the row scrolls.
        let titles = ["AI", "Crypto", "Science & Tech", "Biotech", "Business", "Politics", "Sports", "Gaming",
                      "Health", "Psychology", "Entertainment", "Inspiration", "Videos"]
        XCTAssertGreaterThan(m.contentWidth(titles), 430)
    }
}
