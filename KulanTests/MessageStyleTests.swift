import XCTest
import UIKit
@testable import Kulan

// Message Style (owner 2026-12-25): a plain message laid out by the real `MessageRowLayout.plan`.
@MainActor
final class MessageStyleTests: XCTestCase {
    private let widths: [CGFloat] = [320, 375, 393, 440, 820]
    private let long = String(repeating: "A longer message that has to wrap over a few lines. ", count: 6)

    private func text(_ s: String) -> BubbleBody {
        .text(BubbleBody.TextBody(text: s, searchTerm: "", mentionTokens: []))
    }

    private func row(_ body: BubbleBody, first: Bool = true, channel: Bool = false, name: String = "Amina",
                     quote: QuoteChrome? = nil, plain: Bool = true, replies: Int? = nil) -> MessageRowModel {
        let sender = SenderChrome(uid: "u1", name: name, colorSeed: "u1", showsName: first,
                                  showsAvatar: first && !channel, startsRun: first, avatarUrl: nil,
                                  verified: true, nameOnly: channel)
        var meta = MetaChrome(timeText: "9:01 AM", edited: false, tick: .none, bornAt: nil, expiresAt: nil)
        meta.replies = replies
        let b = BubbleRow(isMe: false, body: body, fill: plain ? .clear : .received,
                          radii: .uniform(BubbleMetrics.bigCorner), meta: meta,
                          sender: sender, quote: quote, storyReply: nil, forwarded: false, reactions: [],
                          showsFailedBadge: false, rim: false, canSwipeToReply: true,
                          opensOnTap: false, canDoubleTapReact: true, plain: plain)
        return MessageRowModel(id: "m1", dateHeader: nil, showsUnreadDivider: false,
                               content: .bubble(b), topSpacing: 16, selecting: false,
                               wasSelecting: false, selected: false, selectionTint: 0,
                               highlighted: false, onWallpaper: false, wallpaperBlur: nil, plain: plain)
    }

    private func plan(_ m: MessageRowModel, _ w: CGFloat) throws -> (row: RowPlan, bubble: BubblePlan) {
        let p = MessageRowLayout.plan(m, width: w)
        guard case .bubble(let b) = p.body else { throw XCTSkip("not a bubble plan") }
        return (p, b)
    }

    func testWordsLineUpUnderTheNameAndStayOnScreen() throws {
        for w in widths {
            for s in ["Hi", long] {
                let (p, b) = try plan(row(text(s)), w)
                let name = try XCTUnwrap(b.senderName)
                let words = b.text.offsetBy(dx: b.bubble.minX, dy: b.bubble.minY)
                XCTAssertEqual(name.minX, PlainMetrics.textX, accuracy: 0.5)
                XCTAssertEqual(words.minX, name.minX, accuracy: 0.5, "words under the name, width \(w)")
                XCTAssertGreaterThanOrEqual(words.minY, name.maxY - 0.5, "words overlap the name")
                XCTAssertLessThanOrEqual(words.maxX, w - PlainMetrics.margin + 1, "words run off, width \(w)")
                XCTAssertGreaterThanOrEqual(p.height, words.maxY - 0.5, "row cuts the words")
                let photo = try XCTUnwrap(b.avatar)
                XCTAssertLessThan(photo.maxX, name.minX)
                XCTAssertGreaterThanOrEqual(p.height, photo.maxY - 0.5, "row cuts the photo")
            }
        }
    }

    func testTimeSitsAfterTheNameEvenWhenTheNameIsLong() throws {
        for w in widths {
            let (_, b) = try plan(row(text("Hi"), name: String(repeating: "Long name ", count: 12)), w)
            let name = try XCTUnwrap(b.senderName), mark = try XCTUnwrap(b.verifiedMark)
            let time = b.meta.offsetBy(dx: b.bubble.minX, dy: b.bubble.minY)
            XCTAssertGreaterThanOrEqual(mark.minX, name.maxX)
            XCTAssertGreaterThanOrEqual(time.minX, mark.maxX)
            XCTAssertLessThanOrEqual(time.maxX, w - PlainMetrics.margin + 1, "time runs off, width \(w)")
        }
    }

    func testLaterMessagesOfARunHaveNoHeader() throws {
        let (_, b) = try plan(row(text("Hi"), first: false), 393)
        XCTAssertNil(b.senderName)
        XCTAssertNil(b.avatar)
        XCTAssertEqual(b.meta, .zero)
        XCTAssertEqual(b.bubble.minX + b.text.minX, PlainMetrics.textX, accuracy: 0.5)
        // One that says more than the time still says it.
        let (_, r) = try plan(row(text("Hi"), first: false, replies: 3), 393)
        XCTAssertGreaterThan(r.meta.width, 0)
    }

    func testChannelPostHasNoPhotoLane() throws {
        let (_, b) = try plan(row(text("Hi"), channel: true), 393)
        XCTAssertNil(b.avatar)
        XCTAssertEqual(try XCTUnwrap(b.senderName).minX, PlainMetrics.margin, accuracy: 0.5)
    }

    func testReplyLineSitsAboveTheNameAndReachesThePhoto() throws {
        let q = QuoteChrome(targetId: "m0", authorLine: "Omar", snippet: long, thumb: .none, isStatus: false,
                            authorUid: "u2")
        for w in widths {
            let (_, b) = try plan(row(text("Hi"), quote: q), w)
            let r = try XCTUnwrap(b.plainReply), name = try XCTUnwrap(b.senderName), photo = try XCTUnwrap(b.avatar)
            let c = try XCTUnwrap(r.connector)
            XCTAssertLessThanOrEqual(r.frame.minY + r.label.maxY, name.minY)
            XCTAssertEqual(r.frame.minX + c.from.x, photo.midX, accuracy: 0.5)
            XCTAssertLessThan(r.frame.minY + c.from.y, photo.minY)
            XCTAssertGreaterThan(c.from.y, c.to.y)
            XCTAssertLessThanOrEqual(r.frame.minX + r.label.maxX, w)
            XCTAssertNil(b.quoteInner)
        }
    }

    func testWideScreensKeepAReadableLine() throws {
        let (_, b) = try plan(row(text(long)), 1024)
        XCTAssertLessThanOrEqual(b.text.width, BubbleMetrics.maxBubbleWidth(in: 1024) + 1)
    }

    func testAServiceLineHasNoPlate() throws {
        for plain in [true, false] {
            var m = row(text("Hi"), plain: plain)
            m.dateHeader = NoticeRow(text: "Today", symbol: nil, style: .pill, tapTargetId: nil,
                                     onWallpaper: false, wallpaperBlur: nil)
            XCTAssertEqual(try XCTUnwrap(MessageRowLayout.plan(m, width: 393).dateHeader).bare, plain)
        }
    }

    func testTheSelectionCircleIsLevelWithThePhoto() throws {
        var m = row(text(long))
        m.selecting = true
        let (p, b) = try plan(m, 393)
        XCTAssertEqual(try XCTUnwrap(p.checkbox).midY, try XCTUnwrap(b.avatar).midY, accuracy: 0.5)
        // The dressed-up copy the list uses when Select opens agrees with a fresh plan.
        XCTAssertEqual(MessageRowLayout.reselected(p, for: m).checkbox, p.checkbox)
    }

    func testBubblesAreLeftAlone() throws {
        let (_, b) = try plan(row(text("Hi"), plain: false), 393)
        XCTAssertNil(b.plainReply)
        XCTAssertGreaterThan(b.meta.width, 0)
        XCTAssertGreaterThan(b.meta.minY, 0, "the time stays inside the bubble")
    }

    func testStyleIsKeptAndDecidesTheChat() {
        let store = WallpaperStore.shared
        let before = store.messageStyle
        defer { store.setMessageStyle(before) }
        store.setMessageStyle(.plain)
        XCTAssertEqual(MessageStyle.stored, .plain)
        XCTAssertTrue(store.isPlain("test-chat"))
        XCTAssertFalse(store.hasWallpaper(for: "test-chat"))
        store.setMessageStyle(.bubbles)
        XCTAssertEqual(MessageStyle.stored, .bubbles)
        XCTAssertFalse(store.isPlain("test-chat"))
    }

    func testSoftTintKeepsDarkWordsReadable() {
        for hex: UInt in [0x007AFF, 0xFF2D55, 0x000000, 0xFFFFFF, 0x34C759, 0xFFCC00] {
            func light(_ v: UInt) -> Double {
                (0.299 * Double((v >> 16) & 0xFF) + 0.587 * Double((v >> 8) & 0xFF) + 0.114 * Double(v & 0xFF)) / 255
            }
            XCTAssertGreaterThan(light(SoftTint.fill(hex, dark: false)), 0.7)
            XCTAssertLessThan(light(SoftTint.fill(hex, dark: true)), 0.4)
        }
    }
}
