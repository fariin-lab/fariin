import SwiftUI   // ChatColorSpec and Theme hand back SwiftUI values that are resolved here, once
import UIKit

// ===== Message → MessageRowModel =====
//
// The one place that reads app state to decide how a row looks. Everything downstream of here is
// pure geometry over a value type.
//
// ⚠️ It takes its context as EXPLICIT INPUTS rather than reaching into ThreadView. That is not
// tidiness — it is what makes the routing decision auditable: `canRender` below is a total function
// of these inputs, so "why did this row go down the old path" is answerable by reading one
// function, and a state that was forgotten cannot silently change a row's appearance.

struct MessageRowContext {
    var me: String
    var cid: String
    var isGroup: Bool
    /// A channel (2026-10-28): every post is the channel speaking, drawn as received for everyone,
    /// its admin too (the reference app's rule), with no sender name or face.
    var isChannel: Bool = false
    /// The channel signs its posts with the admin's name (Sign Posts).
    var signPosts: Bool = false
    /// The channel's name and tick, written at the top of a post that quotes another (owner 2026-11-07).
    var channelTitle: String = ""
    var channelVerified: Bool = false
    /// Is this channel (a quoted post's source, by cid) verified, as far as this phone knows. Read
    /// for the chip on a quote sent with its text hidden (2026-11-21).
    var channelVerifiedFor: (String) -> Bool = { _ in false }
    /// The quote preview (2026-11-21, `QuotePreviewOverlay`): its quoted card as it is, no server
    /// lookup and no host noted for a message that does not exist.
    var quoteFixed: QuoteCard? = nil
    /// My 1:1 call: the other phone has said it is ringing (CallService.calleeRinging).
    var calleeRinging: Bool = false
    /// A channel's reactions (2026-10-29): shown at all (not "off"), may I add one (a follower),
    /// and my pick per post, as shown and as the server holds it (the counts include the latter).
    var channelReactionsOn: Bool = false
    var channelCanReact: Bool = false
    /// Disable Sharing is on in this chat (`ThreadRepository.noForwarding`).
    var noForwarding: Bool = false
    /// The channel has replies off for every post (`Conversation.repliesOff`).
    var repliesOff: Bool = false
    /// The channel turned Quotes off: the bar leaves out the quote count (owner 2026-11-07).
    var quotesOff: Bool = false
    /// Draw every bubble plain, whatever style it was sent with: a group with Bubble styles off
    /// (`Conversation.bubbleStylesOff`) and the official Fariin chat (owner 2026-11-07).
    var stylesOff: Bool = false
    /// A person's Fariin Plus bubble style (owner 2026-11-19, `PlusBubbles`): the author uid ->
    /// the style to draw, already checked (still active, the reader's contrast). One-to-one chats
    /// only: me and the other person. nil = none.
    var plusStyleFor: (String) -> BubbleStyle? = { _ in nil }
    var channelMine: (String) -> String? = { _ in nil }
    var channelConfirmed: (String) -> String? = { _ in nil }
    /// The counts to draw for a post (mid, the post's own): the server's answer to my pick while the
    /// post has not caught up (`ChannelFollows.displayCounts`, 2026-10-29 review fix).
    var channelCounts: (String, [String: Int]) -> [String: Int] = { $1 }
    var dark: Bool
    var selecting: Bool
    /// Their `wasShowingSelectionUI`: was selection mode up on the PREVIOUS pass. See
    /// `MessageRowModel.wasSelecting` for why leaving selection needs two passes.
    var wasSelecting: Bool
    var selectedIds: Set<String>
    var highlightId: String?
    var firstUnreadId: String?
    var chatColor: ChatColorSpec?
    var onWallpaper: Bool
    var wallpaperBlur: WallpaperBlurState?
    var otherLastReadMillis: Double
    /// 2026-09-25: when my messages reached the other phone (1:1). 0 = not known / group.
    var otherDeliveredMillis: Double = 0
    var iBlocked: Bool
    /// Live location docs of this chat, by sharer uid (until, ended), while the chat is open.
    var liveDocs: [String: LiveDocState] = [:]
    /// The clock live cards count down from (ThreadView moves it every 30 s while one runs).
    var liveNow: Date = Date()
    var searchTerm: String
    var nameFor: (String) -> String
    var avatarFor: (String) -> String?
    /// owner 2026-10-18: a group member's Role as the chip shows it, or nil. Groups only.
    var roleFor: (String) -> String? = { _ in nil }
    /// The colour name of that member's tag (owner 2026-10-28), or nil.
    var roleColorFor: (String) -> String? = { _ in nil }
    var resolveOriginal: (String) -> Message?
    /// The quoted message is known to be deleted for everyone, even when `resolveOriginal` cannot
    /// see it: a group drops its tombstones from the list, and an old original is not loaded (audit H5).
    var quoteDeleted: (String) -> Bool = { _ in false }
    /// The quoted message was sent while I had its author blocked: never shown, so a reply to it
    /// says "Not available" instead of the copy of its words the reply carries.
    var quoteHiddenByBlock: (String) -> Bool = { _ in false }
    /// The quoted message was sealed before this phone's keys existed (owner 2026-11-10): the chat
    /// leaves it out, so the reply says "Original message not available" and shows no thumbnail.
    var quoteBeforeThisDevice: (String) -> Bool = { _ in false }
    /// Is this story still live? A reply to one that has expired shows "Story unavailable" rather
    /// than an empty frame, and the card stops being a door.
    var storyIsLive: (_ storyId: String, _ author: String) -> Bool = { _, _ in true }
    /// 2026-09-24 feature-audit: my edits the server has not answered yet. Their footer shows the
    /// sending clock, as the reference app does for an edit in flight.
    var editPendingIds: Set<String> = []
    /// Files being downloaded to open right now (audit 2026-11-26, `ThreadView.openFile`): their
    /// bubble shows the spinner.
    var openingFileIds: Set<String> = []
    /// The bubble's time never reads later than now (the chat's rule, see `timeText` in `bubble`).
    /// The Scheduled sheet turns it off: there the time IS in the future, the time it will go out.
    var clampTimeToNow: Bool = true
    /// The Scheduled sheet's rows (owner 2026-11-30, build 1282): a post not out yet has no views,
    /// no Reply bar and no share arrow. Drawing only.
    var notPostedYet: Bool = false
    /// The disappearing timer in force now, and since when (the notice that set it, or nil when that
    /// notice is outside the loaded window). See `provisionalExpiry`.
    var timer: (since: Date?, seconds: Int)? = nil
    /// The Restricted chat request notice I can answer right now, or nil. See `ThreadView`.
    var liveRestrictRequestId: String? = nil
    /// The other person's name in a 1:1 (story mention cards: "You mentioned NAME in a story").
    var otherName: String = ""
    /// A group message's replies as drawn (owner 2026-12-01, `GroupReplyCounts`): the larger of the
    /// server's count and this phone's. Read only in a group, never in a channel.
    var replyCount: (Message) -> Int = { _ in 0 }
    /// This list is the replies screen of one message: no reply counts drawn in it.
    var inReplyThread: Bool = false
    /// The chat draws its messages plain (owner 2026-12-25, `WallpaperStore.isPlain`).
    var plain: Bool = false
}

/// ⚠️ `@MainActor` because it genuinely is main-actor work, not to silence a warning: it reads
/// `AuthService`, `PlayedVoice`, `HiddenMessages`, `VerificationIndex` and `MediaOpenRects`, and it
/// is only ever called from ThreadView's body. Saying so is cheaper than a nonisolated shim that
/// pretends otherwise.
@MainActor
enum MessageRowModelBuilder {

    // ── Per-row search term and time text (perf audit T4 / L4) ──

    /// The search term as THIS row draws it: the term where the row has a highlight, "" where it has
    /// none. Every row used to carry the raw term, so each keystroke in the search field changed every
    /// row's model and every plan; now only the rows that light up differ. The test is the one
    /// `BubbleText` highlights with (two characters, `ChatSearch.highlightRanges`), so what is drawn
    /// cannot change.
    static func rowTerm(_ term: String, in text: String) -> String {
        guard term.count >= 2, !text.isEmpty,
              !ChatSearch.highlightRanges(in: text, query: term).isEmpty else { return "" }
        return term
    }

    /// A row's shortened time, formatted once per minute stamp instead of on every rebuild of every
    /// row. Emptied when the locale, the 12/24-hour setting or the time zone changes, which are the
    /// only other inputs `formatted` has.
    private static var timeTexts: [Int: String] = [:]
    private static var timeWatch: [NSObjectProtocol] = []
    static func timeText(_ d: Date) -> String {
        if timeWatch.isEmpty {
            for name in [NSLocale.currentLocaleDidChangeNotification, .NSSystemTimeZoneDidChange] {
                timeWatch.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated { timeTexts.removeAll() }
                })
            }
        }
        let minute = Int((d.timeIntervalSince1970 / 60).rounded(.down))
        if let s = timeTexts[minute] { return s }
        let s = d.formatted(date: .omitted, time: .shortened)
        if timeTexts.count > 5000 { timeTexts.removeAll() }
        timeTexts[minute] = s
        return s
    }

    /// Can this message be drawn by the UIKit row system yet?
    ///
    /// ⛔ THIS IS THE MIGRATION'S ONE ROUTING GATE. Phase 1 owns text, jumbomoji, tombstones,
    /// replies, reactions, group chrome, chat colours, system/pin/call rows and every row
    /// decoration. Media and the cards arrive in phases 2 and 3 — until then those messages return
    /// nil here and keep the old path, so nothing is drawn wrong while the port is under way.
    ///
    /// ⚠️ A KIND THAT IS NOT LISTED MUST NOT FALL THROUGH TO "text". That mistake has already been
    /// made once on this gate: a system notice matched "plain delivered text" and rendered as a
    /// blue bubble with delivery ticks. Every unhandled kind is refused explicitly at the bottom.
    static func canRender(_ m: Message) -> Bool {
        if m.deleted { return true }                       // the tombstone capsule
        if m.isCall { return true }
        if m.isSystem { return true }
        if m.pinNotice != nil { return true }
        // ⚠️ VIEW-ONCE FIRST, before the kind tests below say yes to its photo. A view-once message
        // is a PILL, not its media — the picture must never be drawn in the list, which is the
        // whole security property. `bubble()` sends it to `.pill` for the same reason.
        if m.viewOnce { return true }
        // ⛔ PENDING MEDIA BEFORE THE KIND TESTS, and this ordering is a real bug fixed rather than
        // a tidy-up. `isImage` is true for a message that merely has `localImageData` — which is
        // exactly what an optimistic, still-uploading photo has — so with the kind tests first a
        // pending photo matched "photo" and was drawn as a finished media bubble instead of the
        // pending placeholder. The old `content` chain tested pending first for the same reason.
        if m.pendingMediaKind != nil || m.isPendingImage { return true }
        if m.isImage || m.isVideo || m.isGif { return true }
        if m.isAlbum || m.isFile { return true }
        if m.isAudio { return true }
        if m.locationCard != nil || m.contactCard != nil || m.liveCard != nil { return true }
        if m.poll != nil { return true }
        if m.isFeatureMarker { return true }               // the "update the app" notice
        // ⛔ TOTAL. Every branch above returns true and so does this one: there is no message the
        // UIKit rows cannot draw, and nothing routes to SwiftUI any more. A message with no kind
        // and no words is a data anomaly, and it draws an empty bubble — which is exactly what the
        // old `content` chain's final `else` did with it.
        //
        // ⚠️ THE LIST IS 100% UIKIT FROM HERE. This function is kept rather than deleted because it
        // is the readable statement of WHICH kinds exist, and because a future kind added to
        // `Message` should have to come here and say what it is instead of silently falling into
        // "text" — the mistake that once drew a system notice as a blue bubble with delivery ticks.
        return true
    }

    static func model(for msg: Message, at index: Int, ctx: MessageRowContext,
                      isFirstInCluster: Bool, isLastInCluster: Bool,
                      dateHeader: String?, topSpacing: CGFloat) -> MessageRowModel? {
        guard canRender(msg) else { return nil }

        let header: NoticeRow? = dateHeader.map {
            NoticeRow(text: $0, symbol: nil, style: .pill, tapTargetId: nil,
                      onWallpaper: ctx.onWallpaper, wallpaperBlur: ctx.wallpaperBlur)
        }

        let content: MessageRowModel.Content
        if let pin = msg.pinNotice {
            let who = msg.authorId == ctx.me ? "You" : ctx.nameFor(msg.authorId)
            content = .notice(NoticeRow(text: "\(who) pinned \(pin.label)", symbol: nil, style: .pill,
                                        tapTargetId: pin.messageId,
                                        onWallpaper: ctx.onWallpaper, wallpaperBlur: ctx.wallpaperBlur))
        } else if msg.isFeatureMarker, msg.contactCard == nil, msg.locationCard == nil, msg.poll == nil,
                  msg.liveCard == nil {
            content = .notice(NoticeRow(
                text: "This message was sent using a newer version of the app. Update to the latest version to view it.",
                symbol: nil, style: .unsupported, tapTargetId: nil,
                onWallpaper: ctx.onWallpaper, wallpaperBlur: ctx.wallpaperBlur))
        } else if let sm = msg.storyMention, !ctx.isGroup {
            content = .notice(storyMentionRow(msg, sm, ctx: ctx))
        } else if msg.isSystem {
            content = .notice(systemNotice(msg, ctx: ctx))
        } else if msg.isCall {
            content = .call(callRow(msg, ctx: ctx))
        } else {
            content = .bubble(bubble(msg, ctx: ctx, first: isFirstInCluster, last: isLastInCluster))
        }

        return MessageRowModel(
            id: msg.rowId,
            dateHeader: header,
            showsUnreadDivider: msg.id == ctx.firstUnreadId,
            content: content,
            topSpacing: topSpacing,
            selecting: ctx.selecting,
            wasSelecting: ctx.wasSelecting,
            selected: ctx.selectedIds.contains(msg.id),
            selectionTint: selectionTint(ctx),
            highlighted: msg.id == ctx.highlightId,
            onWallpaper: ctx.onWallpaper,
            wallpaperBlur: ctx.wallpaperBlur,
            plain: ctx.plain)
    }

    /// Does this kind lie straight on the page in a plain chat? A poll, a place, a contact, an
    /// article and a view-once or still-arriving pill are cards with buttons, so they keep a surface.
    private static func liesOnPage(_ body: BubbleBody) -> Bool {
        switch body {
        case .text, .jumbomoji, .tombstone, .media, .album, .file, .voice: return true
        case .contact, .location: return true
        case .poll, .pill, .article: return false
        }
    }

    /// A document or song bubble: never part of a run's shared corners.
    private static func isFileBody(_ body: BubbleBody) -> Bool {
        if case .file = body { return true }
        return false
    }

    private static func isArticleBody(_ body: BubbleBody) -> Bool {
        if case .article = body { return true }
        return false
    }

    /// The article card's data, from the post alone (SPEC 2.2): the card map plus the post's own
    /// photo fields for the cover. A cover is drawn only when the card says there is one AND the
    /// post carries a picture, so a card whose file is missing draws the no-cover look, never a
    /// grey box.
    private static func articleBody(_ msg: Message, _ card: ArticleCard,
                                    ctx: MessageRowContext) -> BubbleBody.ArticleCardBody {
        let url = msg.imageUrl.flatMap { $0.isEmpty ? nil : $0 }
        let hasCover = card.hasCover && url != nil
        return BubbleBody.ArticleCardBody(
            cid: ctx.cid, aid: msg.id, card: card,
            coverUrl: hasCover ? url : nil,
            coverEnc: hasCover ? msg.enc : nil,
            coverBlurhash: hasCover ? msg.blurhash : nil,
            coverWidth: hasCover ? msg.width : nil,
            coverHeight: hasCover ? msg.height : nil,
            accentSeed: ctx.channelTitle.isEmpty ? ctx.cid : ctx.channelTitle,
            edited: msg.edited || card.editedAt != nil)
    }

    /// A text message whose quote is of an ARTICLE post (2026-12-01, SPEC 11.7), drawn as the
    /// article; nil for any other quote.
    private static func articleQuoteBody(_ msg: Message, qid: String, text: String,
                                         ctx: MessageRowContext) -> BubbleBody? {
        guard !qid.isEmpty else { return nil }
        if ctx.quoteFixed == nil { QuoteStore.shared.noteHost(qid, cid: ctx.cid, mid: msg.id) }
        guard let c = shownQuote(qid, snap: msg.quoteSnap, fixed: ctx.quoteFixed), c.state == .ok,
              ArticleQuoteLines.parse(c.text, mid: c.mid) != nil else { return nil }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // F1: a forward is the link alone (`ChatService.forwardArticle`); the whole bubble is the
        // card, the accent "Forwarded from <channel>" line above it.
        let linkAlone = words.isEmpty || (hasPostLink(words) && !words.contains(where: { $0.isWhitespace }))
        if msg.forwarded, linkAlone, let a = ArticleQuotes.body(c, host: .forwarded) {
            return .article(a)
        }
        var card = quoteBody(qid, cid: ctx.cid, mid: msg.id, snap: msg.quoteSnap, fixed: ctx.quoteFixed,
                             verifiedFor: ctx.channelVerifiedFor)
        // These draw the full card or the quote box, never the compact card `quoteBody` set up.
        card.articleCompact = false
        var shown = text
        var bold: [NSRange] = text == msg.text ? msg.boldRanges : []
        var links: [TextLink] = text == msg.text ? msg.textLinks : []
        if let q = ArticleQuotes.sentence(in: text), var a = ArticleQuotes.body(c, host: .linked) {
            // "Quote in chat": the sentence in the white box, my words under it.
            a.quoted = q.sentence
            card.quotedArticle = a
            card.articleSentence = q.sentence
            shown = q.words
            bold = []
            links = []
        } else if hasPostLink(text), let a = ArticleQuotes.body(c, host: .linked) {
            // L1: the link stays as words, the full card under it.
            card.postLink = true
            card.quotedArticle = a
        } else if let a = ArticleQuotes.body(c, host: .quoted) {
            // A channel quote (SPEC 11.7 FINAL): my words first, then the full card inside the
            // quote card, with or without words.
            card.quotedArticle = a
        } else {
            return nil
        }
        return .text(BubbleBody.TextBody(
            text: shown,
            searchTerm: rowTerm(ctx.searchTerm, in: shown),
            mentionTokens: msg.mentions.map { "@\(ctx.nameFor($0))" },
            linkPreview: card,
            bold: bold,
            links: links,
            tags: true))
    }

    // ── The bubble ──

    private static func bubble(_ msg: Message, ctx: MessageRowContext,
                               first: Bool, last: Bool) -> BubbleRow {
        // In a channel nobody's post is "mine" on screen; `authored` still drives its sending state.
        let authored = msg.authorId == ctx.me
        let isMe = authored && !ctx.isChannel
        // A plain chat (owner 2026-12-25): theirs has no bubble, mine keeps one in a soft tint.
        let plain = ctx.plain && !isMe, soft = ctx.plain && isMe
        let text = msg.safeText
        // Custom emoji in the words (owner 2026-11-28): 1 to 3 of them and nothing else = jumbo, drawn
        // big without a bubble like jumbomoji. Any other mix stays a text bubble, drawn inline there.
        let ownLinks = text == msg.text ? msg.textLinks : []
        let hasCustomEmoji = !msg.deleted && ownLinks.contains { CustomEmojiText.isMarker($0.url) }
        let customJumbo = hasCustomEmoji ? CustomEmojiText.jumbo(text, links: ownLinks) : nil
        var jumboEmoji: [TextLink] = []

        let body: BubbleBody
        if msg.deleted {
            // 2026-09-24 feature-audit: an admin's delete of my message is not "You deleted".
            // A channel article's tombstone has its own words (owner mockup 2026-12-01, S2).
            body = .tombstone(msg.wasArticle == true ? "This article was removed."
                              : isMe && msg.deletedBy == nil ? "You deleted this message" : "This message was deleted")
        } else if msg.viewOnce {
            body = .pill(viewOncePill(msg, ctx: ctx, isMe: isMe))
        // ⛔ A CHANNEL ARTICLE (owner 2026-12-01, SPEC 2.2 draw order): after the tombstone, BEFORE
        // the photo branch. The card post is also `type: "image"` with the cover as its photo, so the
        // photo test below would otherwise draw it as a captioned picture of the old-app text.
        } else if let card = msg.article, ctx.isChannel {
            body = .article(articleBody(msg, card, ctx: ctx))
        // ⛔ A STICKER HAS NO BUBBLE — owner 2026-10-17. The media box with no fill and no corners,
        // the art aspect-fit in about 160pt, the time on its own capsule like a bare photo.
        } else if let s = msg.sticker {
            body = .media(stickerBody(msg, s, ctx: ctx))
        // ⛔ A VOICE NOTE IS NEVER A PLACEHOLDER PILL. `ChatService.sendAudio` writes the duration
        // and the true waveform into the document BEFORE the first byte is uploaded, and says why:
        // "the recipient can be shown a REAL voice bubble immediately". The generic pending branch
        // below was overriding that and drawing a text-shaped bubble with a spinner and the words
        // "Voice message" — his screenshot, 2026-08-26: "when it is loading don't change the whole
        // voice bubble". A photo has nothing to draw before its bytes arrive; a voice note has
        // everything except the URL, which is needed only to press play.
        // ⛔ AND A PHOTO IS NEVER A PLACEHOLDER PILL EITHER — his screenshot, 2026-08-27: sending or
        // forwarding a picture draws a bubble with a spinner and the word "Photo" where the picture
        // should be. The SwiftUI copy of this row has always excluded it (`pendingKind != "image"`)
        // and this builder never got that exclusion, so the two halves of the app disagreed and the
        // UIKit list is the one on screen.
        //
        // ⚠️ A FORWARD IS WHY IT SHOWS UP AT ALL. `pendingMediaKind` is nil whenever local bytes are
        // present, which keeps an ordinary send out of it — the sender's own copy is the better
        // picture. A forward has no local bytes: nothing was picked from the library, it is a
        // re-send of something already on the server. So the sender lands here too, and unlike a
        // video or a document a photo HAS something to draw meanwhile — the blurhash and thumbnail
        // carried over from the original, at the real aspect ratio, which is exactly what
        // `isPendingImage` was written for.
        // ⛔ AND NOR IS A VIDEO — owner, 2026-09-26, a screenshot of a spinner and the word "Video"
        // where the clip should be. `announceVideo` writes the poster, duration and pixel size
        // BEFORE the transcode, so there is always a real bubble to draw; the ring on it says the
        // clip is still coming.
        } else if let pending = msg.pendingMediaKind, pending != "audio", pending != "image",
                  pending != "video" {
            // Still being prepared: a spinner and a word. The real bubble arrives when the write
            // lands, carrying the poster and the dimensions the placeholder cannot know.
            body = .pill(BubbleBody.PillBody(
                symbol: "arrow.up.circle", label: pendingLabel(pending),
                // Not forever (owner 2026-11-19, a document that spun for good): a sender that
                // never finished leaves `uploading` set, and past `uploadingLive`'s 30 minutes the
                // spinner stops, the same rule the photo ring keeps.
                spent: false, opens: false, busy: msg.uploadingLive))
        // `isImage` needs a URL or local bytes, so a pending photo is not `isImage` yet and has to be
        // named here as well — the same footnote the voice branch below carries, for the same reason.
        } else if msg.isImage || msg.isVideo || msg.isGif || msg.isPendingImage
                    || msg.pendingMediaKind == "video" {
            var m = mediaBody(msg, ctx: ctx)
            // A photo or video that quotes a channel post carries the card (owner 2026-11-07).
            // Sent with the quote's text hidden (2026-11-21): the card, without the post's words.
            // A GIF carries it the same way (2026-11-21, a GIF sent while quoting).
            if m.kind == .photo || m.kind == .video || m.kind == .gif { m.quoteCard = msg.quoteId.map { quoteBody($0, cid: ctx.cid, mid: msg.id, snap: msg.quoteSnap, fixed: ctx.quoteFixed, hideText: msg.quoteMediaOnly == true, verifiedFor: ctx.channelVerifiedFor) } }
            body = .media(m)
        } else if msg.isAlbum {
            var a = albumBody(msg, ctx: ctx)
            a.quoteCard = msg.quoteId.map { quoteBody($0, cid: ctx.cid, mid: msg.id, snap: msg.quoteSnap, fixed: ctx.quoteFixed, hideText: msg.quoteMediaOnly == true, verifiedFor: ctx.channelVerifiedFor) }
            body = .album(a)
        } else if msg.isFile {
            body = .file(fileBody(msg, isMe: isMe, ctx: ctx))
        } else if let live = msg.liveCard {
            // LIVE LOCATION (2026-11-13): the same map card, its line says how long it runs; the
            // live page (tap) follows where the person is now.
            // Our own words (owner 2026-11-13): "Live · 52 min left", "Live · ended 5:31 AM".
            let doc = ctx.liveDocs[msg.authorId]
            let over = !LiveDocState.running(card: live.until, doc: doc, now: ctx.liveNow)
            let endedAt = (doc?.ended == true ? doc?.at : nil).map { min($0, live.until) } ?? live.until
            body = .location(BubbleBody.LocationBody(
                lat: live.lat, lon: live.lon,
                label: over ? "Live · ended \(endedAt.formatted(date: .omitted, time: .shortened))"
                            : "Live · \(LiveDocState.left(until: live.until, now: ctx.liveNow))",
                action: over ? nil : (msg.authorId == ctx.me ? "Stop" : "Open Live Map"),
                live: !over,
                photo: ctx.avatarFor(msg.authorId)))
        } else if let loc = msg.locationCard {
            body = .location(BubbleBody.LocationBody(
                lat: loc.lat, lon: loc.lon,
                // A share with no label says "Location", as it always did. The COORDINATES are
                // deliberately not on the face of it: the map replaced them, and a coordinate is
                // the one thing about a place that tells you nothing.
                label: (loc.label?.isEmpty == false ? loc.label! : "Location")))
        // ⚠️ `isAudio` REQUIRES A URL OR LOCAL BYTES, so an uploading note is not `isAudio` yet —
        // it has to be named here as well, or it falls through to a plain text bubble.
        } else if msg.isAudio || msg.pendingMediaKind == "audio" {
            body = .voice(voiceBody(msg, ctx: ctx))
        } else if let poll = msg.poll {
            body = .poll(BubbleBody.PollBody(
                pollId: poll.id, messageId: msg.id, question: poll.question,
                options: poll.options, multiple: poll.multiple,
                correct: poll.correct, endsAt: poll.endsAt, closed: msg.pollClosed,
                // A channel never shows who voted (2026-10-29, S4): no faces on its poll bubble.
                hideVoters: poll.hideVoters || ctx.isChannel,
                inChannel: ctx.isChannel, images: poll.images))
        } else if let card = msg.contactCard {
            body = .contact(BubbleBody.ContactBody(
                uid: card.uid, name: card.name, photo: card.photo,
                // No button for my own card, and none for the person I am already talking to —
                // there is no chat to open, and a button that does nothing is worse than none.
                canMessage: card.uid != ctx.me && ChatService.convId(ctx.me, card.uid) != ctx.cid))
        // A QUOTE SENT WITH ITS TEXT HIDDEN (2026-11-21, `quote.mediaOnly`): my words, and the
        // quoted post's picture, video poster or album as this bubble's own media, the channel named
        // on a chip. A post that is not there for this reader (deleted, private) or has no picture
        // draws the quote card below instead, and for a hidden-text quote that card never carries
        // the post's words (`quoteBody(hideText:)`, 2026-11-21 audit).
        } else if msg.quoteMediaOnly == true, let qid = msg.quoteId,
                  let quoted = mediaOnlyBody(msg, qid: qid, ctx: ctx) {
            body = quoted
        // ⛔ AN ARTICLE OUTSIDE ITS CHANNEL (owner 2026-12-01, SPEC 11.7): forwarded (the whole
        // bubble is the card), a pasted post link (the card under the link), a quoted sentence (the
        // white box over my words), a channel quote (my words, then the card in the quote card).
        } else if msg.quoteMediaOnly != true, let qid = msg.quoteId,
                  let quoted = articleQuoteBody(msg, qid: qid, text: text, ctx: ctx) {
            body = quoted
        } else if (hasCustomEmoji ? customJumbo != nil : text.jumbomojiCount > 0),
                  msg.linkPreview == nil, msg.quoteId == nil,
                  msg.replyTo == nil || msg.replyTo?.isStatus == true {
            jumboEmoji = customJumbo ?? []
            // Borderless applies only to a message with nothing else in the box: an emoji-only
            // REPLY keeps its bubble, because the quote shares that box with it, and so does one
            // carrying a link card.
            //
            // ⚠️ EXCEPT A STORY REPLY, which is the owner's own ruling. Its card is drawn ABOVE the
            // bubble, never inside it, so nothing shares the box and there is no reason to draw one
            // — an emoji story reply looks like an emoji message with a card on top.
            body = .jumbomoji(text)
        } else {
            body = .text(BubbleBody.TextBody(
                text: text,
                searchTerm: rowTerm(ctx.searchTerm, in: text),
                mentionTokens: msg.mentions.map { "@\(ctx.nameFor($0))" },
                // Only what TRAVELLED with the message renders — there is no viewer-side fetch, so
                // an older message without an embedded preview stays a plain link.
                // A call link takes the call card whatever preview travelled with it: the web page
                // behind the link knows nothing about the call, and older messages carry none.
                // A quoted channel post takes the card's place (owner 2026-11-06, `quoteBody`).
                // A post sent as its link (owner 2026-11-13, "B"): the same quote data, the link card.
                linkPreview: msg.quoteId.map { qid -> BubbleBody.LinkPreview in
                    var card = quoteBody(qid, cid: ctx.cid, mid: msg.id, snap: msg.quoteSnap, fixed: ctx.quoteFixed,
                                         hideText: msg.quoteMediaOnly == true, verifiedFor: ctx.channelVerifiedFor)
                    card.postLink = Self.hasPostLink(text)
                    return card
                } ?? callLinkPreview(text) ?? msg.linkPreview.map(linkPreviewBody),
                bold: text == msg.text ? msg.boldRanges : [],
                links: text == msg.text ? msg.textLinks : [],
                tags: true))
        }

        // MY fill is the chat colour if one is set, else the default blue — a colour is a colour and
        // a wallpaper does not change that. THEIRS is whatever `Theme.receivedSurface` decides, the
        // same call the old bubbles made, so a chat cannot draw two different incoming surfaces
        // depending on which route a message took.
        //
        // A tombstone takes this same fill: the owner reversed the neutral placeholder deliberately
        // ("always use same color like other bubble, if i change color change it"). What keeps it
        // quieter than the message it replaced is that it is a CAPSULE and carries no time and no
        // tick — not a different colour.
        // A bubble style the sender chose (owner 2026-11-06, `BubbleStyles`): its fill and its own
        // text colour, on their side and mine alike. Unknown ids and deleted messages draw as before.
        // Text bubbles only (5-angle check): poll, location and contact cards draw their own white
        // details for my side, which a pastel would swallow.
        // Never in a channel or the official chat, nor in a group whose admins turned styles off
        // (owner 2026-11-07, SPEC section 5): the `bs` stays on the message, only the drawing is skipped.
        let bubbleStyle: BubbleStyle? = {
            // ⛔ 1:1 CHATS ONLY (owner 2026-11-10: "bubble style is only chat user, not groups and
            // channels; groups just use Bubble Color"). A group draws its plain / Bubble Color fill.
            // Nor in a plain chat (2026-12-25): theirs has no bubble to style, mine is the soft tint.
            guard !msg.deleted, !ctx.isChannel, !ctx.isGroup, !ctx.stylesOff, !ctx.plain, case .text = body else { return nil }
            // A free style the message carries wins (the sender chose it for that message); the
            // author's Plus style (owner 2026-11-19, from their profile) draws the rest.
            return BubbleStyles.find(msg.bubbleStyle) ?? ctx.plusStyleFor(msg.authorId)
        }()
        // ⛔ EVERY STYLED BUBBLE WEARS ITS PICTURE (owner 2026-11-07, replacing SPEC section 3's
        // last-of-run rule): with last-only, sending a new message took the art off the one before,
        // which read as the old style being erased. Colour styles' decorations stay last-of-run.
        let picture: PictureStyle? = bubbleStyle?.picture
        // A poll card is SOLID, never the wallpaper blur (owner 2026-11-14, colour option 1: the
        // blurred wallpaper under the see-through option rows made them muddy).
        let pollCardSolid: Bool = { if case .poll = body { return AppFeatures.pollCard }; return false }()
        let fill: BubbleFill = bubbleStyle.map { s -> BubbleFill in
            let look = s.look(ctx.dark)
            // Soft Glass with no wallpaper behind: a blur of the plain page is nearly invisible,
            // so it takes its own soft colour there.
            if look.glass && !ctx.onWallpaper { return .solid(look.fill.first ?? 0xF2F2F7) }
            return BubbleStyles.fill(look)
        } ?? (plain ? (liesOnPage(body) ? .clear : .solid(PlainMetrics.page(dark: ctx.dark)))
              : isMe ? myFill(ctx) : pollCardSolid ? .received : receivedFill(ctx))

        let tick: BubbleTicks.Kind
        if ctx.isChannel, authored, !msg.deleted, msg.sendState == .sending {
            tick = .sending   // my post on its way; a sent post shows no tick (it has no reader)
        } else if !isMe || msg.deleted {
            tick = .none
        } else {
            switch msg.sendState {
            case .sending: tick = .sending
            case .failed: tick = .failed
            case nil where ctx.editPendingIds.contains(msg.id):
                tick = .sending   // 2026-09-24 feature-audit: an edit still waiting for the server
            case nil where msg.held:
                tick = .sent      // held by their block: never delivered, not even after an unblock
            case nil:
                // A blocked contact's lastRead is ignored, matching what the old path passed in as
                // `otherLastRead` — or a blocked chat shows ✓✓ on one row class and ✓ on another.
                let sentMs = msg.createdAt.timeIntervalSince1970 * 1000
                let read = !ctx.iBlocked && ctx.otherLastReadMillis >= sentMs
                // 2026-09-25: one tick = on the server, two faded = on their phone, two solid = read.
                let delivered = !ctx.iBlocked && ctx.otherDeliveredMillis >= sentMs
                tick = read ? .read : (delivered ? .delivered : .sent)
            }
        }

        // ⛔ NO NAME ON BARE MEDIA (owner 2026-10-18, build 973: "a picture in a group gets a band
        // with the name; no name on a sticker, gif or photo, like the reference"). A photo, video,
        // gif, album or sticker with no caption, quote or Forwarded line is drawn as in a 1:1 chat;
        // the avatar beside the run still says who sent it. With words on it, the name stays.
        let bareMedia: Bool = {
            guard msg.replyTo == nil, !msg.forwarded, !msg.deleted else { return false }
            switch body {
            case .media(let m): return m.caption == nil && m.quoteCard == nil
            case .album(let a): return a.caption == nil && a.quoteCard == nil
            default: return false
            }
        }()
        let mediaBody: Bool = {
            switch body {
            case .media, .album: return true
            default: return false
            }
        }()
        var sender: SenderChrome?
        if ctx.isGroup, !isMe, !ctx.isChannel {
            sender = SenderChrome(
                uid: msg.authorId,
                name: ctx.nameFor(msg.authorId),
                colorSeed: msg.authorId,
                // Plain (2026-12-25): name and photo head the run together, over a picture too.
                showsName: first && (plain || !bareMedia),
                showsAvatar: plain ? first : last,
                startsRun: first,
                avatarUrl: ctx.avatarFor(msg.authorId),
                verified: VerificationIndex.of(msg.authorId)?.showsBadge == true,
                role: ctx.roleFor(msg.authorId),
                roleColor: ctx.roleColorFor(msg.authorId),
                endsRun: last)
        } else if plain, !ctx.isChannel {
            // A one-to-one chat: with no bubble, the photo and the name say whose words these are.
            sender = SenderChrome(
                uid: msg.authorId, name: ctx.nameFor(msg.authorId), colorSeed: msg.authorId,
                showsName: first, showsAvatar: first, startsRun: first,
                avatarUrl: ctx.avatarFor(msg.authorId),
                verified: VerificationIndex.of(msg.authorId)?.showsBadge == true,
                endsRun: last)
        } else if ctx.isChannel, let names = collabNames(msg, ctx: ctx), plain || !mediaBody {
            // ⛔ A COLLAB POST NAMES BOTH CHANNELS (owner 2026-12-19): "Kasim & Tech Daily" on top,
            // the original's channel first, the same words in both channels. Not over a picture
            // (owner 2026-11-07): a photo post says it in its signature line instead.
            sender = SenderChrome(
                uid: ctx.cid, name: names, colorSeed: ctx.cid,
                showsName: true, showsAvatar: false, startsRun: true,
                avatarUrl: nil, verified: false, nameOnly: true)
        } else if ctx.isChannel, !ctx.channelTitle.isEmpty,
                  plain || (msg.quoteId != nil && !msg.deleted && !mediaBody) {
            // In a plain channel every post is headed by its name, views and time (2026-12-25).
            // Not over a picture, video or album (owner 2026-11-07: the name sat in a band above the photo).
            // ⛔ A QUOTE POST SAYS WHOSE IT IS (owner 2026-11-07, "show my channel name in quote
            // posts"): the channel's name at the top of the bubble, over its words and the quoted
            // card, so the card's own channel name is not read as the poster. Quote posts only.
            sender = SenderChrome(
                uid: ctx.cid, name: ctx.channelTitle, colorSeed: ctx.cid,
                showsName: true, showsAvatar: false, startsRun: true,
                avatarUrl: nil, verified: ctx.channelVerified, nameOnly: true)
        }

        var storyReply: StoryReplyChrome?
        if let reply = msg.replyTo, reply.isStatus, !msg.deleted {
            let live = ctx.storyIsLive(reply.id, reply.authorId)
            let mine = reply.authorId == ctx.me
            storyReply = StoryReplyChrome(
                storyId: reply.id, authorId: reply.authorId,
                caption: isMe ? (mine ? "You replied to your story" : "You replied to their story")
                              : (mine ? "\(ctx.nameFor(msg.authorId)) replied to your story"
                                      : "\(ctx.nameFor(msg.authorId)) replied to their story"),
                thumbUrl: reply.storyThumbUrl,
                anchorKey: "storyreply-\(msg.id)",
                unavailable: !live,
                opens: live,
                isReaction: reply.isReaction == true)
        }

        var quote: QuoteChrome?
        if let reply = msg.replyTo, !reply.isStatus, !msg.deleted {
            let original = ctx.resolveOriginal(reply.id)
            let blocked = ctx.quoteHiddenByBlock(reply.id)
            // Deleted for everyone, seen or not in the list (audit H5): the words it carries are a
            // copy of the deleted message, so they are not drawn.
            let gone = ctx.quoteDeleted(reply.id)
            let oldSeal = ctx.quoteBeforeThisDevice(reply.id)
            quote = QuoteChrome(
                targetId: reply.id,
                authorLine: reply.authorId == ctx.me ? "You" : ctx.nameFor(reply.authorId),
                snippet: blocked ? "Not available"
                    : (gone ? "This message was deleted"
                        : (oldSeal ? "Original message not available" : replyLabel(reply: reply, original: original))),
                thumb: blocked || gone || oldSeal ? .none : replyThumb(original, ctx: ctx),
                isStatus: false,
                authorUid: reply.authorId,
                authorPhoto: ctx.avatarFor(reply.authorId))
        }

        // A tombstone is a placeholder, never a reactable message. Empty here is STRUCTURAL: every
        // badge, overhang and tap surface derives from this one value, so a deleted row cannot
        // render or respond to reactions no matter what the data still says.
        let reactions: [ReactionChip] = (msg.deleted || msg.isStoryReaction) ? [] : reactionChips(msg, ctx: ctx)

        return BubbleRow(
            isMe: isMe,
            body: body,
            fill: fill,
            // A picture-styled bubble stands alone (owner 2026-11-07): no run corners, its own shape
            // while the picture decodes: the picture's own corner radius, so it never flashes square.
            // ⛔ A FILE STANDS ALONE TOO (owner 2026-11-21): a document or song sent after a photo
            // took the photo's run corners (one small corner where they meet), so the two looked
            // glued together. A file bubble always wears its own four round corners.
            // Plain (2026-12-25): no bubble to join to the next one, so every corner is a full one.
            radii: picture.map { BubbleRadii.uniform($0.cornerRadius) }
                ?? (plain || isFileBody(body) ? BubbleRadii.uniform(BubbleMetrics.bigCorner) : BubbleRadii.cluster(isMe: isMe, first: first, last: last)),
            // ⛔ CLAMPED TO NOW. A pending message carries THIS phone's clock while everything it is
            // compared against carries the server's, and the repository maintains a whole clock-offset
            // median because the two disagree. Ordering already corrects for it; display did not.
            //
            // Clock eight minutes fast at 23:55: your own bubble read "12:03 AM", a "Today" separator
            // was inserted above it for tomorrow, and a second later the server echo dropped the time
            // back to "11:55 PM" and the separator vanished. Away from midnight it was still an
            // eight-minute jump on every send.
            //
            // Theirs applies `clampBeforeNow` on every display path for exactly this — a timestamp in
            // the future is never a fact about a message, it is a fact about the clock.
            meta: MetaChrome(timeText: timeText(ctx.clampTimeToNow ? min(msg.createdAt, Date()) : msg.createdAt),
                             edited: msg.edited && !msg.deleted,
                             // ⛔ MY OWN POST SHOWS 1 THE MOMENT IT LANDS (owner 2026-10-30: "it counts
                             // now but a bit behind other apps"). The server counts the author's view
                             // as the post is created (onNewMessage), so 1 is already true; waiting for
                             // the server's write only made it appear late.
                             // Not while it is still on its way (offline): the clock says so, and
                             // a "1" beside it read as posted (Android check, 2026-11-06).
                             // ⛔ FROM THE FIRST FRAME (owner 2026-11-10: the eye and its count
                             // arrived after the post was sent, a late pop). My own post shows its
                             // 1 while it goes out too; the spinning clock beside it still says it
                             // is on its way. A failed send shows none.
                             views: ctx.isChannel && !ctx.notPostedYet && !msg.deleted && msg.sendState != .failed
                                 ? (msg.authorId == ctx.me ? max(msg.views, 1) : msg.views) : nil,
                             signature: collabSignature(msg, ctx: ctx, media: mediaBody && !plain)
                                 ?? (ctx.isChannel && ctx.signPosts && !msg.deleted ? ctx.nameFor(msg.authorId) : nil),
                             // A group message's replies (owner 2026-12-01): the arrow and count.
                             replies: replyCountShown(msg, ctx: ctx),
                             tick: tick,
                             bornAt: msg.createdAt,
                             // A tombstone is already gone; putting a countdown on one would be
                             // promising to remove something that has been removed.
                             expiresAt: msg.deleted ? nil : (msg.expiresAt ?? provisionalExpiry(msg, ctx: ctx))),
            sender: sender,
            quote: quote,
            storyReply: storyReply,
            forwarded: msg.forwarded && !msg.deleted,
            forwardFrom: msg.forwarded && !msg.deleted ? msg.forwardSource?.title : nil,
            forwardPhoto: msg.forwarded && !msg.deleted ? msg.forwardSource?.photo : nil,
            forwardIsChannel: msg.forwardSource?.isChannel ?? false,
            forwardCid: msg.forwardSource?.cid,
            reactions: reactions,
            showsFailedBadge: authored && msg.sendState == .failed,
            // Theirs only, and only on a wallpaper — the reference guards it `hasWallpaper,
            // isIncoming`, and an outgoing bubble never wears one.
            rim: (!isMe && ctx.onWallpaper) || (plain && !liesOnPage(body)) || bubbleStyle?.look(ctx.dark).glass == true,
            // A story react-bar emoji can be swiped to reply too (owner 2026-11-08); it still takes
            // no long press and no reaction of its own.
            canSwipeToReply: msg.sendState == nil && !msg.deleted,
            // Media whose single tap opens something. Deliberately NOT gifs: a gif plays where it
            // sits and opens nothing, so there is no tap for the recogniser to hold up — which is
            // why it keeps the double-tap shortcut and the others give it away.
            opensOnTap: msg.isImage || msg.isVideo || msg.isAlbum || msg.isFile || isArticleBody(body),
            // An article card opens on touch-up and never waits for a second tap (SPEC 4.4.1, R45):
            // its reactions come from the bar and the long press.
            canDoubleTapReact: msg.sendState == nil && !msg.deleted && !msg.isStoryReaction && !isArticleBody(body),
            textHex: soft ? SoftTint.ink(dark: ctx.dark) : bubbleStyle.map { $0.look(ctx.dark).text },
            // Decorations: the sender chose them, this is a text bubble, and it is the LAST of its run.
            decor: {
                // Not on a failed send (the red retry mark sits there), and not over a group's avatar.
                guard let s = bubbleStyle, s.picture == nil, msg.bubbleDecor, last, case .text = body, msg.sendState != .failed else { return [] }
                return BubbleDecorSets.placed(styleId: s.id, isMe: isMe, dark: ctx.dark, first: first,
                                              besideAvatar: !isMe && ctx.isGroup && !ctx.isChannel)
            }(),
            picture: picture?.id,
            pictureRim: picture?.lightText == true && ctx.dark,
            wide: ctx.isChannel && !msg.deleted,
            shareable: ctx.isChannel && !ctx.notPostedYet && !msg.deleted && !ctx.noForwarding,
            quoteBar: postBar(msg, ctx: ctx),
            customEmoji: jumboEmoji,
            ink: {
                guard msg.fx == SendEffect.ink.rawValue, !msg.deleted, case .text = body else { return false }
                return true
            }(),
            plain: plain,
            soft: soft)
    }

    /// ⛔ "REPLIES · QUOTES" UNDER A CHANNEL POST (owner 2026-11-06). Shown once the post is out, when
    /// it can take replies or has been quoted. Replies off (the channel's or the post's) leaves only
    /// the quotes; neither leaves no bar.
    private static func postBar(_ msg: Message, ctx: MessageRowContext) -> QuoteBarChrome? {
        // ⛔ FROM THE FIRST FRAME (owner 2026-11-10: the post sent small, then "popped" bigger when
        // the Reply bar arrived with the server's answer). A post still sending wears its bar
        // already; only a FAILED send goes without (its retry mark sits there).
        guard ctx.isChannel, !ctx.notPostedYet, !msg.deleted, msg.sendState != .failed else { return nil }
        // Off hides the Reply part entirely (owner 2026-11-07: "in post don't show Reply"); the bar
        // stays only for quotes.
        let showReplies = !msg.repliesOff(channelDefault: ctx.repliesOff)
        let quotes = ctx.quotesOff ? 0 : msg.quoteCount
        guard showReplies || quotes > 0 else { return nil }
        return QuoteBarChrome(count: quotes, faces: quotes > 0 ? msg.quoteFaces : [],
                              replies: showReplies ? msg.replyCount : nil,
                              replyFaces: showReplies && msg.replyCount > 0 ? msg.replyFaces : [])
    }

    /// The reply count a group message's footer draws, or nil for none (owner 2026-12-01). Groups
    /// only, not inside the replies screen, not on a deleted, failed or still-sending message.
    private static func replyCountShown(_ m: Message, ctx: MessageRowContext) -> Int? {
        guard ctx.isGroup, !ctx.isChannel, !ctx.inReplyThread, !m.deleted, !m.isSystem,
              m.sendState == nil else { return nil }
        let n = ctx.replyCount(m)
        return n > 0 ? n : nil
    }

    /// ⛔ THE TIMER ICON FROM THE FIRST FRAME — owner, 2026-09-29: messages sent right after the
    /// timer was set showed no icon, or grew one later and shifted. `expiresAt` is the server's
    /// (`onNewMessage` stamps it after the message lands), so my own bubble had no icon while
    /// sending, and gained one when the stamp came back. The reference app carries the timer on
    /// the message from the moment it is written. Here: a message the server has not stamped yet,
    /// written after the notice that turned the current timer on, draws with the time it will get.
    /// Drawing only; hiding still waits for the real stamp (`ThreadRepository`).
    private static func provisionalExpiry(_ m: Message, ctx: MessageRowContext) -> Date? {
        guard let t = ctx.timer, t.seconds > 0 else { return nil }
        // Notice out of the loaded window: only messages still in flight or just sent can be new.
        let since = t.since ?? Date().addingTimeInterval(-120)
        guard m.createdAt >= since else { return nil }
        return m.createdAt.addingTimeInterval(TimeInterval(t.seconds))
    }

    private static func mediaBody(_ m: Message, ctx: MessageRowContext) -> BubbleBody.MediaBody {
        let kind: BubbleBody.MediaBody.Kind = m.isGif ? .gif : (m.isVideo ? .video : .photo)
        let caption = m.text.isEmpty ? nil : BubbleBody.TextBody(
            text: m.text, searchTerm: rowTerm(ctx.searchTerm, in: m.text),
            mentionTokens: m.mentions.map { "@\(ctx.nameFor($0))" }, bold: m.boldRanges, links: m.textLinks,
            tags: true)
        let duration: String? = {
            guard kind == .video, let d = MediaDuration.clean(m.duration), d > 0 else { return nil }
            let s = Int(d)
            return String(format: "%d:%02d", s / 60, s % 60)
        }()
        var body = BubbleBody.MediaBody(
            kind: kind,
            url: m.imageUrl,
            enc: m.enc,
            posterUrl: m.thumbUrl,
            posterEnc: m.thumbEnc,
            localData: m.localImageData,
            blurhash: m.blurhash,
            inlineThumbBase64: m.thumb,
            thumbCacheId: m.rowId,
            // The MESSAGE id, not the row id — see MediaBody.flightKey.
            flightKey: MediaOpenRects.key(.chat, m.id),
            pixelWidth: m.width,
            pixelHeight: m.height,
            durationText: duration,
            caption: caption,
            uploading: m.sendState == .sending || m.uploadingLive || m.mediaEditUploading,
            sendFailed: m.sendState == .failed,
            clientId: m.clientId,
            cancellable: m.authorId == ctx.me && m.sendState == .sending,
            // A gif is a public url with nothing to hold back; a photo goes through the
            // auto-download policy, which may keep it behind a tap.
            gated: kind == .photo,
            videoUrl: kind == .video ? m.videoUrl : nil,
            messageId: m.id,
            authorId: m.authorId)
        // A Scratch Card photo (owner 2026-11-29) wears its cover: mine always, a received one until
        // it is revealed on this phone.
        if kind == .photo, ScratchCard.showsCover(m, cid: ctx.cid, me: ctx.me) {
            body.scratchCover = m.scratch
            body.scratchLocked = m.authorId != ctx.me
        }
        return body
    }

    /// 2026-10-17 chat stickers. The art is drawn by `RowStickerView`: a built-in one from this
    /// phone's pack (the public `imageUrl` copy only when the pack lacks it), one I made through the
    /// photo decrypt path. No caption, no gate (a sticker is small and is the whole message).
    private static func stickerBody(_ m: Message, _ s: Sticker, ctx: MessageRowContext) -> BubbleBody.MediaBody {
        BubbleBody.MediaBody(
            kind: .sticker,
            url: m.imageUrl,
            enc: m.enc,
            posterUrl: nil,
            posterEnc: nil,
            localData: m.localImageData,
            blurhash: nil,
            inlineThumbBase64: nil,
            thumbCacheId: m.rowId,
            flightKey: MediaOpenRects.key(.chat, m.id),
            pixelWidth: m.width ?? 512,
            pixelHeight: m.height ?? 512,
            durationText: nil,
            caption: nil,
            uploading: m.sendState == .sending && s.source == .mine,
            sendFailed: m.sendState == .failed,
            clientId: m.clientId,
            cancellable: false,
            gated: false,
            messageId: m.id,
            authorId: m.authorId,
            sticker: s,
            stickerMessage: videoStickerMessage(m, s))
    }

    /// 2026-12-01 video stickers (SPEC 7.4): what the bubble's `VideoStickerView` needs, and nothing
    /// that changes while the row is on screen. Every field is copied from `m` (createdAt too), so two
    /// builds of the same row are equal and the player is never reset by a reaction or a tick.
    private static func videoStickerMessage(_ m: Message, _ s: Sticker) -> Message? {
        guard let wire = m.stickerWire, wire.isVideo else { return nil }
        var v = Message(localSticker: s, png: nil, width: m.width ?? 512, height: m.height ?? 512,
                        authorId: m.authorId, clientId: m.id, sendState: .sending)
        v.sendState = nil
        v.clientId = m.clientId
        v.createdAt = m.createdAt
        v.imageUrl = m.imageUrl
        v.enc = m.enc
        v.stickerPack = m.stickerPack
        v.stickerId = m.stickerId
        v.stickerEmoji = m.stickerEmoji
        v.stickerAnimated = m.stickerAnimated
        v.stickerWire = wire
        return v
    }

    private static func albumBody(_ m: Message, ctx: MessageRowContext) -> BubbleBody.AlbumBody {
        // An optimistic album has only `localAlbum`; a receiver's has only `albumSizes` until the
        // tiles land. Hidden-for-me tiles are dropped, but never while the album is still
        // optimistic — nothing can have been hidden yet.
        let optimistic = !m.localAlbum.isEmpty
        let count = optimistic ? m.localAlbum.count : m.album.count
        var visible: [Int] = optimistic
            ? Array(0..<count)
            : (0..<count).filter { !HiddenMessages.isHidden("\(m.id)-\($0)") }
        // ⛔ AN X'd TILE LEAVES AT ONCE — owner, 2026-09-29: "send several, cancel one, it stays until
        // the others finish uploading". The send loop already skips it; the tile only dimmed. Its
        // KEY keeps the original index (`i` below), so every other tile's ring and done mark still
        // match. Never below two while optimistic: the mosaic is built for two and up, and a lone
        // survivor becomes a photo once the send lands (`Message.init`), so the last X'd one just dims.
        // ⛔ EVEN DOWN TO ONE — owner, 2026-09-29, two photos, one X'd: "it stays blurred until the
        // other finishes; make it go at once, like the reference". The survivor is drawn alone, as
        // a one-tile group (`MediaGroupLayout.solve` has a one-item case, full width), exactly what
        // it becomes when the send lands (`Message.init` reads a one-item album as a photo).
        var cancelledSome = false
        if optimistic, let cid = m.clientId {
            let kept = visible.filter { !MediaSend.shared.isItemCancelled(MediaSend.itemKey(cid, $0)) }
            if !kept.isEmpty, kept.count < visible.count { visible = kept; cancelledSome = true }
        }
        // The two-slot floor is for a receiver's placeholder grid; an X'd optimistic group shows
        // exactly what is left.
        let n = cancelledSome ? visible.count : max(visible.count, 2)
        let shown = min(n, 10)          // the album ceiling; the rest rides a "+N" on the last tile

        var tiles: [BubbleBody.AlbumBody.Tile] = []
        for slot in 0..<shown {
            let i = slot < visible.count ? visible[slot] : slot
            // ⚠️ THE ASPECT HAS TO BE RIGHT BEFORE THE TILES EXIST, or the mosaic solves one
            // arrangement now and a different one when the real tiles land — it changes under the
            // reader. Three sources, best first.
            var aspect: Double = 1
            if m.album.indices.contains(i), m.album[i].height > 0 {
                aspect = m.album[i].width / m.album[i].height
            } else if m.albumSizes.indices.contains(i), m.albumSizes[i].count == 2,
                      m.albumSizes[i][1] > 0 {
                aspect = m.albumSizes[i][0] / m.albumSizes[i][1]
            } else if m.localAlbum.indices.contains(i),
                      let ui = UIImage(data: m.localAlbum[i]), ui.size.height > 0 {
                aspect = Double(ui.size.width / ui.size.height)
            }
            let item = m.album.indices.contains(i) ? m.album[i] : nil
            let isVideo = m.localAlbumIsVideo.indices.contains(i) ? m.localAlbumIsVideo[i]
                                                                  : (item?.isVideo ?? false)
            let duration: String? = {
                guard let d = MediaDuration.clean(item?.duration), d > 0 else { return nil }
                let s = Int(d)
                return String(format: "%d:%02d", s / 60, s % 60)
            }()
            tiles.append(BubbleBody.AlbumBody.Tile(
                url: item?.imageUrl, enc: item?.enc, aspect: aspect,
                isVideo: isVideo, durationText: duration,
                localData: m.localAlbum.indices.contains(i) ? m.localAlbum[i] : nil,
                flightKey: MediaOpenRects.key(.chat, "\(m.id)-\(i)"),
                uploadKey: m.clientId.map { MediaSend.itemKey($0, i) },
                videoUrl: isVideo ? item?.videoUrl : nil,
                videoEnc: isVideo ? item?.videoEnc : nil,
                itemId: "\(m.id)-\(i)",
                authorId: m.authorId))
        }
        let caption = m.text.isEmpty ? nil : BubbleBody.TextBody(
            text: m.text, searchTerm: rowTerm(ctx.searchTerm, in: m.text),
            mentionTokens: m.mentions.map { "@\(ctx.nameFor($0))" }, bold: m.boldRanges, links: m.textLinks,
            tags: true)
        return BubbleBody.AlbumBody(
            tiles: tiles, extra: n - shown, caption: caption,
            // ⚠️ `|| m.uploading` — the RECEIVER's half, and it was missing while the single-photo
            // path two hundred lines up has always had it. `sendState` exists only on my own
            // optimistic message, so an album still being uploaded by the other person drew blurred
            // tiles with no indicator at all: the wire carries `uploading: true` for exactly this
            // and nothing read it. See [[kulan-media-send-order]] — a message exists before its
            // bytes do, on purpose, and the ring is what says so.
            uploading: m.sendState == .sending || m.uploadingLive,
            sendFailed: m.sendState == .failed,
            cancellable: m.authorId == ctx.me && m.sendState == .sending,
            blurhash: m.blurhash,
            inlineThumbBase64: m.thumb, thumbCacheId: m.rowId)
    }

    /// A view-once photo or a one-time voice note, in the owner's two sizes (2026-11-07, with his
    /// design picture beside the reference app's chat):
    ///   UNOPENED, the big card: a 40pt dashed ring holding a bold "1", "Photo" / "Voice" over a
    ///   second line ("Tap to view" / "Tap to play" for theirs, "Not opened yet" for mine).
    ///   OPENED, the small one-line bubble: an empty 24pt ring and "Opened" in italic.
    ///
    /// ⚠️ THE TWO SIDES READ DIFFERENT FACTS. The recipient's bubble is spent by their own open
    /// (`ViewedOnce`, this phone) or by the server's burn (`consumed`, another of their phones).
    /// The SENDER's "Opened" is the other person's open only. The sender can never open their own
    /// (owner 2026-11-07, replacing 2026-10-03's one view for the sender), so mine never taps.
    private static func viewOncePill(_ m: Message, ctx: MessageRowContext,
                                     isMe: Bool) -> BubbleBody.PillBody {
        let voice = m.isAudio
        let usedHere = ViewedOnce.contains(m.id)
        let opened = isMe ? m.consumed : (usedHere || m.consumed)
        let canOpen = !isMe && !usedHere && !opened
        // Fetch the sealed bytes while the bubble is on screen, so opening only decrypts.
        if voice, !isMe, canOpen, m.sendState == nil {
            let id = m.id, url = m.audioUrl, cid = ctx.cid
            Task { @MainActor in OneTimeVoicePrefetch.start(id: id, audioUrl: url, cid: cid) }
        }
        if opened {
            return BubbleBody.PillBody(symbol: "", label: "Opened", spent: true, opens: false,
                                       busy: false, onceRing: .empty)
        }
        let sub = isMe ? "Not opened yet" : (voice ? "Tap to play" : "Tap to view")
        // A view-once video (owner 2026-11-29) is named as one.
        return BubbleBody.PillBody(symbol: "", label: voice ? "Voice" : (m.type == "video" ? "Video" : "Photo"), spent: false,
                                   opens: canOpen, busy: false, onceRing: .one, onceSubtitle: sub)
    }

    private static func pendingLabel(_ kind: String) -> String {
        switch kind {
        case "video": return "Video"
        case "audio": return "Voice message"
        case "file":  return "Document"
        case "album": return "Photos"
        default:      return "Photo"
        }
    }

    private static func voiceBody(_ m: Message, ctx: MessageRowContext) -> BubbleBody.VoiceBody {
        let secs = MediaDuration.whole(m.duration)
        return BubbleBody.VoiceBody(
            messageId: m.id,
            url: m.audioUrl, enc: m.enc, localData: m.localAudioData,
            bars: m.waveform,
            durationText: String(format: "%d:%02d", secs / 60, secs % 60),
            durationSeconds: secs,
            // The unread dot: a note I did not send, that is not my own optimistic copy, and that
            // `PlayedVoice` has no record of me listening to.
            unplayed: m.authorId != ctx.me && m.localAudioData == nil
                && PlayedVoice.shared.isUnplayed(cid: ctx.cid, messageId: m.id, createdAt: m.createdAt),
            // Still uploading: everything is drawn, only the disc spins. See `VoiceBody.loading`.
            loading: m.pendingMediaKind == "audio")
    }

    /// The call card for the first call link in `text`, or nil. The key is validated by the same
    /// parser the app uses when the link is tapped (`KulanApp.route`), so a card never offers to
    /// join something the tap would refuse. The title is always "Kulan Call": the link's own name
    /// is encrypted in its server document, and fetching it would make this builder async.
    private static func callLinkPreview(_ text: String) -> BubbleBody.LinkPreview? {
        // Cheap gate first: this runs for every text message the list builds.
        guard mentionsCallLink(text) else { return nil }
        let edges = CharacterSet(charactersIn: ".,;:!?()[]{}<>\"'")
        for token in text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }) {
            var s = String(token).trimmingCharacters(in: edges)
            guard mentionsCallLink(s) else { continue }
            if !s.lowercased().hasPrefix("https://") { s = "https://" + s }
            guard let url = URL(string: s), case .call(let key)? = KulanApp.route(from: url) else { continue }
            return BubbleBody.LinkPreview(
                shape: .call(key: key), url: url.absoluteString,
                title: "Fariin Call", desc: "Use this link to join a Fariin call",
                host: url.host ?? "fariin.com",
                imageUrl: nil, imageEnc: nil)
        }
        return nil
    }

    /// Both spellings of a call link: the path form on its own host (call.fariin.com/video/…,
    /// /voice/…) and the old fragment form (fariin.com/call/#key=…). A substring test only; the
    /// router above decides whether it is really a key.
    private static func mentionsCallLink(_ s: String) -> Bool {
        s.range(of: "call.fariin.com/", options: .caseInsensitive) != nil
            || s.range(of: "fariin.com/call", options: .caseInsensitive) != nil
    }

    /// The @name in a public name link (fariin.com/<name>) or a public channel post's link
    /// (fariin.com/<name>/<id>), or nil.
    private static func publicNameInLink(_ u: URL) -> String? {
        switch KulanApp.route(from: u) {
        case .name(let n)?: return n
        case .post(let n?, _, _)?: return n
        default: return nil
        }
    }

    private static func linkPreviewBody(_ p: Message.LinkPreviewData) -> BubbleBody.LinkPreview {
        // The handle is read from the URL rather than stored, so every message ever sent — including
        // ones from before profile cards existed — answers the same way with no migration.
        let handle = URL(string: p.url).flatMap { LinkPreviewService.profileHandle(in: $0) }
        if let code = URL(string: p.url).flatMap({ LinkPreviewService.groupCode(in: $0) }) {
            return groupLinkBody(p, code: code)
        }
        // A PUBLIC GROUP'S NAME LINK, fariin.com/<name> (owner 2026-10-21: "no Join button"): its
        // card was sent from `publicGroupDraft` ("N members"), so it gets the group card's button.
        // The tap goes through `openGroupLink`, which opens the group page in the app.
        // A channel post's link that went without its post (the sender could not quote it) gets
        // its channel's card; the tap opens the post (2026-11-08).
        if let u = URL(string: p.url), let name = Self.publicNameInLink(u),
           p.desc.range(of: #"^[0-9.,KM]+ (members?|followers?)$"#, options: .regularExpression) != nil {
            // Looked up now so the tap opens at once, and today's count wins over the one the
            // sender's phone saw (owner 2026-10-23: the card said 8 members, Juni has 11).
            GroupDirectory.prewarm(name: name)
            let live = GroupDirectory.cachedCid(name: name).flatMap { GroupDirectory.cachedPreview(name: name, cid: $0) }
            return BubbleBody.LinkPreview(
                shape: .group(code: name, member: live?.isMember ?? false),
                url: p.url, title: live?.title ?? p.title,
                // A channel counts followers, so the card says Channel + Open Channel (owner 2026-11-06).
                desc: live.map { $0.isChannel
                    ? GroupDirectory.followersLine(ChannelCountBias.visitorCount($0.cid, memberCount: $0.memberCount, followerCount: $0.followerCount))
                    : GroupDirectory.membersLine($0.memberCount) } ?? p.desc, host: p.host,
                imageUrl: p.imageUrl, imageEnc: p.imageEnc)
        }
        let shape: BubbleBody.LinkPreview.Shape
        if handle != nil, p.desc.isEmpty, p.title == "Unavailable" {
            shape = .profileUnavailable
        } else if let handle {
            // Looked up now, so the card's Send Message has nothing left to wait for.
            ProfileCardDoor.prewarm(handle)
            shape = .profile(handle: handle)
        } else if let link = URL(string: p.url).flatMap({ LinkPreviewService.storyLink(in: $0) }) {
            shape = .story(id: link.id, handle: link.handle)
        } else {
            shape = .article
        }
        return BubbleBody.LinkPreview(
            // A YouTube card says "YouTube", as the reference's does, whatever spelling the link used.
            shape: shape, url: p.url, title: p.title, desc: p.desc,
            host: URL(string: p.url).flatMap { LinkPreviewService.youtubeID(in: $0) } != nil ? "YouTube" : p.host,
            imageUrl: p.imageUrl, imageEnc: p.imageEnc)
    }

    /// ⛔ A QUOTED CHANNEL POST (owner 2026-11-06): the article card's shape, filled from the server's
    /// answer for this reader (`QuoteStore`): the channel's name, the post's text as quoted, its first
    /// picture, "Quoted post" under them. Post deleted / This channel is private when that is the
    /// answer, with no picture. "Loading…" until the first answer lands.
    /// A channel post's own link in the words: fariin.com/<name>/<number or id>, or the private
    /// form fariin.com/c/<cid>/<number or id> (`ChannelPostLink`). Not a profile (one part) and not
    /// a story (/s/).
    static func hasPostLink(_ text: String) -> Bool {
        text.range(of: #"fariin\.com/(?:c/[A-Za-z0-9]+|(?!s/)[A-Za-z0-9_]+)/(?!s/)[A-Za-z0-9]+(?![A-Za-z0-9/])"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The card a quote draws for this reader: the server's answer, or the copy the message carries
    /// until then (see `quoteBody`). nil while neither is on hand. `fixed` (the quote preview) is
    /// taken as it is. Also what the chat opens a hidden-text quote's media from (`openQuotedMedia`).
    static func shownQuote(_ qid: String, snap: QuoteCard?, fixed: QuoteCard?) -> QuoteCard? {
        if let fixed { return fixed }
        // No id yet: my own quote sent before the server had made it (2026-12-01, `sendQuote`)
        // draws the composer's card it carries; a post link's bubble (`sendPostLink`) has none and
        // draws the loading bars. A message from the server always has an id.
        guard !qid.isEmpty else { return snap }
        // No server answer yet: the copy the message carries (2026-11-19, `QuoteCard.wire`) draws the
        // card at once instead of the bars. `card(_:)` still asks the server, whose answer wins.
        // A "private" answer still being asked again (`isProvisionalPrivate`) does not replace the
        // copy: the card would read private for a few seconds and then come back.
        let served = QuoteStore.shared.card(qid)
        let keepCopy = snap != nil && QuoteStore.shared.isProvisionalPrivate(qid)
        guard var c = (keepCopy ? snap : served) ?? snap else { return nil }
        // The server's answer leaves out a post's R2 picture (2026-11-21, "images/videos disappear
        // when I quote VE3"): the copy this message carries still has it (`QuoteCard.keepingMedia`).
        if let snap { c = c.keepingMedia(of: snap) }
        return c
    }

    /// A quote sent with its text hidden (2026-11-21): the quoted post's media as this message's
    /// own, my words as its caption, the channel on a chip. nil when the post is not shown to this
    /// reader or has no picture: the normal quote card is drawn then. The media is the quote's own
    /// pictures (https or the channel's R2 files, never sealed), so it loads like the card's.
    private static func mediaOnlyBody(_ msg: Message, qid: String, ctx: MessageRowContext) -> BubbleBody? {
        if !qid.isEmpty, ctx.quoteFixed == nil { QuoteStore.shared.noteHost(qid, cid: ctx.cid, mid: msg.id) }
        guard let c = shownQuote(qid, snap: msg.quoteSnap, fixed: ctx.quoteFixed), c.state == .ok,
              ["photo", "video", "album"].contains(c.kind), !c.image.isEmpty else { return nil }
        // Media carried from another channel (2026-11-26, `QuoteCard.viaTitle`): the chip names the
        // channel it came from, as the post it was quoted from did.
        let viaName = c.viaTitle.flatMap { $0.isEmpty ? nil : $0 }
        let chip = viaName.map { BubbleBody.QuoteChip(name: $0, photoUrl: c.viaPhoto, verified: false) }
            ?? BubbleBody.QuoteChip(name: c.heading, photoUrl: c.photoUrl.isEmpty ? nil : c.photoUrl,
                                    verified: sealOf(c, verifiedFor: ctx.channelVerifiedFor))
        let text = msg.safeText
        let caption: BubbleBody.TextBody? = text.isEmpty ? nil : BubbleBody.TextBody(
            text: text, searchTerm: rowTerm(ctx.searchTerm, in: text),
            mentionTokens: msg.mentions.map { "@\(ctx.nameFor($0))" },
            bold: text == msg.text ? msg.boldRanges : [], links: text == msg.text ? msg.textLinks : [],
            tags: true)
        let pics = (c.images ?? []).filter { !$0.isEmpty }
        if pics.count >= 2 {
            var tiles: [BubbleBody.AlbumBody.Tile] = []
            for (i, url) in pics.prefix(4).enumerated() {
                tiles.append(BubbleBody.AlbumBody.Tile(
                    url: url, enc: nil, aspect: 1, isVideo: false, durationText: nil, localData: nil,
                    flightKey: MediaOpenRects.key(.chat, "\(msg.id)-q\(i)"), uploadKey: nil,
                    itemId: "\(msg.id)-q\(i)", authorId: msg.authorId))
            }
            var a = BubbleBody.AlbumBody(
                tiles: tiles, extra: 0, caption: caption,
                uploading: false, sendFailed: msg.sendState == .failed, cancellable: false,
                blurhash: nil, inlineThumbBase64: nil, thumbCacheId: msg.rowId)
            a.quoteChip = chip
            return .album(a)
        }
        let video = c.kind == "video"
        let duration: String? = video ? c.duration.flatMap { raw -> String? in
            guard let d = MediaDuration.clean(raw), d > 0 else { return nil }
            let s = Int(d)
            return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                             : String(format: "%d:%02d", s / 60, s % 60)
        } : nil
        var m = BubbleBody.MediaBody(
            kind: video ? .video : .photo,
            url: video ? nil : c.image,
            enc: nil,
            posterUrl: video ? c.image : nil,
            posterEnc: nil,
            localData: nil,
            blurhash: nil,
            inlineThumbBase64: nil,
            thumbCacheId: msg.rowId,
            flightKey: MediaOpenRects.key(.chat, "\(msg.id)-q"),
            // Not known from the quote: a landscape box, the picture filling it.
            pixelWidth: 4,
            pixelHeight: 3,
            durationText: duration,
            caption: caption,
            uploading: false,
            sendFailed: msg.sendState == .failed,
            clientId: msg.clientId,
            cancellable: false,
            // The post's own picture, as its card shows it: never held behind a tap.
            gated: false,
            videoUrl: nil,
            messageId: msg.id,
            authorId: msg.authorId)
        m.quoteChip = chip
        return .media(m)
    }

    /// The blue seal after a quoted channel's name (2026-11-21, owner: verified VE3's quote had none):
    /// what the server said of the channel, else what this phone knows of it (my chats, the channels
    /// I follow). Only on a card that names the channel (shown or Post deleted).
    static func sealOf(_ c: QuoteCard, verifiedFor: (String) -> Bool) -> Bool {
        guard c.state == .ok || c.state == .deleted else { return false }
        // F-40: a copy the sender wrote, not yet answered by the server, never wears the seal.
        if c.unconfirmed == true { return false }
        if let v = c.verified { return v }
        return !c.cid.isEmpty && verifiedFor(c.cid)
    }

    /// `hideText`: the sender hid the quote's text (`quote.mediaOnly`) and its media is not drawn as
    /// the bubble's own (attached media, or no picture on hand): the card keeps the channel's face and
    /// the post's picture, and says "Photo", "Video", "Album" or "Post" in place of the post's words.
    private static func quoteBody(_ qid: String, cid: String, mid: String, snap: QuoteCard? = nil,
                                  fixed: QuoteCard? = nil, hideText: Bool = false,
                                  verifiedFor: (String) -> Bool = { _ in false }) -> BubbleBody.LinkPreview {
        // Where this card sits, so a reader of THIS chat sees a quote of a private channel's post
        // (owner 2026-11-08). The server checks the quote really was sent in this message.
        // A post link's bubble before its quote exists (`sendPostLink`): loading bars, no lookup.
        if !qid.isEmpty, fixed == nil { QuoteStore.shared.noteHost(qid, cid: cid, mid: mid) }
        guard var c = shownQuote(qid, snap: snap, fixed: fixed) else {
            // Drawn as skeleton bars, never as these words (owner 2026-11-10, `QuoteSkeleton`).
            return BubbleBody.LinkPreview(shape: .article, url: "fariin-quote://\(qid)", title: QuoteSkeleton.title,
                                          desc: QuoteSkeleton.desc, host: "Quoted post", imageUrl: nil, imageEnc: nil)
        }
        if hideText, c.state == .ok { c.text = "" }   // no words, no poll: the kind's own word
        // A quoted article that is gone (owner 2026-12-01, 11.6 S2) says so as an article.
        let goneArticle = c.state != .ok && snap.map { ArticleQuoteLines.parse($0.text, mid: $0.mid) != nil } == true
        let seal = sealOf(c, verifiedFor: verifiedFor)
        let image = c.state == .ok && !c.image.isEmpty ? c.image : nil
        // An album post's pictures (owner 2026-11-08: two photos quoted showed one). Only with a
        // first picture, and only 2 to 4 of them; anything else is the single-picture card.
        let album = (c.images ?? []).filter { !$0.isEmpty }
        let images = image != nil && album.count >= 2 ? Array(album.prefix(4)) : []
        // A poll post (owner 2026-11-14, his pick "Mini poll" / "Link card"): the poll itself, its
        // votes read live from the original post. No picture.
        if let poll = c.poll, !c.cid.isEmpty, !c.mid.isEmpty {
            return BubbleBody.LinkPreview(shape: .article, url: "fariin-quote://\(qid)", title: c.heading,
                                          desc: poll.question, host: "", imageUrl: nil, imageEnc: nil,
                                          avatarUrl: c.photoUrl.isEmpty ? nil : c.photoUrl,
                                          titleVerified: seal,
                                          quotedPoll: BubbleBody.QuotedPoll(
                                            cid: c.cid, mid: c.mid, question: poll.question,
                                            options: poll.options, multiple: poll.multiple, endsAt: poll.endsAt))
        }
        // A song or a playlist (owner 2026-11-21, design "QA"): the cover with a play glyph, the
        // name and "Playlist · N songs" / "<artist> · 3:07". The words are its name, not drawn twice.
        if c.state == .ok, c.kind == "music" {
            var line = c.musicLine
            if !c.isPlaylist, line == "Song", !c.mid.isEmpty, let known = QuoteCard.songLine(trackId: c.mid) { line = known }
            return BubbleBody.LinkPreview(shape: .article, url: "fariin-quote://\(qid)", title: c.heading,
                                          desc: c.body, host: "", imageUrl: image, imageEnc: nil,
                                          avatarUrl: c.photoUrl.isEmpty ? nil : c.photoUrl, titleVerified: seal,
                                          quotedMusic: BubbleBody.QuotedMusic(cid: c.cid, name: c.musicName,
                                                                              line: line, track: c.musicTrack))
        }
        // The card (owner 2026-11-06, his reference): the channel's photo and name, the post's
        // picture, its words; under my own words (MessageRowLayout places it below the text).
        // A video post's poster wears a play badge and its length (2026-11-21).
        let video = image != nil && c.kind == "video"
        let length: String? = video ? c.duration.flatMap { raw -> String? in
            guard let d = MediaDuration.clean(raw), d > 0 else { return nil }
            let s = Int(d)
            return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                             : String(format: "%d:%02d", s / 60, s % 60)
        } : nil
        var card = BubbleBody.LinkPreview(shape: .article, url: "fariin-quote://\(qid)", title: c.heading,
                                          desc: c.body, host: "", imageUrl: images.first ?? image, imageEnc: nil,
                                          avatarUrl: c.photoUrl.isEmpty ? nil : c.photoUrl, titleVerified: seal,
                                          imageUrls: images, quotedVideo: video, videoDuration: length)
        // The picture came from another channel (2026-11-26): its name goes under the words.
        if image != nil, let via = c.viaTitle, !via.isEmpty { card.quoteVia = via }
        // A quoted ARTICLE (owner 2026-12-01, SPEC 11.7 FINAL): the FULL article card inside the
        // quote card, under the words and photos added to it, as in any quote post. The title and
        // "Article · 6 min read" stay as the card's words for anything that reads them.
        if let a = ArticleQuotes.body(c, host: .quoted) {
            card.desc = a.card.title
            card.quoteVia = nil
            card.articleLine = ArticleQuotes.compactLine(a)
            card.quotedArticle = a
            card.articleCompact = false
        }
        if goneArticle { card.desc = "Article no longer available" }
        return card
    }

    /// owner 2026-10-18: a group link's card. What the sender's phone got from the server travels in
    /// the message (`LinkPreviewService.groupDraft`); a fresher answer this phone already holds
    /// (`GroupLinkDoor`, looked up when the card is drawn) wins, so the count is today's. A message
    /// from before group cards carries the WEBSITE's preview (the site banner), which is never shown:
    /// until the lookup lands it reads as a plain group invite with the letter circle.
    private static func groupLinkBody(_ p: Message.LinkPreviewData, code: String) -> BubbleBody.LinkPreview {
        GroupLinkDoor.prewarm(code)
        let sentDead = p.desc.isEmpty && p.title == "Unavailable"
        let fromServer = p.desc.range(of: #"^[0-9.,KM]+ (members?|followers?)$"#, options: .regularExpression) != nil
        var title = fromServer ? p.title : "Group invite"
        var desc = fromServer ? p.desc : "Fariin group"
        var image = fromServer ? p.imageUrl : nil
        var enc = fromServer ? p.imageEnc : nil
        if let live = GroupLinkDoor.lastFound(code) {
            title = live.title
            desc = live.membersLine
            image = live.photoUrl
            enc = nil
        }
        let member = GroupLinkDoor.isMember(code)
        let dead = !member && (GroupLinkDoor.refusal(code) != nil || (sentDead && GroupLinkDoor.cached(code) == nil))
        return BubbleBody.LinkPreview(
            shape: dead ? .groupUnavailable : .group(code: code, member: member),
            url: p.url, title: title, desc: desc, host: p.host,
            imageUrl: image, imageEnc: enc)
    }

    private static func fileBody(_ m: Message, isMe: Bool, ctx: MessageRowContext) -> BubbleBody.FileBody {
        let size: String = {
            guard let b = m.fileSize else { return "Document" }
            if b >= 1_048_576 { return String(format: "%.1f MB", Double(b) / 1_048_576) }
            if b >= 1024 { return String(format: "%.0f KB", Double(b) / 1024) }
            return "\(b) B"
        }()
        var body = BubbleBody.FileBody(
            // A direction mark in the name would fake its type (bug hunt K-41).
            name: BidiControls.strip(m.fileName ?? "Document"), sizeLabel: size,
            previewUrl: m.thumbUrl, previewEnc: m.thumbEnc, localPreview: m.localImageData,
            uploading: m.sendState == .sending)
        body.opening = ctx.openingFileIds.contains(m.id)
        body.music = musicBody(m, isMe: isMe, ctx: ctx)
        return body
    }

    /// A song or a playlist (owner 2026-11-21). The first track's key is the message id, the one the
    /// document path already caches the message's own file under, so a song the auto-download
    /// fetched as a document plays at once (see `MusicTrackRef.id`).
    private static func musicBody(_ m: Message, isMe: Bool, ctx: MessageRowContext) -> BubbleBody.FileBody.Music? {
        // The words sent with it (owner 2026-11-21, the send sheet), drawn as a caption. A playlist
        // sent before the caption existed has no `listName`, and its `text` is its name instead.
        let trimmed = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let caption: BubbleBody.TextBody? = (trimmed.isEmpty || trimmed == "…" || trimmed == "🔒") ? nil
            : BubbleBody.TextBody(
                text: m.text, searchTerm: rowTerm(ctx.searchTerm, in: m.text),
                mentionTokens: m.mentions.map { "@\(ctx.nameFor($0))" }, bold: m.boldRanges, links: m.textLinks,
                tags: true)
        if let songs = m.tracks, songs.count >= 2 {
            let refs = songs.enumerated().map { i, t in
                MusicTrackRef(id: i == 0 ? m.id : "\(m.id)-t\(i)", url: t.url, enc: t.enc,
                              fileName: t.fileName, fileSize: t.fileSize,
                              ownCopy: m.clientId.map { "sent-file-\($0)-t\(i)" },
                              title: t.title, artist: t.artist)
            }
            // The name rides the first song's sealed `listName` (before the send sheet: the
            // message's sealed text); a seal not open yet reads as no name.
            let name = (m.listName ?? m.text).trimmingCharacters(in: .whitespacesAndNewlines)
            return .init(messageId: m.id, tracks: refs, isPlaylist: true,
                         title: (name == "…" || name == "🔒") ? "" : name,
                         expanded: MusicPlaylistUI.isExpanded(m.id), isMe: isMe,
                         caption: m.listName != nil ? caption : nil)
        }
        guard MusicFiles.isAudio(fileName: m.fileName) else { return nil }
        let one = MusicTrackRef(id: m.id, url: m.fileUrl ?? "", enc: m.enc,
                                fileName: m.fileName ?? "Audio", fileSize: m.fileSize ?? 0,
                                ownCopy: m.clientId.map { "sent-file-\($0)" },
                                title: m.songTitle, artist: m.songArtist)
        return .init(messageId: m.id, tracks: [one], isPlaylist: false, title: "",
                     expanded: false, isMe: isMe, caption: caption)
    }

    /// The filled tick's colour: the chat's own, exactly as theirs tints the selection indicator
    /// with `chatColorValue`. A gradient chat takes its first stop — the indicator is a 24pt disc
    /// and a gradient across it would read as a flat colour anyway. Falls back to the same default
    /// bubble blue `myFill` uses, so an untinted chat looks unchanged.
    private static func selectionTint(_ ctx: MessageRowContext) -> UInt {
        guard let spec = ctx.chatColor, let first = spec.colors.first else {
            return ctx.dark ? 0x0A84FF : 0x007AFF      // Theme.defaultBubble
        }
        return first
    }

    private static func myFill(_ ctx: MessageRowContext) -> BubbleFill {
        if ctx.plain {
            return .solid(SoftTint.fill(ctx.chatColor?.colors.first ?? (ctx.dark ? 0x0A84FF : 0x007AFF), dark: ctx.dark))
        }
        guard let spec = ctx.chatColor else {
            return .solid(ctx.dark ? 0x0A84FF : 0x007AFF)      // Theme.defaultBubble
        }
        return spec.isGradient ? .gradient(spec.colors) : .solid(spec.colors.first ?? 0x3A76F0)
    }

    private static func receivedFill(_ ctx: MessageRowContext) -> BubbleFill {
        switch Theme.receivedSurface(ctx.dark, onWallpaper: ctx.onWallpaper, blur: ctx.wallpaperBlur) {
        case .flat:
            // ⚠️ `.flat` IS TWO DIFFERENT COLOURS. Theme returns the incoming grey off a wallpaper
            // and the PAGE BACKGROUND when Reduce Transparency is on over one. Theme still makes
            // the decision; this only reads the same flag it read to tell the two apart.
            return (ctx.onWallpaper && UIAccessibility.isReduceTransparencyEnabled) ? .background : .received
        case .slice(let state): return .wallpaperSlice(state)
        // The system blur. This branch used to return the flat grey, because a material was then a
        // fallback for a slice that could not be built; it is the surface itself now.
        case .material: return .material
        }
    }

    /// ⚠️ GROUPED BY UID, NOT BY VALUE. The old version grouped `msg.reactions.values`, which throws
    /// the uid away in the same expression that counts it — so the chip could say how many but never
    /// who. `msg.reactions` is uid → emoji, and the reactor is the key.
    private static func reactionChips(_ msg: Message, ctx: MessageRowContext) -> [ReactionChip] {
        if ctx.isChannel { return channelChips(msg, ctx: ctx) }
        guard !msg.reactions.isEmpty else { return [] }
        let mine = msg.reactions[ctx.me]
        var byEmoji: [String: [String]] = [:]
        for (uid, emoji) in msg.reactions { byEmoji[emoji, default: []].append(uid) }
        return byEmoji.map { emoji, uids in
            // Sorted so the face a chip shows is stable between rebuilds — an avatar that swaps
            // between two reactors on every repaint is worse than no avatar.
            let faces = uids.count > ReactionChip.maxFaces ? [] : uids.sorted().map {
                ReactionFace(uid: $0, name: ctx.nameFor($0), photoUrl: ctx.avatarFor($0))
            }
            return ReactionChip(emoji: emoji, count: uids.count, mine: mine == emoji, faces: faces)
        }
        .sorted { $0.count != $1.count ? $0.count > $1.count : $0.emoji > $1.emoji }
    }

    /// A channel post: counts only, never faces (followers never see who reacted). My pick still on
    /// its way moves the counts at once. Nobody yet: nothing (owner 2026-10-29 removed the empty
    /// "add" chip; double tap and the long-press bar are the ways in).
    private static func channelChips(_ msg: Message, ctx: MessageRowContext) -> [ReactionChip] {
        guard ctx.channelReactionsOn, !msg.isSystem, !msg.isCall else { return [] }
        let mine = ctx.channelMine(msg.id), held = ctx.channelConfirmed(msg.id)
        // Same emoji with or without its variation selector = one chip, and mine (audit E3).
        let counts = ChannelEmoji.merged(ctx.channelCounts(msg.id, msg.reactionCounts), mine: mine, held: held)
        let chips = counts.map {
            ReactionChip(emoji: $0.key, count: $0.value, mine: ChannelEmoji.same(mine, $0.key), faces: [], showCount: true)
        }
        .sorted { $0.count != $1.count ? $0.count > $1.count : $0.emoji > $1.emoji }
        return chips
    }

    private static func replyThumb(_ o: Message?, ctx: MessageRowContext) -> QuoteChrome.Thumb {
        // Never for a deleted original: its thumbnail is gone from Storage, so this would draw an
        // empty box next to the words saying it was deleted.
        guard let o, !o.deleted else { return .none }
        // ⛔ AND NEVER FOR A VIEW-ONCE ORIGINAL. This is the one path that could walk around the
        // rule the rest of the row system enforces.
        //
        // A view-once photo is deliberately routed to a PILL by `canRender`/`bubble`, so its picture
        // is never drawn in the list at all. This function does not go through that gate: it reads
        // the original `Message` and pulls `imageUrl` + `enc` straight into a 34pt image view. So
        // anyone replying to a view-once photo caused it to be rendered — permanently, in BOTH
        // threads, and still there after the single view had been spent. The one guarantee the
        // feature makes is the one it could not keep.
        guard !o.viewOnce else { return .none }
        // Nor a Scratch Card photo I have not revealed yet (2026-11-29): the quote's thumbnail would
        // show what the cover hides.
        if ScratchCard.hidesPhoto(o, cid: ctx.cid, me: ctx.me) { return .none }
        if o.isImage, let url = o.imageUrl { return .media(url: url, enc: o.enc, play: false) }
        if o.isAlbum, let first = o.album.first { return .media(url: first.imageUrl, enc: first.enc, play: false) }
        if o.isGif, let url = o.imageUrl { return .gif(url: url) }
        // 2026-10-17 chat stickers: one I made is a sealed PNG like a photo. A built-in one draws
        // from the pack, not a url, so its quote carries the words only.
        if o.isSticker {
            if o.stickerPack == "mine", let url = o.imageUrl, !url.isEmpty { return .media(url: url, enc: o.enc, play: false) }
            // 2026-12-01: a public sticker's `imageUrl` is its plain https poster on the sticker host
            // (a still, SPEC R37: a quote never plays), drawn like a GIF's link.
            if o.stickerPack == StickerPackIds.pub, let url = o.imageUrl, url.hasPrefix("https://") {
                return .media(url: url, enc: nil, play: false)
            }
            return .none
        }
        if o.isVideo, let url = o.thumbUrl { return .media(url: url, enc: o.thumbEnc, play: true) }
        return .none
    }

    private static func replyLabel(reply: ReplyRef, original o: Message?) -> String {
        if reply.isStatus { return "Status" }
        // The quote is a SNAPSHOT baked into the replying message, so deleting the original left its
        // words readable inside every reply to it. We cannot rewrite someone else's message, but we
        // can refuse to render the stale copy once we can see the original is gone.
        if o?.deleted == true { return "This message was deleted" }
        // The words follow the same rule as the picture: a view-once original is named by what it
        // WAS, never by its caption, which is content the sender meant to be seen once.
        if o?.viewOnce == true { return o?.type == "video" ? "Video" : "Photo" }
        if let o, o.isSticker { return StickerSend.label(emoji: o.stickerEmoji) }   // 2026-10-17
        // A channel article (2026-12-01): its title, never the old-app fallback lines it carries.
        if let a = o?.article { return ArticleCardLook.previewLine(a) }
        if let o, o.isImage || o.isGif || o.isVideo || o.isAlbum {
            if !o.text.isEmpty { return quoteSafeLabel(o.text) }   // the caption wins
            if o.isAlbum { return "Photos" }
            if o.isGif { return "GIF" }
            if o.isVideo { return "Video" }
            return "Photo"
        }
        return reply.text.isEmpty ? "Message" : quoteSafeLabel(reply.text)
    }

    // ── System notices ──

    /// The notice tap target that means "the Restricted chat request", not a message to jump to.
    static let restrictRequestTarget = "restrict-request"
    /// The two answers under an open Restricted chat request (`NoticeRow.actions` ids).
    static let restrictReject = "restrict-reject"
    static let restrictAccept = "restrict-accept"

    /// The sentences `ChatService` writes about Restricted chat (and, 2026-10-19, the group's
    /// Restricted group switch), minus the writer's name: "turned on Restricted chat." etc. Nil for
    /// any other notice.
    private static func restrictedAction(_ text: String) -> String? {
        let actions = ["turned on Restricted chat.", "turned off Restricted chat.",
                       "asked to turn off Restricted chat.", "kept Restricted chat on.",
                       "turned on Restricted group.", "turned off Restricted group."]
        return actions.first { text.hasSuffix(" " + $0) }
    }

    /// The shared wallpaper sentences (`ChatService.notePairWallpaper`) minus the writer's name.
    /// Nil for any other notice.
    private static func pairWallpaperAction(_ text: String) -> String? {
        [ChatService.pairWallpaperSetAction, ChatService.pairWallpaperRemovedAction]
            .first { text.hasSuffix(" " + $0) }
    }

    /// 2026-10-19: a group notice I wrote ("adnan removed Ali") reads "You removed Ali" on my phone,
    /// the same swap the Restricted Chat and timer lines make. The stored sentence starts with the
    /// name my phone had when it wrote it, so the swap happens only when the text still starts with
    /// my name (or "Someone", the writer's fallback for an empty name); after a rename it stays as
    /// written. Others' notices are untouched.
    private static func ownNoticeAsYou(_ m: Message, ctx: MessageRowContext) -> String {
        guard !m.authorId.isEmpty, m.authorId == ctx.me else { return m.text }
        let names = [ProfileStore.shared.me?.name ?? "", ctx.nameFor(m.authorId), "Someone"]
        for name in names where !name.isEmpty && m.text.hasPrefix(name + " ") {
            return "You" + String(m.text.dropFirst(name.count))
        }
        return m.text
    }

    private static func systemNotice(_ m: Message, ctx: MessageRowContext) -> NoticeRow {
        // The disappearing-timer notice is worded HERE, per reader, from the value the writer
        // attached: "You" when I set it, the person's name when they did. The stored sentence (with
        // the writer's name baked in) is still what the chat list shows.
        guard let secs = m.disappearSeconds else {
            // A local notice (the block ones) carries its own symbol; the leading space matches the
            // timer line's, which is how the pill spaces a symbol from its words.
            // An empty symbol is a plain pill (the replies screen's "Start of replies", 2026-12-01).
            if let symbol = m.localNoticeSymbol, symbol.isEmpty {
                return NoticeRow(text: m.text, symbol: nil, style: .pill, tapTargetId: nil,
                                 onWallpaper: ctx.onWallpaper, wallpaperBlur: ctx.wallpaperBlur)
            }
            if let symbol = m.localNoticeSymbol {
                return NoticeRow(text: " " + m.text, symbol: symbol, style: .pill, tapTargetId: nil,
                                 onWallpaper: ctx.onWallpaper, wallpaperBlur: ctx.wallpaperBlur)
            }
            // ⛔ RESTRICTED CHAT NOTICES ARE WORDED PER READER — owner, 2026-10-04: "I did it, so it
            // must say You". The stored sentence has the writer's name baked in (the chat list
            // still shows it); here the name part is replaced by "You" for my own, by the person's
            // name for theirs, with the owner's Restricted chat icon in front.
            if let action = restrictedAction(m.text) {
                let who = m.authorId == ctx.me ? "You" : ctx.nameFor(m.authorId)
                // His wording: "Restricted Chat", as the profile row names it.
                let said = action.replacingOccurrences(of: "Restricted chat", with: "Restricted Chat")
                    .replacingOccurrences(of: "Restricted group", with: "Restricted Group")
                let words = ctx.isChannel ? ChannelWords.apply(said) : said   // a channel's words (2026-10-29)
                // ⛔ THE OPEN REQUEST CARRIES ITS ANSWER (owner, 2026-10-12): Reject and Accept under
                // the request, for the person it was asked of, while it is open. Only the one notice
                // ThreadView names live gets them; older requests and the asker's own copy are a
                // plain line, and the buttons go the moment the request is answered or lapses.
                let live = m.isRestrictRequest && m.id == ctx.liveRestrictRequestId
                return NoticeRow(text: " \(who) \(words)", symbol: "ic_restricted_chat", style: .pill,
                                 tapTargetId: m.isRestrictRequest ? Self.restrictRequestTarget : nil,
                                 onWallpaper: ctx.onWallpaper, wallpaperBlur: ctx.wallpaperBlur,
                                 actions: live ? [NoticeAction(id: Self.restrictReject, title: "Reject"),
                                                  NoticeAction(id: Self.restrictAccept, title: "Accept")] : [])
            }
            // SHARED WALLPAPER (owner 2026-11-20, Fariin Plus `sharedWallpaper`): worded per reader
            // the same way, "You set a new wallpaper for this chat" on the setter's phone and
            // "<Name> set ..." on the other's. A plain pill like the other notices, no icon.
            if let action = pairWallpaperAction(m.text) {
                let who = m.authorId == ctx.me ? "You" : ctx.nameFor(m.authorId)
                return NoticeRow(text: "\(who) \(action)", symbol: nil, style: .pill, tapTargetId: nil,
                                 onWallpaper: ctx.onWallpaper, wallpaperBlur: ctx.wallpaperBlur)
            }
            // A request to turn Restricted chat off answers from its own notice, as in the
            // reference app (`ThreadView` reads this target and offers Turn Off / Keep On).
            // A channel's notices say "channel" (owner 2026-10-29: "You changed the group wallpaper",
            // "This group is now verified"): the server writes one sentence for both kinds.
            let said = ownNoticeAsYou(m, ctx: ctx)
            return NoticeRow(text: ctx.isChannel ? ChannelWords.apply(said) : said, symbol: nil, style: .pill,
                             tapTargetId: m.isRestrictRequest ? Self.restrictRequestTarget : nil,
                             onWallpaper: ctx.onWallpaper, wallpaperBlur: ctx.wallpaperBlur)
        }
        // Owner, 2026-10-10: always "You" for my own change. `nameFor` returns MY NAME for my uid in
        // one of the chat's two contexts (it is also used for sender labels), so the line flipped
        // between "You" and "adnan abdi". Same rule as the Restricted Chat notices above.
        let who = m.authorId == ctx.me ? "You" : ctx.nameFor(m.authorId)
        let line = secs > 0
            ? " \(who) set disappearing message time to \(ChatService.disappearLabel(secs))."
            : " \(who) turned off disappearing messages."
        return NoticeRow(text: line, symbol: "timer", style: .pill, tapTargetId: nil,
                         onWallpaper: ctx.onWallpaper, wallpaperBlur: ctx.wallpaperBlur)
    }

    // ── Story mention ──

    /// ⛔ THE STORY MENTION CARD — owner 2026-10-16, with the reference app's pictures: the story in a
    /// ring, "You mentioned NAME in a story" / "NAME mentioned you in a story", View Story. Once the
    /// story is gone (deleted or expired, the same live test a story reply uses) it becomes one
    /// centred line saying so. See `StoryMentions` for how the message is sent.
    private static func storyMentionRow(_ m: Message, _ sm: StoryMentionRef, ctx: MessageRowContext) -> NoticeRow {
        let mine = m.authorId == ctx.me
        let name = mine ? (ctx.otherName.isEmpty ? "them" : ctx.otherName) : ctx.nameFor(m.authorId)
        guard ctx.storyIsLive(sm.id, m.authorId) else {
            // Two lines, broken after the name (owner 2026-10-16: one long line looked bad).
            let line = mine ? "The story where you mentioned \(name)\nis no longer available"
                            : "The story where \(name) mentioned you\nis no longer available"
            return NoticeRow(text: line, symbol: nil, style: .pill, tapTargetId: nil,
                             onWallpaper: ctx.onWallpaper, wallpaperBlur: ctx.wallpaperBlur,
                             boldName: name)
        }
        let line = mine ? "You mentioned \(name) in a story" : "\(name) mentioned you in a story"
        return NoticeRow(text: line, symbol: nil, style: .storyCard, tapTargetId: nil,
                         onWallpaper: ctx.onWallpaper, wallpaperBlur: ctx.wallpaperBlur,
                         actions: [NoticeAction(id: "storymention:\(m.id)", title: "View Story")],
                         storyThumbUrl: sm.thumbUrl,
                         flightKey: MediaOpenRects.key(.storyRow, "storymention-\(m.id)"),
                         boldName: name)
    }

    // ── Call rows ──

    private static func callRow(_ m: Message, ctx: MessageRowContext) -> CallRow {
        let mine = m.callerUid == ctx.me
        // The row exists from the first ring and `recordCall` finalises it in place. The age
        // fallbacks are the safety net for a writer that died mid-call: an orphan "ringing" renders
        // as a normal unanswered call, a stale "ongoing" as a plain ended one.
        let age = Date().timeIntervalSince(m.createdAt)
        // Group call audit 2026-10-23: a group chat's call reads as THIS viewer saw it (joined on any
        // device, rung and missed, or never rung), not the one outcome the record stores for the
        // whole group. A record without `joinedUids` (1:1, an older server) keeps its own outcome.
        let outcome = GroupCallOutcome.mine(stored: m.callOutcome, callerUid: m.callerUid,
                                            joined: m.callJoinedUids, rung: m.callRungUids, me: ctx.me)
        let ringing = outcome == "ringing" && age < 120
        let ongoing = outcome == "ongoing" && age < 4 * 3600
        // Legacy "declined" records render exactly as missed.
        let missed = outcome == "missed" || outcome == "declined"
            || (outcome == "ringing" && age >= 120)
        let video = m.callVideo
        // "Missed call" (red) is ONLY for calls I RECEIVED and did not answer. When I was the caller
        // and nobody picked up it is an outgoing call with "No answer" — never red, never "call
        // back", because I was the one calling.
        // ⛔ SILENCED BY MY FOCUS (owner, 2026-10-11, the reference's bubble): an incoming call this
        // phone's Focus kept from ringing reads "Silenced voice call · Focus mode", grey, not the
        // missed red. The call message's id is "call_<callId>". See `FocusSilencedCalls`.
        let silenced = missed && !mine && m.id.hasPrefix("call_")
            && FocusSilencedCalls.contains(String(m.id.dropFirst(5)))
        let incomingMissed = missed && !mine && !silenced
        let time = timeText(m.createdAt)
        let status = silenced ? (video ? "Silenced video call" : "Silenced voice call")
            : video ? (incomingMissed ? "Missed video call" : "Video call")
                    : (incomingMissed ? "Missed voice call" : "Voice call")
        let detail: String = {
            if silenced { return "Focus mode · \(time)" }
            // My own call says what the call screen says (owner 2026-10-29: the bubble said Ringing
            // while the screen said Calling): Ringing only once the other phone has said it rings.
            if ringing { return (mine && !ctx.calleeRinging ? "Calling" : "Ringing") + " · \(time)" }
            if ongoing { return "Ongoing · \(time)" }
            if incomingMissed { return "Call back · \(time)" }
            if missed { return "No answer · \(time)" }        // my unanswered outgoing call
            // Never rung and never in it (controls audit 5-5): the group talked, I did not. No length,
            // as the Calls tab shows it.
            if outcome == GroupCallOutcome.notJoined { return time }
            if let d = m.callDuration, d > 0 { return "\(durationLabel(d)) · \(time)" }
            return "\(mine ? "Outgoing" : "Incoming") · \(time)"
        }()
        let symbol: String = {
            if video { return incomingMissed ? "video.slash.fill" : "video.fill" }
            if incomingMissed { return "phone.arrow.down.left" }
            return mine ? "phone.arrow.up.right" : "phone.arrow.down.left"
        }()
        // A received Plain call moves its time to the sender line. Retain the
        // full detail for VoiceOver, live call state and the standard layout.
        let headed = ctx.plain && !mine
        let cardDetail: String? = {
            guard headed else { return nil }
            if silenced { return "Focus mode" }
            if ringing { return "Ringing" }
            if ongoing { return "Ongoing" }
            if !missed, outcome != GroupCallOutcome.notJoined, let d = m.callDuration, d > 1 {
                return durationLabel(d)
            }
            return ""
        }()
        return CallRow(
            mine: mine, status: status, detail: detail, symbol: symbol,
            missedIncoming: incomingMissed, live: ringing || ongoing, video: video,
            // The call bubble follows the chat colour like every other sent bubble, instead of
            // always being the brand accent.
            fill: mine ? myFill(ctx) : ctx.plain ? .solid(PlainMetrics.page(dark: ctx.dark)) : receivedFill(ctx),
            rim: !mine && (ctx.onWallpaper || ctx.plain),
            silenced: silenced,
            // In a group, whose call it was (owner 2026-10-20: "I don't know who is calling").
            // And in a plain one-to-one chat, where the photo lane is there for every message.
            callerName: (ctx.isGroup || ctx.plain) && !mine ? ctx.nameFor(m.callerUid ?? m.authorId) : nil,
            callerPhoto: (ctx.isGroup || ctx.plain) && !mine ? ctx.avatarFor(m.callerUid ?? m.authorId) : nil,
            callerKey: headed ? (m.callerUid ?? m.authorId) : "",
            headerTime: headed ? time : nil, cardDetail: cardDetail,
            plain: ctx.plain)
    }

    private static func durationLabel(_ s: Int) -> String {
        if s < 60 { return "\(s) sec" }
        if s < 3600 { return String(format: "%d:%02d", s / 60, s % 60) }
        return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
    }
}

// MARK: - Collab posts (owner 2026-12-19)

/// "Kasim & Tech Daily" for a shared channel post (the original's channel first), nil otherwise.
/// A post still waiting for the other channel's yes names only its own channel, so nothing shows.
func collabNames(_ msg: Message, ctx: MessageRowContext) -> String? {
    guard ctx.isChannel, !msg.deleted else { return nil }
    let own = ctx.channelTitle.isEmpty ? "This channel" : ctx.channelTitle
    if let c = msg.collab, c.accepted { return "\(own) & \(c.title)" }
    if let o = msg.collabOf { return "\(o.title) & \(own)" }
    return nil
}

/// A photo, video or album collab post carries the pair in its signature line instead of a band.
func collabSignature(_ msg: Message, ctx: MessageRowContext, media: Bool) -> String? {
    guard media, let names = collabNames(msg, ctx: ctx) else { return nil }
    return names
}

