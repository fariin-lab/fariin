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

    func testStageThreeShowsForYouThenAdded() {
        XCTAssertEqual(NewsPageRules.stageSegments, [.forYou, .added])
    }

    func testTapSelectedAddedGoesToTop() {
        XCTAssertEqual(NewsPageRules.segmentTap(.added, selected: .added, transitioning: false), .goToTopOfAdded)
        XCTAssertEqual(NewsPageRules.segmentTap(.forYou, selected: .forYou, transitioning: false), .scrollToTop)
    }

    func testTapOtherSegmentSwitchesAndShutterBlocks() {
        XCTAssertEqual(NewsPageRules.segmentTap(.forYou, selected: .added, transitioning: false), .switchTo(.forYou))
        XCTAssertEqual(NewsPageRules.segmentTap(.added, selected: .added, transitioning: true), .ignore)
    }

    // MARK: Stage 2: tab re-tap, mode, News menu (SPEC 8.1, 8.6, ANIMATIONS 1.7, 2.3)

    func testTabReselectGoesToTopOfAddedAndWaitsForShutter() {
        XCTAssertEqual(NewsPageRules.tabReselect(segment: .added, transitioning: false), .goToTopOfAdded)
        XCTAssertEqual(NewsPageRules.tabReselect(segment: .forYou, transitioning: false), .scrollToTop)
        XCTAssertEqual(NewsPageRules.tabReselect(segment: .added, transitioning: true), .ignore)
    }

    func testStoredModeDefaultsToCompact() {
        XCTAssertEqual(NewsPageRules.modeKey, "news.displayMode.v1")
        XCTAssertEqual(NewsPageRules.storedMode(nil), .compact)
        XCTAssertEqual(NewsPageRules.storedMode("junk"), .compact)
        XCTAssertEqual(NewsPageRules.storedMode("expanded"), .expanded)
        XCTAssertEqual(NewsPageRules.toggled(.compact), .expanded)
        XCTAssertEqual(NewsPageRules.toggled(.expanded), .compact)
    }

    func testModeSymbolAndLabelSayWhatATapDoes() {
        XCTAssertEqual(NewsPageRules.modeSymbol(.compact), "arrow.up.left.and.arrow.down.right")
        XCTAssertEqual(NewsPageRules.modeSymbol(.expanded), "arrow.down.right.and.arrow.up.left")
        XCTAssertEqual(NewsPageRules.modeButtonLabel(.compact), "Expand")
        XCTAssertEqual(NewsPageRules.modeButtonLabel(.expanded), "Collapse")
    }

    func testModeTapBlockedBySearchOrShutterButMenuStillApplies() {
        XCTAssertTrue(NewsPageRules.modeTapAllowed(searchActive: false, transitioning: false))
        XCTAssertFalse(NewsPageRules.modeTapAllowed(searchActive: true, transitioning: false))
        XCTAssertFalse(NewsPageRules.modeTapAllowed(searchActive: false, transitioning: true))
        XCTAssertTrue(NewsPageRules.menuModeAnimates(searchActive: false, transitioning: false))
        XCTAssertFalse(NewsPageRules.menuModeAnimates(searchActive: true, transitioning: false))
        XCTAssertEqual(NewsPageRules.menuActionDelay, 0.25)
    }

    func testMenuEntriesInOrder() {
        XCTAssertEqual(NewsPageRules.menuActions(segment: .added),
                       [.reload, .markAllRead, .settings, .mode(.compact), .mode(.expanded)])
        XCTAssertEqual(NewsPageRules.menuActions(segment: .forYou),
                       [.reload, .hiddenChannels, .settings, .mode(.compact), .mode(.expanded)])
        // "Filter Topics" right after Hidden Channels, For you only, only while topics are offered.
        XCTAssertEqual(NewsPageRules.menuActions(segment: .forYou, topicsAvailable: true),
                       [.reload, .hiddenChannels, .filterTopics, .settings, .mode(.compact), .mode(.expanded)])
        XCTAssertEqual(NewsPageRules.menuActions(segment: .added, topicsAvailable: true),
                       [.reload, .markAllRead, .settings, .mode(.compact), .mode(.expanded)])
    }

    @MainActor func testModelStoresModeAndPinchOnlyRemembers() {
        let suite = "NewsPageTests.mode"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        defer { d.removePersistentDomain(forName: suite) }

        let m = NewsPageModel(defaults: d)
        XCTAssertEqual(m.mode, .compact)
        var sent: [NewsDisplayMode] = []
        m.router.switchMode = { mode, _ in sent.append(mode) }

        m.setMode(.expanded, animated: false)
        XCTAssertEqual(m.mode, .expanded)
        XCTAssertEqual(d.string(forKey: NewsPageRules.modeKey), "expanded")
        XCTAssertEqual(sent, [.expanded])

        m.setMode(.expanded, animated: false)   // same mode: nothing sent again
        XCTAssertEqual(sent, [.expanded])

        m.listChangedMode(.compact)             // the list already switched: stored, not sent back
        XCTAssertEqual(m.mode, .compact)
        XCTAssertEqual(d.string(forKey: NewsPageRules.modeKey), "compact")
        XCTAssertEqual(sent, [.expanded])

        XCTAssertEqual(NewsPageModel(defaults: d).mode, .compact)
        m.modeButtonTapped(searchActive: true)  // blocked while search is up
        XCTAssertEqual(m.mode, .compact)
    }
    // MARK: Stage 3: segment memory, list motion, caught-up buttons

    func testStoredSegmentAndFirstOpen() {
        XCTAssertEqual(NewsPageRules.segmentKey, "news.segment.v1")
        XCTAssertNil(NewsPageRules.storedSegment(nil))
        XCTAssertNil(NewsPageRules.storedSegment("added"))
        XCTAssertNil(NewsPageRules.storedSegment(7))
        XCTAssertEqual(NewsPageRules.storedSegment(0), .forYou)
        XCTAssertEqual(NewsPageRules.storedSegment(1), .added)
        XCTAssertEqual(NewsPageRules.firstSegment(addedHasUnread: true), .added)
        XCTAssertEqual(NewsPageRules.firstSegment(addedHasUnread: false), .forYou)
    }

    func testModelStoresSegment() {
        let suite = "NewsPageTests.segment"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        defer { d.removePersistentDomain(forName: suite) }

        let m = NewsPageModel(defaults: d)
        XCTAssertFalse(m.hasStoredSegment)
        m.setSegment(.forYou)
        XCTAssertTrue(m.hasStoredSegment)
        XCTAssertEqual(m.segment, .forYou)
        let again = NewsPageModel(defaults: d)
        XCTAssertTrue(again.hasStoredSegment)
        XCTAssertEqual(again.segment, .forYou)
    }

    func testLocalMotionOnlyForPhoneSideChanges() {
        let L = NewsFeedListController.self
        // Not Interested: the row becomes its panel.
        XCTAssertEqual(L.localMotion(old: ["a", "b", "c"], new: ["a", "hidden-b", "c"]), [])
        // The panel or a hidden channel's row leaves.
        XCTAssertEqual(L.localMotion(old: ["a", "hidden-b", "c"], new: ["a", "c"]), [])
        // Undo: the post comes back from its panel and rises.
        XCTAssertEqual(L.localMotion(old: ["a", "hidden-b", "c"], new: ["a", "b", "c"]), ["b"])
        // A batch from the server, or nothing changed: not local.
        XCTAssertNil(L.localMotion(old: ["a", "b"], new: ["x", "a", "b"]))
        XCTAssertNil(L.localMotion(old: ["a", "b"], new: ["a", "b"]))
        XCTAssertNil(L.localMotion(old: [], new: ["a"]))
    }

    func testHeadInsertionSlidesOnlyNewPostsAboveKeptRows() {
        let L = NewsFeedListController.self
        let posts: Set<String> = ["x", "y", "a", "b"]
        XCTAssertEqual(L.headInsertion(old: ["a", "b"], new: ["x", "y", "a", "b"], posts: posts), ["x", "y"])
        // The divider that comes with them slides in too.
        XCTAssertEqual(L.headInsertion(old: ["a", "b"], new: ["x", "divider", "a", "b"], posts: posts), ["x", "divider"])
        // Nothing new at the head, a whole new list, an empty list, a lone status row: no slide.
        XCTAssertNil(L.headInsertion(old: ["a", "b"], new: ["a", "b", "x"], posts: posts))
        XCTAssertNil(L.headInsertion(old: ["a", "b"], new: ["x", "y"], posts: posts))
        XCTAssertNil(L.headInsertion(old: [], new: ["x", "a"], posts: posts))
        XCTAssertNil(L.headInsertion(old: ["a"], new: ["status", "a"], posts: posts))
    }

    func testCaughtUpHasTwoButtons() {
        XCTAssertEqual(NewsStatusMetrics.button(.caughtUp), "Open Added")
        XCTAssertEqual(NewsStatusMetrics.secondButton(.caughtUp), "Find channels")
        XCTAssertNil(NewsStatusMetrics.secondButton(.error))
        XCTAssertNil(NewsStatusMetrics.secondButton(.loadMoreFailed))
    }
}
