import XCTest
@testable import Kulan

// News stage 4 (newsfeed SPEC 8.8, M73): the channel bar's state machine with an injected clock, and
// the island's pure curves (ANIMATIONS 17). No Firebase, no views.
final class NewsBarStateTests: XCTestCase {

    private func facts(_ follow: NewsBarFacts.Follow, canAdd: Bool = true, banned: Bool = false,
                       muted: Bool = false, removing: Bool = false) -> NewsBarFacts {
        NewsBarFacts(follow: follow, canAddToNews: canAdd, banned: banned, muted: muted, archived: false,
                     removingFromChats: removing)
    }

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Truth

    func testTruthLabels() {
        XCTAssertEqual(NewsBarState.truth(facts(.none)), .addToNews)
        XCTAssertEqual(NewsBarState.truth(facts(.none, canAdd: false)), .legacy)   // private / approval
        XCTAssertEqual(NewsBarState.truth(facts(.newsOnly)), .addedToNews)
        XCTAssertEqual(NewsBarState.truth(facts(.newsOnly, canAdd: false)), .addedToNews)
        XCTAssertEqual(NewsBarState.truth(facts(.chats)), .addedToChats)
        XCTAssertEqual(NewsBarState.truth(facts(.member)), .addedToChats)
        XCTAssertEqual(NewsBarState.truth(facts(.chats, removing: true)), .addToNews)
        XCTAssertEqual(NewsBarState.truth(facts(.chats, banned: true)), .legacy)
        XCTAssertEqual(NewsBarState.truth(facts(.none, banned: true)), .legacy)
    }

    func testLabelWordsAndPaint() {
        XCTAssertEqual(NewsBarLabel.addToNews.text, "+ Add to News")
        XCTAssertEqual(NewsBarLabel.addedToNews.text, "Added to News \u{203A}")
        XCTAssertEqual(NewsBarLabel.addedToChats.text, "Added to Chats \u{203A}")
        XCTAssertTrue(NewsBarLabel.addToNews.filled)
        XCTAssertFalse(NewsBarLabel.addedToNews.filled)
        XCTAssertFalse(NewsBarLabel.addedToChats.filled)
    }

    // MARK: Requests

    func testAddNewsShowsAtOnceAndSettlesOnListener() {
        var s = NewsBarState()
        XCTAssertTrue(s.begin(.addNews, now: t0))
        XCTAssertTrue(s.isBusy)
        XCTAssertEqual(s.label(facts(.none)), .addedToNews)              // optimistic from the tap
        s.answered(ok: true, facts: facts(.none), now: t0 + 1)
        XCTAssertFalse(s.isBusy)
        XCTAssertEqual(s.label(facts(.none)), .addedToNews)              // still waiting for the listener
        s.observe(facts(.newsOnly), now: t0 + 2)
        XCTAssertNil(s.pending)
        XCTAssertEqual(s.label(facts(.newsOnly)), .addedToNews)
    }

    func testListenerAheadOfAnswerSettlesOnAnswer() {
        var s = NewsBarState()
        s.begin(.addChats, now: t0)
        s.answered(ok: true, facts: facts(.chats), now: t0 + 1)
        XCTAssertNil(s.pending)
    }

    func testTapsIgnoredWhileRequestRuns() {
        var s = NewsBarState()
        XCTAssertTrue(s.begin(.addNews, now: t0))
        XCTAssertFalse(s.begin(.removeNews, now: t0 + 0.1))
        XCTAssertEqual(s.pending?.intent, .addNews)
        // Answered: a new tap is taken (it replaces the wait).
        s.answered(ok: true, facts: facts(.none), now: t0 + 1)
        XCTAssertTrue(s.begin(.removeNews, now: t0 + 1.5))
        XCTAssertEqual(s.pending?.intent, .removeNews)
    }

    func testFailureShowsTruthAtOnce() {
        var s = NewsBarState()
        s.begin(.addNews, now: t0)
        s.answered(ok: false, facts: facts(.none), now: t0 + 1)
        XCTAssertNil(s.pending)
        XCTAssertEqual(s.label(facts(.none)), .addToNews)
    }

    func testTimeoutShowsListenerTruthAfterFiveSeconds() {
        var s = NewsBarState()
        s.begin(.demote, now: t0)
        s.answered(ok: true, facts: facts(.chats), now: t0 + 1)
        XCTAssertEqual(s.nextDeadline, t0 + 6)
        s.observe(facts(.chats), now: t0 + 5.9)
        XCTAssertEqual(s.label(facts(.chats)), .addedToNews)
        s.observe(facts(.chats), now: t0 + 6)
        XCTAssertNil(s.pending)
        XCTAssertEqual(s.label(facts(.chats)), .addedToChats)
        XCTAssertNil(s.nextDeadline)
    }

    func testNoTimeoutBeforeAnswer() {
        var s = NewsBarState()
        s.begin(.removeNews, now: t0)
        s.observe(facts(.none), now: t0 + 60)       // agreed, but the request has not answered
        XCTAssertNotNil(s.pending)
        XCTAssertNil(s.nextDeadline)
    }

    func testSettleRules() {
        XCTAssertTrue(NewsBarIntent.addNews.settled(by: facts(.newsOnly)))
        XCTAssertFalse(NewsBarIntent.addNews.settled(by: facts(.chats)))
        XCTAssertTrue(NewsBarIntent.addChats.settled(by: facts(.chats)))
        XCTAssertTrue(NewsBarIntent.addChats.settled(by: facts(.member)))
        XCTAssertFalse(NewsBarIntent.addChats.settled(by: facts(.newsOnly)))
        XCTAssertTrue(NewsBarIntent.removeNews.settled(by: facts(.none)))
        XCTAssertFalse(NewsBarIntent.removeNews.settled(by: facts(.newsOnly)))
        XCTAssertTrue(NewsBarIntent.demote.settled(by: facts(.newsOnly)))
        XCTAssertFalse(NewsBarIntent.demote.settled(by: facts(.chats)))
    }

    func testServerStatusMapping() {
        XCTAssertEqual(NewsChannelStatus.fromServer("news", on: true), .newsOnly)
        XCTAssertEqual(NewsChannelStatus.fromServer("demoted", on: true), .newsOnly)
        XCTAssertEqual(NewsChannelStatus.fromServer("already", on: true), .newsOnly)
        XCTAssertNil(NewsChannelStatus.fromServer("already", on: false))
        XCTAssertEqual(NewsChannelStatus.fromServer("member", on: false), .chats)
        XCTAssertEqual(NewsChannelStatus.fromServer("removed", on: false), NewsChannelStatus.none)
        XCTAssertEqual(NewsChannelStatus.fromServer("none", on: false), NewsChannelStatus.none)
        XCTAssertNil(NewsChannelStatus.fromServer("weird", on: true))
    }

    // MARK: Island curves (ANIMATIONS 17.1-17.3, 17.7)

    @MainActor func testGlyphWave() {
        // First glyph starts at once, the last one only after p = 0.55 / 1.55.
        XCTAssertEqual(NewsChannelIsland.local(0, index: 0, count: 5), 0)
        XCTAssertEqual(NewsChannelIsland.local(1, index: 4, count: 5), 1, accuracy: 1e-9)
        XCTAssertEqual(NewsChannelIsland.local(0.3, index: 4, count: 5), 0)
        XCTAssertEqual(NewsChannelIsland.local(0.5, index: 0, count: 1), 0.775, accuracy: 1e-9)
        XCTAssertGreaterThan(NewsChannelIsland.local(0.5, index: 0, count: 5),
                             NewsChannelIsland.local(0.5, index: 4, count: 5))
    }

    @MainActor func testGlyphMotion() {
        let out0 = NewsChannelIsland.outgoing(0), out1 = NewsChannelIsland.outgoing(1)
        XCTAssertEqual(out0.dy, 0); XCTAssertEqual(out0.alpha, 1); XCTAssertEqual(out0.blur, 0)
        XCTAssertEqual(out1.dy, -16); XCTAssertEqual(out1.alpha, 0); XCTAssertEqual(out1.blur, 3.5)
        let in0 = NewsChannelIsland.incoming(0), in1 = NewsChannelIsland.incoming(1)
        XCTAssertEqual(in0.dy, 16, accuracy: 1e-9); XCTAssertEqual(in0.alpha, 0); XCTAssertEqual(in0.blur, 3.5)
        XCTAssertEqual(in1.dy, 0, accuracy: 1e-9); XCTAssertEqual(in1.alpha, 1); XCTAssertEqual(in1.blur, 0)
        // backOut overshoots a little past 1 before settling.
        XCTAssertGreaterThan(NewsChannelIsland.backOut(0.8), 1)
    }

    @MainActor func testIslandWidth() {
        XCTAssertEqual(NewsChannelIsland.width(for: ""), 185)
        XCTAssertGreaterThanOrEqual(NewsChannelIsland.width(for: "Added to Chats \u{203A}"), 185)
        XCTAssertEqual(NewsChannelIsland.ramp(0.5, 0, 1), 0.5)
        XCTAssertEqual(NewsChannelIsland.smooth(0.5), 0.5)
        XCTAssertEqual(NewsChannelIsland.smooth(1), 1)
    }
}
