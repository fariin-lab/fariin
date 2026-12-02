import XCTest
import SwiftUI
@testable import Kulan

// News page (newsfeed SPEC 8.1, 10, stage 1): branch order, the strip's story order, segment taps.
// Pure logic: no views on screen.
final class NewsPageTests: XCTestCase {

    // MARK: Branch order

    func testNewsOnlyWithGateAndCompactWidth() {
        XCTAssertTrue(NewsPageRules.showsNews(isOn: true, sizeClass: .compact))
        XCTAssertFalse(NewsPageRules.showsNews(isOn: true, sizeClass: .regular))
        XCTAssertFalse(NewsPageRules.showsNews(isOn: true, sizeClass: nil))
        XCTAssertFalse(NewsPageRules.showsNews(isOn: false, sizeClass: .compact))
        XCTAssertFalse(NewsPageRules.showsNews(isOn: false, sizeClass: .regular))
    }

    func testGateIsUidBasedAndKillSwitchWins() {
        let owner = "SVf0zxDVZzO8oLbGvM150QWgIWd2"
        XCTAssertTrue(NewsFeature.isOn(uid: owner, users: [owner], off: false))
        XCTAssertFalse(NewsFeature.isOn(uid: owner, users: [owner], off: true))
        XCTAssertFalse(NewsFeature.isOn(uid: "someoneElse", users: [owner], off: false))
        XCTAssertFalse(NewsFeature.isOn(uid: nil, users: [owner], off: false))
        XCTAssertFalse(NewsFeature.isOn(uid: owner, users: [], off: false))
    }

    func testStripHiddenWhenStoriesOff() {
        XCTAssertTrue(NewsPageRules.showsStrip(storiesOptedOut: false))
        XCTAssertFalse(NewsPageRules.showsStrip(storiesOptedOut: true))
    }

    // MARK: Story order follows the strip

    private func order(_ tapped: String, mine: Bool = false, _ shown: [String]) -> [String] {
        NewsPageRules.storyOrder(tapped: tapped, isMine: mine, displayed: shown, id: { $0 })
    }

    func testFriendWalksTheStripAsDrawn() {
        XCTAssertEqual(order("b", ["c", "b", "a"]), ["c", "b", "a"])
    }

    func testMyStoryLeadsIntoTheStrip() {
        XCTAssertEqual(order("me", mine: true, ["c", "b"]), ["me", "c", "b"])
        XCTAssertEqual(order("me", mine: true, ["me", "c"]), ["me", "c"])
    }

    func testTappedPersonMissingFromOrderGoesFirst() {
        XCTAssertEqual(order("x", ["a", "b"]), ["x", "a", "b"])
        XCTAssertEqual(order("x", []), ["x"])
    }

    // MARK: Island taps

    func testStageOneShowsAddedOnly() {
        XCTAssertEqual(NewsPageRules.stageSegments, [.added])
    }

    func testTapSelectedAddedGoesToTop() {
        XCTAssertEqual(NewsPageRules.segmentTap(.added, selected: .added, transitioning: false), .goToTopOfAdded)
        XCTAssertEqual(NewsPageRules.segmentTap(.forYou, selected: .forYou, transitioning: false), .scrollToTop)
    }

    func testTapOtherSegmentSwitchesAndShutterBlocks() {
        XCTAssertEqual(NewsPageRules.segmentTap(.forYou, selected: .added, transitioning: false), .switchTo(.forYou))
        XCTAssertEqual(NewsPageRules.segmentTap(.added, selected: .added, transitioning: true), .ignore)
    }
}
