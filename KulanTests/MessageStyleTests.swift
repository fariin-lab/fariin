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
                XCTAssertEqual(photo.size, CGSize(width: 40, height: 40))
                XCTAssertEqual(name.minX - photo.maxX, 10, accuracy: 0.5)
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
        XCTAssertEqual(try XCTUnwrap(b.avatar).size, CGSize(width: 34, height: 34))
        XCTAssertNil(b.plainReply)
        XCTAssertGreaterThan(b.meta.width, 0)
        XCTAssertGreaterThan(b.meta.minY, 0, "the time stays inside the bubble")
    }

    func testPinnedAvatarKeepsItsSizeAcrossRowsAndStyleChanges() throws {
        let view = MessageRowView(frame: CGRect(x: 0, y: 0, width: 393, height: 200))
        for (plain, first) in [(true, true), (true, false), (false, true), (true, true)] {
            let m = row(text("Hello"), first: first, plain: plain)
            let (p, _) = try plan(m, 393)
            view.apply(m, plan: p, cid: "test")
            view.placeRunAvatar(minY: 12)
            let avatar = try XCTUnwrap(view.subviews.compactMap { $0 as? RowAvatarView }.first { !$0.isHidden })
            let side: CGFloat = plain ? 40 : 34
            XCTAssertEqual(avatar.bounds.size, CGSize(width: side, height: side))
            XCTAssertEqual(avatar.frame.minY, 12, accuracy: 0.5)
        }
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

    private func post(_ body: BubbleBody, shared: Bool = true) throws -> MessageRowModel {
        var m = row(body, channel: true, name: String(repeating: "Fariin ", count: 8))
        guard case .bubble(var b) = m.content else { throw XCTSkip("Expected post") }
        b.wide = true
        b.shareable = shared
        b.meta.views = 12_345
        b.quoteBar = QuoteBarChrome(count: 8, faces: [], replies: 17, replyFaces: ["", "", ""])
        b.reactions = ["❤️", "👏", "👍", "🎉", "🤩", "🔥", "💯"].map {
            ReactionChip(emoji: $0, count: 35, mine: $0 == "👏", faces: [], showCount: true)
        }
        m.content = .bubble(b)
        return m
    }

    func testPlainUnreadMarkerUsesRegularTextAndMirroredTrails() throws {
        for width in widths {
            var m = row(text("Hi"))
            let old = MessageRowLayout.plan(m, width: width)
            m.showsUnreadDivider = true
            let current = MessageRowLayout.plan(m, width: width)
            let d = try XCTUnwrap(current.divider)
            XCTAssertEqual(current.contentTop - old.contentTop, 36, accuracy: 0.01)
            let font = try XCTUnwrap(d.attr.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
            XCTAssertEqual(font, UIFont.systemFont(ofSize: 13))
            XCTAssertTrue(d.chevrons)
            XCTAssertEqual(d.label.midX, width / 2, accuracy: 0.01)
            XCTAssertEqual(d.label.midY, 18.5, accuracy: 0.01)
            XCTAssertEqual(d.leftLine.size, CGSize(width: 44, height: 8))
            XCTAssertEqual(d.leftLine.midY, d.label.midY, accuracy: 0.01)
            XCTAssertEqual(d.label.minX - d.leftLine.maxX, 14, accuracy: 0.01)
            XCTAssertEqual(d.rightLine.minX - d.label.maxX, 14, accuracy: 0.01)
            m.plain = false
            XCTAssertFalse(try XCTUnwrap(MessageRowLayout.plan(m, width: width).divider).chevrons)
        }
    }

    func testPlainChannelHeaderAndQuoteStayOnThePage() throws {
        var card = BubbleBody.LinkPreview(shape: .article, url: "fariin-quote://news",
                                          title: "News", desc: "Quoted text", host: "News",
                                          imageUrl: "https://example.org/photo.jpg", imageEnc: nil)
        card.imageUrls = ["https://example.org/photo.jpg", "https://example.org/second.jpg"]
        let body = BubbleBody.text(.init(text: "My post", searchTerm: "", mentionTokens: [], linkPreview: card))
        let m = try post(body)
        for width in widths {
            let (_, b) = try plan(m, width)
            let name = try XCTUnwrap(b.senderName)
            XCTAssertEqual(name.midY, b.bubble.minY + b.meta.midY, accuracy: 0.5)
            XCTAssertGreaterThan(b.bubble.minX + b.meta.minX, name.maxX)
            let link = try XCTUnwrap(b.linkPlan)
            XCTAssertTrue(link.flatQuote)
            XCTAssertEqual(try XCTUnwrap(link.avatar).minX, 0)
            XCTAssertEqual(link.heroTiles.count, 2)
            XCTAssertEqual(try XCTUnwrap(link.heroTiles.first).minX, 0)
            XCTAssertEqual(try XCTUnwrap(link.heroTiles.last).maxX, link.card.width, accuracy: 0.5)
            XCTAssertEqual(try XCTUnwrap(link.hero).width, link.card.width, accuracy: 0.5)
            XCTAssertEqual(try XCTUnwrap(link.hero).maxY, link.card.height, accuracy: 0.5)
            let (_, classic) = try plan(row(body, plain: false), width)
            let original = try XCTUnwrap(classic.linkPlan)
            XCTAssertFalse(original.flatQuote)
            XCTAssertEqual(try XCTUnwrap(original.avatar).minX, 10)
        }
        guard case .bubble(let row) = m.content else { XCTFail(); return }
        let line = BubbleText.meta(row.meta, isMe: false, color: .secondaryLabel, plainHeader: true)
        let iconIndex = (line.string as NSString).range(of: "\u{FFFC}").location
        XCTAssertNotEqual(iconIndex, NSNotFound)
        guard iconIndex != NSNotFound else { return }
        XCTAssertTrue(line.string.hasPrefix(row.meta.timeText))
        XCTAssertTrue(line.string.hasSuffix(BubbleText.compactViews(12_345)))
        let icon = try XCTUnwrap(line.attribute(.attachment, at: iconIndex, effectiveRange: nil) as? NSTextAttachment)
        XCTAssertEqual(icon.bounds.width - icon.bounds.height, 4, accuracy: 0.01)
        XCTAssertLessThanOrEqual(icon.bounds.maxY, BubbleMetrics.metaFont.ascender + 0.01)
        XCTAssertGreaterThanOrEqual(icon.bounds.minY, BubbleMetrics.metaFont.descender - 0.01)
    }

    func testSignedPlainChannelKeepsMetadataBesideNameAndPastedLinksKeepTheirCard() throws {
        var card = BubbleBody.LinkPreview(shape: .article, url: "fariin-quote://example",
                                          title: "News", desc: "News", host: "News",
                                          imageUrl: nil, imageEnc: nil)
        card.postLink = true
        var m = try post(.text(.init(text: "Post", searchTerm: "", mentionTokens: [], linkPreview: card)))
        guard case .bubble(var b) = m.content else { XCTFail(); return }
        b.meta.signature = String(repeating: "W", count: 32)
        m.content = .bubble(b)
        for width in widths {
            let (_, p) = try plan(m, width)
            let name = try XCTUnwrap(p.senderName)
            let column = try XCTUnwrap(p.plainColumn)
            XCTAssertEqual(name.midY, p.bubble.minY + p.meta.midY, accuracy: 0.5)
            XCTAssertLessThanOrEqual(p.meta.maxX + p.bubble.minX, column.maxX + 0.5)
            XCTAssertFalse(try XCTUnwrap(p.linkPlan).flatQuote)
        }
    }

    func testChannelColumnAndWrappedFooterStayInsideThePage() throws {
        for width in widths {
            for shared in [true, false] {
                let m = try post(text(long), shared: shared)
                let (p, b) = try plan(m, width)
                let col = try XCTUnwrap(b.plainColumn)
                XCTAssertNil(b.avatar)
                XCTAssertEqual(col.minX, 16, accuracy: 0.5)
                if width < 500 {
                    XCTAssertEqual(col.maxX, width - 16 - (shared ? 45 : 0), accuracy: 0.5)
                }
                XCTAssertTrue(b.glassReactions)
                XCTAssertEqual(b.reactions.count, 7)
                XCTAssertEqual(b.reactionFaces.count, 7)
                XCTAssertEqual(b.reactionAttrs.count, 7)
                XCTAssertLessThanOrEqual(b.meta.maxX + b.bubble.minX, col.maxX + 1)
                for r in b.reactions {
                    XCTAssertGreaterThanOrEqual(r.minX, col.minX)
                    XCTAssertLessThanOrEqual(r.maxX, col.maxX + 0.5)
                    XCTAssertGreaterThanOrEqual(r.minY, b.bubble.minY + b.text.maxY)
                }
                let bar = try XCTUnwrap(b.quoteBar).offsetBy(dx: b.bubble.minX, dy: b.bubble.minY)
                XCTAssertEqual(bar.height, 42)
                XCTAssertEqual(bar.width, col.width)
                XCTAssertEqual(bar.minY, try XCTUnwrap(b.reactions.last).maxY + 6, accuracy: 0.5)
                XCTAssertEqual(p.height, bar.maxY, accuracy: 0.5)
            }
        }
    }

    func testSelectingRemeasuresAndRestoresTheColumn() throws {
        let store = RowPlanStore()
        for width in widths {
            var m = row(text(long))
            let before = store.plan(for: m, width: width)
            m.selecting = true
            let selected = store.plan(for: m, width: width)
            let fresh = MessageRowLayout.plan(m, width: width)
            XCTAssertEqual(selected.height, fresh.height)
            guard case .bubble(let b) = selected.body else { XCTFail(); return }
            let right = try XCTUnwrap(b.plainColumn).maxX + selected.selectionShift
            XCTAssertLessThanOrEqual(right, width - 16 + 0.5)
            m.selecting = false
            m.wasSelecting = true
            XCTAssertEqual(store.plan(for: m, width: width).height, before.height)
        }
    }

    func testMediaAndArticleHaveDetachedControls() throws {
        var bodies: [BubbleBody] = []
        for kind in [BubbleBody.MediaBody.Kind.photo, .video, .gif] {
            let media = BubbleBody.MediaBody(kind: kind, url: nil, enc: nil, posterUrl: nil, posterEnc: nil,
                localData: nil, blurhash: nil, inlineThumbBase64: nil, thumbCacheId: "thumb", flightKey: "post",
                pixelWidth: 1200, pixelHeight: 800, durationText: nil, caption: nil, uploading: false,
                sendFailed: false, clientId: nil, cancellable: false, gated: false)
            bodies.append(.media(media))
        }
        let card = try XCTUnwrap(ArticleCard(map: ["title": "Headline", "mins": 2]))
        bodies.append(.article(.init(cid: "channel", aid: "story", card: card, coverUrl: nil, coverEnc: nil,
                                     coverBlurhash: nil, coverWidth: nil, coverHeight: nil,
                                     accentSeed: "seed", edited: false)))
        for body in bodies {
            var m = try post(body)
            m.dateHeader = NoticeRow(text: "Today", symbol: nil, style: .pill, tapTargetId: nil,
                                     onWallpaper: false, wallpaperBlur: nil)
            m.showsUnreadDivider = true
            let (p, b) = try plan(m, 375)
            let col = try XCTUnwrap(b.plainColumn)
            XCTAssertGreaterThanOrEqual(col.minY, p.contentTop)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(b.reactions.first).minY, b.bubble.maxY)
            XCTAssertEqual(try XCTUnwrap(b.quoteBar).maxY + b.bubble.minY, p.height, accuracy: 0.5)
            if case .media(let media) = body {
                let mp = try XCTUnwrap(b.mediaPlan)
                XCTAssertEqual(mp.media.width, col.width, accuracy: 1)
                XCTAssertEqual(mp.playBadge != nil, media.kind == .video)
                XCTAssertNil(mp.metaCapsule)
            }
        }
    }

    func testPlainFilesMusicVoiceAndLiveLocation() throws {
        var file = BubbleBody.FileBody(name: "notes.pdf", sizeLabel: "1 MB", previewUrl: "test",
                                      previewEnc: nil, localPreview: nil, uploading: false)
        let (_, document) = try plan(row(.file(file)), 375)
        XCTAssertEqual(try XCTUnwrap(document.filePlan).slot.size, CGSize(width: 44, height: 44))
        file.music = .init(messageId: "track", tracks: [], isPlaylist: false, title: "Track",
                           expanded: false, isMe: false)
        let (_, music) = try plan(row(.file(file)), 375)
        XCTAssertGreaterThan(try XCTUnwrap(music.filePlan?.music?.times).height, 0)
        let voice = BubbleBody.VoiceBody(messageId: "note", url: nil, enc: nil, localData: nil,
                                         bars: [1, 2, 3], durationText: "0:15", durationSeconds: 15,
                                         unplayed: true, loading: false)
        let (_, audio) = try plan(row(.voice(voice)), 320)
        XCTAssertEqual(try XCTUnwrap(audio.voicePlan).disc.minX + audio.bubble.minX, PlainMetrics.textX, accuracy: 0.5)
        let voicePlan = try XCTUnwrap(audio.voicePlan)
        XCTAssertLessThanOrEqual(audio.bubble.minY + voicePlan.duration.maxY,
                                 try XCTUnwrap(audio.plainColumn).maxY + 0.5)
        let map = BubbleBody.LocationBody(lat: 0, lon: 0, label: "Location", action: "Open Live Map", live: true)
        let (_, location) = try plan(row(.location(map)), 320)
        XCTAssertEqual(try XCTUnwrap(location.locationPlan?.button).height, 42)
    }

    func testPlainCallHasOneTimestampAndCollapsesWithoutDuration() throws {
        var m = row(text("placeholder"))
        var call = CallRow(mine: false, status: "Missed voice call", detail: "Call back · 9:01 AM",
                           symbol: "phone.fill", missedIncoming: true, live: false, video: false,
                           fill: .received, rim: true, callerName: "Amina", headerTime: "9:01 AM",
                           cardDetail: "", plain: true)
        m.content = .call(call)
        guard case .call(let short) = MessageRowLayout.plan(m, width: 320).body else { XCTFail(); return }
        XCTAssertEqual(short.detailAttr.length, 0)
        XCTAssertLessThan(try XCTUnwrap(short.headerName).maxY, short.bubble.minY)
        XCTAssertEqual(try XCTUnwrap(short.avatar).size, CGSize(width: 40, height: 40))
        XCTAssertGreaterThan(short.disc.minX, short.status.maxX)
        call.cardDetail = "1:23"
        m.content = .call(call)
        guard case .call(let full) = MessageRowLayout.plan(m, width: 320).body else { XCTFail(); return }
        XCTAssertGreaterThan(full.bubble.height, short.bubble.height)
        XCTAssertEqual(full.detailAttr.string, "1:23")
    }

    func testForwardReactionShareAndReplyTargetsDoNotOverlap() throws {
        var m = try post(text("Hello"))
        guard case .bubble(var b) = m.content else { XCTFail(); return }
        b.forwarded = true
        b.forwardFrom = "Source"
        b.forwardCid = "channel"
        m.content = .bubble(b)
        let (p, layout) = try plan(m, 375)
        let view = MessageRowView(frame: CGRect(x: 0, y: 0, width: p.width, height: p.height))
        view.apply(m, plan: p, cid: "test")
        let forward = try XCTUnwrap(layout.forwarded)
        let first = try XCTUnwrap(layout.reactions.first)
        let bar = try XCTUnwrap(layout.quoteBar).offsetBy(dx: layout.bubble.minX, dy: layout.bubble.minY)
        let share = CGPoint(x: bar.maxX + 23, y: bar.maxY - 15)
        XCTAssertTrue(view.hitsForwardSource(CGPoint(x: forward.midX, y: forward.midY)))
        XCTAssertTrue(view.hitsReactions(CGPoint(x: first.midX, y: first.midY)))
        XCTAssertTrue(view.hitsQuoteBar(CGPoint(x: bar.midX, y: bar.midY)))
        XCTAssertFalse(view.hitsQuoteBar(share))
        XCTAssertTrue(view.hitsShare(share))
        b.shareable = false
        m.content = .bubble(b)
        view.apply(m, plan: MessageRowLayout.plan(m, width: 375), cid: "test")
        XCTAssertFalse(view.hitsShare(share))
    }

    func testPlainSelectionOffsetAndParking() throws {
        var m = row(text(long))
        m.selecting = true
        let incoming = MessageRowLayout.plan(m, width: 375)
        XCTAssertEqual(try XCTUnwrap(incoming.checkbox).minX + incoming.selectionShift, 14)
        XCTAssertEqual(incoming.selectionShift, 42)
        XCTAssertEqual(MessageRowLayout.pinnedCheckTop(12, visibleTop: -40, height: 700, avatarSize: 40), 12)
        XCTAssertEqual(MessageRowLayout.pinnedCheckTop(12, visibleTop: 100, height: 700, avatarSize: 40), 106)
        XCTAssertEqual(MessageRowLayout.pinnedCheckTop(12, visibleTop: 700, height: 700, avatarSize: 40), 668)
        XCTAssertEqual(MessageRowLayout.pinnedCheckTop(12, visibleTop: 100, height: 700, avatarSize: 34), 103)
        guard case .bubble(var sent) = m.content else { XCTFail(); return }
        sent.isMe = true
        sent.plain = false
        sent.soft = true
        sent.sender = nil
        sent.fill = .received
        m.content = .bubble(sent)
        let p = MessageRowLayout.plan(m, width: 375)
        XCTAssertEqual(p.selectionShift, -6)
        XCTAssertEqual(try XCTUnwrap(p.checkbox).minX + p.selectionShift, 14)
        m.selecting = false
        let closed = MessageRowLayout.reselected(p, for: m)
        XCTAssertEqual(closed.selectionShift, 0)
        XCTAssertNil(closed.checkbox)
        m.plain = false
        m.selecting = true
        let regular = MessageRowLayout.plan(m, width: 375)
        XCTAssertEqual(regular.selectionShift, 0)
        XCTAssertEqual(try XCTUnwrap(regular.checkbox).minX, 6)
    }

    func testPlainLiftUsesTextPaddingAndCardOutline() throws {
        var m = row(text("Short"))
        let (p, b) = try plan(m, 375)
        let view = MessageRowView(frame: CGRect(x: 0, y: 0, width: p.width, height: p.height))
        view.apply(m, plan: p, cid: "test")
        let rect = try XCTUnwrap(view.plainLiftRect)
        XCTAssertEqual(rect.minX, PlainMetrics.textX - 11, accuracy: 0.5)
        XCTAssertTrue(rect.contains(try XCTUnwrap(b.senderName)))
        guard case .bubble(var card) = m.content else { XCTFail(); return }
        card.fill = .received
        card.rim = true
        m.content = .bubble(card)
        let (newPlan, box) = try plan(m, 375)
        view.apply(m, plan: newPlan, cid: "test")
        let edge = 1 + 2 * BubbleMetrics.hairline
        XCTAssertEqual(view.plainLiftRect, box.bubble.insetBy(dx: -edge, dy: -edge))
    }

    func testContactAndLocationAlignWithPlainColumn() throws {
        let body = BubbleBody.ContactBody(uid: "other", name: "Amina", photo: nil, canMessage: true)
        let map = BubbleBody.LocationBody(lat: 0, lon: 0, label: "Map", action: "Open", live: true)
        for width in widths {
            let (_, b) = try plan(row(.contact(body)), width)
            let card = try XCTUnwrap(b.contactPlan)
            XCTAssertEqual(card.avatar.width, 40)
            XCTAssertEqual(card.avatar.minX, 13)
            XCTAssertEqual(card.name.minX, 63)
            XCTAssertEqual(try XCTUnwrap(card.button).height, 36)
            let (_, location) = try plan(row(.location(map)), width)
            let button = try XCTUnwrap(location.locationPlan?.button)
            XCTAssertEqual(button.width, try XCTUnwrap(location.plainColumn).width, accuracy: 0.5)
            XCTAssertEqual(button.minX, 0)
        }
        let (_, normal) = try plan(row(.contact(body), plain: false), 375)
        XCTAssertEqual(try XCTUnwrap(normal.contactPlan).avatar.width, 44)
    }

    func testVisibleRangeMatchesFullScan() {
        var frames: [CGRect] = []
        var y: CGFloat = 0
        for i in 0..<2000 {
            let height = CGFloat((i * 71) % 230 + 1)
            frames.append(CGRect(x: 0, y: y, width: 375, height: height))
            y += height
        }
        for top in [-1000, -1, 0, 1, 90, 6000, 34700, 230000, 500000] {
            for x in [0, 450] {
                let rect = CGRect(x: x, y: top, width: 375, height: 800)
                let expected = frames.indices.filter { frames[$0].intersects(rect) }
                let actual = MessageLayout.verticalRange(frames, in: rect).filter { frames[$0].intersects(rect) }
                XCTAssertEqual(actual, expected)
            }
        }
        XCTAssertTrue(MessageLayout.verticalRange([], in: .zero).isEmpty)
        XCTAssertTrue(MessageLayout.verticalRange(frames, in: .null).isEmpty)
    }

    func testLayoutStoresDropCachedChatsWhenSessionEnds() {
        let cid = "temporary-test-chat"
        let prior = RowPlanStore.forChat(cid)
        XCTAssertTrue(prior === RowPlanStore.forChat(cid))
        RowPlanStore.removeAllChats()
        XCTAssertFalse(prior === RowPlanStore.forChat(cid))
    }

    func testMetadataRangeKeepsPrefixesLiteral() {
        XCTAssertEqual(LocalMessageDB.metaUpperBound("pull."), "pull/")
        XCTAssertEqual(LocalMessageDB.metaUpperBound("restore.checked"), "restore.checkee")
        XCTAssertEqual(LocalMessageDB.metaUpperBound("x%_"), "x%`")
        XCTAssertNil(LocalMessageDB.metaUpperBound(""))
        XCTAssertNil(LocalMessageDB.metaUpperBound("🔍"))
    }

    func testStylePickerIndicatorFollowsAllThreeCards() {
        for width in widths {
            for rtl in [false, true] {
                let styles: [MessageStyle] = rtl ? [.bubbles, .plain, .auto] : [.auto, .plain, .bubbles]
                let frames = styles.map { MessageStylePicker.indicatorFrame(for: $0, width: width, rtl: rtl) }
                XCTAssertEqual(frames[0].minX, 0, accuracy: 0.01)
                XCTAssertEqual(frames[1].midX, width / 2, accuracy: 0.01)
                XCTAssertEqual(frames[2].maxX, width, accuracy: 0.01)
                for i in 1...2 {
                    XCTAssertEqual(frames[i].minX - frames[i - 1].maxX, 12, accuracy: 0.01)
                    XCTAssertEqual(frames[i].width, frames[0].width, accuracy: 0.01)
                }
            }
        }
    }

    func testStyleSweepCoversTheFullPreviewInEitherDirection() {
        for width in widths {
            let size = CGSize(width: width, height: 148)
            for rtl in [false, true] {
                for style in MessageStyle.allCases {
                    let card = MessageStylePicker.indicatorFrame(for: style, width: width - 32, rtl: rtl)
                        .offsetBy(dx: 16, dy: 0)
                    let sweep = StyleSweep(size: size, card: card)
                    let x = sweep.center.x * width
                    let y = sweep.center.y * size.height
                    XCTAssertEqual(x, card.midX, accuracy: 0.01)
                    XCTAssertGreaterThan(y, size.height)
                    XCTAssertLessThan(sweep.radii(at: 0).outer, y - size.height)
                    var previous: CGFloat = 0
                    for step in 0...60 {
                        let r = sweep.radii(at: CGFloat(step) / 60)
                        XCTAssertGreaterThanOrEqual(r.inner, 0)
                        XCTAssertLessThan(r.inner, r.outer)
                        XCTAssertGreaterThanOrEqual(r.outer, previous)
                        previous = r.outer
                    }
                    let end = sweep.radii(at: 1).inner
                    XCTAssertGreaterThanOrEqual(end + 0.01, hypot(x, y))
                    XCTAssertGreaterThanOrEqual(end + 0.01, hypot(width - x, y))
                }
            }
        }
    }

    func testRapidStyleReversalsKeepTheMaskButReplaceTheCompletion() {
        let start = StyleSweep.Run(style: .bubbles, plain: false, continuing: nil)
        let reverse = StyleSweep.Run(style: .plain, plain: true, continuing: start)
        XCTAssertTrue(reverse.targetPlain)
        XCTAssertFalse(reverse.revealsPlain)
        XCTAssertEqual(reverse.origin, .bubbles)
        XCTAssertNotEqual(start.id, reverse.id)
        let again = StyleSweep.Run(style: .auto, plain: false, continuing: reverse)
        XCTAssertEqual(again.origin, .bubbles)
        XCTAssertFalse(again.targetPlain)
        XCTAssertNotEqual(again.id, reverse.id)
        let fresh = StyleSweep.Run(style: .plain, plain: true, continuing: nil)
        XCTAssertTrue(fresh.revealsPlain)
        XCTAssertEqual(fresh.origin, .plain)
    }

    func testGlassDoesNotAccumulateOrSurviveReuse() {
        let chip = ReactionChipView(frame: CGRect(x: 0, y: 0, width: 80, height: 30))
        for enabled in [true, true, false, true, false] {
            chip.configure(NSAttributedString(string: "👍"), mine: false, onMyBubble: false, faces: [], glass: enabled)
            let plates = chip.subviews.compactMap { $0 as? PlainGlass }
            XCTAssertEqual(plates.count, enabled ? 1 : 0)
            XCTAssertFalse(plates.contains { $0.isUserInteractionEnabled })
        }
    }
}
