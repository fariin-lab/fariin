import UIKit

// ===== ONE plan per row: the height the list measures AND the rects the cell draws =====
//
// ⛔ THE RULE THIS FILE EXISTS TO ENFORCE. Before the migration a row was measured by rendering the
// SwiftUI bubble into an off-screen `UIHostingController` and asking its size, then rendered again
// inside a `UIHostingConfiguration` at a slightly different proposed width, on a different layout
// clock. Every "the bubble is clipped", "the text ellipsises with room below it", "the gap under
// this row is wrong" report came out of those two passes disagreeing.
//
// Here there is one pass. `plan(_:width:)` returns a RowPlan; the list's height is `plan.height`
// and the cell's layout is `plan`'s rects. They cannot disagree because they are the same value.
//
// Everything is in ROW coordinates unless a comment says otherwise.

/// The "Forwarded from" block's parts (owner 2026-11-10), in the block's own coordinates so they
/// need no shifting when the row moves: the block's frame is `BubblePlan.forwarded`.
struct ForwardFromPlan {
    var line1: CGRect       // "Forwarded from"
    var photo: CGRect       // the source's photo, 20pt
    var title: CGRect       // its name, one line, cut short at the end
    var chevron: CGRect
    var line1Color: UIColor
    var ink: UIColor        // the title, and the chevron at 70%
}

struct QuoteInnerPlan {
    var accent: CGRect
    var thumb: CGRect?
    var name: CGRect
    var snippet: CGRect
    var nameAttr: NSAttributedString
    var snippetAttr: NSAttributedString
    /// ⛔ THE GAP THE TEXT COLUMN MUST LEAVE ON ITS RIGHT, so the view can re-stretch that column to
    /// the width the box is ACTUALLY drawn at.
    ///
    /// The quote box is filled to the bubble's content width by the caller, while these inner rects
    /// were computed against the quote's own measured width and never re-laid — so replying to a
    /// short message with a long one drew a grey box about 280 wide holding a text column about 150
    /// wide, ellipsising at roughly half the box with a hundred points of empty grey beside it. That
    /// is the "reply empty space" report. The comment above these rects claimed the caller laid them
    /// out against the filled width; nothing did.
    var trailingInset: CGFloat
}

/// Where a photo/video/gif bubble's parts go, in BUBBLE coordinates.
///
/// The media wears the bubble's own corners and sits flush against them — no inset — and the
/// caption, when there is one, is flush below it under the SAME background and the same clip. One
/// bubble, never two.
struct MediaPlan {
    var media: CGRect
    /// The caption block, with its 12pt insets already applied to `captionText`.
    var caption: CGRect?
    var captionText: CGRect?
    var captionAttr: NSAttributedString?
    /// The caption's tappable runs (links, @names, #tags), in `captionAttr`'s ranges.
    var captionLinks: [BubbleText.LinkRun] = []
    var captionMetaOnOwnLine: Bool
    /// The footer. On a captioned bubble it lives in the caption row like any other meta; on a bare
    /// photo it floats on the picture in its own dark capsule, which is why it has a background
    /// rect of its own.
    var metaCapsule: CGRect?
    var duration: CGRect?               // a video's "0:42" badge
    var playBadge: CGRect?              // a video's play glyph
    var uploadRing: CGRect?
    var kind: BubbleBody.MediaBody.Kind
}

/// The mosaic. Tile rects come from `MediaGroupLayout.solve`, the same solver the SwiftUI grid
/// used — it is a pure function over aspects, so there was nothing to port.
struct AlbumPlan {
    struct Tile {
        var rect: CGRect                // grid coordinates
        var playBadge: CGRect?
        var duration: CGRect?
        var durationAttr: NSAttributedString?
        var extraAttr: NSAttributedString?   // the "+N" that rides the last tile
        var ring: CGRect?
    }
    var grid: CGRect                    // bubble coordinates
    var tiles: [Tile]
    var caption: CGRect?
    var captionText: CGRect?
    var captionAttr: NSAttributedString?
    /// The caption's tappable runs (links, @names, #tags), in `captionAttr`'s ranges.
    var captionLinks: [BubbleText.LinkRun] = []
    var captionMetaOnOwnLine: Bool
    var metaCapsule: CGRect?
}

/// A document row: the slot (a 44×58 page preview or a 26pt glyph), the name, the size.
struct FilePlan {
    var slot: CGRect                    // bubble coordinates
    var slotIsPreview: Bool
    var name: CGRect
    var nameAttr: NSAttributedString
    var size: CGRect
    var sizeAttr: NSAttributedString
    var spinner: CGRect?
    /// A song or a playlist (owner 2026-11-21): the music row's rects. The four above are zero then.
    var music: MusicPlan? = nil
}

/// A song: the round play button, the title over the artist, a thin seek bar, the times. A playlist:
/// the cover, the title over "Playlist · N songs", the open/fold button, and when open one row per
/// track. ⚠️ THE WIDTH IS FIXED, like the voice note's: tags and covers are read after the row is
/// drawn (the file has to be on the phone first) and must never resize the bubble when they land.
struct MusicPlan {
    var button: CGRect                  // bubble coordinates; a playlist's cover
    var title: CGRect
    var subtitle: CGRect
    var bar: CGRect?                    // a song: the seek bar's touch rect, the line at its middle
    var times: CGRect?                  // a song: "0:42 / 3:15"
    var chevron: CGRect?                // a playlist: open / fold
    var rows: [CGRect]                  // an open playlist: one per track
}

/// A shared place. The map sits where a photo's picture sits — flush to the top and the sides —
/// with the words below it under the same background and the same clip. One bubble, not a card
/// inside a card.
struct LocationPlan {
    var map: CGRect                     // bubble coordinates
    var pin: CGRect
    var label: CGRect
    var labelAttr: NSAttributedString
    var chevron: CGRect
    /// A running live location's button under the row (nil otherwise).
    var button: CGRect? = nil
    var buttonAttr: NSAttributedString? = nil
}

/// A shared contact: the avatar row, then a full-width "message" button under it.
struct ContactPlan {
    var avatar: CGRect
    var name: CGRect
    var nameAttr: NSAttributedString
    var chevron: CGRect
    var button: CGRect?
    var buttonLabel: CGRect?
    var buttonAttr: NSAttributedString?
}

/// A poll. Every rect is fixed; only the bars' FILL and the percentages change as votes land.
///
/// owner 2026-10-21: two looks, chosen from his mockups. "Thick bars" (default): each option a row
/// with an 8pt bar under it. "Filled rows" (`AppFeatures.pollRows`): each option a rounded row that
/// fills from the left behind its words. The plan carries which one, so the view never asks again.
struct PollPlan {
    struct Option {
        var glyph: CGRect
        var label: CGRect
        var labelAttr: NSAttributedString
        /// The same words in the chosen weight (semibold in Filled rows). Measured with the label,
        /// so switching to it never needs more room.
        var labelChosenAttr: NSAttributedString
        var percent: CGRect             // the slot, right-aligned; the text is written live
        /// Thick bars: the bar under the words. Filled rows: the whole row, which the fill grows in.
        var track: CGRect
        /// The tap target for a vote.
        var hit: CGRect
        // Card look (2026-11-14) only, zero in the older looks.
        /// The words once results show, shortened by the faces and the percentage. Same height as
        /// `label`: the plan measured the words at both widths and kept the taller.
        var labelResult: CGRect = .zero
        /// The small tick (or quiz cross) before the words once results show.
        var mark: CGRect = .zero
        /// 2026-11-14: the option's picture, 34pt, before the words (zero when it has none). Before
        /// results it sits after the ring, with results after the tick slot.
        var thumb: CGRect = .zero
        var thumbResult: CGRect = .zero
    }
    var filledRows: Bool
    /// The side inset, so the in-bubble sender name lines up with the question.
    var inset: CGFloat
    var question: CGRect
    var questionAttr: NSAttributedString
    var subtitle: CGRect
    var subtitleAttr: NSAttributedString
    var options: [Option]
    var trackRadius: CGFloat
    /// The colour of the tick inside a chosen option's filled circle: the bubble's own fill.
    var checkColor: UIColor
    var hairline: CGRect?               // Thick bars only, above the footer
    var total: CGRect                   // footer left, "N votes · View results", written live
    // ── Card look (owner 2026-11-14, "go build" on his canvas). Off in the two older looks. ──
    /// Full 46pt capsules on a light track, the fill grows from the left, faces and percent on the
    /// right. The subtitle carries the vote count; the footer says public or anonymous and the time
    /// left.
    var card: Bool = false
    /// My own bubble: every poll colour is the bubble's ink at an alpha, not the fixed palette.
    var isMe: Bool = false
    /// Footer right slot for "3 days left" / "Ended", right-aligned, ending before the time.
    var timeLeft: CGRect = .zero
    /// A quiz's "You got it right" / "Not this time" line under the options. Reserved for every
    /// quiz, so answering never re-measures the row.
    var quizLine: CGRect? = nil
    /// Room kept on each option's right for voter faces (0 when votes are hidden).
    var facesWidth: CGFloat = 0
}

/// A capsule with a glyph and a word.
struct PillPlan {
    var glyph: CGRect                   // bubble coordinates
    var label: CGRect
    var labelAttr: NSAttributedString
    var symbol: String
    var busy: Bool
    var dimmed: Bool
    /// A view-once message: the dashed ring drawn in `glyph` instead of the SF symbol, in this colour.
    var onceRing: BubbleBody.PillBody.OnceRing? = nil
    var ringColor: UIColor? = nil
    /// The unopened card's second line ("Tap to view"). nil everywhere else.
    var subLabel: CGRect = .zero
    var subAttr: NSAttributedString? = nil
}

/// A voice note. Every rect is fixed; only the waveform's progress and the disc's glyph change as
/// it plays, and neither is geometry.
struct VoicePlan {
    var disc: CGRect                    // bubble coordinates
    /// At rest: the whole column, because the speed pill is not drawn until the note is playing.
    var wave: CGRect
    /// While the speed pill is on screen: the same rect, shortened by the pill and its gap. Two
    /// rects rather than arithmetic in the view, so the plan still owns every number.
    var waveWithSpeed: CGRect
    var speedPill: CGRect
    var duration: CGRect
    /// The TOTAL length, which is what the label reads at rest.
    var durationAttr: NSAttributedString
    /// The same attributes on their own, so the view can spell an ELAPSED time in them while the
    /// note plays without restating the font and the colour. This file's rule is that the plan owns
    /// every number; a view that rebuilt the styling would be a second place for it to drift.
    var durationAttrs: [NSAttributedString.Key: Any]
    var unreadDot: CGRect               // always reserved; the DOT itself is shown or hidden live
    // ⛔ NO `micGlyph` — owner, 2026-09-02: "remove the small icon next of duration". It was a
    // 10pt `mic.fill` sitting 19pt past the duration text. The unread DOT beside it stays: it is
    // not decoration, it is the mark that says nobody has listened to this note yet.
}

/// The story-reply card that floats above a bubble. ROW coordinates — it is not inside the bubble.
struct StoryReplyPlan {
    var caption: CGRect
    var captionAttr: NSAttributedString
    var bar: CGRect?                    // the 5x140 accent bar beside the card
    var thumb: CGRect?                  // the 80x140 story picture
    var unavailable: CGRect?
    var unavailableAttr: NSAttributedString?
}

/// The OG card inside a text bubble. Rects are in BUBBLE coordinates.
struct LinkPreviewPlan {
    var card: CGRect
    var flatQuote = false
    var hero: CGRect?                   // an article's 170pt picture
    /// A quoted album's pictures inside `hero` (2 to 4, card coordinates, 2pt gaps). Empty = the
    /// hero is one picture.
    var heroTiles: [CGRect] = []
    var avatar: CGRect?                 // a profile's 44pt round photo
    var title: CGRect
    var titleAttr: NSAttributedString
    var subtitle: CGRect?
    var subtitleAttr: NSAttributedString?
    var host: CGRect?
    var hostAttr: NSAttributedString?
    var divider: CGRect?
    var button: CGRect?
    var buttonLabel: CGRect?
    var buttonAttr: NSAttributedString?
    /// A call card's 44pt tinted circle with the video glyph, in CARD coordinates.
    var glyph: CGRect? = nil
    /// A call card's "Join Call" button. ⚠️ BUBBLE coordinates, not card ones: it sits under the
    /// words and the time, outside the card, and is placed by the bubble layout.
    var join: CGRect? = nil
    var joinLabel: CGRect? = nil
    var joinAttr: NSAttributedString? = nil
    /// A quoted or linked poll post (owner 2026-11-14), CARD coordinates. nil for every other card.
    var poll: QuotedPollPlan? = nil
    /// A quoted song or playlist (owner 2026-11-21, design "QA"), CARD coordinates. nil for every
    /// other card.
    var music: QuotedMusicPlan? = nil
    /// A channel quote of an ARTICLE (owner 2026-12-01, SPEC 11.7 FINAL): the full article card
    /// under the quote card's header, CARD coordinates, and its plan (measured with
    /// its own origin). nil for every other card.
    var article: CGRect? = nil
    var articlePlan: ArticleCardPlan? = nil
    /// The compact article card at `article` (words or photos added, mockup steps 16-17), drawn by
    /// the quote card's own view. nil for every other card.
    var articleCompact: ArticleCompactPlan? = nil
}

/// The music row inside a quote card: the 52pt cover (its play glyph is its whole rect), the name
/// (the plan's `subtitle`) and its second line here. CARD coordinates.
struct QuotedMusicPlan {
    var cover: CGRect
    var line: CGRect
    var lineAttr: NSAttributedString
}

/// The poll inside a quote card ("Mini poll") or a post-link card ("Link card"), owner 2026-11-14.
/// Only the fills, the percentages and the footer words are written live; no rect depends on a vote.
struct QuotedPollPlan {
    struct Bar {
        var track: CGRect
        var label: CGRect
        var labelAttr: NSAttributedString
        var percent: CGRect
    }
    /// The link card's 44pt square with the drawn bar chart; nil in a quote card.
    var glyph: CGRect?
    /// Up to three option bars (quote card only).
    var bars: [Bar] = []
    var more: CGRect?
    var moreAttr: NSAttributedString?
    /// The live line: "N votes · tap to vote" (quote) or "N options · N votes · fariin.com" (link).
    var footer: CGRect
    var footerAttr: NSAttributedString
    var optionCount: Int
    var linkCard: Bool
}

struct BubblePlan {
    var bubble: CGRect                  // the bubble's own frame, row coordinates
    var radii: BubbleRadii
    /// A true capsule, with CIRCULAR ends. Not the same shape as a continuous corner at half the
    /// height — a squircle that far round reads as a lozenge, and the tombstone is a capsule in the
    /// design precisely so it does not read as a bubble.
    var isCapsule: Bool = false
    var fill: BubbleFill
    var rim: Bool

    // Inside the bubble
    var text: CGRect
    var meta: CGRect
    var metaOnOwnLine: Bool
    var quote: CGRect?                  // bubble coordinates
    var quoteInner: QuoteInnerPlan?
    var bodyAttr: NSAttributedString
    var links: [BubbleText.LinkRun]
    var textColor: UIColor
    var metaColor: UIColor
    var tombstoneIcon: CGRect?          // the slashed circle on a deleted-message capsule
    var mediaPlan: MediaPlan?           // set only for a photo/video/gif bubble
    var albumPlan: AlbumPlan?
    var filePlan: FilePlan?
    var locationPlan: LocationPlan?
    var contactPlan: ContactPlan?
    var pollPlan: PollPlan?
    var linkPlan: LinkPreviewPlan?
    var storyReplyPlan: StoryReplyPlan?
    var voicePlan: VoicePlan?
    var pillPlan: PillPlan?
    // Outside the bubble, row coordinates
    var avatar: CGRect?
    var senderName: CGRect?
    var senderNameAttr: NSAttributedString?
    var verifiedMark: CGRect?
    /// owner 2026-10-18: the sender's Role chip after the name (and tick) inside the first bubble,
    /// its words, and the tint its capsule is filled with. nil when there is no role or no room.
    var roleChip: CGRect? = nil
    var roleAttr: NSAttributedString? = nil
    var roleTint: UIColor? = nil
    var forwarded: CGRect?
    var forwardedIcon: CGRect?
    /// Set when `forwarded` is the two-line "Forwarded from <group or channel>" block inside the
    /// bubble (owner 2026-11-10) rather than the one-line tag; `forwardedIcon` is nil then.
    /// Defaulted so the plans built without decorations keep their memberwise inits.
    var forwardFromPlan: ForwardFromPlan? = nil
    var reactions: [CGRect]             // one per chip, row coordinates
    var reactionAttrs: [NSAttributedString]
    var reactionMine: [Bool]
    /// One per chip, aligned with `reactions`. Empty where the chip shows a count instead of faces.
    var reactionFaces: [[ReactionFace]] = []
    /// ⛔ WHICH SIDE'S BUBBLE THESE PILLS SIT ON, carried so the cell can colour them — the
    /// reference app picks a reaction's palette by side before it asks anything else, and the cell
    /// has a `BubblePlan`, not the `BubbleRow` that knows `isMe`. See `ReactionChipView.configure`.
    ///
    /// ⚠️ DEFAULTED so the three plans built without decorations keep their memberwise inits.
    var reactionsOnMyBubble: Bool = false
    /// The pills sit OUTSIDE the bubble, under a picture, on the wallpaper (2026-09-27). They take a
    /// dark see-through fill like the time capsule, since there is no bubble colour under them.
    var reactionsFreeform: Bool = false
    var glassReactions = false
    /// Page coordinates, including the detached controls. The share button uses the
    /// column edge even for short text, narrow attachments and multi-line reactions.
    var plainColumn: CGRect? = nil
    /// The red (!) outside a failed send's bubble, in row coordinates. See `decorations`.
    var failBadge: CGRect?
    /// A channel post's "N Quotes" bar along the bubble's bottom, BUBBLE coordinates (owner 2026-11-06).
    var quoteBar: CGRect? = nil
    var quoteBarAttr: NSAttributedString? = nil
    var quoteBarFaces: [String] = []
    /// The reply icon in place of faces (owner 2026-11-07): replies on, none yet (or their faces not in yet).
    var quoteBarIcon = false
    /// The faces are people (round), not channels.
    var quoteBarPeople = false
    /// A picture style's stretchable picture behind the words (owner 2026-11-07); nil for most bubbles.
    var picture: PicturePlan? = nil
    /// A channel article's card (2026-12-01, `ArticleCardLayout`); nil for every other bubble.
    /// Defaulted so the other plans keep their memberwise inits.
    var articlePlan: ArticleCardPlan? = nil
    /// Where that card sits, BUBBLE coordinates (owner 2026-12-01, SPEC 11.7: a pasted link's
    /// card 6 pt in, a channel quote's card inside the quote card). nil = the whole bubble.
    var articleFrame: CGRect? = nil
    /// A quoted sentence's white box ("Quote in chat", 11.7), drawn at `articleFrame`.
    var articleBox: ArticleQuoteBoxPlan? = nil
    /// The reply line above a plain message's name, with the curve down to the photo (2026-12-25).
    var plainReply: PlainReplyPlan? = nil
}

/// "Name  what they said" over a plain message (owner 2026-12-25). `frame` is in row coordinates,
/// everything else in the frame's own.
struct PlainReplyPlan {
    var frame: CGRect
    var face: CGRect
    var label: CGRect
    var attr: NSAttributedString
    var thumb: CGRect?
    /// The line from over the sender's photo (`from`) up and round to the small face (`to`).
    var connector: (from: CGPoint, to: CGPoint)?
}

/// Where a picture style's picture is drawn: BUBBLE coordinates, reaching past the bubble's outline
/// by the style's art (`PictureStyle.art`) on every side.
struct PicturePlan: Equatable {
    var id: String
    var frame: CGRect
    var rim: Bool
    /// How far the bubble's bottom edge sits under its last line of content: the style's own bottom
    /// inset plus whatever the bubble grew to reach its corners. Reactions inside measure from it.
    var textBottomInset: CGFloat = BubbleMetrics.vPad
}

struct NoticePlan {
    var capsule: CGRect
    var text: CGRect                    // capsule coordinates
    var attr: NSAttributedString
    var style: NoticeRow.Style
    var onWallpaper: Bool
    var wallpaperBlur: WallpaperBlurState?
    /// The answer buttons under the notice, in ROW coordinates like `capsule`. See `NoticeRow.actions`.
    var buttons: [NoticeButtonPlan] = []
    /// `.storyCard`: the story picture and its ring, in CAPSULE coordinates, and what fills them.
    var image: CGRect? = nil
    var ring: CGRect? = nil
    var storyThumbUrl: String? = nil
    var flightKey: String = ""
    /// `.pill` with more than one line only (owner 2026-10-17): each line's own background, in
    /// CAPSULE coordinates, stacked touching. Empty means the plain capsule, as before.
    var lineRows: [CGRect] = []
    var lineRadius: CGFloat = 0
    /// Grey words on the page with no plate (a plain chat, 2026-12-25).
    var bare = false
}

struct NoticeButtonPlan {
    var id: String
    var rect: CGRect                    // row coordinates
    var text: CGRect                    // button coordinates
    var attr: NSAttributedString
}

struct DividerPlan {
    var leftLine: CGRect
    var label: CGRect
    var rightLine: CGRect
    var attr: NSAttributedString
    /// Fading chevrons beside the words instead of lines (a plain chat, 2026-12-25).
    var chevrons = false
}

struct CallPlan {
    var plain = false
    var headerName: CGRect? = nil
    var headerTime: CGRect? = nil
    var bubble: CGRect
    var disc: CGRect                    // bubble coordinates
    var status: CGRect
    var detail: CGRect
    var statusAttr: NSAttributedString
    var detailAttr: NSAttributedString
    var symbol: String
    var iconColor: UIColor
    var discColor: UIColor
    var fill: BubbleFill
    var rim: Bool
    /// The caller's face beside a group call row (row coordinates), as a group message has.
    var avatar: CGRect? = nil
}

enum RowBodyPlan {
    case bubble(BubblePlan)
    case notice(NoticePlan)
    case call(CallPlan)
}

struct RowPlan {
    var width: CGFloat
    var height: CGFloat
    var dateHeader: NoticePlan?
    var divider: DividerPlan?
    var body: RowBodyPlan
    var checkbox: CGRect?
    /// Horizontal offset of the content while the selection control is visible.
    var selectionShift: CGFloat = 0
    /// Where the row's own content starts (below a date pill and the unread divider), and which side
    /// it sits on (nil: a notice, never selectable). Kept so a plan can be re-dressed for a selection
    /// flip without laying the row out again (`MessageRowLayout.reselected`, perf audit L1).
    var contentTop: CGFloat = 0
    var leading: Bool? = nil
}

enum MessageRowLayout {

    // Selection chrome, to the reference's numbers: a 28pt circle 6pt in from the edge. A row on the
    // leading side slides 42pt; a row on the trailing side stays and the circle slides in by itself.
    static let checkboxSize: CGFloat = 28
    static let checkboxLeading: CGFloat = 6
    static let selectionShift: CGFloat = 42
    /// Their `CVComponentMessage.selectionAnimationDuration`. One number for the row slide, the bar
    /// swap and the delay before the second pass takes the circle out of the cell — if they drift,
    /// the circle is either removed mid-slide or left parked on screen after it.
    static let selectionAnimationDuration: TimeInterval = 0.2

    // ── The entry point ──

    static func plan(_ m: MessageRowModel, width: CGFloat) -> RowPlan {
        let width = max(1, width)
        var y: CGFloat = 0

        // The day separator and the unread divider stack ABOVE the row's own content, in that
        // order — the same shape the SwiftUI row had, which is what keeps row ids stable.
        var header: NoticePlan?
        if let d = m.dateHeader {
            var p = notice(d, width: width, plain: m.plain)
            p.capsule.origin.y += y + 8                       // .padding(.vertical, 8)
            y += p.capsule.height + 16
            header = p
        }
        var divider: DividerPlan?
        if m.showsUnreadDivider {
            var p = unreadDivider(width: width, plain: m.plain)
            let top = y + (m.plain ? PlainMetrics.unreadTop : 8)
            p.leftLine.origin.y += top
            p.label.origin.y += top
            p.rightLine.origin.y += top
            y = top + (m.plain ? PlainMetrics.unreadHeight + PlainMetrics.unreadBottom : p.label.height + 8)
            divider = p
        }

        // ⛔ THE SELECTION LANE EXISTS WHILE `selecting || wasSelecting`, exactly as theirs does.
        // Their whole build and measure of the selection column is guarded by
        // `isShowingSelectionUI || wasShowingSelectionUI`, so the lane is still there for the ONE
        // pass that slides the circle out, and gone on the next. Keying it on `selecting` alone is
        // what left the row no space to animate out through.
        // Bubbles slide without reflow. A Plain row can use the full width, so
        // it must give the selection lane real space before the animation starts.
        let contentX = BubbleMetrics.rowMargin
        let contentW = max(1, width - BubbleMetrics.rowMargin * 2)

        var body: RowBodyPlan
        var contentHeight: CGFloat

        switch m.content {
        case .bubble(let b):
            // 2026-10-17 (owner, "there's no space"): a sticker has no bubble to separate it, so two
            // in a row from the same person touched. It always keeps a gap above it.
            var top = m.topSpacing
            if case .media(let mb) = b.body, mb.kind == .sticker { top = max(top, 8) }
            // 2026-10-25 (owner, "no space between images, just slightly"): two photos or videos in
            // a row read as one block at the 2 pt grouped gap. A little more, not a sticker's 8.
            else if case .media = b.body { top = max(top, 5) }
            // 2026-10-21 (owner, "spaces between polls are small"): two big poll cards from the same
            // person read as one block at the 2 pt grouped gap. A poll keeps 10 above it.
            if case .poll = b.body { top = max(top, 10) }
            // A picture-styled bubble is never merged into a run (owner 2026-11-07): the normal
            // small gap above it, and its art above the outline comes on top of that (`bubble`).
            if case .text = b.body, b.picture != nil { top = max(top, 6) }
            let reserved = b.plain && m.selecting ? selectionShift : 0
            var displayed = b
            if b.plain && m.selecting { displayed.shareable = false }
            var p = bubble(displayed, originX: contentX, availableWidth: contentW, rowWidth: width - reserved,
                           topSpacing: top)
            contentHeight = p.totalHeight
            p.plan.offsetVertically(by: y)
            body = .bubble(p.plan)
        case .notice(let n):
            var p = notice(n, width: width, plain: m.plain)
            p.capsule.origin.y += y + 6
            for i in p.buttons.indices { p.buttons[i].rect.origin.y += y + 6 }
            // The buttons hang under the pill, so the row is as tall as the lowest of them.
            // A story card holds its button inside, so the card itself can be the lowest thing.
            let bottom = max(p.capsule.maxY, p.buttons.map(\.rect.maxY).max() ?? 0)
            contentHeight = bottom - p.capsule.minY + 12      // .padding(.vertical, 6)
            body = .notice(p)
        case .call(let c):
            // A group call by someone else leaves the avatar column, as their messages do. In a
            // plain chat it lines up with the plain messages, the photo at its top (2026-12-25).
            let lane = c.plain && c.callerName != nil
            let col: CGFloat = lane ? PlainMetrics.textX - contentX
                : c.callerName != nil ? BubbleMetrics.avatarSize + BubbleMetrics.avatarGap : 0
            let spare = lane && m.selecting ? selectionShift : 0
            let available = lane ? max(1, width - PlainMetrics.textX - PlainMetrics.margin - spare) : contentW - col
            var p = call(c, originX: contentX + col, availableWidth: available, rowWidth: width)
            let top = c.plain ? max(8, m.topSpacing) : 8
            p.bubble.origin.y = y + top
            if lane, let name = c.callerName, let time = c.headerTime {
                let font = BubbleMetrics.senderNameFont
                let small = BubbleMetrics.metaFont
                let timeW = min(available, ceil((time as NSString).size(withAttributes: [.font: small]).width))
                let nameW = min(max(0, available - timeW - PlainMetrics.nameToMeta),
                                ceil((name as NSString).size(withAttributes: [.font: font]).width))
                let header = CGRect(x: PlainMetrics.textX, y: y + top, width: nameW, height: ceil(font.lineHeight))
                p.headerName = header
                p.headerTime = CGRect(x: header.maxX + PlainMetrics.nameToMeta,
                                      y: header.minY + font.ascender - small.ascender,
                                      width: timeW, height: ceil(small.lineHeight))
                p.bubble.origin.y = header.maxY + PlainMetrics.nameToBlock
            }
            if col > 0 {
                let size = lane ? PlainMetrics.avatarSize : BubbleMetrics.avatarSize
                p.avatar = CGRect(x: lane ? PlainMetrics.avatarX : contentX,
                                  y: lane ? y + top : p.bubble.maxY - size,
                                  width: size, height: size)
            }
            contentHeight = max(p.bubble.maxY, p.avatar?.maxY ?? 0) - y
            body = .call(p)
        }

        // The checkbox is centred against the row's content, not the whole row: with a date header
        // above, centring on the row would float it into the separator.
        //
        // A leading row's circle sits one slide to the left of its place, so the row's own slide
        // carries it in and back out. A notice cannot be selected, as in the reference: no circle,
        // and it does not move.
        let leading: Bool?
        switch m.content {
        case .bubble(let b): leading = !b.isMe
        case .call(let c): leading = !c.mine
        case .notice: leading = nil
        }
        var result = RowPlan(width: width, height: y + contentHeight,
                             dateHeader: header, divider: divider, body: body, checkbox: nil,
                             contentTop: y, leading: leading)
        positionSelection(&result, model: m)
        return result
    }

    /// A cell's transform moves its check along with the content. Compensate
    /// once here so both cached and freshly measured rows land on the same x.
    private static func positionSelection(_ p: inout RowPlan, model m: MessageRowModel) {
        p.checkbox = nil
        p.selectionShift = 0
        guard m.selecting || m.wasSelecting, let incoming = p.leading else { return }
        let shift: CGFloat = incoming ? selectionShift : (m.plain ? -6 : 0)
        let x: CGFloat = m.plain ? 14 : checkboxLeading
        let mid = checkboxMidY(m, p.body, top: p.contentTop, height: p.height - p.contentTop)
        p.checkbox = CGRect(x: x - shift, y: mid - checkboxSize / 2,
                            width: checkboxSize, height: checkboxSize)
        if m.selecting { p.selectionShift = shift }
    }

    static func reselected(_ p: RowPlan, for m: MessageRowModel) -> RowPlan {
        if m.plain, p.leading == true, (p.selectionShift > 0) != m.selecting {
            return plan(m, width: p.width)
        }
        var out = p
        positionSelection(&out, model: m)
        return out
    }

    /// Keep the check beside the parked avatar, stopping before the row ends.
    static func pinnedCheckTop(_ original: CGFloat, visibleTop: CGFloat, height: CGFloat,
                               avatarSize: CGFloat) -> CGFloat {
        let parked = floor(visibleTop + (avatarSize - checkboxSize) / 2)
        return max(original, min(parked, height - checkboxSize - 4))
    }

    private struct BubbleResult { var plan: BubblePlan; var totalHeight: CGFloat }

    private static func bubble(_ b: BubbleRow, originX: CGFloat, availableWidth: CGFloat,
                               rowWidth: CGFloat, topSpacing: CGFloat) -> BubbleResult {
        b.plain ? plainMessage(b, rowWidth: rowWidth, topSpacing: topSpacing)
                : bubbleBody(b, originX: originX, availableWidth: availableWidth,
                             rowWidth: rowWidth, topSpacing: topSpacing)
    }

    // ── A plain message (owner 2026-12-25, `MessageStyle`) ──

    /// The link colour on my soft bubble; nil for every other message.
    private static func softLink(_ b: BubbleRow) -> UIColor? {
        guard b.soft, case .solid(let fill) = b.fill else { return nil }
        return SoftTint.link(on: fill, dark: b.textHex == SoftTint.ink(dark: true))
    }

    /// Where the selection circle sits. A plain chat puts it level with what the row starts with (the
    /// photo, the first line, the top of a picture), so it reads as that message's; bubbles keep it
    /// in the middle of the row.
    private static func checkboxMidY(_ m: MessageRowModel, _ body: RowBodyPlan, top: CGFloat, height: CGFloat) -> CGFloat {
        if m.plain, case .call(let c) = body { return c.avatar?.midY ?? c.bubble.midY }
        guard m.plain, case .bubble(let row) = m.content, case .bubble(let b) = body else { return top + height / 2 }
        if let a = b.avatar { return a.midY }
        if let name = b.senderName { return name.midY }
        if let forward = b.forwarded {
            let line = b.forwardFromPlan == nil ? forward.height : ceil(BubbleMetrics.fwdFromFont.lineHeight)
            return forward.minY + line / 2
        }
        if row.boxless, b.text.height > 0 {
            return b.bubble.minY + b.text.minY + min(b.text.height, ceil(BubbleMetrics.bodyFont.lineHeight)) / 2
        }
        return b.bubble.minY + min(b.bubble.height / 2, 17.5)
    }

    /// The air a kind keeps between its bubble's edge and its content. A plain message has no
    /// visible edge, so its box is laid out as ever and then moved up and left by this much: the
    /// words land under the name, and nothing inside the box has to know.
    private static func plainInset(_ b: BubbleRow) -> CGSize {
        guard b.boxless else { return .zero }
        switch b.body {
        case .text, .jumbomoji: return CGSize(width: BubbleMetrics.hPad, height: BubbleMetrics.vPad)
        case .tombstone: return CGSize(width: 14, height: 8)
        case .file(let f): return CGSize(width: f.music != nil ? 12 : 13, height: 10)
        case .voice: return CGSize(width: 13, height: 7)
        default: return .zero          // a picture is flush with its box
        }
    }

    /// How much of the box under the last thing drawn is empty, given back to the row.
    private static func plainTail(_ b: BubbleRow, _ p: BubblePlan) -> CGFloat {
        guard b.boxless, b.storyReply == nil else { return 0 }
        if p.mediaPlan?.caption != nil || p.albumPlan?.caption != nil { return 10 }   // `captionBlock`
        return plainInset(b).height
    }

    /// Reply line, then photo · name · mark · tag · time, then the forwarded line, then the message
    /// itself with no bubble. The message is planned by `bubbleBody` like any other, with the parts
    /// this header draws taken off it, so every kind keeps ONE set of measurements.
    private static func plainMessage(_ b: BubbleRow, rowWidth: CGFloat, topSpacing: CGFloat) -> BubbleResult {
        let lane = b.sender.map { !$0.nameOnly } ?? false
        let x = lane ? PlainMetrics.textX : PlainMetrics.margin
        // The whole column on a phone; on a wide screen (an iPad) a line of words stays readable.
        let cap: CGFloat = rowWidth > 500 ? floor(rowWidth * (rowWidth >= 768 ? 0.65 : 0.85)) : .greatestFiniteMagnitude
        let side: CGFloat = b.showsFailedBadge ? 28
            : (b.wide && b.shareable && b.canSwipeToReply ? PlainMetrics.sideButtonsWidth : 0)
        let right = max(x + 1, min(rowWidth - PlainMetrics.margin - side, x + cap))
        let w = right - x
        let head = b.sender?.showsName == true
        var y = topSpacing

        // The reply line. Its curve is finished below, once the photo's place is known.
        var reply: PlainReplyPlan?
        if let q = b.quote {
            reply = plainReply(q, x: x, y: y, width: w)
            y = (reply?.frame.maxY ?? y) + PlainMetrics.replyToName
        }

        // The name line.
        var avatar: CGRect?, name: CGRect?, mark: CGRect?, chipRect: CGRect?, metaRow: CGRect?
        var nameAttr: NSAttributedString?
        let chip = head ? roleChip(b) : nil
        if head, let s = b.sender {
            let attr = NSAttributedString(string: s.name, attributes: [
                .font: BubbleMetrics.senderNameFont,
                .foregroundColor: s.nameOnly ? BubblePalette.receivedText : BubblePalette.senderColor(s.colorSeed)])
            let one = BubbleText.size(attr, width: .greatestFiniteMagnitude)
            let meta = BubbleText.lineSize(BubbleText.meta(b.meta, isMe: false, color: BubblePalette.receivedMeta, plainHeader: true))
            let tick: CGFloat = s.verified ? 4 + BubbleMetrics.verifiedSide : 0
            // The time always keeps its room; a long name is cut, and the tag goes before the name is.
            let reservedName = min(one.width, 44) + tick + PlainMetrics.nameToMeta
            let separate = !s.nameOnly && meta.width + reservedName > w
            let timeWidth = min(meta.width, s.nameOnly ? max(0, w - reservedName) : w)
            let room = max(0, w - tick - (separate ? 0 : timeWidth + PlainMetrics.nameToMeta))
            let nameW = min(one.width, room)
            name = CGRect(x: x, y: y, width: nameW, height: one.height)
            nameAttr = attr
            var end = x + nameW
            if s.verified {
                mark = CGRect(x: end + 4, y: y + (one.height - BubbleMetrics.verifiedSide) / 2,
                              width: BubbleMetrics.verifiedSide, height: BubbleMetrics.verifiedSide)
                end += tick
            }
            if let chip {
                let lead = PlainMetrics.nameToMeta + 5
                let chipW = min(chip.size.width, room - nameW - lead - 10)
                if chipW >= BubbleMetrics.roleMinWidth {
                    chipRect = CGRect(x: end + lead, y: y + (one.height - chip.size.height) / 2,
                                      width: chipW, height: chip.size.height)
                    end += lead + chipW + 10
                }
            }
            // Align the smaller figures to the channel title's visual center. Keep
            // private and group sender headers on their existing baseline.
            let metaOffset = s.nameOnly ? (one.height - meta.height) / 2
                : BubbleMetrics.senderNameFont.ascender - BubbleMetrics.metaFont.ascender
            metaRow = CGRect(x: separate ? x : end + PlainMetrics.nameToMeta,
                             y: separate ? y + one.height : y + metaOffset,
                             width: timeWidth, height: meta.height)
            if lane, s.showsAvatar {
                // Centred between the name's caps and the first line of words.
                let f = BubbleMetrics.senderNameFont
                let centre = ((f.ascender - f.capHeight) + one.height + PlainMetrics.nameToText
                              + BubbleMetrics.bodyFont.ascender) / 2
                avatar = CGRect(x: PlainMetrics.avatarX, y: y + max(0, centre - PlainMetrics.avatarSize / 2),
                                width: PlainMetrics.avatarSize, height: PlainMetrics.avatarSize)
            }
            y += one.height + (separate ? meta.height : 0)
        }
        if let a = avatar, var r = reply {
            // The frame grows left and down to hold the curve; what is inside it moves right.
            let left = a.midX - PlainMetrics.connectorWidth / 2
            let dx = r.frame.minX - left
            r.face.origin.x += dx; r.label.origin.x += dx; r.thumb?.origin.x += dx
            let bottom = max(r.frame.maxY, a.minY - PlainMetrics.connectorGap)
            r.connector = (from: CGPoint(x: PlainMetrics.connectorWidth / 2,
                                         y: a.minY - PlainMetrics.connectorGap - r.frame.minY),
                           to: CGPoint(x: r.face.minX - 3.5, y: r.face.midY))
            r.frame = CGRect(x: left, y: r.frame.minY, width: r.frame.maxX - left, height: bottom - r.frame.minY)
            reply = r
        }

        // The forwarded line.
        var fwdY: CGFloat = 0, fwdSize = CGSize.zero, fwdIconW: CGFloat = 0
        if b.forwarded {
            if head { y += BubbleMetrics.nameForwardGap }
            fwdY = y
            if fromInBubble(b) {
                fwdSize = fwdFromSize(b, maxWidth: w)
                y += fwdSize.height + BubbleMetrics.fwdBottomPad
            } else {
                let icon = UIImage(systemName: "arrowshape.turn.up.right.fill",
                                   withConfiguration: forwardedIconConfig(b))
                fwdIconW = ceil(icon?.size.width ?? 11)
                let font = forwardedLineFont(b)
                let words = ceil((b.forwardedLine as NSString).size(withAttributes: [.font: font]).width)
                fwdSize = CGSize(width: min(fwdIconW + 3 + words, w), height: ceil(font.lineHeight))
                y += fwdSize.height
            }
        }

        // The message, without what the header above already says.
        var inner = b
        inner.sender = nil; inner.quote = nil
        inner.forwarded = false; inner.forwardFrom = nil
        if head || !b.meta.saysMore { inner.meta = .blank }
        if head || b.forwarded || b.quote != nil { y += plainGap(b) }
        // Under a story card the box keeps its place: its own inset lines the words up with the picture.
        let inset = b.storyReply == nil ? plainInset(b) : .zero
        let originX = x - inset.width
        // Reserve failure space once for the header, body and footer alike.
        inner.showsFailedBadge = false
        var out = bubbleBody(inner, originX: originX,
                             availableWidth: right + inset.width - originX,
                             rowWidth: rowWidth, topSpacing: y - inset.height)
        out.totalHeight = max(out.totalHeight - plainTail(b, out.plan), avatar?.maxY ?? 0)

        let box = out.plan.bubble.origin
        out.plan.avatar = avatar
        out.plan.senderName = name
        out.plan.senderNameAttr = nameAttr
        out.plan.verifiedMark = mark
        if let chip, let chipRect {
            out.plan.roleChip = chipRect
            out.plan.roleAttr = chip.attr
            out.plan.roleTint = chip.tint
        }
        if let metaRow {
            // In the box's own coordinates like every footer, so the clock laid over it follows.
            out.plan.meta = metaRow.offsetBy(dx: -box.x, dy: -box.y)
            out.plan.metaColor = BubblePalette.receivedMeta
        } else if inner.meta.isBlank {
            out.plan.meta = .zero
        }
        if b.forwarded, fromInBubble(b) {
            placeFwdFrom(b, plan: &out.plan, x: x, y: fwdY, width: w, size: fwdSize)
        } else if b.forwarded {
            let ih = forwardedIconHeight(b)
            out.plan.forwardedIcon = CGRect(x: x, y: fwdY + (fwdSize.height - ih) / 2, width: fwdIconW, height: ih)
            out.plan.forwarded = CGRect(x: x + fwdIconW + 3, y: fwdY,
                                        width: max(0, fwdSize.width - fwdIconW - 3), height: fwdSize.height)
        }
        if let r = reply {
            out.plan.plainReply = r
            // The tap's rect (`hitsQuote`): the words and the small face, not the curve.
            let words = r.label.union(r.face).offsetBy(dx: r.frame.minX - box.x, dy: r.frame.minY - box.y)
            out.plan.quote = words
        }
        // Footer controls live below the actual content, including a caption or a
        // continuation's own metadata. Their tap rects use the very same frames.
        var bottom = out.totalHeight
        if !out.plan.reactions.isEmpty {
            var left = x
            var top = bottom + PlainMetrics.capsuleSpacing
            for i in out.plan.reactions.indices {
                var chip = out.plan.reactions[i]
                chip.size.width = min(chip.width, w)
                if left > x && left + chip.width > right {
                    left = x
                    top = bottom + PlainMetrics.capsuleSpacing
                }
                chip.origin = CGPoint(x: left, y: top)
                out.plan.reactions[i] = chip
                left = chip.maxX + BubbleMetrics.reactionChipGap
                bottom = chip.maxY
            }
        }
        if out.plan.quoteBarAttr != nil {
            let top = bottom + PlainMetrics.capsuleSpacing
            out.plan.quoteBar = CGRect(x: x - box.x, y: top - box.y, width: w, height: PlainMetrics.capsuleHeight)
            bottom = top + PlainMetrics.capsuleHeight
        }
        if b.showsFailedBadge {
            let size = BubbleMetrics.failBadge
            let center = max(topSpacing + size / 2, bottom - 16.5)
            out.plan.failBadge = CGRect(x: right + 28 - size, y: center - size / 2, width: size, height: size)
            bottom = max(bottom, center + size / 2)
        }
        out.totalHeight = bottom
        out.plan.plainColumn = CGRect(x: x, y: topSpacing, width: w, height: max(0, bottom - topSpacing))
        return out
    }

    /// Words (or a big emoji) sit close under the name; a picture, a file or a card needs more air.
    private static func plainGap(_ b: BubbleRow) -> CGFloat {
        guard b.storyReply == nil else { return PlainMetrics.nameToBlock }
        switch b.body {
        case .text(let t):
            let box = t.linkPreview?.articleSentence != nil && t.linkPreview?.quotedArticle != nil
            return box ? PlainMetrics.nameToBlock : PlainMetrics.nameToText
        case .jumbomoji, .tombstone: return PlainMetrics.nameToText
        case .contact: return 11 + BubbleMetrics.hairline
        case .file: return PlainMetrics.nameToFile
        case .voice: return PlainMetrics.nameToFile - 3   // its button already stands taller than its row
        default: return PlainMetrics.nameToBlock
        }
    }

    /// The small face, the quoted person's name in their own colour, a tiny picture when there is
    /// one, then their words in grey: one flowing text of at most two lines, its second line back
    /// under the face.
    private static func plainReply(_ q: QuoteChrome, x: CGFloat, y: CGFloat, width: CGFloat) -> PlainReplyPlan {
        let nameFont = BubbleMetrics.senderNameFont
        let textFont = UIFont.systemFont(ofSize: nameFont.pointSize)
        let lead = PlainMetrics.replyFace + PlainMetrics.replyFaceGap
        let para = NSMutableParagraphStyle()
        para.firstLineHeadIndent = lead
        para.baseWritingDirection = .leftToRight   // the face is on the left whatever the name's script
        para.lineBreakMode = .byWordWrapping
        let nameColor = q.authorUid.isEmpty ? BubblePalette.receivedText : BubblePalette.senderColor(q.authorUid)
        let s = NSMutableAttributedString(string: q.authorLine, attributes: [
            .font: nameFont, .foregroundColor: nameColor, .paragraphStyle: para])
        s.append(NSAttributedString(string: "  ", attributes: [.font: textFont, .paragraphStyle: para]))

        let lineH = ceil(max(nameFont.lineHeight, textFont.lineHeight))
        var thumb: CGRect?
        if q.thumb != .none {
            // Only where it fits on the first line whole; a long name goes without.
            // Measured bare: whether a measured width counts the indent or trailing spaces is not
            // something to rely on, so neither is in it.
            let name = BubbleText.size(NSAttributedString(string: q.authorLine, attributes: [.font: nameFont]),
                                       width: .greatestFiniteMagnitude).width
            let gap = ("\u{00A0}\u{00A0}" as NSString).size(withAttributes: [.font: textFont]).width
            let at = lead + ceil(name + gap)
            let side = PlainMetrics.replyThumb
            if at + side + 4 < width {
                thumb = CGRect(x: at, y: (lineH - side) / 2, width: side, height: side)
                let hole = NSTextAttachment()
                hole.image = UIImage()
                hole.bounds = CGRect(x: 0, y: 0, width: side + 4, height: 1)
                let space = NSMutableAttributedString(attachment: hole)
                space.addAttributes([.font: textFont, .paragraphStyle: para],
                                    range: NSRange(location: 0, length: space.length))
                s.append(space)
            }
        }
        let snippet = q.snippet.split(whereSeparator: \.isNewline).joined(separator: " ")
        s.append(NSAttributedString(string: snippet, attributes: [
            .font: textFont, .foregroundColor: UIColor.secondaryLabel, .paragraphStyle: para]))

        let h = min(max(lineH, BubbleText.size(s, width: width).height), lineH * 2)
        return PlainReplyPlan(frame: CGRect(x: x, y: y, width: width, height: h),
                              face: CGRect(x: 0, y: (lineH - PlainMetrics.replyFace) / 2,
                                           width: PlainMetrics.replyFace, height: PlainMetrics.replyFace),
                              label: CGRect(x: 0, y: 0, width: width, height: h),
                              attr: s, thumb: thumb, connector: nil)
    }

    private static func bubbleBody(_ b: BubbleRow, originX: CGFloat, availableWidth: CGFloat,
                                   rowWidth: CGFloat, topSpacing: CGFloat) -> BubbleResult {
        // A bubble style brings its own text colour, so a pastel keeps dark, readable words.
        let styledText = b.textHex.map { BubblePalette.hex(UInt32(truncatingIfNeeded: $0)) }
        let textColor: UIColor = styledText ?? (b.isMe ? BubblePalette.myText : BubblePalette.receivedText)
        let metaColor: UIColor = b.soft ? BubblePalette.receivedMeta : styledText?.withAlphaComponent(0.8) ?? (b.isMe ? BubblePalette.myMeta : BubblePalette.receivedMeta)
        // The group-mention tint. `.accentColor` in the SwiftUI bubble, which in this app is
        // `.primary` — see the note on BubblePalette.accent.
        let accent = BubblePalette.accent

        // The avatar column exists for the whole cluster so the bubbles stay aligned; only the last
        // bubble of a run actually draws a face into it.
        // A name-only sender (a channel's quote post, owner 2026-11-07) keeps the full width, no photo lane.
        let avatarColumn: CGFloat = b.sender != nil && b.sender?.nameOnly != true
            ? BubbleMetrics.avatarSize + BubbleMetrics.avatarGap : 0
        let columnX = originX + (b.isMe ? 0 : avatarColumn)

        // ⛔ THE FAILED BADGE'S LANE COMES OFF THE COLUMN, NOT OFF THE CAP — his screenshot,
        // 2026-08-27: the red (!) drawn on top of the bubble's trailing edge, over the timestamp.
        //
        // It used to come off `maxBubble` only (`columnW - failBadgeColumn`), which is the reference's
        // line `contentMaxWidth -= sendFailureBadgeSize + spacing` copied to the wrong place. Theirs is
        // a STACK: the badge is the last arranged subview, so the bubble's box genuinely ends where the
        // badge begins and every bubble in it is short by that much, whatever its content. Ours places
        // the bubble by right-aligning it to `columnX + columnW`, so a cap the bubble never reaches
        // changes nothing at all — and a two-word message like his never reaches it. Both ended up
        // right-aligned to the same edge and drew on top of each other.
        //
        // Taking it off the column instead reproduces the stack: every bubble kind below places itself
        // against `columnW`, so all of them step aside by exactly one badge plus its gap, and the cap
        // needs no separate subtraction because the column it clamps against is already short.
        let failBadgeColumn = b.showsFailedBadge ? BubbleMetrics.failBadge + BubbleMetrics.failBadgeGap : 0
        let columnW = max(1, availableWidth - avatarColumn - failBadgeColumn)

        // 72% of the LIST's width, then clamped by whatever the column actually has. On a phone the
        // two are the same number; in Stage Manager they are not.
        // A channel post is wider than a chat bubble but leaves a gap on the right (owner 2026-10-29,
        // second look: edge to edge read as a wall). Left-aligned, 44 pt short of the column.
        // Plain words and pictures use the whole column (2026-12-25): with no bubble there is nothing
        // to keep narrow. A picture still stops at its own largest size (`photoBox`).
        let plainWide: Bool = {
            guard b.boxless else { return false }
            switch b.body {
            case .text, .media, .album, .file, .voice, .contact, .location: return true
            default: return false
            }
        }()
        let maxBubble = b.wide ? (b.plain ? columnW : max(1, columnW - 44))
            : plainWide ? columnW : min(BubbleMetrics.maxBubbleWidth(in: rowWidth), columnW)
        // ⛔ A PICTURE STYLE (owner 2026-11-07, `PictureStyles`): text bubbles only. The bubble rect
        // stays the bubble's own OUTLINE; the picture's art reaches past it by `art` on each side,
        // so the outline is set in by that much and the words sit inside by `textInsets` (SPEC 6).
        let pic: PictureStyle? = {
            guard case .text = b.body, let id = b.picture else { return nil }
            return PictureStyles.find(id)
        }()
        let art = pic?.art ?? .zero
        // A picture's side insets are the most room a side can need; the bubble gives back what its
        // real rows do not (see `PictureStyle.sideRoom`).
        let hPad = pic?.textInsets.left ?? BubbleMetrics.hPad, vPad = pic?.textInsets.top ?? BubbleMetrics.vPad
        let hPadR = pic?.textInsets.right ?? BubbleMetrics.hPad, vPadB = pic?.textInsets.bottom ?? BubbleMetrics.vPad
        let maxContent = max(1, maxBubble - art.left - art.right - hPad - hPadR)

        var y = topSpacing

        // ── The two tags above the bubble ──
        //
        // ⚠️ THEY ARE MEASURED NOW AND POSITIONED LATER, once the bubble's own edges are known.
        // The SwiftUI column was a VStack whose width was its widest child — almost always the
        // bubble — so `.padding(.trailing, 12)` on the Forwarded tag meant "12 from the BUBBLE's
        // trailing edge", not from the screen's. Placing it against the full row width instead
        // parked it out at the margin, far from the message it belongs to.

        var senderNameAttr: NSAttributedString?
        var senderNameSize: CGSize = .zero
        if let s = b.sender, s.showsName {
            let attr = NSAttributedString(string: s.name, attributes: [
                .font: BubbleMetrics.senderNameFont,
                // A channel's own name wears the bubble's text colour, like the app's other labels,
                // not a palette colour (owner 2026-11-07).
                .foregroundColor: s.nameOnly ? textColor : BubblePalette.senderColor(s.colorSeed)])
            senderNameAttr = attr
            // ONE LINE, as it is drawn - owner audit 2026-10-06 chat #80. The label is a plain
            // one-line UILabel that truncates, but a name wider than `maxContent` was measured
            // wrapped, so the row reserved two lines above the bubble and drew one: a gap.
            let oneLine = BubbleText.size(attr, width: .greatestFiniteMagnitude)
            // The tick's room comes off the cap first, the reference app's own order (the name is
            // laid out against the width less `credibilityIconWidth`, :2888), so a long name
            // truncates instead of pushing the tick out of the bubble.
            let tickRoom: CGFloat = s.verified ? 4 + BubbleMetrics.verifiedSide : 0
            senderNameSize = CGSize(width: max(0, min(oneLine.width, maxContent - tickRoom)),
                                    height: oneLine.height)
            // owner 2026-10-18: inside the bubble it pushes the CONTENT down, not the bubble. Only a
            // bubble-less message (sticker, big emoji, notice capsule) keeps it floating above.
            if !nameInBubble(b) { y += senderNameSize.height + BubbleMetrics.senderNameGap }
        }

        // The story-reply card is measured with the tags and placed with them — it sits above the
        // bubble in the same column, and like them it pushes the bubble down.
        // The card pushes the bubble down before anything else is laid out. Placed later, by
        // `decorations`, once the bubble's own edges are known — the same two-step the sender name
        // and the Forwarded tag take, and for the same reason.
        if let sr = b.storyReply {
            y += storyReplyCardSize(sr, maxWidth: columnW).height + BubbleMetrics.senderNameGap
        }

        var forwardedSize: CGSize = .zero
        var forwardedIconW: CGFloat = 0
        if b.forwarded, fromInBubble(b) {
            // owner 2026-11-10: from a group or channel it is a two-line block inside the bubble's
            // head, measured here exactly as it is drawn: line 1 + 3 + the taller of the 20pt photo
            // and the title. Never wider than the content column; the title is the part cut short.
            forwardedSize = fwdFromSize(b, maxWidth: maxContent)
        } else if b.forwarded {
            // The glyph's real width, not a guess: an SF Symbol at 9pt is not a square, and a
            // hard-coded box would leave the word sitting at the wrong distance from it.
            let icon = UIImage(systemName: "arrowshape.turn.up.right.fill",
                               withConfiguration: forwardedIconConfig(b))
            forwardedIconW = ceil(icon?.size.width ?? 11)
            // A forwarded article's line is SF 13 semibold (owner 2026-12-01, F1), measured as drawn.
            let fwdFont = forwardedLineFont(b)
            let h = ceil(fwdFont.lineHeight)
            let w = ceil((b.forwardedLine as NSString)
                .size(withAttributes: [.font: fwdFont]).width)
            // "Forwarded from <name>" (owner 2026-11-10) never widens the bubble past its maximum:
            // a long name is cut short by the one-line label instead.
            forwardedSize = CGSize(width: min(forwardedIconW + 3 + w, maxContent), height: h)
            // Under an in-bubble name the Forwarded line goes in with it, name first (the reference
            // app's header order: author, then forward info, then reply, :2755-3051).
            if !nameInBubble(b) { y += h + BubbleMetrics.senderNameGap }
        }
        // Where the in-bubble name band ends (0 when there is none), and how wide it needs the
        // content column to be. Every bubble kind below starts its content under it.
        let nameHeader = nameHeaderBottom(b, senderNameSize: senderNameSize, forwardedSize: forwardedSize)
        let nameHeaderW = nameHeaderWidth(b, senderNameSize: senderNameSize, forwardedSize: forwardedSize)

        // ── Inside the bubble ──

        var quoteOuter: CGSize = .zero
        var quoteInner: QuoteInnerPlan?
        if let q = b.quote {
            let (size, inner) = quoteSize(q, textColor: textColor, maxWidth: maxContent)
            quoteOuter = size
            quoteInner = inner
        }

        // The OG card, when one travelled with the message. It is FULL-WIDTH inside the bubble —
        // it does not hug — so it always drives the bubble to the cap. Measured here because it
        // sits between the quote and the words and therefore contributes to the height.
        var linkCard: BubbleBody.LinkPreview?
        if case .text(let t) = b.body { linkCard = t.linkPreview }

        // The body, measured at the width the text actually wraps in.
        var bodyAttr = NSAttributedString()
        var links: [BubbleText.LinkRun] = []
        var metaOwnLine = false
        var inlineMinW: CGFloat = 0        // last line + footer, when the footer shares it
        var bodySize: CGSize = .zero
        var isTombstone = false
        var isJumbo = false

        switch b.body {
        case .text(let t):
            let built = BubbleText.build(t, meta: b.meta, isMe: b.isMe, textColor: textColor,
                                         accent: accent, textAvail: maxContent,
                                         linkColor: softLink(b) ?? (b.textHex != nil ? textColor : nil),   // styled: links in its text colour
                                         liveEmoji: true)   // no rlottie here on main (`CustomEmojiText.inline`)
            bodyAttr = built.body
            links = built.links
            metaOwnLine = built.metaOnOwnLine
            inlineMinW = built.minContentWidth
            bodySize = BubbleText.size(bodyAttr, width: maxContent)
        case .jumbomoji(let glyphs):
            isJumbo = true
            let count = glyphs.filter { !$0.isWhitespace }.count
            let font = BubbleText.jumbomojiFont(max(1, min(5, count)))
            if b.customEmoji.isEmpty {
                bodyAttr = NSAttributedString(string: glyphs, attributes: [.font: font, .foregroundColor: textColor])
            } else {
                // Custom emoji jumbo (owner 2026-11-28): the same sizes as jumbomoji, as pictures.
                let m = NSMutableAttributedString(string: glyphs, attributes: [.font: font, .foregroundColor: textColor])
                CustomEmojiText.inline(m, links: b.customEmoji, font: font, cachedOnly: true)
                bodyAttr = m
            }
            bodySize = BubbleText.size(bodyAttr, width: maxContent)
            metaOwnLine = true      // the emoji never shares its line with the footer
        case .tombstone(let words):
            isTombstone = true
            bodyAttr = NSAttributedString(string: words, attributes: [
                .font: UIFont.italicSystemFont(ofSize: 15),
                .foregroundColor: (b.strong ? UIColor.white.withAlphaComponent(0.72)
                                          : UIColor.secondaryLabel.withAlphaComponent(0.85))])
            bodySize = BubbleText.size(bodyAttr, width: max(1, maxContent - 18))
        case .pill(let p) where p.onceRing != nil:
            // ⛔ A VIEW-ONCE MESSAGE, IN THE OWNER'S TWO SIZES (2026-11-07, his design picture beside
            // the reference app's chat; ours was a cramped capsule he called ugly). Still no media:
            // the picture is never drawn in the list.
            //   UNOPENED (ring `.one`): a card, 14 / 18 of padding, at least 190 wide, 22 corners.
            //   A 40pt dashed ring with a bold "1", then two lines: "Photo" 18 semibold over a
            //   13pt secondary line, with the time and ticks on that second line's baseline.
            //   OPENED (ring `.empty`): one line, a 24pt empty ring and "Opened" in italic.
            let scale = BubbleMetrics.bodyFont.pointSize / 17   // follows the phone's text size
            let big = p.onceRing == .one
            // owner 2026-11-09: the unopened card was too big for both sides. Compact, the same
            // numbers as Android: a 30pt ring, 10 gap, a 16pt title, no extra gap under it, near
            // one-line height, at least 140 wide.
            let padV: CGFloat = big ? 4 : 9, padH: CGFloat = 14
            let ringW = ceil((big ? 30 : 24) * scale)
            let ringGap: CGFloat = 10, metaGap: CGFloat = 12
            let titleFont = big ? UIFont.systemFont(ofSize: 16 * scale, weight: .semibold)
                                : UIFont.italicSystemFont(ofSize: BubbleMetrics.bodyFont.pointSize)
            let attr = NSAttributedString(string: p.label, attributes: [
                .font: titleFont, .foregroundColor: big ? textColor : metaColor])
            let subFont = UIFont.systemFont(ofSize: 13 * scale)
            let subAttr: NSAttributedString? = big ? NSAttributedString(string: p.onceSubtitle ?? "", attributes: [
                .font: subFont, .foregroundColor: metaColor]) : nil
            let metaAttrO = BubbleText.meta(b.meta, isMe: b.isMe, color: metaColor)
            let metaSizeO = BubbleText.lineSize(metaAttrO)
            let textX = padH + ringW + ringGap
            let textCap = max(1, maxBubble - textX - padH)
            let titleSize = lineSizeOf(attr, cap: textCap)
            let subSize = subAttr.map { lineSizeOf($0, cap: max(1, textCap - metaGap - metaSizeO.width)) } ?? .zero
            let lineGap: CGFloat = 0
            // The line the footer rides: the subtitle on the card, the word on the small one.
            let footLineW = big ? subSize.width : titleSize.width
            let textW = max(big ? titleSize.width : 0, footLineW + metaGap + metaSizeO.width)
            let bubbleWO = min(maxBubble, max(big ? 140 : 0, textX + textW + padH))
            let textH = big ? titleSize.height + lineGap + subSize.height : titleSize.height
            let rowH = max(ringW, textH)
            let bubbleHO = rowH + padV * 2
            let titleY = padV + (rowH - textH) / 2
            let subY = titleY + titleSize.height + lineGap
            // Baselines meet: the footer's (its first font is the meta font) and its line's.
            let footY = big ? subY + subFont.ascender : titleY + titleFont.ascender
            let metaY = footY - BubbleMetrics.metaFont.ascender
            let xO = b.isMe ? (columnX + columnW - bubbleWO) : columnX
            let rectO = CGRect(x: xO, y: y, width: bubbleWO, height: bubbleHO)
            // ⛔ THE BUBBLE'S OWN INK, NEVER A FIXED GREEN (owner 2026-11-29: "why they using that
            // color, fix"). Unopened: on theirs the bubble's text ink (the app's accent, or a custom
            // style's text colour), on mine the footer's ink, the same as my time and ticks. Opened:
            // the footer's ink on both. All three follow light, dark and a custom bubble style.
            let ringColor: UIColor = (!big || b.isMe) ? metaColor : textColor
            var outO = BubblePlan(
                bubble: rectO, radii: .uniform(big ? 18 : bubbleHO / 2), isCapsule: !big,
                fill: b.fill, rim: b.rim,
                text: .zero,
                meta: CGRect(x: bubbleWO - padH - metaSizeO.width, y: metaY,
                             width: metaSizeO.width, height: metaSizeO.height),
                metaOnOwnLine: false, quote: nil, quoteInner: nil,
                bodyAttr: NSAttributedString(), links: [], textColor: textColor, metaColor: metaColor,
                tombstoneIcon: nil, mediaPlan: nil, albumPlan: nil, filePlan: nil,
                locationPlan: nil, contactPlan: nil, pollPlan: nil, linkPlan: nil,
                storyReplyPlan: nil, voicePlan: nil,
                pillPlan: PillPlan(
                    glyph: CGRect(x: padH, y: padV + (rowH - ringW) / 2, width: ringW, height: ringW),
                    label: CGRect(x: textX, y: titleY, width: titleSize.width, height: titleSize.height),
                    labelAttr: attr, symbol: p.symbol, busy: false, dimmed: p.spent,
                    onceRing: p.onceRing, ringColor: ringColor,
                    subLabel: CGRect(x: textX, y: subY, width: subSize.width, height: subSize.height),
                    subAttr: subAttr),
                avatar: nil, senderName: nil, senderNameAttr: nil, verifiedMark: nil,
                forwarded: nil, forwardedIcon: nil, reactions: [], reactionAttrs: [], reactionMine: [],
                failBadge: nil)
            let bottomO = decorations(b, plan: &outO, bubbleRect: rectO, columnX: columnX,
                                      columnW: columnW, originX: originX, topSpacing: topSpacing,
                                      senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                                      forwardedSize: forwardedSize, forwardedIconW: forwardedIconW,
                                      y: rectO.maxY)
            // Grown by its reactions row, the small one takes card corners instead of a tall capsule
            // (the same fix the capsule below carries, owner 2026-09-29).
            if outO.bubble.height > rectO.height + 0.5 {
                outO.isCapsule = false
                outO.radii = .uniform(22)
            }
            return BubbleResult(plan: outO, totalHeight: bottomO)
        case .pill(let p):
            // The same capsule the tombstone wears: a glyph, a word, and no footer of its own —
            // except this one DOES carry the time, because a view-once photo is still a message.
            let glyphW: CGFloat = 20, gap: CGFloat = 8, hPadP: CGFloat = 15, vPadP: CGFloat = 11
            let attr = NSAttributedString(string: p.label, attributes: [
                .font: p.spent ? UIFont.italicSystemFont(ofSize: 15)
                               : UIFont.systemFont(ofSize: 15, weight: .medium),
                .foregroundColor: textColor.withAlphaComponent(p.spent ? 0.6 : 1)])
            let labelSize = lineSizeOf(attr, cap: maxContent)
            let metaAttrP = BubbleText.meta(b.meta, isMe: b.isMe, color: metaColor)
            let metaSizeP = BubbleText.lineSize(metaAttrP)
            let innerW = glyphW + gap + labelSize.width + gap + metaSizeP.width
            let bubbleWP = min(maxBubble, innerW + hPadP * 2)
            let rowH = max(glyphW, max(labelSize.height, metaSizeP.height))
            let bubbleHP = rowH + vPadP * 2
            let xP = b.isMe ? (columnX + columnW - bubbleWP) : columnX
            let rectP = CGRect(x: xP, y: y, width: bubbleWP, height: bubbleHP)
            var outP = BubblePlan(
                bubble: rectP, radii: .uniform(bubbleHP / 2), isCapsule: true,
                fill: b.fill, rim: b.rim,
                text: .zero,
                meta: CGRect(x: bubbleWP - hPadP - metaSizeP.width,
                             y: vPadP + (rowH - metaSizeP.height) / 2,
                             width: metaSizeP.width, height: metaSizeP.height),
                metaOnOwnLine: false, quote: nil, quoteInner: nil,
                bodyAttr: NSAttributedString(), links: [], textColor: textColor, metaColor: metaColor,
                tombstoneIcon: nil, mediaPlan: nil, albumPlan: nil, filePlan: nil,
                locationPlan: nil, contactPlan: nil, pollPlan: nil, linkPlan: nil,
                storyReplyPlan: nil, voicePlan: nil,
                pillPlan: PillPlan(
                    glyph: CGRect(x: hPadP, y: vPadP + (rowH - glyphW) / 2,
                                  width: glyphW, height: glyphW),
                    label: CGRect(x: hPadP + glyphW + gap, y: vPadP + (rowH - labelSize.height) / 2,
                                  width: labelSize.width, height: labelSize.height),
                    labelAttr: attr, symbol: p.symbol, busy: p.busy, dimmed: p.spent),
                avatar: nil, senderName: nil, senderNameAttr: nil, verifiedMark: nil,
                forwarded: nil, forwardedIcon: nil, reactions: [], reactionAttrs: [], reactionMine: [],
                failBadge: nil)
            let bottomP = decorations(b, plan: &outP, bubbleRect: rectP, columnX: columnX,
                                      columnW: columnW, originX: originX, topSpacing: topSpacing,
                                      senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                                      forwardedSize: forwardedSize, forwardedIconW: forwardedIconW,
                                      y: rectP.maxY)
            // ⛔ A REACTED PILL IS A BUBBLE, NOT A TALL CAPSULE — owner, 2026-09-29, a one-time
            // voice with a heart: "the bubble does not look like my bubble design". The reactions
            // row made the pill taller and it stayed a capsule, so its ends became half of that
            // height. Grown by its decorations, it takes the chat's own bubble corners.
            if outP.bubble.height > rectP.height + 0.5 {
                outP.isCapsule = false
                outP.radii = b.radii
            }
            return BubbleResult(plan: outP, totalHeight: bottomP)
        case .media(let m):
            // A media bubble is laid out entirely differently — the picture is flush to the
            // bubble's edges rather than inset by hPad/vPad, and the footer either joins the
            // caption row or floats on the picture. It gets its own function and returns here.
            return media(m, row: b, originX: originX, columnX: columnX, columnW: columnW,
                         maxBubble: maxBubble, textColor: textColor, metaColor: metaColor,
                         accent: accent, topSpacing: topSpacing, y: y,
                         senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                         forwardedSize: forwardedSize, forwardedIconW: forwardedIconW)
        case .album(let a):
            return album(a, row: b, originX: originX, columnX: columnX, columnW: columnW,
                         maxBubble: maxBubble, textColor: textColor, metaColor: metaColor,
                         accent: accent, topSpacing: topSpacing, y: y,
                         senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                         forwardedSize: forwardedSize, forwardedIconW: forwardedIconW)
        case .file(let f) where f.music != nil:
            return music(f, f.music!, row: b, originX: originX, columnX: columnX, columnW: columnW,
                         maxBubble: maxBubble, textColor: textColor, metaColor: metaColor,
                         accent: accent, topSpacing: topSpacing, y: y,
                         senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                         forwardedSize: forwardedSize, forwardedIconW: forwardedIconW)
        case .file(let f):
            return file(f, row: b, originX: originX, columnX: columnX, columnW: columnW,
                        maxBubble: maxBubble, textColor: textColor, metaColor: metaColor,
                        topSpacing: topSpacing, y: y,
                        senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                        forwardedSize: forwardedSize, forwardedIconW: forwardedIconW)
        case .location(let l):
            return location(l, row: b, originX: originX, columnX: columnX, columnW: columnW,
                            maxBubble: maxBubble, textColor: textColor, metaColor: metaColor,
                            topSpacing: topSpacing, y: y,
                            senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                            forwardedSize: forwardedSize, forwardedIconW: forwardedIconW)
        case .voice(let v):
            return voice(v, row: b, originX: originX, columnX: columnX, columnW: columnW,
                         maxBubble: maxBubble, textColor: textColor, metaColor: metaColor,
                         topSpacing: topSpacing, y: y,
                         senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                         forwardedSize: forwardedSize, forwardedIconW: forwardedIconW)
        case .poll(let p):
            return poll(p, row: b, originX: originX, columnX: columnX, columnW: columnW,
                        maxBubble: maxBubble, textColor: textColor, metaColor: metaColor,
                        topSpacing: topSpacing, y: y,
                        senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                        forwardedSize: forwardedSize, forwardedIconW: forwardedIconW)
        case .contact(let c):
            return contact(c, row: b, originX: originX, columnX: columnX, columnW: columnW,
                           maxBubble: maxBubble, textColor: textColor, metaColor: metaColor,
                           topSpacing: topSpacing, y: y,
                           senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                           forwardedSize: forwardedSize, forwardedIconW: forwardedIconW)
        case .article(let a):
            return article(a, row: b, originX: originX, columnX: columnX, columnW: columnW,
                           maxBubble: maxBubble, textColor: textColor, metaColor: metaColor,
                           topSpacing: topSpacing, y: y,
                           senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                           forwardedSize: forwardedSize, forwardedIconW: forwardedIconW)
        }

        let metaAttr = BubbleText.meta(b.meta, isMe: b.isMe, color: metaColor)
        let metaSize = BubbleText.lineSize(metaAttr)

        // A tombstone is a capsule with its own insets and no footer at all — a notice has no
        // delivery state to report.
        if isTombstone {
            let iconW: CGFloat = 14
            // ⛔ NAME INSIDE — owner 2026-10-22: in a group the sender's name sat above the deleted
            // capsule, outside it, unlike every other bubble. With a name it is a two-line bubble:
            // the name band on top (`nameHeader`), the slashed circle and the words under it.
            let named = nameHeader > 0
            let textTop: CGFloat = named ? nameHeader + BubbleMetrics.nameToText : 8
            let innerW = max(iconW + 6 + bodySize.width, nameHeaderW)
            let bubbleW = min(maxBubble, innerW + 28)
            let bubbleH = textTop + bodySize.height + 8
            let x = b.isMe ? (columnX + columnW - bubbleW) : columnX
            let rect = CGRect(x: x, y: y, width: bubbleW, height: bubbleH)
            var plan = BubblePlan(
                bubble: rect, radii: .uniform(named ? 18 : bubbleH / 2), isCapsule: !named, fill: b.fill, rim: b.rim,
                text: CGRect(x: 14 + iconW + 6, y: textTop, width: bubbleW - 28 - iconW - 6, height: bodySize.height),
                meta: .zero, metaOnOwnLine: false, quote: nil, quoteInner: nil,
                bodyAttr: bodyAttr, links: [], textColor: textColor, metaColor: metaColor,
                tombstoneIcon: CGRect(x: 14, y: textTop + (bodySize.height - iconW) / 2, width: iconW, height: iconW),
                mediaPlan: nil, albumPlan: nil, filePlan: nil, locationPlan: nil, contactPlan: nil, pollPlan: nil, linkPlan: nil, storyReplyPlan: nil, voicePlan: nil, pillPlan: nil,
                avatar: nil, senderName: nil, senderNameAttr: nil, verifiedMark: nil,
                forwarded: nil, forwardedIcon: nil, reactions: [], reactionAttrs: [], reactionMine: [],
                failBadge: nil)
            if let s = b.sender, s.showsAvatar {
                plan.avatar = CGRect(x: originX, y: rect.maxY - BubbleMetrics.avatarSize,
                                     width: BubbleMetrics.avatarSize, height: BubbleMetrics.avatarSize)
            }
            // A tombstone carries neither an edited tag nor a Forwarded one — the notice replaced
            // the message — but a group sender's name still sits above it, so the run reads
            // correctly. Positioned against the capsule's own edge, like every other tag.
            if let attr = senderNameAttr {
                // Inside the bubble's top-left when named (see above), else above it as before.
                let nameX = rect.minX + (named ? 14 : 12)
                let nameY = named ? rect.minY + BubbleMetrics.nameTop : topSpacing
                let tick: CGFloat = b.sender?.verified == true ? 4 + BubbleMetrics.verifiedSide : 0
                let nameW = named ? max(0, min(senderNameSize.width, bubbleW - 28 - tick)) : senderNameSize.width
                plan.senderName = CGRect(x: nameX, y: nameY, width: nameW, height: senderNameSize.height)
                plan.senderNameAttr = attr
                if b.sender?.verified == true {
                    plan.verifiedMark = CGRect(x: nameX + nameW + 4,
                                               y: nameY + (senderNameSize.height - BubbleMetrics.verifiedSide) / 2,
                                               width: BubbleMetrics.verifiedSide, height: BubbleMetrics.verifiedSide)
                }
            }
            return BubbleResult(plan: plan, totalHeight: rect.maxY)
        }

        // The bubble hugs the WIDEST part — usually the body, but a long quote widens it. Then the
        // quote FILLS that hugged width (the reference app's own model): measure natural, render
        // filled, so a one-character reply never collapses into a tiny box above a wide message.
        var contentW = max(bodySize.width, quoteOuter.width)
        // On its own line the footer is a real row, so it can drive the bubble wider than the words
        // do — a two-character message from me still has to fit "12:34 ✓✓".
        // A quoted channel post's card goes UNDER my words (owner 2026-11-06), so the time takes its
        // own line below the card.
        // A web link's preview goes under the words too (owner 2026-11-21: "make it bottom not top"),
        // so the post reads first and the card sits under the link it came from.
        // A quoted sentence's white box goes ABOVE my words (owner 2026-12-01, 11.7); any article
        // card takes the time onto its own line.
        let sentenceBox = linkCard?.articleSentence != nil && linkCard?.quotedArticle != nil
        let cardBelow = !sentenceBox && (linkCard?.url.hasPrefix("fariin-quote://") == true || linkCard?.shape == .article)
        if cardBelow || linkCard?.quotedArticle != nil { metaOwnLine = true }
        if b.meta.isBlank { metaOwnLine = false }   // no footer, so no line for it (2026-12-25)
        if metaOwnLine { contentW = max(contentW, metaSize.width) }
        // Sharing the last line, the bubble widens until that line and the footer both fit — the
        // reference app's `contentWidth + statusWidth`. `build` already checked it is within the cap.
        else { contentW = max(contentW, inlineMinW) }
        // A link card does not hug: it is drawn full-width, so it takes the bubble to the cap.
        if let lc = linkCard {
            // ⛔ A STORY LINK IS A CARD OF ITS OWN SIZE, NOT THE BUBBLE CAP (owner, 2026-10-12: "the
            // story link preview looks big; not too small, just fix it"). Full width with a 1.25
            // portrait picture made it most of the screen; 240 wide keeps it readable and tappable.
            if case .story = lc.shape { contentW = min(maxContent, 240) } else { contentW = maxContent }
        }
        // At least as wide as the name band, so a one-word reply under a long name still holds the
        // whole name and its tick (owner 2026-10-18; the reference app's `headerSize.width`, :2919).
        contentW = max(contentW, nameHeaderW)
        contentW = min(maxContent, ceil(contentW))

        // Under the name: 1pt to the words, 5pt to a quote or a link card (the second reference app).
        var innerY: CGFloat = nameHeader > 0
            ? nameHeader + ((quoteOuter.height > 0 || linkCard != nil) ? BubbleMetrics.nameToBlock
                                                                      : BubbleMetrics.nameToText)
            : vPad
        var quoteRect: CGRect?
        if quoteOuter.height > 0 {
            quoteRect = CGRect(x: hPad, y: innerY, width: contentW, height: quoteOuter.height)
            innerY += quoteOuter.height + 4                   // VStack spacing 4
        }

        var linkPlan: LinkPreviewPlan?
        var articleFrameOut: CGRect?
        var articlePlanOut: ArticleCardPlan?
        var articleBoxOut: ArticleQuoteBoxPlan?
        func placeCard() {
            guard let card = linkCard else { return }
            // ⛔ AN ARTICLE IN A CHAT (owner 2026-12-01, SPEC 11.7). A pasted link (L1): the full
            // card under the link, 6 pt in from the bubble's edges. A quoted sentence: the white
            // box, as wide. Neither is a link card.
            if let art = card.quotedArticle, art.host == .linked {
                let w = max(1, contentW + hPad + hPadR - 12)
                if let s = card.articleSentence {
                    let box = ArticleQuoteBoxLayout.measure(art, sentence: s, channel: card.title, width: w)
                    articleBoxOut = box
                    articleFrameOut = CGRect(x: 6, y: innerY, width: w, height: box.size.height)
                    innerY += box.size.height + 4
                } else {
                    let m = ArticleCardLayout.measure(art, width: w, top: 0)
                    articlePlanOut = m.plan
                    let h = ceil(m.bottom + 10)
                    articleFrameOut = CGRect(x: 6, y: innerY, width: w, height: h)
                    innerY += h + 4
                }
                return
            }
            let (size, plan) = linkPreview(card, textColor: textColor, width: contentW, plain: b.boxless)
            var placed = plan
            let rect = CGRect(x: hPad, y: innerY, width: contentW, height: size.height)
            placed.card = rect
            linkPlan = placed
            // A channel quote of an article with nothing added: its card inside the quote card.
            // The compact one is drawn by the quote card's view; its frame is only the tap's.
            if let r = placed.article {
                articleFrameOut = r.offsetBy(dx: rect.minX, dy: rect.minY)
                articlePlanOut = placed.articlePlan
            }
            innerY += size.height + 4                   // VStack spacing 4
        }
        if !cardBelow { placeCard() }

        // Re-measure the body at the FINAL content width. With a quote driving the bubble wider the
        // text has more room than it was measured with, and a stale height would leave a gap under
        // the last line.
        // ⛔ A LONG MESSAGE IS DRAWN IN FULL. The 20-line "Read more" collapse tried here on
        // 2026-08-27 is REMOVED on his order the next day: it cut his messages in the middle and
        // the cut followed them into the long-press preview. A bubble is as tall as its words.
        let finalBodySize = BubbleText.size(bodyAttr, width: contentW)
        let textRect = CGRect(x: hPad, y: innerY, width: contentW, height: finalBodySize.height)
        innerY += finalBodySize.height
        if cardBelow {
            if finalBodySize.height > 0 { innerY += 6 }
            placeCard()
            innerY -= 4   // the card's own trailing spacing; the footer adds its gap
        }

        var metaRect: CGRect
        if metaOwnLine {
            // ⛔ THE FOOTER NEEDS ROOM WHEN IT TAKES ITS OWN LINE — his screenshot, 2026-08-28: the
            // time sitting right up against the last line of the message. Two points is the gap
            // between two paragraphs of the same sentence, not between a message and its timestamp,
            // and it read as the two touching. `metaGap` is the number this file already uses for
            // the same distance measured sideways, so the footer sits the same distance from the
            // words whichever way it lands.
            innerY += BubbleMetrics.metaGap
            metaRect = CGRect(x: hPad + contentW - metaSize.width, y: innerY,
                              width: metaSize.width, height: metaSize.height)
            innerY += metaSize.height
        } else {
            // Overlaid bottom-trailing on the last line, in the room `inlineMinW` made beside it.
            metaRect = CGRect(x: hPad + contentW - metaSize.width,
                              y: innerY - metaSize.height - 1,
                              width: metaSize.width, height: metaSize.height)
        }

        // A call link's "Join Call" button: full width under the words and the time. Added to
        // `innerY` here, so the bubble, and the off-screen sizer that measures through this same
        // function, both carry its height.
        // A group invite's Open Group / View Group takes the same place (owner 2026-10-19).
        var bottomButton: String?
        switch linkCard?.shape {
        case .call?: bottomButton = "Join Call"
        // A channel's link says Channel (2026-10-29): its line counts followers, a group's members.
        case .group(_, let member)?:
            let channel = GroupDirectory.isChannelLine(linkCard?.desc ?? "")
            bottomButton = member ? (channel ? "Open Channel" : "Open Group") : (channel ? "View Channel" : "View Group")
        default: break
        }
        if let bottomButton, var placed = linkPlan {
            innerY += 8
            let button = CGRect(x: hPad, y: innerY, width: contentW, height: 36)
            let attr = NSAttributedString(string: bottomButton, attributes: [
                .font: UIFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: textColor])
            let size = lineSizeOf(attr)
            placed.join = button
            placed.joinAttr = attr
            placed.joinLabel = CGRect(x: button.midX - size.width / 2, y: button.midY - size.height / 2,
                                      width: size.width, height: size.height)
            linkPlan = placed
            innerY += button.height
        }

        var bubbleW = contentW + hPad + hPadR
        var bubbleH = innerY + vPadB
        // A picture cannot shrink below its own corners: the bubble grows to them, the time stays
        // at the trailing edge, and a lone line of words is centred in the extra height.
        var picShift = CGPoint.zero
        var centreX: CGFloat = 0
        if let pic, linkPlan == nil, articleFrameOut == nil {
            // ⛔ THE WORDS SIT IN THE MIDDLE (owner 2026-11-07, device screenshot of "test" in every
            // style): the two sides clear different amounts of corner art, so a short message laid
            // from the left inset left all the spare room on one side (manga, baddie and skull on
            // the left, bunny and cat girl on the right). Now the block of words and time is
            // centred between the outline's own edges: the bubble widens, room allowing, until the
            // smaller side matches the larger clearance, and the block never enters either side's
            // clearance. A message that fills the width keeps both clearances exactly as before.
            // ⛔ AND EACH SIDE CLEARS ONLY THE ART BESIDE ITS OWN ROWS (owner 2026-11-07, build 1118:
            // an empty block after the ticks in security, whose guard sits ABOVE the bubble). The
            // block's real distance from the top and bottom edges, once the bubble has grown to its
            // corners, decides which corner art it shares rows with (`PictureStyle.sideRoom`).
            let minH = ceil(pic.minBubble.height)
            let shiftY: CGFloat = bubbleH < minH && quoteRect == nil ? floor((minH - bubbleH) / 2) : 0
            // Never more than the insets the words were measured in.
            let side = pic.sideRoom(top: (headerInBubble(b) ? BubbleMetrics.nameTop : vPad) + shiftY,
                                    bottom: max(bubbleH, minH) - innerY - shiftY, height: max(bubbleH, minH))
            let sideL = min(side.left, hPad), sideR = min(side.right, hPadR)
            // ⛔ NO MIRRORED ROOM (owner 2026-11-07, his build: short words 40-50pt in from the left on
            // bunny, sakura, skull). Each side keeps only its own room; a bubble the corners make
            // wider than the words centres them in the spare width.
            let tight = contentW + sideL + sideR
            bubbleW = max(tight, ceil(pic.minBubble.width))
            bubbleW = ceil(bubbleW)
            // Whole points, rounded away from the art: the room on each side is a whole number.
            let x = min(max(((bubbleW - contentW) / 2).rounded(), sideL), floor(bubbleW - sideR - contentW))
            centreX = x - hPad
            quoteRect = quoteRect?.offsetBy(dx: centreX, dy: 0)
        }
        if let pic {
            let minSize = pic.minBubble
            if bubbleW < minSize.width { picShift.x = ceil(minSize.width) - bubbleW; bubbleW = ceil(minSize.width) }
            if bubbleH < minSize.height {
                if quoteRect == nil && linkPlan == nil && articleFrameOut == nil { picShift.y = floor((ceil(minSize.height) - bubbleH) / 2) }
                bubbleH = ceil(minSize.height)
            }
            metaRect = metaRect.offsetBy(dx: picShift.x + centreX, dy: picShift.y)
            y += ceil(art.top)   // the art above the outline is part of this row, never the one above
        }
        let bubbleX = b.isMe ? (columnX + columnW - ceil(art.right) - bubbleW) : columnX + ceil(art.left)
        var bubbleRect = CGRect(x: bubbleX, y: y, width: bubbleW, height: bubbleH)
        var textRectOut = textRect.offsetBy(dx: centreX, dy: picShift.y), metaRectOut = metaRect, bodyAttrOut = bodyAttr

        // ⛔ A STORY REACTION SITS ON THE CARD'S CORNER — owner 2026-10-13, with a drawing: an emoji
        // sent from the story's react bar is not a message under the card but a mark on it. The
        // emoji overlaps the card's bottom corner on the side away from the grey bar, and the time
        // sits just under the card. ONLY for the react bar (`StoryReplyChrome.isReaction`); a typed
        // reply, even one emoji, keeps the ordinary layout. The card is placed exactly as before
        // (`storyReplyPlan` measures from this bubble's outer edge, which does not move).
        if isJumbo, let sr = b.storyReply, sr.isReaction, !sr.unavailable, sr.thumbUrl?.isEmpty == false,
           senderNameAttr == nil, !b.forwarded {
            bodyAttrOut = NSAttributedString(string: bodyAttr.string, attributes: [
                .font: UIFont.systemFont(ofSize: Self.storyReactionGlyph), .foregroundColor: textColor])
            let glyph = lineSizeOf(bodyAttrOut)
            let cardBottom = y - BubbleMetrics.senderNameGap
            let right = columnX + columnW, left = columnX
            let bar: CGFloat = 5, gap: CGFloat = 9
            let cardMinX = b.isMe ? right - bar - gap - storyCardWidth : left + bar + gap
            let cardMaxX = cardMinX + storyCardWidth
            let centerX = b.isMe ? cardMinX + 6 : cardMaxX - 6
            let g = CGRect(x: centerX - glyph.width / 2, y: cardBottom - glyph.height * 0.62,
                           width: glyph.width, height: glyph.height)
            // 12pt down, level with the emoji's lower half (owner's two drawings, measured).
            let m = CGRect(x: b.isMe ? cardMaxX - metaSize.width : cardMinX, y: cardBottom + 12,
                           width: metaSize.width, height: metaSize.height)
            let u = g.union(m)
            let box = b.isMe ? CGRect(x: u.minX, y: u.minY, width: right - u.minX, height: u.height)
                             : CGRect(x: left, y: u.minY, width: u.maxX - left, height: u.height)
            bubbleRect = box
            textRectOut = g.offsetBy(dx: -box.minX, dy: -box.minY)
            metaRectOut = m.offsetBy(dx: -box.minX, dy: -box.minY)
        }
        y = bubbleRect.maxY

        var plan = BubblePlan(
            bubble: bubbleRect,
            radii: isJumbo ? .uniform(0) : b.radii,
            isCapsule: false,
            fill: isJumbo ? .clear : b.fill,                  // a jumbomoji bubble keeps its box and drops its fill
            rim: isJumbo ? false : b.rim,
            text: textRectOut, meta: metaRectOut, metaOnOwnLine: metaOwnLine,
            quote: quoteRect, quoteInner: quoteInner,
            // ⛔ A BORDERLESS BUBBLE'S FOOTER CANNOT USE THE OUTGOING COLOUR. `myMeta` is white at
            // 70% and exists for the blue fill; the jumbomoji branch above clears that fill and drops
            // the rim, so the footer was left drawing white on whatever the page is. In light mode
            // with no wallpaper the page is white — so every emoji-only message you send had no
            // visible timestamp and no visible send state at all.
            //
            // Incoming was fine by accident: `receivedMeta` is a system secondary label, which is
            // already surface-relative. This gives the outgoing side the same property when there is
            // no bubble under it. Theirs does the same thing for the same reason.
            bodyAttr: bodyAttrOut, links: links, textColor: textColor,
            metaColor: isJumbo ? BubblePalette.receivedMeta : metaColor,
            tombstoneIcon: nil, mediaPlan: nil, albumPlan: nil, filePlan: nil, locationPlan: nil, contactPlan: nil, pollPlan: nil, linkPlan: linkPlan, storyReplyPlan: nil, voicePlan: nil, pillPlan: nil,
            avatar: nil, senderName: nil, senderNameAttr: nil, verifiedMark: nil,
            forwarded: nil, forwardedIcon: nil, reactions: [], reactionAttrs: [], reactionMine: [],
            failBadge: nil)
        // An article in a chat (2026-12-01, 11.7): moved with the words when a picture style shifts them.
        plan.articleFrame = articleFrameOut?.offsetBy(dx: picShift.x, dy: picShift.y)
        plan.articlePlan = articlePlanOut
        plan.articleBox = articleBoxOut

        // Reactions, the retry line, the avatar and the two tags are the same for every bubble
        // kind, so they are placed in ONE function. A media bubble that grew its own copy would be
        // a second set of numbers to keep in step, and this row already has a history of two paths
        // drifting apart.
        if let pic {
            plan.picture = PicturePlan(id: pic.id, frame: .zero, rim: b.pictureRim,
                                       textBottomInset: max(0, bubbleH - innerY - picShift.y))
        }
        y = decorations(b, plan: &plan, bubbleRect: bubbleRect, columnX: columnX, columnW: columnW,
                        originX: originX, topSpacing: topSpacing, senderNameAttr: senderNameAttr,
                        senderNameSize: senderNameSize, forwardedSize: forwardedSize,
                        forwardedIconW: forwardedIconW, y: y)
        if pic != nil {
            // Placed once the bubble has its final size (reactions inside it grow it downward).
            // Bubble coordinates, reaching past the outline by the art and `PictureArt.pad`.
            let p = PictureArt.pad
            plan.picture?.frame = CGRect(x: -art.left - p, y: -art.top - p,
                                         width: plan.bubble.width + art.left + art.right + p * 2,
                                         height: plan.bubble.height + art.top + art.bottom + p * 2)
            y = max(y, plan.bubble.maxY + ceil(art.bottom))
        }
        return BubbleResult(plan: plan, totalHeight: y)
    }


    /// The parts every bubble kind shares, placed once: the reaction badges, the retry line, the
    /// group avatar, the sender name and the Forwarded tag. Returns the column's new bottom edge.
    ///
    /// ⚠️ The two tags are positioned HERE, against the bubble's own edges, because only the caller
    /// knows where the bubble ended up. `senderNameSize` and `forwardedSize` were measured before
    /// the bubble was laid out (they push it down); this is where they are finally placed.
    private static func decorations(_ b: BubbleRow, plan: inout BubblePlan, bubbleRect: CGRect,
                                    columnX: CGFloat, columnW: CGFloat, originX: CGFloat,
                                    topSpacing: CGFloat, senderNameAttr: NSAttributedString?,
                                    senderNameSize: CGSize, forwardedSize: CGSize,
                                    forwardedIconW: CGFloat, y startY: CGFloat) -> CGFloat {
        var y = startY
        // Reactions hang OFF the bubble's edge, overlapping the corner they belong to — a badge
        // floating in the gap between two bubbles belongs to neither.
        if !b.reactions.isEmpty {
            // ⛔ REACTIONS LIVE INSIDE THE BUBBLE NOW — owner, 2026-09-16, with the reference app's
            // bubble: a row of pills beneath the text, each holding the emoji and the reactor's face,
            // and the timestamp sitting at the end of that same row.
            //
            // ⚠️ MEDIA AND ALBUMS KEEP THE OLD OVERHANG. Their content fills the bubble edge to edge
            // — a strip inside it would eat the picture, and their timestamp is already a capsule
            // floating ON the image rather than a line of text to share. Everything else (text, voice,
            // call, cards) has a meta line, and that line is where these belong.
            // ⛔ …UNLESS IT HAS A CAPTION — owner, 2026-09-29, a reacted photo with a caption: "the
            // reaction works like on a bare image; make it enter the bubble like a text message".
            // A caption is a strip of text under the picture, so its reactions go inside, under the
            // caption, exactly as a text bubble's do, and the time joins them (see `metaJoins`).
            let captioned = plan.mediaPlan?.caption != nil || plan.albumPlan?.caption != nil
            // ⛔ A BARE PICTURE WITH THE REPLY BAR TAKES THEM INSIDE TOO (owner 2026-11-07: the badge
            // hanging off the picture sat on "Reply" and did not read as his own). The bar gives the
            // post a bottom, so the pills sit in a strip between the picture and the bar, in the
            // bubble's colours. The time stays on the picture.
            let bareWithBar = b.quoteBar != nil && plan.mediaPlan?.caption == nil && plan.albumPlan?.caption == nil
                && (plan.mediaPlan != nil || plan.albumPlan != nil)
            let inside = b.plain || (plan.mediaPlan == nil && plan.albumPlan == nil) || captioned || bareWithBar

            // ⛔ EVERY REACTION, NO "+n" (owner 2026-11-03, a channel post with 5 showing 3 and "+2",
            // beside the reference app's post with twelve). Inside a bubble the pills wrap onto as
            // many rows as they need. Only the small badge hanging off a bare picture keeps the cap:
            // it is one row on the wallpaper and has nowhere to wrap to.
            let shown = inside ? b.reactions : Array(b.reactions.prefix(3))
            let extra = b.reactions.count - shown.count
            var chips: [(NSAttributedString, Bool, [ReactionFace])] = shown.map { chip in
                // The channel's "add a reaction" chip: a smiling face and a small plus, real symbols.
                if chip.isAdd {
                    let s = NSMutableAttributedString()
                    for (name, size, weight, dy) in [("face.smiling", CGFloat(15), UIImage.SymbolWeight.regular, CGFloat(-3)),
                                                     ("plus", CGFloat(9), UIImage.SymbolWeight.bold, CGFloat(5))] {
                        guard let img = UIImage(systemName: name,
                                                withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: weight))?
                            .withTintColor(.secondaryLabel, renderingMode: .alwaysOriginal) else { continue }
                        let a = NSTextAttachment(image: img)
                        a.bounds = CGRect(x: 0, y: dy, width: img.size.width, height: img.size.height)
                        s.append(NSAttributedString(attachment: a))
                    }
                    return (s, false, [])
                }
                let emojiFont = UIFont.systemFont(ofSize: inside ? BubbleMetrics.reactionEmojiFont
                                                                 : BubbleMetrics.reactionEmojiFontSmall)
                let s = CustomReaction.isCustom(chip.emoji)
                    ? NSMutableAttributedString(attributedString: CustomReaction.pillText(chip.emoji, font: emojiFont))
                    : NSMutableAttributedString(string: chip.emoji, attributes: [.font: emojiFont])
                // The count appears only where there are no faces to show — see `ReactionChip`.
                if chip.count > 1 || chip.showCount, chip.faces.isEmpty {
                    s.append(NSAttributedString(string: " \(chip.count)", attributes: [
                        .font: UIFont.systemFont(ofSize: 12, weight: .semibold),
                        // On the solid accent pill of mine (see `ReactionChipView.configure`), the page
                        // colour: the accent is `.label`, black in light mode and WHITE in dark, so a
                        // fixed white number vanished on it in dark mode (owner 2026-10-30).
                        .foregroundColor: chip.mine ? ((inside && !b.strong) || b.soft ? UIColor.systemBackground : BubblePalette.accent)
                                                    : UIColor.secondaryLabel]))
                }
                return (s, chip.mine, chip.faces)   // the faces on pictures too (owner, 2026-09-27)
            }
            if extra > 0 {
                chips.append((NSAttributedString(string: "+\(extra)", attributes: [
                    .font: UIFont.systemFont(ofSize: 12, weight: .semibold),
                    .foregroundColor: UIColor.secondaryLabel]), false, []))
            }
            var widths: [CGFloat] = []
            // ⛔ A FIXED HEIGHT, THEIR NUMBER — see `BubbleMetrics.reactionChipHeight`. It used to be
            // derived from whichever was taller, the text or the face, which made an emoji-only pill
            // and a pill with a count two different heights in the same row.
            let height: CGFloat = inside ? BubbleMetrics.reactionChipHeight : BubbleMetrics.reactionChipHeightSmall
            for (attr, _, faces) in chips {
                let s = BubbleText.size(attr, width: .greatestFiniteMagnitude)
                // Faces: lead, emoji, gap, the overlapped faces, trail (see `BubbleMetrics.reactionFaceLead`).
                if faces.isEmpty {
                    widths.append(s.width + (inside ? BubbleMetrics.reactionChipInset : BubbleMetrics.reactionFaceLeadSmall) * 2)
                } else if inside {
                    widths.append(BubbleMetrics.reactionFaceLead + s.width + BubbleMetrics.reactionFaceGap
                                  + BubbleMetrics.reactionFaceStack(faces.count, small: false)
                                  + BubbleMetrics.reactionFaceTrail)
                } else {
                    widths.append(BubbleMetrics.reactionFaceLeadSmall + s.width + BubbleMetrics.reactionFaceGapSmall
                                  + BubbleMetrics.reactionFaceStack(faces.count, small: true)
                                  + BubbleMetrics.reactionFaceTrailSmall)
                }
            }
            let total = widths.reduce(0, +)
                + CGFloat(max(0, chips.count - 1)) * BubbleMetrics.reactionChipGap

            if b.plain {
                // The page owns these chips. Do not enlarge an article, map or photo to fit
                // them, or move its time. Wrap at the column width after the body is measured.
                plan.glassReactions = true
                for (i, chip) in chips.enumerated() {
                    plan.reactions.append(CGRect(x: 0, y: 0, width: widths[i], height: height))
                    plan.reactionAttrs.append(chip.0)
                    plan.reactionMine.append(chip.1)
                    plan.reactionFaces.append(chip.2)
                }
            } else if inside {
                // ⚠️ THE BUBBLE GROWS DOWNWARD, WHICH IS WHY THIS IS SAFE TO DO HERE. Everything above
                // is positioned from the bubble's TOP and was laid out before `decorations` ran, so
                // extending the bottom edge moves none of it. Growing upward, or widening from the
                // leading edge, would.
                // ⛔ THE OTHER REFERENCE APP'S NUMBERS — owner, 2026-09-27, the gap between a text and
                // its reaction pills ringed: "make it like theirs, report before and after". Read from
                // its source: the pills start where the TEXT starts (both sit on the bubble's content
                // inset), the row sits 3pt under the last line, and the bubble ends ~6pt under the
                // pills. Ours started the pills 10pt in under text that starts 15pt in (they stuck out
                // 5pt to the left), 12pt under the text, and 10pt above the bubble's edge.
                // A caption's text sits 12 in (`captionBlock`), so its pills and time do too.
                // A picture style's words sit further in (clear of its corner art); the pills follow them.
                // A plain message's pills start where its own content does (2026-12-25).
                let padH: CGFloat = b.boxless ? plainInset(b).width : (captioned || bareWithBar) ? 12 : (plan.picture != nil ? plan.text.minX : BubbleMetrics.hPad)
                // Measured from the old bubble bottom, which already sits `vPad` under the text:
                // 3 - vPad puts the pills 3pt under the last line. A picture style's bubble may sit
                // further under its words (its inset plus the height it grew to its corners), so
                // that real gap is what comes back off.
                let bottomInset = plan.picture?.textBottomInset ?? BubbleMetrics.vPad
                // A card (a quoted post) ending the bubble gets 10pt, not 3: the pills touched its
                // bottom edge (owner 2026-11-07, "tucking quote bubble").
                let cardLast = (plan.linkPlan?.card.maxY ?? 0) > plan.text.maxY && plan.linkPlan?.join == nil
                // Under a bare picture there is no text inset to take back: 8pt clear of the picture.
                let gapAbove: CGFloat = bareWithBar ? 8 : (cardLast ? 10 : b.boxless ? 6 : 3) - bottomInset
                // ⛔ AND A GAP BELOW IT, WHICH THERE WAS NOT — owner, 2026-09-23: "react badge is
                // touching bubble bottom angle".
                //
                // ⚠️ THE OLD ARITHMETIC LEFT EXACTLY ONE POINT. The strip grew the bubble by
                // `height + 2` and then centred the pill inside that band, so the pill's bottom
                // landed 1pt above the bubble's own bottom edge — flush against it to the eye, and
                // worse against a rounded corner, which curves in exactly where the pill ends.
                //
                // ⚠️ `vPad`, NOT A NEW NUMBER. That is the bubble's own vertical text inset, so the
                // pills now sit the same distance off the bottom edge as the words sit off the top.
                // The bubble gets its padding back instead of the strip eating it.
                // A picture style keeps its pills as far off the bottom edge as its words (clear of
                // the shallow art there, `PictureStyle.textInsets`).
                let gapBelow: CGFloat = plan.picture.flatMap { PictureStyles.find($0.id) }?.textInsets.bottom
                    ?? 6   // theirs: 6 less a pixel under the row

                // The pills flow left to right and start a new row when the next one would not fit
                // in the widest the bubble may be. `rowW` is each row's own width.
                let rowGap: CGFloat = 6
                // ⛔ AT THE BUBBLE'S OWN CAP, NOT THE COLUMN (owner 2026-11-05: six pills on one row ran
                // past the bubble and pushed the share button off screen). The reference wraps the
                // pills inside the widest the bubble may be, about four to a row on a phone.
                // The bubble's own cap, as `layout` sets it (this function is not handed it): a channel
                // post 44 pt short of the column, any other bubble the usual fraction of it. Never less
                // than the bubble already is.
                let maxBubble = max(plan.bubble.width,
                                    b.wide ? max(1, columnW - 44)
                                           : min(BubbleMetrics.maxBubbleWidth(in: columnW), columnW))
                // ⛔ A PICTURE STYLE CENTRES THE WHOLE BLOCK (owner 2026-11-07, build 1118: doctor with
                // a heart and a face pill, a wide empty band on the left and everything pushed right).
                // The words, the pills and the time are one block, centred between the outline's
                // edges the way the words alone are, and each side clears only the corner art beside
                // the rows it holds: the words' rows, and the pill row `gapBelow` over the bottom edge.
                // A link card keeps its own layout (as in `layout`).
                let pic = plan.linkPlan == nil ? plan.picture.flatMap { PictureStyles.find($0.id) } : nil
                let picCap = pic.map { maxBubble - $0.art.left - $0.art.right }
                // The room beside the words' rows and the pill row's, in a bubble `bubbleH` tall.
                let wordsTop = (nameInBubble(b) && senderNameAttr != nil) || fromInBubble(b) ? BubbleMetrics.nameTop
                    : min(plan.text.minY, plan.quote?.minY ?? plan.text.minY)
                func picRoomAt(_ bubbleH: CGFloat) -> (left: CGFloat, right: CGFloat)? {
                    guard let p = pic else { return nil }
                    let words = p.sideRoom(top: wordsTop, bottom: gapBelow + height, height: bubbleH)
                    let pills = p.sideRoom(top: bubbleH - gapBelow - height, bottom: gapBelow, height: bubbleH)
                    return (left: max(words.left, pills.left), right: max(words.right, pills.right))
                }
                // Measured first at about the height one row of pills gives the bubble, then again at
                // its final height to centre the block.
                let picRoom = picRoomAt(max(plan.bubble.height, plan.text.maxY + 3 + height + gapBelow))
                let maxRowW: CGFloat
                if let picRoom, let picCap {
                    maxRowW = max(0, picCap - picRoom.left - picRoom.right)
                } else {
                    maxRowW = max(0, ((captioned || bareWithBar) ? plan.bubble.width : maxBubble) - padH * 2)
                }
                var rows: [[Int]] = [[]]
                var rowW: [CGFloat] = [0]
                for (i, w) in widths.enumerated() {
                    let r = rows.count - 1
                    if rows[r].isEmpty {
                        rows[r].append(i); rowW[r] = w
                    } else if rowW[r] + BubbleMetrics.reactionChipGap + w > maxRowW {
                        rows.append([i]); rowW.append(w)
                    } else {
                        rows[r].append(i); rowW[r] += BubbleMetrics.reactionChipGap + w
                    }
                }
                let lastRowW = rowW.last ?? 0
                let widestRow = rowW.max() ?? 0
                let rowsH = CGFloat(rows.count) * height + CGFloat(rows.count - 1) * rowGap
                let stripH = gapAbove + rowsH + gapBelow

                // ⛔ THE FOOTER JOINS THE REACTION ROW WHEN IT FITS — the reference app's rule
                // (its status node: `currentRowWidth + layoutSize.width > constrainedSize.width`
                // decides), owner 2026-09-26: a reacted voice note kept its time up on the duration
                // row. An inline footer and a voice footer are overlays and just move. A text
                // footer on a row of its own gives that row back, so no empty band is left above
                // the pills. When it does not fit, it stays where it was.
                // ⛔ PLUS THE TIMER ICON'S ROOM — owner, 2026-09-28, a heart chip running into the
                // disappearing-message icon. The icon is drawn just left of the time
                // (`MessageRowView.setExpiryTimer`, 12pt with its gap) and `footerWidth` reserves that
                // for a text line, but this row counted only the time, so the chips ran under it.
                // (The timer icon is inside the footer text now, so `plan.meta.width` counts it.)
                let metaW = BubbleMetrics.metaInlineGap + plan.meta.width
                // ⛔ A CAPTION IS A TEXT BUBBLE UNDER A PICTURE, SAME RULE — owner, 2026-09-30, a reacted
                // photo with a caption: "too much empty space, use my bubble logic". Its time was
                // pinned to the caption (I had written that it is not drawn from `plan.meta`; it is,
                // `MessageRowView` places the one footer label from it), so a reaction added a whole
                // row under a time that already had a row to itself. It joins the pills now, against
                // the picture's own width, because a captioned bubble may not widen past its picture.
                // The time joins the LAST row of pills when it fits there.
                let fitsOnRow = picRoom.map { $0.left + lastRowW + metaW + $0.right <= (picCap ?? maxBubble) }
                    ?? (padH + lastRowW + metaW + padH <= (captioned ? plan.bubble.width : maxBubble))
                // ⛔ A FILE'S TIME ROW IS THE SAME KIND OF ROW — owner, 2026-10-03, a reacted zip: the
                // time sat alone under the file and the pills hung below it, a whole empty band
                // between. A file bubble has no text, so it never counted as a text row here; its
                // footer is still a line of its own under the content, and gives it back the same way.
                let ownTextRow = plan.metaOnOwnLine
                    && (plan.text != .zero || captioned || plan.filePlan != nil)
                // ⛔ NOT UNDER A CARD'S BUTTON (owner 2026-10-29: a reacted channel invite card, the
                // heart chip over "Open Channel"). There the footer row sits ABOVE the button (Join
                // Call, Open/View Group or Channel), so giving its height back from the bubble's bottom
                // ate into the button and the pills landed on it. The footer stays put; the pills get a
                // row of their own under the button.
                let hasBottomButton = plan.linkPlan?.join != nil
                // ⛔ WHEN IT DOES NOT FIT, THE TIME GOES UNDER THE PILLS, BOTTOM RIGHT (owner 2026-11-05,
                // screenshots: five pills sent the time back up beside "Hello"). The reference app's
                // status line joins the last pill row when there is room and otherwise takes a row of
                // its own under them; it never climbs back to the text.
                let textLike = plan.text != .zero || captioned || plan.filePlan != nil
                let canMove = !hasBottomButton && !bareWithBar && (!plan.metaOnOwnLine || ownTextRow)
                let metaJoins = fitsOnRow && canMove
                let metaBelow = !metaJoins && canMove && textLike
                // Two points under the last pill row, then the time, then the strip's own bottom gap.
                let metaBelowExtra: CGFloat = metaBelow ? 2 + plan.meta.height : 0

                var grown = plan.bubble
                if (metaJoins || metaBelow) && ownTextRow {
                    // The gap given back is the one that row was laid out with: a text line's footer
                    // sits `metaGap` under it, a file's sits 4 under the file row (see `file`).
                    let gapAbove: CGFloat = plan.filePlan != nil ? 4 : BubbleMetrics.metaGap
                    let freed = gapAbove + plan.meta.height
                    grown.size.height -= freed
                    // The caption block gives the row back too, so it still ends where the bubble did.
                    plan.mediaPlan?.caption?.size.height -= freed
                    plan.albumPlan?.caption?.size.height -= freed
                }
                grown.size.height += stripH + metaBelowExtra
                // A picture bubble that grew to its corners may now pull the pills up into that
                // extra height; it still never ends shorter than it was.
                if plan.picture != nil { grown.size.height = max(grown.size.height, plan.bubble.height) }

                // Where the pills start and where the time ends, in bubble coordinates.
                var pillX = padH
                var metaRight: CGFloat?
                if picCap != nil, let room = picRoomAt(grown.height) {
                    let blockW = max(plan.text.width, plan.quote?.width ?? 0, widestRow,
                                     lastRowW + (metaJoins ? metaW : 0), metaBelow ? plan.meta.width : 0)
                    // Each side its own room, no mirrored band (see `layout`).
                    let want = ceil(max(grown.width, blockW + room.left + room.right))
                    if b.isMe { grown.origin.x -= want - grown.width }
                    grown.size.width = want
                    let x = min(max(((want - blockW) / 2).rounded(), room.left), floor(want - room.right - blockW))
                    let dx = x - plan.text.minX
                    plan.text.origin.x += dx
                    plan.quote = plan.quote?.offsetBy(dx: dx, dy: 0)
                    if !(metaJoins || metaBelow) { plan.meta.origin.x += dx }
                    pillX = x
                    metaRight = x + blockW
                }
                // Widen only if it must, and never past the column the bubble was measured against.
                let need = padH + max(widestRow, lastRowW + (metaJoins ? metaW : 0),
                                      metaBelow ? plan.meta.width : 0) + padH
                if picRoom == nil, need > grown.width {
                    let want = min(need, max(maxBubble, grown.width))
                    let delta = want - grown.width
                    grown.size.width += delta
                    // A bubble of mine is right-aligned: it grows leftwards, away from its own edge.
                    if b.isMe {
                        grown.origin.x -= delta
                        // ⛔ A BIG EMOJI STAYS ON ITS SIDE — owner 2026-10-15, a reacted emoji reply
                        // that jumped left. A jumbomoji has no visible bubble, so the widening above
                        // showed only as the emoji (kept at the bubble's leading inset) moving left.
                        // It moves with the right edge instead; text in a filled bubble still starts
                        // at the left, as it should.
                        if case .jumbomoji = b.body { plan.text.origin.x += delta }
                    }
                }
                plan.bubble = grown

                // Meta is in BUBBLE coordinates; the chips are in ROW coordinates.
                if metaJoins {
                    plan.metaOnOwnLine = true
                    plan.meta.origin.x = (metaRight ?? grown.width - padH) - plan.meta.width
                    plan.meta.origin.y = grown.height - gapBelow - height + (height - plan.meta.height) / 2
                } else if metaBelow {
                    plan.metaOnOwnLine = true
                    plan.meta.origin.x = (metaRight ?? grown.width - padH) - plan.meta.width
                    plan.meta.origin.y = grown.height - gapBelow - plan.meta.height
                }

                // ⛔ THE SAME SIDE ON BOTH — owner, 2026-09-23, shown the two side by side and asked
                // directly. **THIS DELIBERATELY DOES NOT FOLLOW THE REFERENCE APP**, whose rule is one
                // line in their source: `alignment = isIncoming ? .left : .right`. I ported that rule
                // and he does not want it. He wants the pills in one place on every row, with the
                // time at the trailing end of each.
                //
                // ⚠️ SO DO NOT "RESTORE" THE SIDE SPLIT BY READING THEIR SOURCE AGAIN. It is not an
                // oversight and it is not a port that was left half done; it is his choice against a
                // faithful copy, and this comment exists so that whoever finds that line next does
                // not helpfully undo it.
                //
                // ⚠️ AND THE "TUCKING ANGLE" IN HIS FIRST REPORT WAS NEVER THIS. Moving the side did
                // not answer it. The real cause was the pill sitting ONE POINT off the bubble’s bottom
                // edge, which `gapBelow` above now fixes. Two faults in one screenshot, and the
                // alignment change was my wrong guess at the first of them.
                plan.reactionsOnMyBubble = b.strong   // the soft tint takes the ordinary pills (2026-12-25)
                // Sat on `gapBelow` rather than centred in the band. Centring split the two gaps
                // evenly, which is how a deliberate 2 above and 10 below became 6 and 6. The last row
                // sits there; earlier rows stack above it.
                let lastY = grown.maxY - gapBelow - metaBelowExtra - height
                for (r, row) in rows.enumerated() {
                    var cx = grown.minX + pillX
                    let cy = lastY - CGFloat(rows.count - 1 - r) * (height + rowGap)
                    for i in row {
                        let w = widths[i]
                        plan.reactions.append(CGRect(x: cx, y: cy, width: w, height: height))
                        plan.reactionAttrs.append(chips[i].0)
                        plan.reactionMine.append(chips[i].1)
                        plan.reactionFaces.append(chips[i].2)
                        cx += w + BubbleMetrics.reactionChipGap
                    }
                }
                // The bubble is taller now, so the row's bottom is its bottom. No overhang is
                // reserved, because nothing hangs any more.
                y = max(y, grown.maxY)
            } else {
                // Media keeps the badge hanging off the corner it belongs to, and this branch already
                // chose its side correctly. Only the gap changes here.
                //
                // ⛔ `reactionsOnMyBubble` STAYS FALSE HERE, DELIBERATELY. It is not an oversight and
                // it is not the same question as the side. This badge hangs OUTSIDE the bubble, on
                // the wallpaper, so it has no bubble colour to take — and the reference agrees: the
                // path that draws reactions off a bubble passes `type: .freeform`, which picks a
                // static fill chosen to read on a wallpaper rather than either side's palette. The
                // white-at-alpha treatment would be nearly invisible out here.
                // ⛔ ON THE PICTURE'S BOTTOM-LEFT EDGE, SMALL — owner, 2026-09-27, two GIFs with their
                // hearts ringed: "which image owns that reaction, no one can understand; make it left,
                // small, overlapping the owner GIF". Earlier the same day it sat 4pt UNDER the picture,
                // which put it in the gap between two pictures, belonging to neither (and before that
                // it sat on the time). Now a smaller pill (26pt, 20pt face) straddles the picture's
                // bottom edge on the LEFT, half on the picture and half below it: attached to the one it
                // belongs to, and on the opposite side from the time capsule.
                let inset: CGFloat = 8
                var cx = bubbleRect.minX + inset
                var cy = bubbleRect.maxY - height / 2
                // 2026-10-17 (owner): on a STICKER the badge sat under the time pill, apart from it. It
                // goes on the time's own line, just left of the pill, the way a sticker's footer reads.
                if case .media(let mb) = b.body, mb.kind == .sticker, plan.meta != .zero {
                    let meta = plan.meta.offsetBy(dx: bubbleRect.minX, dy: bubbleRect.minY)
                    let total = widths.reduce(0, +) + BubbleMetrics.reactionChipGap * CGFloat(max(0, widths.count - 1))
                    // ⛔ CLEAR OF THE TIME CAPSULE, ALWAYS — owner 2026-10-18 (build 969, a reacted custom
                    // sticker: badge and time overlapping). It was clamped to the sticker's left edge, so on
                    // a narrow sticker the badge was pushed back onto the time. It is placed from the
                    // CAPSULE now (6 pt gap) and may run past the sticker into the free column beside it,
                    // stopping only at the column's own edge.
                    let capsule = (plan.mediaPlan?.metaCapsule).map { $0.offsetBy(dx: bubbleRect.minX, dy: bubbleRect.minY) }
                    let clearX = (capsule?.minX ?? (meta.minX - 10)) - 6
                    cx = clearX - total
                    // No room on the left (a received sticker hugs the column's start): after the time.
                    if cx < columnX { cx = (capsule?.maxX ?? meta.maxX + 10) + 6 }
                    cy = (capsule?.midY ?? meta.midY) - height / 2
                }
                plan.reactionsFreeform = true
                plan.glassReactions = b.soft
                for (i, w) in widths.enumerated() {
                    plan.reactions.append(CGRect(x: cx, y: cy, width: w, height: height))
                    plan.reactionAttrs.append(chips[i].0)
                    plan.reactionMine.append(chips[i].1)
                    plan.reactionFaces.append(chips[i].2)
                    cx += w + BubbleMetrics.reactionChipGap
                }
                // The row ends under the pills.
                y = max(y, cy + height)
            }
        }

        // ⛔ THE FAILED BADGE SITS OUTSIDE THE BUBBLE, ON THE TRAILING EDGE — his order, 2026-08-26:
        // "remove this text… make it like the reference's retry button", with a photograph of their
        // failed message. Read from their `CVComponentMessage`: the badge is the LAST subview of the
        // row's outer horizontal stack, so it lands past the bubble's trailing edge, and the bubble
        // is narrowed by the badge plus the stack's spacing to make room for it.
        //
        // Their numbers, used verbatim: a 24pt box, 8pt from the bubble (`messageStackSpacing`),
        // tinted `ows_accentRed` (0xF44336). Theirs also raises the badge off the row's bottom so
        // its centre lands on the last text line's axis; our footer IS that line, so the badge is
        // centred on the footer instead, which is the same intent expressed in our own geometry.
        //
        // ⚠️ NO TEXT — his instruction, twice ("no more text"). Theirs replaces the timestamp with
        // "Send Failed"; ours keeps the time. The badge is the whole of the message.
        // ⛔ "N QUOTES" ALONG A CHANNEL POST'S BOTTOM (owner 2026-11-06, his pick of the previews):
        // the photos of up to three public channels that quoted it, the count, a chevron; a tap opens
        // the Quotes page. Last, under the reactions and the time, so none of their arithmetic moves:
        // the bubble only grows downward. Pills hanging off a bare picture move down with the edge.
        if let qb = b.quoteBar {
            let barH: CGFloat = b.plain ? 0 : 44
            var grown = plan.bubble
            let top = grown.height
            grown.size.height += barH
            plan.bubble = grown
            if plan.reactionsFreeform {
                plan.reactions = plan.reactions.map { $0.offsetBy(dx: 0, dy: barH) }
            }
            plan.quoteBar = CGRect(x: 0, y: top, width: grown.width, height: barH)
            // "3 Replies · 4 Quotes"; "Reply" on a post with neither yet (owner 2026-11-06).
            var parts: [String] = []
            if let r = qb.replies { parts.append(r == 0 ? "Reply" : "\(r.formatted()) \(r == 1 ? "Reply" : "Replies")") }
            if qb.count > 0 { parts.append("\(qb.count.formatted()) \(qb.count == 1 ? "Quote" : "Quotes")") }
            plan.quoteBarAttr = NSAttributedString(
                string: parts.joined(separator: " · "),
                attributes: [.font: UIFont.systemFont(ofSize: 15, weight: .semibold),
                             .foregroundColor: UIColor.label])   // no blue (owner 2026-11-06); 15pt (2026-11-07)
            // Replies on: the icon until someone replies, then the repliers' faces (owner 2026-11-07).
            // Replies off: the quoting channels' faces as before.
            if let r = qb.replies {
                if r > 0, !qb.replyFaces.isEmpty {
                    plan.quoteBarFaces = qb.replyFaces
                    plan.quoteBarPeople = true
                } else {
                    plan.quoteBarIcon = true
                }
            } else {
                plan.quoteBarFaces = qb.faces
            }
            // ⛔ THE BUBBLE IS AT LEAST AS WIDE AS ITS BAR (owner 2026-11-09, screenshot: posts "1", "2"
            // and "test" cut the bar to "Re..." and "5 Repl..."). The bar's own pieces (QuoteBarView:
            // padding, the icon or up to three 30 pt faces, 10 pt, the words, the chevron, padding)
            // decide a minimum; a narrower bubble grows to it, never past the column. The time is
            // laid out from the bubble's trailing edge, so it moves with it.
            if !b.plain, let words = plan.quoteBarAttr {
                let lead = QuoteBarView.lead(faces: min(3, plan.quoteBarFaces.count), icon: plan.quoteBarIcon)
                let need = ceil(words.size().width) + lead + BubbleMetrics.hPad * 2 + 12 + 16
                let grow = min(need, columnW) - grown.width
                if grow > 0.5 {
                    grown.size.width += grow
                    if b.isMe { grown.origin.x -= grow }
                    plan.bubble = grown
                    if plan.meta != .zero { plan.meta = plan.meta.offsetBy(dx: grow, dy: 0) }
                    plan.quoteBar = CGRect(x: 0, y: top, width: grown.width, height: barH)
                }
            }
            y = max(y, grown.maxY, plan.reactions.map(\.maxY).max() ?? 0)
        }

        if b.showsFailedBadge {
            // `plan.meta` is bubble-local; the badge lives in row coordinates like the avatar.
            let cy = plan.meta == .zero ? bubbleRect.maxY - BubbleMetrics.vPad - BubbleMetrics.failBadge / 2
                                        : bubbleRect.minY + plan.meta.midY
            // ⚠️ `columnW` STOPS AT THE BUBBLE'S TRAILING EDGE — the badge's own lane was taken out of
            // it up in `bubble(_:)`, which is what stops the two overlapping. So the badge is placed
            // FORWARD of that edge by the stack's spacing, and its far side lands back on the row's
            // real trailing margin. Reading `columnX + columnW - failBadge` here, as this line used
            // to, would now park it inside the bubble a second time.
            plan.failBadge = CGRect(x: columnX + columnW + BubbleMetrics.failBadgeGap,
                                    y: cy - BubbleMetrics.failBadge / 2,
                                    width: BubbleMetrics.failBadge, height: BubbleMetrics.failBadge)
            y = max(y, plan.failBadge!.maxY)
        }

        if let s = b.sender, s.showsAvatar {
            // Bottom-aligned with the COLUMN, not with the bubble — the row is an
            // `HStack(alignment: .bottom)` and the column's bottom edge is `y`, which by now
            // includes the reaction overhang and the retry line. Aligning to the bubble instead
            // would float the face above the badges on any reacted message.
            plan.avatar = CGRect(x: originX, y: y - BubbleMetrics.avatarSize,
                                width: BubbleMetrics.avatarSize, height: BubbleMetrics.avatarSize)
        }

        // Now the bubble's edges are known, the card and the two tags take their real positions.
        var tagY = topSpacing
        // The card is re-measured here rather than passed in, so EVERY bubble kind places it the
        // same way — a story reply can carry a photo or a voice note as easily as words, and a
        // parameter would have meant six call sites each remembering to hand it over.
        if let sr = b.storyReply {
            plan.storyReplyPlan = storyReplyPlan(sr, isMe: b.isMe, bubbleRect: bubbleRect,
                                                 columnW: columnW, top: tagY, maxWidth: columnW)
            tagY += storyReplyCardSize(sr, maxWidth: columnW).height + BubbleMetrics.senderNameGap
        }
        // ⛔ INSIDE THE BUBBLE, TOP-LEFT, ABOVE THE CONTENT — owner 2026-10-18. Every kind left
        // `nameHeaderBottom` of room at its top. The inset is the kind's own content inset, so
        // the name lines up with the words (or the quote) under it. A fixed-width bubble (photo,
        // poll, voice) does not grow for the name; it truncates to fit instead.
        // A poll's own side inset (owner 2026-10-21 redesign: 16 or 14), so the name sits over the question.
        // A picture style: over its words, clear of the corner art (owner 2026-11-07).
        // The "Forwarded from" block (owner 2026-11-10) takes the same inset.
        let headInset: CGFloat = plan.pollPlan?.inset ?? (plan.contactPlan != nil ? 12
            : (plan.picture != nil ? plan.text.minX : BubbleMetrics.hPad))
        if senderNameAttr != nil, nameInBubble(b) {
            let tick: CGFloat = b.sender?.verified == true ? 4 + BubbleMetrics.verifiedSide : 0
            let nameW = max(0, min(senderNameSize.width, bubbleRect.width - headInset * 2 - tick))
            let nameY = bubbleRect.minY + BubbleMetrics.nameTop
            plan.senderName = CGRect(x: bubbleRect.minX + headInset, y: nameY,
                                     width: nameW, height: senderNameSize.height)
            if b.sender?.verified == true {
                plan.verifiedMark = CGRect(x: bubbleRect.minX + headInset + nameW + 4,
                                           y: nameY + (senderNameSize.height - BubbleMetrics.verifiedSide) / 2, width: BubbleMetrics.verifiedSide, height: BubbleMetrics.verifiedSide)
            }
            // owner 2026-10-18 ROLE: the chip follows the name and the tick on the same line, in the
            // name's colour. It is the part that gives way: the name keeps its width, the role
            // truncates into what is left, and goes altogether when that is too little to read.
            if let chip = roleChip(b) {
                let x = bubbleRect.minX + headInset + nameW + tick + BubbleMetrics.roleGap
                let room = bubbleRect.maxX - headInset - x
                let w = min(chip.size.width, room)
                if w >= BubbleMetrics.roleMinWidth {
                    plan.roleChip = CGRect(x: x, y: nameY + (senderNameSize.height - chip.size.height) / 2,
                                           width: w, height: chip.size.height)
                    plan.roleAttr = chip.attr
                    plan.roleTint = chip.tint
                }
            }
            if b.forwarded, fromInBubble(b) {
                // Under the name, 2pt down, like the one-line tag it replaces.
                placeFwdFrom(b, plan: &plan, x: bubbleRect.minX + headInset,
                             y: nameY + senderNameSize.height + BubbleMetrics.nameForwardGap,
                             width: bubbleRect.width - headInset * 2, size: forwardedSize)
            } else if b.forwarded {
                let fy = nameY + senderNameSize.height + BubbleMetrics.nameForwardGap
                let x = bubbleRect.minX + headInset
                let ih = forwardedIconHeight(b)
                plan.forwardedIcon = CGRect(x: x, y: fy + (forwardedSize.height - ih) / 2,
                                            width: forwardedIconW, height: ih)
                plan.forwarded = CGRect(x: x + forwardedIconW + 3, y: fy,
                                        width: max(0, min(forwardedSize.width,
                                                          bubbleRect.width - headInset * 2) - forwardedIconW - 3),
                                        height: forwardedSize.height)
            }
            plan.senderNameAttr = senderNameAttr
            return y
        }
        if senderNameAttr != nil {
            plan.senderName = CGRect(x: bubbleRect.minX + 12, y: tagY,
                                    width: senderNameSize.width, height: senderNameSize.height)
            if b.sender?.verified == true {
                plan.verifiedMark = CGRect(x: bubbleRect.minX + 12 + senderNameSize.width + 4,
                                      y: tagY + (senderNameSize.height - BubbleMetrics.verifiedSide) / 2, width: BubbleMetrics.verifiedSide, height: BubbleMetrics.verifiedSide)
            }
            tagY += senderNameSize.height + BubbleMetrics.senderNameGap
        }
        if b.forwarded, fromInBubble(b) {
            // No name inside (my bubble, a 1:1, a later bubble of a run): the block alone heads
            // the bubble, at the name's 7pt from its top.
            placeFwdFrom(b, plan: &plan, x: bubbleRect.minX + headInset,
                         y: bubbleRect.minY + BubbleMetrics.nameTop,
                         width: bubbleRect.width - headInset * 2, size: forwardedSize)
        } else if b.forwarded {
            let x = b.isMe ? (bubbleRect.maxX - 12 - forwardedSize.width) : (bubbleRect.minX + 12)
            let ih = forwardedIconHeight(b)
            plan.forwardedIcon = CGRect(x: x, y: tagY + (forwardedSize.height - ih) / 2,
                                       width: forwardedIconW, height: ih)
            plan.forwarded = CGRect(x: x + forwardedIconW + 3, y: tagY,
                                   width: forwardedSize.width - forwardedIconW - 3,
                                   height: forwardedSize.height)
        }

        plan.senderNameAttr = senderNameAttr
        return y
    }

    // ── The group sender's name inside the bubble (owner 2026-10-18) ──

    /// Does this row's name go INSIDE its bubble? Yes for every incoming bubble that has one, the
    /// way both reference apps draw a group run: the name in the first bubble's top-left, above the
    /// text, the quote or the picture. No for what has no bubble to hold it (a sticker, a big emoji)
    /// and for the notice capsules: those keep the small name floating above, as before. The first
    /// reference app gives a sticker no name at all (ChatMessageAnimatedStickerItemNode has no author
    /// line); the second keeps it outside the sticker (CVComponentSenderName.swift:68, borderless).
    static func nameInBubble(_ b: BubbleRow) -> Bool {
        guard !b.isMe, let s = b.sender, s.showsName else { return false }
        return holdsHeader(b)
    }

    /// Whether this kind has a bubble whose top can hold a header (the name, the "Forwarded from"
    /// block). A sticker, a big emoji and a notice capsule have none.
    private static func holdsHeader(_ b: BubbleRow) -> Bool {
        switch b.body {
        // A deleted message keeps its sender's name inside, like a text bubble (owner 2026-10-22).
        case .jumbomoji, .pill:
            return false
        case .media(let m):
            // A sticker sent as a reply keeps its bubble (see `media`), so it holds the name too.
            return !(m.kind == .sticker && b.quote == nil)
        case .article(let a):
            // A forwarded article (owner 2026-12-01, F1): the whole bubble is the card, so the
            // "Forwarded from <channel>" line goes above it.
            return a.host != .forwarded
        default:
            return true
        }
    }

    /// Bubble-local y where the in-bubble name band ends: 7pt of top inset, the name, and the
    /// Forwarded line under it when the message was forwarded. 0 when the name is not inside.
    private static func nameHeaderBottom(_ b: BubbleRow, senderNameSize: CGSize,
                                         forwardedSize: CGSize) -> CGFloat {
        guard headerInBubble(b) else { return 0 }
        var h = BubbleMetrics.nameTop
        if nameInBubble(b) {
            h += senderNameSize.height
            if b.forwarded { h += BubbleMetrics.nameForwardGap + forwardedSize.height }
        } else {
            // Only the "Forwarded from" block (my bubble, a 1:1, or not the first of a run).
            h += forwardedSize.height
        }
        if fromInBubble(b) { h += BubbleMetrics.fwdBottomPad }
        return ceil(h)
    }

    /// A forwarded channel article (owner 2026-12-01, F1): its "Forwarded from <channel>" line is
    /// the accent, SF 13 semibold, with a 14 pt forward arrow.
    static func forwardsArticle(_ b: BubbleRow) -> Bool {
        if case .article(let a) = b.body { return a.host == .forwarded }
        return false
    }

    /// The one-line Forwarded tag's font: the app's own, or F1's for a forwarded article.
    static func forwardedLineFont(_ b: BubbleRow) -> UIFont {
        let base = BubbleMetrics.forwardedFont
        guard forwardsArticle(b) else { return base }
        return UIFont.systemFont(ofSize: (base.pointSize * 13 / 11).rounded(), weight: .semibold)
    }

    /// The Forwarded tag's arrow: 9 pt, or about 14 pt tall for a forwarded article (F1).
    static func forwardedIconConfig(_ b: BubbleRow) -> UIImage.SymbolConfiguration {
        forwardsArticle(b)
            ? UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            : UIImage.SymbolConfiguration(pointSize: 9)
    }

    static func forwardedIconHeight(_ b: BubbleRow) -> CGFloat { forwardsArticle(b) ? 14 : 9 }

    /// "Forwarded from <group or channel>" as the two-line block inside the bubble's head (owner
    /// 2026-11-10), on mine and theirs alike. Only where there is a bubble to hold it; a sticker or
    /// a big emoji keeps the one grey line above it, as before.
    static func fromInBubble(_ b: BubbleRow) -> Bool {
        b.forwarded && b.forwardFrom != nil && holdsHeader(b)
    }

    /// The bubble's head holds a header band: the sender's name, the "Forwarded from" block, or both.
    private static func headerInBubble(_ b: BubbleRow) -> Bool {
        nameInBubble(b) || fromInBubble(b)
    }

    /// The block's size: "Forwarded from" on line 1, 3pt, then the photo, 6pt, the title and the
    /// chevron on line 2 (as tall as the taller of the photo and the title). Capped at `maxWidth`.
    private static func fwdFromSize(_ b: BubbleRow, maxWidth: CGFloat) -> CGSize {
        let line1 = ("Forwarded from" as NSString).size(withAttributes: [.font: BubbleMetrics.fwdFromFont])
        let title = ((b.forwardFrom ?? "") as NSString).size(withAttributes: [.font: BubbleMetrics.fwdTitleFont])
        let line2W = BubbleMetrics.fwdPhoto + BubbleMetrics.fwdPhotoGap + ceil(title.width) + BubbleMetrics.fwdChevron
        let h = ceil(BubbleMetrics.fwdFromFont.lineHeight) + BubbleMetrics.fwdLineGap
            + max(BubbleMetrics.fwdPhoto, ceil(BubbleMetrics.fwdTitleFont.lineHeight))
        return CGSize(width: min(max(ceil(line1.width), line2W), maxWidth), height: h)
    }

    /// The forwarded block's colour on their bubble: #2392FE by day, #5AAEFF at night.
    private static let fwdInkTheirs = UIColor { t in
        t.userInterfaceStyle == .dark
            ? UIColor(red: 0x5A / 255.0, green: 0xAE / 255.0, blue: 0xFF / 255.0, alpha: 1)
            : UIColor(red: 0x23 / 255.0, green: 0x92 / 255.0, blue: 0xFE / 255.0, alpha: 1)
    }
    /// On my bubble: #CFE7FF, pale enough to read on the blue and on any chat colour.
    private static let fwdInkMine = UIColor(red: 0xCF / 255.0, green: 0xE7 / 255.0, blue: 0xFF / 255.0, alpha: 1)

    /// Places the block at (x, y) in row coordinates, `width` wide at most, in the bubble's own
    /// colours: on my bubble white (line 1 at 75%), on theirs the secondary grey and the accent, and
    /// a bubble style's own text colour when it has one, the way the words and the time pick theirs.
    private static func placeFwdFrom(_ b: BubbleRow, plan: inout BubblePlan, x: CGFloat, y: CGFloat,
                                      width: CGFloat, size: CGSize) {
        let w = max(0, min(size.width, width))
        let line1H = ceil(BubbleMetrics.fwdFromFont.lineHeight)
        let titleH = ceil(BubbleMetrics.fwdTitleFont.lineHeight)
        let line2Y = line1H + BubbleMetrics.fwdLineGap
        let line2H = max(BubbleMetrics.fwdPhoto, titleH)
        let photo = CGRect(x: 0, y: line2Y + (line2H - BubbleMetrics.fwdPhoto) / 2,
                           width: BubbleMetrics.fwdPhoto, height: BubbleMetrics.fwdPhoto)
        let titleX = BubbleMetrics.fwdPhoto + BubbleMetrics.fwdPhotoGap
        // The title takes what the photo and the chevron leave, up to its own width.
        let titleNeed = ceil(((b.forwardFrom ?? "") as NSString)
            .size(withAttributes: [.font: BubbleMetrics.fwdTitleFont]).width)
        let titleW = max(0, min(titleNeed, w - titleX - BubbleMetrics.fwdChevron))
        let title = CGRect(x: titleX, y: line2Y + (line2H - titleH) / 2, width: titleW, height: titleH)
        let chevron = CGRect(x: titleX + titleW, y: line2Y + (line2H - BubbleMetrics.fwdChevron) / 2,
                             width: BubbleMetrics.fwdChevron, height: BubbleMetrics.fwdChevron)
        let styled = b.textHex.map { BubblePalette.hex(UInt32(truncatingIfNeeded: $0)) }
        // BOTH LINES IN A COLOUR OF THEIR OWN (owner 2026-12-01, the reference app's light and dark
        // screenshots: theirs reads as "forwarded" at a glance, ours read blank). On their bubble
        // the app's blue (lighter at night); on mine a pale sky blue that stands off the white words.
        let ink: UIColor = styled ?? (b.isMe ? Self.fwdInkMine : Self.fwdInkTheirs)
        let line1Color: UIColor = styled?.withAlphaComponent(0.75) ?? ink
        plan.forwarded = CGRect(x: x, y: y, width: w, height: size.height)
        plan.forwardedIcon = nil
        plan.forwardFromPlan = ForwardFromPlan(
            line1: CGRect(x: 0, y: 0, width: w, height: line1H),
            photo: photo, title: title, chevron: chevron, line1Color: line1Color, ink: ink)
    }

    /// How wide the content column must be to hold the name band: the name, the reference app's 8pt
    /// of slack, and the verified tick (4 + BubbleMetrics.verifiedSide). 0 when the name is not inside.
    private static func nameHeaderWidth(_ b: BubbleRow, senderNameSize: CGSize,
                                        forwardedSize: CGSize) -> CGFloat {
        guard headerInBubble(b) else { return 0 }
        var w: CGFloat = 0
        if nameInBubble(b) {
            w = senderNameSize.width + BubbleMetrics.nameSlack
            if b.sender?.verified == true { w += 4 + BubbleMetrics.verifiedSide }
            // owner 2026-10-18: a text bubble widens for the Role chip too (the caller caps the column
            // at the screen's width, so a long one truncates rather than overflowing).
            if let chip = roleChip(b) { w += BubbleMetrics.roleGap + chip.size.width }
        }
        if b.forwarded { w = max(w, forwardedSize.width) }
        return ceil(w)
    }

    /// owner 2026-10-18 ROLE: the sender's Role chip, measured on one line: its words in the name's
    /// colour at the small chip size, the capsule's padding around them, and the tint the capsule is
    /// filled with. nil when the name is not inside this bubble or the sender has no role. 1:1 rows
    /// never carry a sender, so never a chip.
    private static func roleChip(_ b: BubbleRow) -> (attr: NSAttributedString, size: CGSize, tint: UIColor)? {
        guard b.plain || nameInBubble(b), let s = b.sender, let role = s.role, !role.isEmpty else { return nil }
        // The colour picked for the tag (owner 2026-10-28: it showed everywhere but here); a tag
        // with none keeps the sender's name colour.
        let color = GroupRole.rgb(s.roleColor).map { v in
            UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                    blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        } ?? BubblePalette.senderColor(s.colorSeed)
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let attr = NSAttributedString(string: role, attributes: [
            .font: BubbleMetrics.roleFont, .foregroundColor: color, .paragraphStyle: para])
        let text = BubbleText.size(attr, width: .greatestFiniteMagnitude)
        let size = CGSize(width: ceil(text.width) + BubbleMetrics.roleHPad * 2,
                          height: ceil(text.height) + BubbleMetrics.roleVPad * 2)
        return (attr, size, color.withAlphaComponent(0.14))
    }

    /// Where a kind's content starts. Under an in-bubble name it is the band plus `gap`; without one
    /// it is the kind's own top inset, exactly as before.
    private static func contentTop(_ b: BubbleRow, senderNameSize: CGSize, forwardedSize: CGSize,
                                   gap: CGFloat = BubbleMetrics.nameToBlock, otherwise: CGFloat) -> CGFloat {
        let h = nameHeaderBottom(b, senderNameSize: senderNameSize, forwardedSize: forwardedSize)
        return h > 0 ? h + gap : otherwise
    }

    // ── A photo / video / gif bubble ──

    /// ⚠️ THE CAPTION GETS THE WHOLE BUBBLE. Every media caption used to be
    /// `HStack { Text; Spacer; meta }`, and an HStack reserves its siblings' width for the FULL
    /// HEIGHT of the row — so the timestamp cut ~70pt off EVERY line of the caption, not just the
    /// last one. On a long caption that reads as a bubble with a tall empty column down its right
    /// side. It uses the same two branches the text bubble does (`BubbleText.build`): the footer
    /// on the last line when that line has room for it, and a real row of its own when it does not.
    private static func media(_ m: BubbleBody.MediaBody, row b: BubbleRow,
                              originX: CGFloat, columnX: CGFloat, columnW: CGFloat,
                              maxBubble: CGFloat, textColor: UIColor, metaColor: UIColor,
                              accent: UIColor, topSpacing: CGFloat, y startY: CGFloat,
                              senderNameAttr: NSAttributedString?, senderNameSize: CGSize,
                              forwardedSize: CGSize, forwardedIconW: CGFloat) -> BubbleResult {
        var y = startY
        // A channel post's picture fills the bubble's width (taller ones up to 1.25 × as high).
        let box = b.wide ? wideMediaBox(m, width: maxBubble, plain: b.plain) : mediaBox(m, maxBubbleWidth: maxBubble)
        // A reply quote or an in-bubble name over a very thin picture would be crushed to a few
        // points, so the bubble is at least 120 wide then; the picture fills it (aspect fill).
        let hasHeader = m.kind != .sticker && (b.quote != nil || headerInBubble(b))
        let bubbleW = min(maxBubble, hasHeader ? max(120, box.width) : box.width)

        // The quote sits ABOVE the picture, inset like the text bubble's, in its own band.
        var quoteRect: CGRect?
        var quoteInner: QuoteInnerPlan?
        // owner 2026-10-18: under an in-bubble name the picture (or its quote) starts below the name
        // band, full width, the second reference app's layout (name nested at the top, media full
        // width under it).
        var innerY: CGFloat = contentTop(b, senderNameSize: senderNameSize,
                                         forwardedSize: forwardedSize, otherwise: 0)
        if let q = b.quote {
            let (size, inner) = quoteSize(q, textColor: textColor,
                                          maxWidth: max(1, bubbleW - BubbleMetrics.hPad * 2))
            quoteInner = inner
            innerY = contentTop(b, senderNameSize: senderNameSize, forwardedSize: forwardedSize,
                                otherwise: BubbleMetrics.vPad)
            quoteRect = CGRect(x: BubbleMetrics.hPad, y: innerY,
                               width: bubbleW - BubbleMetrics.hPad * 2, height: size.height)
            innerY += size.height + 4
            _ = size
        }

        // The picture, flush to the bubble's own edges.
        let mediaRect = CGRect(x: 0, y: innerY, width: bubbleW, height: box.height)
        innerY = mediaRect.maxY

        // The footer: in the caption row when there is a caption, floating on the picture when not.
        // Those two places have different things behind them, so they get different colours: the
        // caption row sits on the bubble and keeps the direction colour, the floating one sits on
        // the dark capsule. `footerColor` is what the row view will actually redraw the string
        // with — it reads `BubblePlan.metaColor`, not the media plan.
        var footerColor = metaColor
        let metaAttr = BubbleText.meta(b.meta, isMe: b.isMe, color: metaColor)
        var plan = MediaPlan(media: mediaRect, caption: nil, captionText: nil, captionAttr: nil,
                             captionMetaOnOwnLine: false, metaCapsule: nil, duration: nil,
                             playBadge: nil, uploadRing: nil, kind: m.kind)
        var metaRect: CGRect
        var linkPlan: LinkPreviewPlan?

        if let card = m.quoteCard {
            let r = quotedCaption(m.caption, card: card, meta: b.meta, metaAttr: metaAttr, row: b,
                                  textColor: textColor, accent: accent, bubbleW: bubbleW, top: innerY)
            plan.caption = r.block
            plan.captionText = r.text
            plan.captionAttr = r.attr
            plan.captionLinks = r.links
            plan.captionMetaOnOwnLine = true
            metaRect = r.meta
            linkPlan = r.link
            innerY = r.block.maxY
        } else if let caption = m.caption, !caption.text.isEmpty {
            let r = captionBlock(caption, meta: b.meta, metaAttr: metaAttr, row: b,
                                 textColor: textColor, accent: accent,
                                 bubbleW: bubbleW, top: innerY)
            plan.caption = r.block
            plan.captionText = r.text
            plan.captionAttr = r.attr
            plan.captionLinks = r.links
            plan.captionMetaOnOwnLine = r.metaOnOwnLine
            metaRect = r.meta
            innerY = r.block.maxY
        } else {
            // ⛔ ON THE CAPSULE THE COLOUR FOLLOWS THE SURFACE, NOT THE MESSAGE — his screenshot,
            // 2026-08-28: an incoming GIF's time is nearly unreadable in light mode.
            //
            // The floating capsule is `black at 0.35` in BOTH themes, because it sits on a
            // photograph and has to work over anything. The footer's colour, though, was chosen by
            // DIRECTION: mine is white at 70%, theirs is `.secondaryLabel` — which in light mode is
            // near-black. So an incoming photo or gif drew dark text on a dark pill, and only in
            // light mode, and only on media somebody else sent. Every one of those qualifiers is in
            // his report.
            //
            // This is the same rule as the jumbomoji footer, pointing the other way: a footer takes
            // its colour from whatever is actually behind it. The capsule is always dark, so the
            // text on it is always light — and because the row view rebuilds the string from
            // `BubblePlan.metaColor`, the ticks and the sending clock follow it too.
            footerColor = BubblePalette.metaOnMedia
            let r = floatingMeta(BubbleText.meta(b.meta, isMe: b.isMe, color: BubblePalette.metaOnMedia),
                                 over: mediaRect)
            // Nothing to say, no capsule (a plain message's time is beside the name, 2026-12-25).
            let blank = b.meta.isBlank
            plan.metaCapsule = blank ? nil : r.capsule
            metaRect = blank ? .zero : r.text
            // 2026-10-18 (owner): a sticker I MADE is a cut-out photo that fills its box to the
            // bottom, so the time and the reaction sat on the face. They go on a line under it; the
            // reaction follows the time (see the sticker branch in `decorations`). Pack art has its
            // own clear margin and keeps the footer where it was.
            // 2026-10-21 (owner, the new .tgs packs: "reaction badge and time overlapping"): those
            // fill their whole square to the bottom too, so EVERY sticker's footer goes under it.
            if m.kind == .sticker, b.quote == nil, !blank {
                let dy = mediaRect.maxY + 4 - r.capsule.minY
                plan.metaCapsule = r.capsule.offsetBy(dx: 0, dy: dy)
                metaRect = r.text.offsetBy(dx: 0, dy: dy)
                innerY = r.capsule.maxY + dy
            }
        }

        if m.kind == .video {
            // ⚠️ NO PLAY BADGE WHILE IT UPLOADS. A play badge means "this is ready, tap it", which
            // is not true mid-send, and the badge and the ring are drawn at the centre of the same
            // rect — the album path has said so since it was written and this one did not, so a
            // sending video wore a ring on top of a play triangle.
            if !m.uploading {
                // At most 52 pt (owner 2026-10-28): a big video wore a huge disc at 28 %.
                let side: CGFloat = min(52, min(box.width, box.height) * 0.28)
                plan.playBadge = CGRect(x: mediaRect.midX - side / 2, y: mediaRect.midY - side / 2,
                                        width: side, height: side)
            }
            // The duration stays either way: it is true while it uploads and it sits in the corner.
            if let d = m.durationText {
                let attr = NSAttributedString(string: d, attributes: [
                    .font: UIFont.systemFont(ofSize: 11, weight: .semibold),
                    .foregroundColor: UIColor.white])
                let s = BubbleText.size(attr, width: box.width)
                let w = s.width + 12, h = s.height + 4
                // ⛔ TOP LEFT, CLEAR OF THE ROUND CORNER (owner 2026-11-13, second screenshot: "don't
                // change the position, give space from the corner"). At 5 pt in, the pill sat inside
                // the bubble's curve and looked squeezed against it; 10 pt keeps it off the curve.
                let inset: CGFloat = 10
                plan.duration = CGRect(x: mediaRect.minX + inset, y: mediaRect.minY + inset, width: w, height: h)
            }
        }
        // 2026-10-17 (owner): a sticker shows no upload ring; it is small and goes up in a moment.
        // Owner 2026-11-15: a FORWARD shows no ring either. Its file is copied (or sealed) on the
        // server, nothing goes up from the phone, so it reads as sent with only the clock in the
        // time pill until it lands, the way the reference apps show a forward.
        if m.uploading && m.kind != .sticker && !b.forwarded {
            // 52, his number off the side-by-side (2026-08-27): 44 with an 8pt inset drew a 28pt
            // thread in the middle of a 250pt photo and he could barely see it. The disc is the
            // tap target as well as the indicator — see UploadRingView.
            let side: CGFloat = 52
            plan.uploadRing = CGRect(x: mediaRect.midX - side / 2, y: mediaRect.midY - side / 2,
                                     width: side, height: side)
        }

        let bubbleH = innerY
        let bubbleX = b.isMe ? (columnX + columnW - bubbleW) : columnX
        let bubbleRect = CGRect(x: bubbleX, y: y, width: bubbleW, height: bubbleH)
        y = bubbleRect.maxY

        // 2026-10-17 chat stickers: the box stays (taps, menu, reactions hang off it) and drops its
        // fill, rim and corners, the jumbomoji rule. A sticker sent as a REPLY keeps its fill: the
        // quote's colours are made for the bubble and would be unreadable on a wallpaper.
        let bare = m.kind == .sticker && b.quote == nil
        var out = BubblePlan(
            bubble: bubbleRect, radii: bare ? .uniform(0) : b.radii, isCapsule: false,
            fill: bare ? .clear : b.fill, rim: bare ? false : b.rim,
            text: .zero, meta: metaRect, metaOnOwnLine: plan.captionMetaOnOwnLine,
            quote: quoteRect, quoteInner: quoteInner,
            bodyAttr: NSAttributedString(), links: [], textColor: textColor, metaColor: footerColor,
            tombstoneIcon: nil, mediaPlan: plan, albumPlan: nil, filePlan: nil, locationPlan: nil, contactPlan: nil, pollPlan: nil, linkPlan: linkPlan, storyReplyPlan: nil, voicePlan: nil, pillPlan: nil,
            avatar: nil, senderName: nil, senderNameAttr: nil, verifiedMark: nil,
            forwarded: nil, forwardedIcon: nil, reactions: [], reactionAttrs: [], reactionMine: [],
            failBadge: nil)
        placeQuotedArticle(linkPlan, in: &out)

        let bottom = decorations(b, plan: &out, bubbleRect: bubbleRect, columnX: columnX,
                                 columnW: columnW, originX: originX, topSpacing: topSpacing,
                                 senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                                 forwardedSize: forwardedSize, forwardedIconW: forwardedIconW, y: y)
        return BubbleResult(plan: out, totalHeight: bottom)
    }

    // ── An album bubble ──

    private static func album(_ a: BubbleBody.AlbumBody, row b: BubbleRow,
                              originX: CGFloat, columnX: CGFloat, columnW: CGFloat,
                              maxBubble: CGFloat, textColor: UIColor, metaColor: UIColor,
                              accent: UIColor, topSpacing: CGFloat, y startY: CGFloat,
                              senderNameAttr: NSAttributedString?, senderNameSize: CGSize,
                              forwardedSize: CGSize, forwardedIconW: CGFloat) -> BubbleResult {
        let y = startY
        // ⛔ A CHANNEL ALBUM IS AS WIDE AS A CHANNEL POST (owner 2026-11-11: "post becomes small, add
        // size but don't add too much"). A chat album stays at 300; a channel's takes the post width
        // (`maxBubble` is already the column less the share button's lane).
        let albumWidth = b.wide ? maxBubble : min(maxBubble, b.boxless ? 350 : 300)
        // Never taller than a chat album could get (300 x 1.5), so the wider channel album does not
        // make a column of tall shots any taller.
        let albumHeightCap = min(albumWidth * 1.5, 450)
        // A SQUARE box: the width is the bubble's and the height only bounds the hand-tuned 2/3/4
        // arrangements, exactly as the reference bounds them.
        let sizes = a.tiles.map { CGSize(width: max(0.01, $0.aspect), height: 1) }
        let raw = MediaGroupLayout.solve(itemSizes: sizes,
                                         maxSize: CGSize(width: albumWidth, height: albumWidth))
        // ⛔ A GROUP OF TALL PICTURES IS NOT A NARROW BUBBLE — owner, 2026-10-04 on 824: "3 or 4
        // images look small". Bounded by a square, portrait tiles (phone screenshots) solve to a
        // mosaic about half the album width. Scaled up uniformly to the album width, proportions
        // kept, height capped at 1.5 widths so a column of tall shots cannot run off the screen.
        let solved: MediaGroupLayout.Result = {
            guard raw.size.width > 1, raw.size.height > 1, raw.size.width < albumWidth - 1 else { return raw }
            let s = min(albumWidth / raw.size.width, albumHeightCap / raw.size.height)
            guard s > 1.01 else { return raw }
            func up(_ r: CGRect) -> CGRect {
                CGRect(x: (r.minX * s).rounded(), y: (r.minY * s).rounded(),
                       width: (r.width * s).rounded(), height: (r.height * s).rounded())
            }
            return MediaGroupLayout.Result(
                tiles: raw.tiles.map { MediaGroupLayout.Tile(index: $0.index, rect: up($0.rect), edges: $0.edges) },
                size: CGSize(width: (raw.size.width * s).rounded(), height: (raw.size.height * s).rounded()))
        }()
        let bubbleW = min(maxBubble, max(1, solved.size.width))

        // Under an in-bubble name (owner 2026-10-18), as in `media`.
        var innerY: CGFloat = contentTop(b, senderNameSize: senderNameSize,
                                         forwardedSize: forwardedSize, otherwise: 0)
        var quoteRect: CGRect?
        var quoteInner: QuoteInnerPlan?
        if let q = b.quote {
            let (size, inner) = quoteSize(q, textColor: textColor,
                                          maxWidth: max(1, bubbleW - BubbleMetrics.hPad * 2))
            quoteInner = inner
            innerY = contentTop(b, senderNameSize: senderNameSize, forwardedSize: forwardedSize,
                                otherwise: BubbleMetrics.vPad)
            quoteRect = CGRect(x: BubbleMetrics.hPad, y: innerY,
                               width: bubbleW - BubbleMetrics.hPad * 2, height: size.height)
            innerY += size.height + 4
        }

        let grid = CGRect(x: 0, y: innerY, width: solved.size.width, height: solved.size.height)
        innerY = grid.maxY

        // See `mediaPlan`: the floating footer sits on the dark capsule in both themes, so it takes
        // its colour from the capsule rather than from who sent the album.
        var footerColor = metaColor
        var tiles: [AlbumPlan.Tile] = []
        for (i, t) in solved.tiles.enumerated() {
            var tile = AlbumPlan.Tile(rect: t.rect, playBadge: nil, duration: nil,
                                      durationAttr: nil, extraAttr: nil, ring: nil)
            let model = a.tiles.indices.contains(t.index) ? a.tiles[t.index] : nil
            let isLast = i == solved.tiles.count - 1
            if a.extra > 0, isLast {
                tile.extraAttr = NSAttributedString(string: "+\(a.extra)", attributes: [
                    .font: UIFont.systemFont(ofSize: min(t.rect.width, t.rect.height) * 0.22, weight: .semibold),
                    .foregroundColor: UIColor.white])
            } else if model?.isVideo == true, !a.uploading {
                // A play badge means "this is ready, tap it", which is not true mid-upload — and
                // while the album uploads the tile shows its OWN ring instead.
                let side = min(52, min(t.rect.width, t.rect.height) * 0.28)
                tile.playBadge = CGRect(x: t.rect.midX - side / 2, y: t.rect.midY - side / 2,
                                        width: side, height: side)
                if let d = model?.durationText {
                    let attr = NSAttributedString(string: d, attributes: [
                        .font: UIFont.systemFont(ofSize: 11, weight: .semibold),
                        .foregroundColor: UIColor.white])
                    let s = lineSizeOf(attr)
                    tile.durationAttr = attr
                    tile.duration = CGRect(x: t.rect.minX + 5, y: t.rect.maxY - 5 - (s.height + 4),
                                           width: s.width + 12, height: s.height + 4)
                }
            }
            if a.uploading, a.extra == 0 || !isLast {
                // Same 52 as a single photo. A tile only goes smaller when the tile itself is
                // small, which is the case the halving rule is here for.
                let side = min(52, min(t.rect.width, t.rect.height) * 0.5)
                tile.ring = CGRect(x: t.rect.midX - side / 2, y: t.rect.midY - side / 2,
                                   width: side, height: side)
            }
            tiles.append(tile)
        }

        var plan = AlbumPlan(grid: grid, tiles: tiles, caption: nil, captionText: nil,
                             captionAttr: nil, captionMetaOnOwnLine: false, metaCapsule: nil)
        let metaAttr = BubbleText.meta(b.meta, isMe: b.isMe, color: metaColor)
        var metaRect: CGRect
        var linkPlan: LinkPreviewPlan?
        if let card = a.quoteCard {
            let r = quotedCaption(a.caption, card: card, meta: b.meta, metaAttr: metaAttr, row: b,
                                  textColor: textColor, accent: accent, bubbleW: bubbleW, top: innerY)
            plan.caption = r.block
            plan.captionText = r.text
            plan.captionAttr = r.attr
            plan.captionLinks = r.links
            plan.captionMetaOnOwnLine = true
            metaRect = r.meta
            linkPlan = r.link
            innerY = r.block.maxY
        } else if let caption = a.caption, !caption.text.isEmpty {
            let r = captionBlock(caption, meta: b.meta, metaAttr: metaAttr, row: b,
                                 textColor: textColor, accent: accent,
                                 bubbleW: bubbleW, top: innerY)
            plan.caption = r.block
            plan.captionText = r.text
            plan.captionAttr = r.attr
            plan.captionLinks = r.links
            plan.captionMetaOnOwnLine = r.metaOnOwnLine
            metaRect = r.meta
            innerY = r.block.maxY
        } else {
            // Same rule as the single-media branch above: the capsule is dark in both themes, so
            // the footer on it is light whoever sent the album.
            footerColor = BubblePalette.metaOnMedia
            let r = floatingMeta(BubbleText.meta(b.meta, isMe: b.isMe, color: BubblePalette.metaOnMedia),
                                 over: grid)
            plan.metaCapsule = b.meta.isBlank ? nil : r.capsule
            metaRect = b.meta.isBlank ? .zero : r.text
        }

        let bubbleRect = CGRect(x: b.isMe ? (columnX + columnW - bubbleW) : columnX,
                                y: y, width: bubbleW, height: innerY)
        var out = BubblePlan(
            bubble: bubbleRect, radii: b.radii, isCapsule: false, fill: b.fill, rim: b.rim,
            text: .zero, meta: metaRect, metaOnOwnLine: plan.captionMetaOnOwnLine,
            quote: quoteRect, quoteInner: quoteInner,
            bodyAttr: NSAttributedString(), links: [], textColor: textColor, metaColor: footerColor,
            tombstoneIcon: nil, mediaPlan: nil, albumPlan: plan, filePlan: nil, locationPlan: nil, contactPlan: nil, pollPlan: nil, linkPlan: linkPlan, storyReplyPlan: nil, voicePlan: nil, pillPlan: nil,
            avatar: nil, senderName: nil, senderNameAttr: nil, verifiedMark: nil,
            forwarded: nil, forwardedIcon: nil, reactions: [], reactionAttrs: [], reactionMine: [],
            failBadge: nil)
        placeQuotedArticle(linkPlan, in: &out)
        let bottom = decorations(b, plan: &out, bubbleRect: bubbleRect, columnX: columnX,
                                 columnW: columnW, originX: originX, topSpacing: topSpacing,
                                 senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                                 forwardedSize: forwardedSize, forwardedIconW: forwardedIconW,
                                 y: bubbleRect.maxY)
        return BubbleResult(plan: out, totalHeight: bottom)
    }

    /// A photo or album channel quote of an ARTICLE (SPEC 11.7 FINAL): the full card the quote
    /// card measured, placed in the bubble so the row draws it over the quote card (`articleFrame`).
    private static func placeQuotedArticle(_ link: LinkPreviewPlan?, in out: inout BubblePlan) {
        guard let link, let r = link.article, let plan = link.articlePlan else { return }
        out.articleFrame = r.offsetBy(dx: link.card.minX, dy: link.card.minY)
        out.articlePlan = plan
    }

    // ── A file bubble ──

    private static func file(_ f: BubbleBody.FileBody, row b: BubbleRow,
                             originX: CGFloat, columnX: CGFloat, columnW: CGFloat,
                             maxBubble: CGFloat, textColor: UIColor, metaColor: UIColor,
                             topSpacing: CGFloat, y startY: CGFloat,
                             senderNameAttr: NSAttributedString?, senderNameSize: CGSize,
                             forwardedSize: CGSize, forwardedIconW: CGFloat) -> BubbleResult {
        let y = startY
        let hPad: CGFloat = 13, vPad: CGFloat = 10, gap: CGFloat = b.plain ? 8 : 10
        let hasPreview = f.localPreview != nil || !(f.previewUrl?.isEmpty ?? true)
        let slotSize = b.plain ? CGSize(width: 44, height: 44)
            : (hasPreview ? CGSize(width: 44, height: 58) : CGSize(width: 26, height: 26))
        let maxContent = max(1, maxBubble - hPad * 2)

        let nameAttr = NSAttributedString(string: f.name, attributes: [
            .font: UIFont.systemFont(ofSize: 15, weight: .medium), .foregroundColor: textColor])
        let sizeAttr = NSAttributedString(string: f.sizeLabel, attributes: [
            .font: UIFont.systemFont(ofSize: 12),
            .foregroundColor: b.strong ? UIColor.white.withAlphaComponent(0.8) : UIColor.secondaryLabel])
        let metaAttr = BubbleText.meta(b.meta, isMe: b.isMe, color: metaColor)
        let metaSize = BubbleText.lineSize(metaAttr)

        let textAvail = max(1, maxContent - slotSize.width - gap)
        let nameSize = lineSizeOf(nameAttr, cap: textAvail)
        let sizeSize = lineSizeOf(sizeAttr, cap: textAvail)
        let textW = max(nameSize.width, sizeSize.width)

        var quoteOuter: CGSize = .zero
        var quoteInner: QuoteInnerPlan?
        if let q = b.quote {
            let (size, inner) = quoteSize(q, textColor: textColor, maxWidth: maxContent)
            quoteOuter = size
            quoteInner = inner
        }

        let rowW = slotSize.width + gap + textW
        // At least the in-bubble name's width (owner 2026-10-18).
        let contentW = min(maxContent, max(max(rowW, quoteOuter.width), metaSize.width,
                                           nameHeaderWidth(b, senderNameSize: senderNameSize,
                                                           forwardedSize: forwardedSize)))

        var innerY = contentTop(b, senderNameSize: senderNameSize, forwardedSize: forwardedSize,
                                otherwise: vPad)
        var quoteRect: CGRect?
        if quoteOuter.height > 0 {
            quoteRect = CGRect(x: hPad, y: innerY, width: contentW, height: quoteOuter.height)
            innerY += quoteOuter.height + 4
        }

        // The slot and the two lines are centred against each other, as the HStack centred them.
        let rowH = max(slotSize.height, nameSize.height + 2 + sizeSize.height)
        let slot = CGRect(x: hPad, y: innerY + (rowH - slotSize.height) / 2,
                          width: slotSize.width, height: slotSize.height)
        let textX = hPad + slotSize.width + gap
        let stackTop = innerY + (rowH - (nameSize.height + 2 + sizeSize.height)) / 2
        let namesW = max(1, contentW - slotSize.width - gap)
        let plan = FilePlan(
            slot: slot, slotIsPreview: hasPreview,
            name: CGRect(x: textX, y: stackTop, width: namesW, height: nameSize.height),
            nameAttr: nameAttr,
            size: CGRect(x: textX, y: stackTop + nameSize.height + 2, width: namesW, height: sizeSize.height),
            sizeAttr: sizeAttr,
            spinner: f.uploading || f.opening ? slot : nil)   // opening: audit 2026-11-26
        innerY += rowH + 4

        let metaRect = CGRect(x: hPad + contentW - metaSize.width, y: innerY,
                              width: metaSize.width, height: metaSize.height)
        innerY += metaSize.height + vPad

        let bubbleW = contentW + hPad * 2
        let bubbleRect = CGRect(x: b.isMe ? (columnX + columnW - bubbleW) : columnX,
                                y: y, width: bubbleW, height: innerY)
        var out = BubblePlan(
            bubble: bubbleRect, radii: b.radii, isCapsule: false, fill: b.fill, rim: b.rim,
            text: .zero, meta: metaRect, metaOnOwnLine: true,
            quote: quoteRect, quoteInner: quoteInner,
            bodyAttr: NSAttributedString(), links: [], textColor: textColor, metaColor: metaColor,
            tombstoneIcon: nil, mediaPlan: nil, albumPlan: nil, filePlan: plan, locationPlan: nil, contactPlan: nil, pollPlan: nil, linkPlan: nil, storyReplyPlan: nil, voicePlan: nil, pillPlan: nil,
            avatar: nil, senderName: nil, senderNameAttr: nil, verifiedMark: nil,
            forwarded: nil, forwardedIcon: nil, reactions: [], reactionAttrs: [], reactionMine: [],
            failBadge: nil)
        let bottom = decorations(b, plan: &out, bubbleRect: bubbleRect, columnX: columnX,
                                 columnW: columnW, originX: originX, topSpacing: topSpacing,
                                 senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                                 forwardedSize: forwardedSize, forwardedIconW: forwardedIconW,
                                 y: bubbleRect.maxY)
        return BubbleResult(plan: out, totalHeight: bottom)
    }

    // ── A song or a playlist ──
    //
    // Owner 2026-11-21. Everything below is worked out from `maxBubble` and the counts the model
    // carries, nothing from the tags, so the row is the same size before and after the song's file
    // arrives and before, during and after playback (the voice note's rule, see below).

    static let musicTitleFont = UIFont.systemFont(ofSize: 15, weight: .semibold)
    static let musicSubtitleFont = UIFont.systemFont(ofSize: 13)

    private static func music(_ f: BubbleBody.FileBody, _ mu: BubbleBody.FileBody.Music, row b: BubbleRow,
                              originX: CGFloat, columnX: CGFloat, columnW: CGFloat,
                              maxBubble: CGFloat, textColor: UIColor, metaColor: UIColor,
                              accent: UIColor, topSpacing: CGFloat, y startY: CGFloat,
                              senderNameAttr: NSAttributedString?, senderNameSize: CGSize,
                              forwardedSize: CGSize, forwardedIconW: CGFloat) -> BubbleResult {
        let y = startY
        let hPad: CGFloat = 12, vPad: CGFloat = 10, gap: CGFloat = 10
        let captioned = mu.caption != nil
        let maxContent = max(1, maxBubble - hPad * 2)
        let metaAttr = BubbleText.meta(b.meta, isMe: b.isMe, color: metaColor)
        let metaSize = BubbleText.lineSize(metaAttr)

        var quoteOuter: CGSize = .zero
        var quoteInner: QuoteInnerPlan?
        if let q = b.quote {
            let (size, inner) = quoteSize(q, textColor: textColor, maxWidth: maxContent)
            quoteOuter = size
            quoteInner = inner
        }
        let natural: CGFloat = mu.isPlaylist ? 252 : 240
        let contentW = min(maxContent, max(natural, quoteOuter.width, metaSize.width,
                                           nameHeaderWidth(b, senderNameSize: senderNameSize,
                                                           forwardedSize: forwardedSize)))

        var innerY = contentTop(b, senderNameSize: senderNameSize, forwardedSize: forwardedSize,
                                otherwise: vPad)
        var quoteRect: CGRect?
        if quoteOuter.height > 0 {
            quoteRect = CGRect(x: hPad, y: innerY, width: contentW, height: quoteOuter.height)
            innerY += quoteOuter.height + 6
        }

        let titleH = ceil(musicTitleFont.lineHeight)
        let subH = ceil(musicSubtitleFont.lineHeight)
        let stackH = titleH + 2 + subH
        let plan: MusicPlan
        var metaRect: CGRect = .zero
        if !mu.isPlaylist {
            let side: CGFloat = b.plain ? 44 : 46
            let button = CGRect(x: hPad, y: innerY, width: side, height: side)
            let textX = hPad + side + gap
            let textW = max(1, contentW - side - gap)
            let top = innerY + (side - stackH) / 2
            let title = CGRect(x: textX, y: top, width: textW, height: titleH)
            let sub = CGRect(x: textX, y: top + titleH + 2, width: textW, height: subH)
            innerY += side + 2
            let bar = CGRect(x: textX, y: innerY, width: textW, height: 18)
            innerY += 18
            // With a caption the footer moves under the words, so the times take the whole row.
            // Playback time remains visible even when the send time moved into the header.
            let timeHeight = b.plain ? max(metaSize.height, ceil(UIFont.monospacedDigitSystemFont(
                ofSize: 12, weight: .regular).lineHeight)) : metaSize.height
            let times = CGRect(x: textX, y: innerY,
                               width: max(1, captioned || b.meta.isBlank ? textW : textW - metaSize.width - 6),
                               height: timeHeight)
            if !captioned {
                metaRect = CGRect(x: hPad + contentW - metaSize.width, y: innerY,
                                  width: metaSize.width, height: metaSize.height)
            }
            innerY += timeHeight + (captioned ? 0 : vPad)
            plan = MusicPlan(button: button, title: title, subtitle: sub, bar: bar, times: times,
                             chevron: nil, rows: [])
        } else {
            let side: CGFloat = 52, chev: CGFloat = 30
            let cover = CGRect(x: hPad, y: innerY, width: side, height: side)
            let chevron = CGRect(x: hPad + contentW - chev, y: innerY + (side - chev) / 2,
                                 width: chev, height: chev)
            let textX = hPad + side + gap
            let textW = max(1, contentW - side - gap - chev - 6)
            let top = innerY + (side - stackH) / 2
            let title = CGRect(x: textX, y: top, width: textW, height: titleH)
            let sub = CGRect(x: textX, y: top + titleH + 2, width: textW, height: subH)
            innerY += side
            var rows: [CGRect] = []
            if mu.expanded {
                innerY += 8
                for _ in mu.tracks {
                    rows.append(CGRect(x: hPad, y: innerY, width: contentW, height: 52))
                    innerY += 52
                }
            }
            innerY += 4
            if !captioned {
                metaRect = CGRect(x: hPad + contentW - metaSize.width, y: innerY,
                                  width: metaSize.width, height: metaSize.height)
                innerY += metaSize.height + vPad
            }
            plan = MusicPlan(button: cover, title: title, subtitle: sub, bar: nil, times: nil,
                             chevron: chevron, rows: rows)
        }

        // The caption (owner 2026-11-21, the send sheet): the words under the music row at the
        // content's width, the footer on their last line when it fits, else on a row of its own,
        // the text bubble's rule. Drawn by the row's body label, so links and #tags answer a tap.
        var captionRect: CGRect = .zero
        var captionAttr = NSAttributedString()
        var captionLinks: [BubbleText.LinkRun] = []
        var metaOwnLine = true
        if let cap = mu.caption {
            let built = BubbleText.build(cap, meta: b.meta, isMe: b.isMe, textColor: textColor,
                                         accent: accent, textAvail: contentW,
                                         linkColor: softLink(b))
            let size = BubbleText.size(built.body, width: contentW)
            let top = innerY + 6
            captionRect = CGRect(x: hPad, y: top, width: contentW, height: size.height)
            captionAttr = built.body
            captionLinks = built.links
            innerY = top + size.height
            if built.metaOnOwnLine {
                innerY += 4   // the gap `decorations` gives back for a file's own footer row
                metaRect = CGRect(x: hPad + contentW - metaSize.width, y: innerY,
                                  width: metaSize.width, height: metaSize.height)
                innerY += metaSize.height + vPad
            } else {
                metaOwnLine = false
                metaRect = CGRect(x: hPad + contentW - metaSize.width, y: innerY - metaSize.height - 1,
                                  width: metaSize.width, height: metaSize.height)
                innerY += vPad
            }
        }

        let filePlan = FilePlan(slot: .zero, slotIsPreview: false, name: .zero,
                                nameAttr: NSAttributedString(), size: .zero,
                                sizeAttr: NSAttributedString(), spinner: nil, music: plan)
        let bubbleW = contentW + hPad * 2
        let bubbleRect = CGRect(x: b.isMe ? (columnX + columnW - bubbleW) : columnX,
                                y: y, width: bubbleW, height: innerY)
        var out = BubblePlan(
            bubble: bubbleRect, radii: b.radii, isCapsule: false, fill: b.fill, rim: b.rim,
            text: captionRect, meta: metaRect, metaOnOwnLine: metaOwnLine,
            quote: quoteRect, quoteInner: quoteInner,
            bodyAttr: captionAttr, links: captionLinks, textColor: textColor, metaColor: metaColor,
            tombstoneIcon: nil, mediaPlan: nil, albumPlan: nil, filePlan: filePlan, locationPlan: nil, contactPlan: nil, pollPlan: nil, linkPlan: nil, storyReplyPlan: nil, voicePlan: nil, pillPlan: nil,
            avatar: nil, senderName: nil, senderNameAttr: nil, verifiedMark: nil,
            forwarded: nil, forwardedIcon: nil, reactions: [], reactionAttrs: [], reactionMine: [],
            failBadge: nil)
        let bottom = decorations(b, plan: &out, bubbleRect: bubbleRect, columnX: columnX,
                                 columnW: columnW, originX: originX, topSpacing: topSpacing,
                                 senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                                 forwardedSize: forwardedSize, forwardedIconW: forwardedIconW,
                                 y: bubbleRect.maxY)
        return BubbleResult(plan: out, totalHeight: bottom)
    }

    // ── A voice note ──
    //
    // ⛔ THE WIDTH IS A CONSTANT AND THAT IS THE WHOLE POINT. The old bubble bloomed on first play,
    // and the cause was never the waveform: it was a greedy `Spacer` beside the footer, which
    // SwiftUI re-resolved toward the bubble cap on the reconfigure that fired when playback began.
    // Here nothing is flexible — every rect below is worked out from `maxBubble`, which the layout
    // knows before it measures anything, so the bubble is identical before, during and after
    // playback. ⚠️ It used to be derived from the note's DURATION instead; that was equally
    // constant and equally safe, and it is gone only because he chose a wider bubble on
    // 2026-08-27 — see the block inside `voice`.

    private static func voice(_ v: BubbleBody.VoiceBody, row b: BubbleRow,
                              originX: CGFloat, columnX: CGFloat, columnW: CGFloat,
                              maxBubble: CGFloat, textColor: UIColor, metaColor: UIColor,
                              topSpacing: CGFloat, y startY: CGFloat,
                              senderNameAttr: NSAttributedString?, senderNameSize: CGSize,
                              forwardedSize: CGSize, forwardedIconW: CGFloat) -> BubbleResult {
        let y = startY
        let hPad: CGFloat = 13, vPad: CGFloat = 7   // vPad 8 → 7 in the 2026-08-27 slimming
        // ⛔ FULL WIDTH — HIS ORDER, 2026-08-27, ON A SIDE-BY-SIDE HE SHOT HIMSELF. THIS REVERSES
        // THE 2026-08-24 DECISION RECORDED HERE, AND THE HISTORY IS KEPT BECAUSE IT HAS NOW FLIPPED
        // TWICE AND WILL BE ASKED AGAIN.
        //
        // 2026-08-24 morning: built flexible, every note a full max-width bubble, because the
        // reference genuinely is flexible — their `AudioMessageView.measure` declares the waveform
        // `CGSize(width: 0, …)` with only the height fixed. 2026-08-24 evening: he sent three shots
        // and chose the NARROW one, and this became `min(max, v.contentWidth)` = a fixed 224.
        //
        // 2026-08-27: he put our 0:09 note beside another messenger's 0:03 and asked why ours looks
        // short. It looks short because 224 is fixed and 98 of it is waveform. Theirs fills the
        // bubble. He has now seen the narrow build on a device for three days and chosen the wide
        // one with the comparison in front of him, which is the stronger signal of the two.
        //
        // ⚠️ The width is STILL A CONSTANT for a given row width, which is the property that stops
        // the bloom: it comes from `maxBubble`, which the layout already knows before measuring, and
        // NOT from playback state. What the pill's arrival changes is the waveform inside a bubble
        // that does not move — see `waveWithSpeed`.
        //
        // 2026-08-28, AND THIS IS THE THIRD SETTING: he sent the note with the width he wants drawn
        // on it in pen. Measured off that screenshot, his mark is at 274pt where the bubble was 308.
        // So it is no longer the full `maxBubble` — it is a FRACTION of it, which is the part that
        // differs from the 224 he rejected in August. A fraction narrows with the screen; a fixed
        // width does not, and standing still while the screen grew is what made a long note look
        // short beside another app's. See `VoiceMessageView.widthFraction`.
        let contentW = max(1, maxBubble * (b.plain ? 1 : VoiceMessageView.widthFraction) - hPad * 2)
        // Under an in-bubble name (owner 2026-10-18). The note's width is fixed; the name truncates.
        var innerY = contentTop(b, senderNameSize: senderNameSize, forwardedSize: forwardedSize,
                                otherwise: vPad)

        var quoteRect: CGRect?
        var quoteInner: QuoteInnerPlan?
        if let q = b.quote {
            let (size, inner) = quoteSize(q, textColor: textColor, maxWidth: contentW)
            quoteInner = inner
            // The quote FILLS the note's fixed column — the voice bubble is not free to hug, so a
            // content-sized quote would leave bare bubble to its right.
            quoteRect = CGRect(x: hPad, y: innerY, width: contentW, height: size.height)
            innerY += size.height + 4
        }

        let disc = VoiceMessageView.discSize
        let gap = VoiceMessageView.discGap
        let waveH = VoiceMessageView.waveHeight
        let speed = VoiceMessageView.speedSlot
        let columnStart = hPad + disc + gap
        let columnW2 = max(1, contentW - disc - gap)

        // ⛔ TABULAR DIGITS, NOT THE SYSTEM DEFAULT — owner, 2026-09-28, screenshot of "0:..." on a
        // part-played note. The label's box is measured once, against the TOTAL, and the elapsed
        // time is drawn into it. With the default proportional digits a "1" is narrower than a "0"
        // or a "4", so "0:04" is WIDER than a box measured for "0:11" and truncates. Tabular digits
        // make every string of the same shape the same width, which is the only thing that makes
        // "elapsed never outgrows the total" true. The SwiftUI bubble always had `.monospacedDigit()`;
        // the UIKit port dropped it.
        let durationAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: textColor.withAlphaComponent(0.8)]
        let durationAttr = NSAttributedString(string: v.durationText, attributes: durationAttrs)
        let durH = lineSizeOf(durationAttr).height
        let durW = lineSizeOf(durationAttr).width

        // The column is the wave over the duration line; the disc is centred against the pair.
        let stackH = waveH + 6 + durH
        let contentH = max(VoiceMessageView.contentHeight, stackH)
        let stackTop = innerY + (contentH - stackH) / 2

        // ⛔ THE WAVE TAKES THE PILL'S SPACE WHEN THE PILL IS NOT THERE — his order, 2026-08-27:
        // "1x sits there always and takes another 40pt", against a reference that shows a speed
        // control only once you start playing. So the wave has TWO widths and the bubble has one:
        // the full column at rest, the column minus the pill while it plays. Nothing outside the
        // bubble moves either way, which is what makes a live swap safe here — the rule the unread
        // dot's note states is about the ROW's measured size, and that is untouched.
        let waveW = max(1, columnW2)
        let waveWithSpeedW = max(1, columnW2 - gap - speed)

        // ⛔ THE TIMESTAMP IS ANCHORED TO THE BUBBLE'S BOTTOM, exactly as the text bubble's footer
        // is — his order, 2026-08-26, after comparing the two side by side. `innerY + contentH` is
        // the content's bottom (the bubble's own `vPad` comes after), so `bottom - height - 1` is
        // the same expression the text path uses.
        //
        // ⚠️ An overlay, adding no height — which is the shape this bubble's own notes call the safe
        // one, because the row is pre-measured and anything that adds size here would bloom it.
        let metaAttr = BubbleText.meta(b.meta, isMe: b.isMe, color: metaColor)
        let metaSize = BubbleText.lineSize(metaAttr)
        let metaRect = CGRect(x: hPad + contentW - metaSize.width,
                              y: innerY + contentH - metaSize.height - 1,
                              width: metaSize.width, height: metaSize.height)
        // ⛔ THE DURATION SHARES THE TIMESTAMP'S LINE — his order, 2026-08-26, with a screenshot
        // of "0:11" sitting a line above "6:11 PM": "they should be aligned on the same horizontal
        // baseline; the timestamp is correct, fix the duration and icon position." It used to hang
        // 6pt under the wave as part of a centred stack, which is a different anchor from the
        // timestamp's whenever the 55pt floor is taller than the stack. Centred on the timestamp's
        // line now; the dot and the mic are centred on the duration, so they come with it. The
        // wave, the speed pill and the disc keep their places.
        // In a Plain header the empty footer has no baseline. Keep the entire duration
        // (and its unread dot) in the waveform stack, above the next reaction or row.
        let durY = b.meta.isBlank ? stackTop + waveH + 6 : metaRect.midY - durH / 2
        let plan = VoicePlan(
            disc: CGRect(x: hPad, y: innerY + (contentH - disc) / 2, width: disc, height: disc),
            wave: CGRect(x: columnStart, y: stackTop, width: waveW, height: waveH),
            waveWithSpeed: CGRect(x: columnStart, y: stackTop, width: waveWithSpeedW, height: waveH),
            speedPill: CGRect(x: columnStart + waveWithSpeedW + gap, y: stackTop + (waveH - 22) / 2,
                              width: speed, height: 22),
            duration: CGRect(x: columnStart, y: durY, width: durW, height: durH),
            durationAttr: durationAttr,
            durationAttrs: durationAttrs,
            // ⛔ THE DOT'S SLOT IS ALWAYS RESERVED, whether or not the dot is drawn. (It used to be
            // phrased as "and the mic never moves because of it"; the mic is gone, the rule is
            // not.) This is the rule the old bubble states about its own speed
            // pill and mic: the row is pre-measured before playback state arrives, so anything that
            // appears or disappears later would change a height that was already measured. The dot
            // is SHOWN or HIDDEN live by the view; the geometry is a constant.
            unreadDot: CGRect(x: columnStart + durW + 8,
                              y: durY + (durH - 7) / 2,
                              width: 7, height: 7))
        innerY += contentH
        innerY += vPad

        let bubbleW = contentW + hPad * 2
        let bubbleRect = CGRect(x: b.isMe ? (columnX + columnW - bubbleW) : columnX,
                                y: y, width: bubbleW, height: innerY)
        var out = BubblePlan(
            bubble: bubbleRect, radii: b.radii, isCapsule: false, fill: b.fill, rim: b.rim,
            text: .zero, meta: metaRect, metaOnOwnLine: false,   // an overlay: it can join the reaction row
            quote: quoteRect, quoteInner: quoteInner,
            bodyAttr: NSAttributedString(), links: [], textColor: textColor, metaColor: metaColor,
            tombstoneIcon: nil, mediaPlan: nil, albumPlan: nil, filePlan: nil,
            locationPlan: nil, contactPlan: nil, pollPlan: nil, linkPlan: nil,
            storyReplyPlan: nil, voicePlan: plan, pillPlan: nil,
            avatar: nil, senderName: nil, senderNameAttr: nil, verifiedMark: nil,
            forwarded: nil, forwardedIcon: nil, reactions: [], reactionAttrs: [], reactionMine: [],
            failBadge: nil)
        let bottom = decorations(b, plan: &out, bubbleRect: bubbleRect, columnX: columnX,
                                 columnW: columnW, originX: originX, topSpacing: topSpacing,
                                 senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                                 forwardedSize: forwardedSize, forwardedIconW: forwardedIconW,
                                 y: bubbleRect.maxY)
        return BubbleResult(plan: out, totalHeight: bottom)
    }

    // ── The story-reply card ──

    private static let storyCardHeight: CGFloat = 140
    /// The react-bar emoji on the card's corner: about half the card's width (owner 2026-10-13:
    /// 34 "looks small"; his drawing measures ~42pt wide, which a 46pt glyph draws).
    private static let storyReactionGlyph: CGFloat = 46
    private static let storyCardWidth: CGFloat = 80

    private static func storyReplyCaption(_ sr: StoryReplyChrome) -> NSAttributedString {
        NSAttributedString(string: sr.caption, attributes: [
            .font: UIFont.systemFont(ofSize: 12), .foregroundColor: UIColor.secondaryLabel])
    }

    private static func storyReplyCardSize(_ sr: StoryReplyChrome, maxWidth: CGFloat) -> CGSize {
        let caption = lineSizeOf(storyReplyCaption(sr), cap: maxWidth)
        guard !sr.unavailable, sr.thumbUrl?.isEmpty == false else {
            let attr = NSAttributedString(string: "Story unavailable", attributes: [
                .font: UIFont.systemFont(ofSize: 12), .foregroundColor: UIColor.tertiaryLabel])
            let s = lineSizeOf(attr, cap: maxWidth)
            return CGSize(width: max(caption.width, s.width), height: caption.height + 5 + s.height)
        }
        let bar: CGFloat = 5, gap: CGFloat = 9
        return CGSize(width: max(caption.width, bar + gap + storyCardWidth),
                      height: caption.height + 5 + storyCardHeight)
    }

    /// Placed once the bubble's edges are known, like the sender name and the Forwarded tag.
    private static func storyReplyPlan(_ sr: StoryReplyChrome, isMe: Bool,
                                       bubbleRect: CGRect, columnW: CGFloat,
                                       top: CGFloat, maxWidth: CGFloat) -> StoryReplyPlan {
        let captionAttr = storyReplyCaption(sr)
        let captionSize = lineSizeOf(captionAttr, cap: maxWidth)
        // The column aligns the caption and the card to the sender's own side.
        let size = storyReplyCardSize(sr, maxWidth: maxWidth)
        let originX = isMe ? (bubbleRect.maxX - size.width) : bubbleRect.minX
        let captionX = isMe ? (bubbleRect.maxX - captionSize.width) : bubbleRect.minX
        let caption = CGRect(x: captionX, y: top, width: captionSize.width, height: captionSize.height)

        guard !sr.unavailable, sr.thumbUrl?.isEmpty == false else {
            let attr = NSAttributedString(string: "Story unavailable", attributes: [
                .font: UIFont.systemFont(ofSize: 12), .foregroundColor: UIColor.tertiaryLabel])
            let s = lineSizeOf(attr, cap: maxWidth)
            let x = isMe ? (bubbleRect.maxX - s.width) : bubbleRect.minX
            return StoryReplyPlan(caption: caption, captionAttr: captionAttr,
                                  bar: nil, thumb: nil,
                                  unavailable: CGRect(x: x, y: caption.maxY + 5,
                                                      width: s.width, height: s.height),
                                  unavailableAttr: attr)
        }
        let bar: CGFloat = 5, gap: CGFloat = 9
        let cardTop = caption.maxY + 5
        // The accent bar sits on the OUTSIDE of the card — the side the bubble is on.
        let barX = isMe ? (originX + size.width - bar) : originX
        // ⛔ MEASURED FROM THE BAR, BOTH SIDES — owner 2026-10-13 (second report): on my own replies
        // the grey line and the picture had a wide empty gap. `size.width` is the CAPTION's width
        // whenever "You replied to their story" is wider than bar + gap + card, and the picture was
        // pinned to the far (left) edge of that box while the bar sat on the right one.
        let thumbX = isMe ? (barX - gap - storyCardWidth) : (originX + bar + gap)
        return StoryReplyPlan(
            caption: caption, captionAttr: captionAttr,
            bar: CGRect(x: barX, y: cardTop, width: bar, height: storyCardHeight),
            thumb: CGRect(x: thumbX, y: cardTop, width: storyCardWidth, height: storyCardHeight),
            unavailable: nil, unavailableAttr: nil)
    }

    // ── The OG card inside a text bubble ──

    /// A quoted album's pictures inside the one hero rect (owner 2026-11-08), the way the post's own
    /// album sits: 2 side by side, 3 = one big left + two stacked right, 4 = 2x2, 2pt gaps. Fewer
    /// than 2 = no tiles (the single hero).
    private static func quoteAlbumTiles(in r: CGRect, count: Int) -> [CGRect] {
        let gap: CGFloat = 2
        let halfW = ((r.width - gap) / 2).rounded(.down)
        let halfH = ((r.height - gap) / 2).rounded(.down)
        let rightX = r.minX + halfW + gap
        let rightW = r.maxX - rightX
        let lowY = r.minY + halfH + gap
        let lowH = r.maxY - lowY
        switch count {
        case 2:
            return [CGRect(x: r.minX, y: r.minY, width: halfW, height: r.height),
                    CGRect(x: rightX, y: r.minY, width: rightW, height: r.height)]
        case 3:
            return [CGRect(x: r.minX, y: r.minY, width: halfW, height: r.height),
                    CGRect(x: rightX, y: r.minY, width: rightW, height: halfH),
                    CGRect(x: rightX, y: lowY, width: rightW, height: lowH)]
        case 4...:
            return [CGRect(x: r.minX, y: r.minY, width: halfW, height: halfH),
                    CGRect(x: rightX, y: r.minY, width: rightW, height: halfH),
                    CGRect(x: r.minX, y: lowY, width: halfW, height: lowH),
                    CGRect(x: rightX, y: lowY, width: rightW, height: lowH)]
        default:
            return []
        }
    }

    /// Returns the card's size at `width`, and a plan whose rects are relative to the card's own
    /// origin. The caller places it and offsets.
    private static func linkPreview(_ p: BubbleBody.LinkPreview, textColor: UIColor,
                                    width: CGFloat, plain: Bool, compactQuote: Bool = false) -> (CGSize, LinkPreviewPlan) {
        // Pasted links keep their link preview. A quoted post sits directly on the
        // Plain page, including when attached to a photo, video or album.
        let flat = plain && !p.postLink && p.url.hasPrefix("fariin-quote://")
        var result = measureLinkPreview(p, textColor: textColor, width: width,
                                        compactQuote: compactQuote, pad: flat ? 0 : 10)
        result.1.flatQuote = flat
        return result
    }

    private static func measureLinkPreview(_ p: BubbleBody.LinkPreview, textColor: UIColor,
                                           width: CGFloat, compactQuote: Bool, pad: CGFloat) -> (CGSize, LinkPreviewPlan) {
        let inner = max(1, width - pad * 2)
        var y: CGFloat = 0

        switch p.shape {
        case .article where p.url.hasPrefix("fariin-quote://") && p.postLink:
            // ⛔ A POST SENT AS ITS LINK (owner 2026-11-13, his pick "B" of three mockups): the small
            // link card, not the quote card. The post's picture on the left (62pt, rounded), then the
            // channel's photo and name, two lines of the post, and "fariin.com".
            if let qp = p.quotedPoll { return quotedPollLink(p, qp, textColor: textColor, width: width) }
            let cardPad: CGFloat = 8
            let thumb: CGFloat = 62
            let hasThumb = p.imageUrl != nil
            let hero = hasThumb ? CGRect(x: cardPad, y: cardPad, width: thumb, height: thumb) : nil
            let x = cardPad + (hasThumb ? thumb + 10 : 2)
            let colW = max(1, width - x - cardPad)
            var cy = cardPad
            let head: CGFloat = 18
            let avatar = CGRect(x: x, y: cy, width: head, height: head)
            let tW = max(1, colW - head - 6)
            let titleAttr = quoteTitleAttr(p.title, verified: p.titleVerified,
                                           font: UIFont.systemFont(ofSize: 15, weight: .semibold), color: textColor, width: tW)
            let tH = lineSizeOf(titleAttr, cap: tW).height
            let titleRect = CGRect(x: x + head + 6, y: cy + (head - tH) / 2, width: tW, height: tH)
            cy += max(head, tH) + 3
            var subtitle: CGRect?
            var subtitleAttr: NSAttributedString?
            if !p.desc.isEmpty {
                let attr = NSAttributedString(string: p.desc, attributes: [
                    .font: UIFont.systemFont(ofSize: 13), .foregroundColor: textColor])
                let h = cappedHeight(attr, width: colW, lines: 2)
                subtitle = CGRect(x: x, y: cy, width: colW, height: h)
                subtitleAttr = attr
                cy += h + 2
            }
            let hostAttr = NSAttributedString(string: "fariin.com", attributes: [
                .font: UIFont.systemFont(ofSize: 12), .foregroundColor: textColor.withAlphaComponent(0.6)])
            let hostH = lineSizeOf(hostAttr, cap: colW).height
            let hostRect = CGRect(x: x, y: cy, width: colW, height: hostH)
            cy += hostH
            let height = max(cy, hasThumb ? cardPad + thumb : 0) + cardPad
            return (CGSize(width: width, height: height),
                    LinkPreviewPlan(card: .zero, hero: hero, heroTiles: [], avatar: avatar,
                                    title: titleRect, titleAttr: titleAttr,
                                    subtitle: subtitle, subtitleAttr: subtitleAttr,
                                    host: hostRect, hostAttr: hostAttr,
                                    divider: nil, button: nil, buttonLabel: nil, buttonAttr: nil))

        case .article where p.url.hasPrefix("fariin-quote://"):
            // A QUOTED CHANNEL POST (owner 2026-11-06, his reference): a 20pt channel photo with the
            // channel's name in blue, the post's picture with its own corners, then its words.
            if let qp = p.quotedPoll { return quotedPollQuote(p, qp, textColor: textColor, width: width, pad: pad) }
            if let qm = p.quotedMusic { return quotedMusicQuote(p, qm, textColor: textColor, width: width, pad: pad) }
            y = pad
            // ⛔ 24pt PHOTO, 16pt NAME (owner 2026-11-08: "channel name looks small"). The name
            // matches the card's own 16pt words; the header row is the photo's height.
            let head: CGFloat = 24
            let avatar = CGRect(x: pad, y: y, width: head, height: head)
            // A short "Quote" tag with its icon at the header's right end (owner 2026-11-06).
            let tagColor = textColor.withAlphaComponent(0.55)
            let tagAttr = NSMutableAttributedString()
            // The owner's quote icon (asset ic_quote, 2026-11-06), 12pt, in the tag's colour.
            if let icon = UIImage(named: "ic_quote")?.withTintColor(tagColor, renderingMode: .alwaysOriginal) {
                let a = NSTextAttachment(image: icon)
                a.bounds = CGRect(x: 0, y: -2, width: 12, height: 12)
                tagAttr.append(NSAttributedString(attachment: a))
                tagAttr.append(NSAttributedString(string: " "))
            }
            tagAttr.append(NSAttributedString(string: "Quote", attributes: [
                .font: UIFont.systemFont(ofSize: 12), .foregroundColor: tagColor]))
            let tagSize = lineSizeOf(tagAttr)
            let tagRect = CGRect(x: pad + inner - tagSize.width, y: y + (head - tagSize.height) / 2,
                                 width: tagSize.width, height: tagSize.height)
            let titleW = max(1, inner - (head + 8) - tagSize.width - 8)
            // The text colour, no blue (owner 2026-11-06: "don't use blue").
            let titleAttr = quoteTitleAttr(p.title, verified: p.titleVerified,
                                           font: UIFont.systemFont(ofSize: 16, weight: .semibold), color: textColor, width: titleW)
            let tH = lineSizeOf(titleAttr, cap: titleW).height
            let titleRect = CGRect(x: pad + head + 8, y: y + (head - tH) / 2, width: titleW, height: tH)
            y += head + 8
            // A channel quote of an article WITH words or photos added (owner 2026-12-01, mockup
            // steps 16-17): the compact card in the cover colour, 6 pt in, drawn by the card's view.
            let articlePad = min(pad, 6)
            if let art = p.quotedArticle, p.articleCompact {
                let w = max(1, width - 2 * articlePad)
                let cp = ArticleCompactLayout.measure(art, source: p.title, width: w)
                let rect = CGRect(x: articlePad, y: y - 2, width: w, height: cp.size.height)
                var plan = LinkPreviewPlan(card: .zero, hero: nil, heroTiles: [], avatar: avatar,
                                           title: titleRect, titleAttr: titleAttr,
                                           subtitle: nil, subtitleAttr: nil,
                                           host: tagRect, hostAttr: tagAttr,
                                           divider: nil, button: nil, buttonLabel: nil, buttonAttr: nil)
                plan.article = rect
                plan.articleCompact = cp
                return (CGSize(width: width, height: rect.maxY + articlePad), plan)
            }
            // ⛔ A CHANNEL QUOTE OF AN ARTICLE WITH NOTHING ADDED (owner 2026-12-01, SPEC 11.7 FINAL):
            // the same header, then the FULL article card in place of the post's words and picture,
            // 6 pt in from the quote card's edges. The row draws the card (`articleFrame`).
            if let art = p.quotedArticle, art.host == .quoted, p.articleSentence == nil {
                let w = max(1, width - 2 * articlePad)
                let m = ArticleCardLayout.measure(art, width: w, top: 0)
                let rect = CGRect(x: articlePad, y: y - 2, width: w, height: ceil(m.bottom + 10))
                var plan = LinkPreviewPlan(card: .zero, hero: nil, heroTiles: [], avatar: avatar,
                                           title: titleRect, titleAttr: titleAttr,
                                           subtitle: nil, subtitleAttr: nil,
                                           host: tagRect, hostAttr: tagAttr,
                                           divider: nil, button: nil, buttonLabel: nil, buttonAttr: nil)
                plan.article = rect
                plan.articlePlan = m.plan
                return (CGSize(width: width, height: rect.maxY + articlePad), plan)
            }
            var subtitle: CGRect?
            var subtitleAttr: NSAttributedString?
            var hero: CGRect?
            var heroTiles: [CGRect] = []
            var words: NSAttributedString? = p.desc.isEmpty ? nil : NSAttributedString(string: p.desc, attributes: [
                .font: UIFont.systemFont(ofSize: 16), .foregroundColor: textColor])   // 16pt, near the post's own 17 (owner 2026-11-07)
            // The picture came from another channel (owner 2026-11-26, `quoteVia`): "From <name>" on
            // its own line under the words, quieter, so the source channel is still named.
            if let via = p.quoteVia, !via.isEmpty {
                let line = NSMutableAttributedString(attributedString: words ?? NSAttributedString())
                if line.length > 0 { line.append(NSAttributedString(string: "\n")) }
                let quiet = textColor.withAlphaComponent(0.6)
                line.append(NSAttributedString(string: "From ", attributes: [
                    .font: UIFont.systemFont(ofSize: 13), .foregroundColor: quiet]))
                line.append(NSAttributedString(string: via, attributes: [
                    .font: UIFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: quiet]))
                words = line
            }
            // A compact article quote (owner 2026-12-01, 11.7): its title in bold, then
            // "Article · 6 min read", quieter.
            if let articleLine = p.articleLine, !p.desc.isEmpty {
                let line = NSMutableAttributedString(string: p.desc, attributes: [
                    .font: UIFont.systemFont(ofSize: 16, weight: .semibold), .foregroundColor: textColor])
                line.append(NSAttributedString(string: "\n" + articleLine, attributes: [
                    .font: UIFont.systemFont(ofSize: 13), .foregroundColor: textColor.withAlphaComponent(0.6)]))
                words = line
            }
            if p.imageUrl != nil, compactQuote {
                // ⛔ COMPACT WITH A PICTURE (owner 2026-11-07, his own mockup): the picture on the left,
                // the words beside it, at most 4 lines then "...", both from the same top line. The
                // view draws 4 lines too (CardBubbleViews, a quote card with a hero).
                let imgW = (inner * 0.42).rounded()
                let imgH = (imgW * 0.72).rounded()
                hero = CGRect(x: pad, y: y, width: imgW, height: imgH)
                var textH: CGFloat = 0
                if let words {
                    let tx = pad + imgW + 12
                    let tw = max(1, inner - imgW - 12)
                    textH = cappedHeight(words, width: tw, lines: 4)
                    subtitle = CGRect(x: tx, y: y - 2, width: tw, height: textH)
                    subtitleAttr = words
                }
                y += max(imgH, textH)
            } else {
                // ⛔ ONLY A POST WITH ITS OWN PHOTO GETS THE COMPACT CARD (owner 2026-11-07: "you used it
                // everywhere"). A text post quoting keeps the first design: the words (up to 8 lines),
                // then the picture across the card.
                if let words {
                    let h = cappedHeight(words, width: inner, lines: 8)
                    subtitle = CGRect(x: pad, y: y, width: inner, height: h)
                    subtitleAttr = words
                    y += h
                }
                if p.imageUrl != nil {
                    if subtitle != nil { y += 8 }
                    let h = min(220, inner * 0.75)
                    let rect = CGRect(x: pad, y: y, width: inner, height: h)
                    hero = rect
                    heroTiles = quoteAlbumTiles(in: rect, count: p.imageUrls.count)
                    y += h
                }
            }
            y += pad
            return (CGSize(width: width, height: y),
                    LinkPreviewPlan(card: .zero, hero: hero, heroTiles: heroTiles, avatar: avatar,
                                    title: titleRect, titleAttr: titleAttr,
                                    subtitle: subtitle, subtitleAttr: subtitleAttr,
                                    host: tagRect, hostAttr: tagAttr,
                                    divider: nil, button: nil, buttonLabel: nil, buttonAttr: nil))

        case .article:
            var hero: CGRect?
            if p.imageUrl != nil {
                // ⛔ 170, NOT 140. The reference card leads with a big photo and 140 read as a thin
                // strip beside it (his side-by-side).
                hero = CGRect(x: 0, y: 0, width: width, height: 170)
                y = 170
            }
            y += 8
            var titleRect = CGRect(x: pad, y: y, width: inner, height: 0)
            var titleAttr = NSAttributedString()
            if !p.title.isEmpty {
                titleAttr = NSAttributedString(string: p.title, attributes: [
                    .font: UIFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: textColor])
                let h = cappedHeight(titleAttr, width: inner, lines: 2)
                titleRect = CGRect(x: pad, y: y, width: inner, height: h)
                y += h + 2
            }
            var subtitle: CGRect?
            var subtitleAttr: NSAttributedString?
            if !p.desc.isEmpty {
                let attr = NSAttributedString(string: p.desc, attributes: [
                    .font: UIFont.systemFont(ofSize: 12),
                    .foregroundColor: textColor.withAlphaComponent(0.75)])
                let h = cappedHeight(attr, width: inner, lines: 2)
                subtitle = CGRect(x: pad, y: y, width: inner, height: h)
                subtitleAttr = attr
                y += h + 2
            }
            let hostAttr = NSAttributedString(string: p.host, attributes: [
                .font: UIFont.systemFont(ofSize: 11),
                .foregroundColor: textColor.withAlphaComponent(0.55)])
            let hostH = lineSizeOf(hostAttr, cap: inner).height
            let host = CGRect(x: pad, y: y, width: inner, height: hostH)
            y += hostH + 8

            return (CGSize(width: width, height: y),
                    LinkPreviewPlan(card: .zero, hero: hero, avatar: nil,
                                    title: titleRect, titleAttr: titleAttr,
                                    subtitle: subtitle, subtitleAttr: subtitleAttr,
                                    host: host, hostAttr: hostAttr,
                                    divider: nil, button: nil, buttonLabel: nil, buttonAttr: nil))

        case .profile, .profileUnavailable, .group, .groupUnavailable:
            // The two profile shapes share one layout and differ only in their words, so they share
            // a case. A binding cannot ride a multi-pattern case — only `.profile` carries a handle
            // — so it is read out below instead.
            // owner 2026-10-18: a group link's card is this same card: photo, name, "N members",
            // and View Group (Open Group when I am in it); a dead link says so and has no button.
            var handleText = ""
            var unavailable = true
            var unavailableLine = "This account is no longer available"
            var buttonText = "Send Message"
            // ⛔ A GROUP INVITE SAYS WHAT IT IS, AND ITS BUTTON CLOSES THE BUBBLE (owner 2026-10-19,
            // the reference app's invite side by side with ours): "Group invite · 3 members" under
            // the name, and Open Group / View Group full width under the link and the time (the
            // call card's Join Call, placed in the bubble layout), not between the card and the link.
            var isGroupInvite = false
            switch p.shape {
            case .profile(let h): unavailable = false; handleText = h
            case .group: unavailable = false; isGroupInvite = true
            case .groupUnavailable: unavailableLine = "This link is no longer valid"
            default: break
            }

            let avatarSize: CGFloat = 44, gap: CGFloat = 10
            y = 10
            let textX = pad + avatarSize + gap
            let textW = max(1, width - textX - pad)
            let titleAttr = NSAttributedString(
                string: unavailable ? "Unavailable" : p.title,
                attributes: [.font: UIFont.systemFont(ofSize: 15, weight: .semibold),
                             .foregroundColor: textColor])
            let subAttr = NSAttributedString(
                string: unavailable ? unavailableLine
                                    : isGroupInvite ? (p.desc.isEmpty ? "Group invite"
                                        : (GroupDirectory.isChannelLine(p.desc) ? "Channel invite · \(p.desc)" : "Group invite · \(p.desc)"))
                                    : (p.desc.isEmpty ? "@\(handleText)" : p.desc),
                attributes: [.font: UIFont.systemFont(ofSize: 13),
                             .foregroundColor: textColor.withAlphaComponent(0.75)])
            let tH = lineSizeOf(titleAttr, cap: textW).height
            let sH = lineSizeOf(subAttr, cap: textW).height
            let rowH = max(avatarSize, tH + 1 + sH)
            let stackTop = y + (rowH - (tH + 1 + sH)) / 2
            let avatar = CGRect(x: pad, y: y + (rowH - avatarSize) / 2,
                                width: avatarSize, height: avatarSize)
            let title = CGRect(x: textX, y: stackTop, width: textW, height: tH)
            let subtitle = CGRect(x: textX, y: stackTop + tH + 1, width: textW, height: sH)
            y += rowH + ((unavailable || isGroupInvite) ? 10 : 8)

            var divider: CGRect?
            var button: CGRect?
            var buttonLabel: CGRect?
            var buttonAttr: NSAttributedString?
            if !unavailable && !isGroupInvite {
                divider = CGRect(x: 0, y: y, width: width, height: BubbleMetrics.hairline)
                y += BubbleMetrics.hairline
                let attr = NSAttributedString(string: buttonText, attributes: [
                    .font: UIFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: textColor])
                let size = lineSizeOf(attr)
                let b = CGRect(x: 0, y: y, width: width, height: 40)
                button = b
                buttonAttr = attr
                buttonLabel = CGRect(x: b.midX - size.width / 2, y: b.midY - size.height / 2,
                                     width: size.width, height: size.height)
                y = b.maxY
            }

            return (CGSize(width: width, height: y),
                    LinkPreviewPlan(card: .zero, hero: nil, avatar: avatar,
                                    title: title, titleAttr: titleAttr,
                                    subtitle: subtitle, subtitleAttr: subAttr,
                                    host: nil, hostAttr: nil,
                                    divider: divider, button: button,
                                    buttonLabel: buttonLabel, buttonAttr: buttonAttr))

        case .story:
            // The reference app's story card: the author's name, the picture with its own rounded
            // corners, the caption, then the profile card's divider and button, worded View Story.
            y = 8
            let titleAttr = NSAttributedString(string: p.title.isEmpty ? "Story" : p.title, attributes: [
                .font: UIFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: textColor])
            let tH = lineSizeOf(titleAttr, cap: inner).height
            let title = CGRect(x: pad, y: y, width: inner, height: tH)
            y += tH + 6
            var hero: CGRect?
            if p.imageUrl != nil {
                let h = min(300, (inner * 1.2).rounded())
                hero = CGRect(x: pad, y: y, width: inner, height: h)
                y += h + 6
            }
            var subtitle: CGRect?
            var subtitleAttr: NSAttributedString?
            if !p.desc.isEmpty {
                let attr = NSAttributedString(string: p.desc, attributes: [
                    .font: UIFont.systemFont(ofSize: 13),
                    .foregroundColor: textColor.withAlphaComponent(0.75)])
                let h = cappedHeight(attr, width: inner, lines: 2)
                subtitle = CGRect(x: pad, y: y, width: inner, height: h)
                subtitleAttr = attr
                y += h + 6
            }
            y += 2
            let divider = CGRect(x: 0, y: y, width: width, height: BubbleMetrics.hairline)
            y += BubbleMetrics.hairline
            let attr = NSAttributedString(string: "View Story", attributes: [
                .font: UIFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: textColor])
            let size = lineSizeOf(attr)
            let b = CGRect(x: 0, y: y, width: width, height: 40)
            y = b.maxY

            return (CGSize(width: width, height: y),
                    LinkPreviewPlan(card: .zero, hero: hero, avatar: nil,
                                    title: title, titleAttr: titleAttr,
                                    subtitle: subtitle, subtitleAttr: subtitleAttr,
                                    host: nil, hostAttr: nil,
                                    divider: divider, button: b,
                                    buttonLabel: CGRect(x: b.midX - size.width / 2,
                                                        y: b.midY - size.height / 2,
                                                        width: size.width, height: size.height),
                                    buttonAttr: attr))

        case .call:
            // The profile card's row, with a tinted circle and a video glyph where the photo sits,
            // and a third line for the domain. The Join button is NOT in the card; the bubble
            // layout puts it under the words.
            let circle: CGFloat = 44, gap: CGFloat = 10
            y = 10
            let textX = pad + circle + gap
            let textW = max(1, width - textX - pad)
            let titleAttr = NSAttributedString(string: p.title, attributes: [
                .font: UIFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: textColor])
            let subAttr = NSAttributedString(string: p.desc, attributes: [
                .font: UIFont.systemFont(ofSize: 13),
                .foregroundColor: textColor.withAlphaComponent(0.75)])
            let hostAttr = NSAttributedString(string: p.host, attributes: [
                .font: UIFont.systemFont(ofSize: 11),
                .foregroundColor: textColor.withAlphaComponent(0.55)])
            let tH = lineSizeOf(titleAttr, cap: textW).height
            let sH = cappedHeight(subAttr, width: textW, lines: 2)
            let hH = lineSizeOf(hostAttr, cap: textW).height
            let stackH = tH + 1 + sH + 1 + hH
            let rowH = max(circle, stackH)
            let stackTop = y + (rowH - stackH) / 2
            let glyph = CGRect(x: pad, y: y + (rowH - circle) / 2, width: circle, height: circle)
            let title = CGRect(x: textX, y: stackTop, width: textW, height: tH)
            let subtitle = CGRect(x: textX, y: title.maxY + 1, width: textW, height: sH)
            let host = CGRect(x: textX, y: subtitle.maxY + 1, width: textW, height: hH)
            y += rowH + 10

            return (CGSize(width: width, height: y),
                    LinkPreviewPlan(card: .zero, hero: nil, avatar: nil,
                                    title: title, titleAttr: titleAttr,
                                    subtitle: subtitle, subtitleAttr: subAttr,
                                    host: host, hostAttr: hostAttr,
                                    divider: nil, button: nil, buttonLabel: nil, buttonAttr: nil,
                                    glyph: glyph))
        }
    }

    /// A quoted channel's name on its card, and the blue seal right after it when the channel is
    /// verified (2026-11-21, owner: verified VE3's quote showed no seal). A long name is cut here,
    /// with "…", so the seal (and `suffix`) always stay on the line instead of being truncated away.
    static func quoteTitleAttr(_ title: String, verified: Bool, font: UIFont, color: UIColor,
                               width: CGFloat, suffix: String = "") -> NSAttributedString {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        guard verified else { return NSAttributedString(string: title + suffix, attributes: attrs) }
        let side = round(font.pointSize * 0.94)
        func w(_ t: String) -> CGFloat { ceil((t as NSString).size(withAttributes: attrs).width) }
        let tail = suffix.isEmpty ? 0 : w(suffix)
        let room = max(1, width - 4 - side - tail)
        var name = title
        if w(name) > room {
            var chars = Array(title)
            while !chars.isEmpty, w(String(chars) + "…") > room { chars.removeLast() }
            name = String(chars) + "…"
        }
        let s = NSMutableAttributedString(string: name + "\u{00A0}", attributes: attrs)
        let mark = NSTextAttachment(image: VerifiedMark.badge(size: side * VerifiedMark.scale, blue: VerifiedMark.blue,
                                                              weight: VerifiedMark.weight))
        mark.bounds = CGRect(x: 0, y: (font.capHeight - side) / 2, width: side, height: side)
        s.append(NSAttributedString(attachment: mark))
        if !suffix.isEmpty { s.append(NSAttributedString(string: suffix, attributes: attrs)) }
        return s
    }

    /// ⛔ A QUOTED POLL POST, "Mini poll (live)" (owner 2026-11-14, his pick 3 of the canvas): the
    /// quote card's header with a "Poll" tag, the question at 15 bold, up to three 28pt option bars,
    /// "+N more" past three, and the live "N votes · tap to vote" line.
    private static func quotedPollQuote(_ p: BubbleBody.LinkPreview, _ qp: BubbleBody.QuotedPoll,
                                        textColor: UIColor, width: CGFloat, pad: CGFloat) -> (CGSize, LinkPreviewPlan) {
        let inner = max(1, width - pad * 2)
        var y = pad
        let head: CGFloat = 24
        let avatar = CGRect(x: pad, y: y, width: head, height: head)
        let secondary = textColor.withAlphaComponent(0.55)
        let tagAttr = NSMutableAttributedString()
        if let icon = UIImage(systemName: "chart.bar.fill")?.withTintColor(secondary, renderingMode: .alwaysOriginal) {
            let a = NSTextAttachment(image: icon)
            a.bounds = CGRect(x: 0, y: -1, width: 12, height: 11)
            tagAttr.append(NSAttributedString(attachment: a))
            tagAttr.append(NSAttributedString(string: " "))
        }
        tagAttr.append(NSAttributedString(string: "Poll", attributes: [
            .font: UIFont.systemFont(ofSize: 12), .foregroundColor: secondary]))
        let tagSize = lineSizeOf(tagAttr)
        let tagRect = CGRect(x: pad + inner - tagSize.width, y: y + (head - tagSize.height) / 2,
                             width: tagSize.width, height: tagSize.height)
        let titleW = max(1, inner - (head + 8) - tagSize.width - 8)
        let titleAttr = quoteTitleAttr(p.title, verified: p.titleVerified,
                                       font: UIFont.systemFont(ofSize: 16, weight: .semibold), color: textColor, width: titleW)
        let tH = lineSizeOf(titleAttr, cap: titleW).height
        let titleRect = CGRect(x: pad + head + 8, y: y + (head - tH) / 2, width: titleW, height: tH)
        y += head + 8

        let qAttr = NSAttributedString(string: qp.question, attributes: [
            .font: UIFont.systemFont(ofSize: 15, weight: .bold), .foregroundColor: textColor])
        let qH = cappedHeight(qAttr, width: inner, lines: 3)
        let question = CGRect(x: pad, y: y, width: inner, height: qH)
        y += qH + 8

        // Bars: 28pt capsules, 6 apart; the label 13 semibold on the left, the percent 12 bold right.
        let barH: CGFloat = 28, barGap: CGFloat = 6, barInset: CGFloat = 10
        let pFont = UIFont.systemFont(ofSize: 12, weight: .bold)
        let percentW = ceil(("100%" as NSString).size(withAttributes: [.font: pFont]).width) + 2
        let percentH = ceil(pFont.lineHeight)
        var bars: [QuotedPollPlan.Bar] = []
        for (i, opt) in qp.options.prefix(3).enumerated() {
            if i > 0 { y += barGap }
            let track = CGRect(x: pad, y: y, width: inner, height: barH)
            let labelAttr = NSAttributedString(string: opt, attributes: [
                .font: UIFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: textColor])
            let labelW = max(1, inner - barInset * 2 - percentW - 6)
            let lH = lineSizeOf(labelAttr, cap: labelW).height
            bars.append(QuotedPollPlan.Bar(
                track: track,
                label: CGRect(x: pad + barInset, y: y + (barH - lH) / 2, width: labelW, height: lH),
                labelAttr: labelAttr,
                percent: CGRect(x: track.maxX - barInset - percentW, y: y + (barH - percentH) / 2,
                                width: percentW, height: percentH)))
            y += barH
        }
        var more: CGRect?
        var moreAttr: NSAttributedString?
        if qp.options.count > 3 {
            let attr = NSAttributedString(string: "+\(qp.options.count - 3) more", attributes: [
                .font: UIFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: secondary])
            let h = lineSizeOf(attr, cap: inner).height
            y += 6
            more = CGRect(x: pad, y: y, width: inner, height: h)
            moreAttr = attr
            y += h
        }
        y += 8
        let footFont = UIFont.systemFont(ofSize: 12)
        let footerAttr = NSAttributedString(string: "Tap to vote", attributes: [
            .font: footFont, .foregroundColor: textColor.withAlphaComponent(0.6)])
        let footer = CGRect(x: pad, y: y, width: inner, height: ceil(footFont.lineHeight))
        y += footer.height + pad

        var plan = LinkPreviewPlan(card: .zero, hero: nil, heroTiles: [], avatar: avatar,
                                   title: titleRect, titleAttr: titleAttr,
                                   subtitle: question, subtitleAttr: qAttr,
                                   host: tagRect, hostAttr: tagAttr,
                                   divider: nil, button: nil, buttonLabel: nil, buttonAttr: nil)
        plan.poll = QuotedPollPlan(glyph: nil, bars: bars, more: more, moreAttr: moreAttr,
                                   footer: footer, footerAttr: footerAttr,
                                   optionCount: qp.options.count, linkCard: false)
        return (CGSize(width: width, height: y), plan)
    }

    /// ⛔ A QUOTED SONG OR PLAYLIST, "QA · Compact row" (owner 2026-11-21): the quote card's header
    /// (the channel's photo and name, the "Quote" tag), then one row: a 52pt cover rounded 12 with a
    /// play glyph over a 30% dim (a music note on a tinted square when there is no cover), the name
    /// at 15.5 semibold and its line ("Playlist · 2 songs", "<artist> · 3:07") at 13, secondary,
    /// centred beside the cover. The same height whatever the words say.
    private static func quotedMusicQuote(_ p: BubbleBody.LinkPreview, _ qm: BubbleBody.QuotedMusic,
                                         textColor: UIColor, width: CGFloat, pad: CGFloat) -> (CGSize, LinkPreviewPlan) {
        let inner = max(1, width - pad * 2)
        var y = pad
        let head: CGFloat = 24
        let avatar = CGRect(x: pad, y: y, width: head, height: head)
        let tagColor = textColor.withAlphaComponent(0.55)
        let tagAttr = NSMutableAttributedString()
        if let icon = UIImage(named: "ic_quote")?.withTintColor(tagColor, renderingMode: .alwaysOriginal) {
            let a = NSTextAttachment(image: icon)
            a.bounds = CGRect(x: 0, y: -2, width: 12, height: 12)
            tagAttr.append(NSAttributedString(attachment: a))
            tagAttr.append(NSAttributedString(string: " "))
        }
        tagAttr.append(NSAttributedString(string: "Quote", attributes: [
            .font: UIFont.systemFont(ofSize: 12), .foregroundColor: tagColor]))
        let tagSize = lineSizeOf(tagAttr)
        let tagRect = CGRect(x: pad + inner - tagSize.width, y: y + (head - tagSize.height) / 2,
                             width: tagSize.width, height: tagSize.height)
        let titleW = max(1, inner - (head + 8) - tagSize.width - 8)
        let titleAttr = quoteTitleAttr(p.title, verified: p.titleVerified,
                                       font: UIFont.systemFont(ofSize: 16, weight: .semibold), color: textColor, width: titleW)
        let tH = lineSizeOf(titleAttr, cap: titleW).height
        let titleRect = CGRect(x: pad + head + 8, y: y + (head - tH) / 2, width: titleW, height: tH)
        y += head + 8

        let side: CGFloat = 52
        let cover = CGRect(x: pad, y: y, width: side, height: side)
        let x = pad + side + 10
        let colW = max(1, width - pad - x)
        let nameAttr = NSAttributedString(string: qm.name, attributes: [
            .font: UIFont.systemFont(ofSize: 15.5, weight: .semibold), .foregroundColor: textColor])
        let lineAttr = NSAttributedString(string: qm.line, attributes: [
            .font: UIFont.systemFont(ofSize: 13), .foregroundColor: textColor.withAlphaComponent(0.6)])
        let nH = lineSizeOf(nameAttr, cap: colW).height
        let lH = lineSizeOf(lineAttr, cap: colW).height
        let gap: CGFloat = 2
        let top = y + max(0, (side - nH - gap - lH) / 2)
        let nameRect = CGRect(x: x, y: top, width: colW, height: nH)
        let lineRect = CGRect(x: x, y: top + nH + gap, width: colW, height: lH)
        y += side + pad

        // The cover is the music view's own (`plan.music.cover`), not the card's hero.
        var plan = LinkPreviewPlan(card: .zero, hero: nil, heroTiles: [], avatar: avatar,
                                   title: titleRect, titleAttr: titleAttr,
                                   subtitle: nameRect, subtitleAttr: nameAttr,
                                   host: tagRect, hostAttr: tagAttr,
                                   divider: nil, button: nil, buttonLabel: nil, buttonAttr: nil)
        plan.music = QuotedMusicPlan(cover: cover, line: lineRect, lineAttr: lineAttr)
        return (CGSize(width: width, height: y), plan)
    }

    /// ⛔ A POLL POST SENT AS ITS LINK, "Link card" (owner 2026-11-14, his pick 4): a 44pt rounded
    /// square with a drawn bar chart on the left, then "<Channel> · Poll", the question, and the live
    /// "N options · N votes · fariin.com".
    private static func quotedPollLink(_ p: BubbleBody.LinkPreview, _ qp: BubbleBody.QuotedPoll,
                                       textColor: UIColor, width: CGFloat) -> (CGSize, LinkPreviewPlan) {
        let cardPad: CGFloat = 8
        let side: CGFloat = 44
        let glyph = CGRect(x: cardPad, y: cardPad, width: side, height: side)
        let x = cardPad + side + 10
        let colW = max(1, width - x - cardPad)
        var cy = cardPad
        let titleAttr = quoteTitleAttr(p.title, verified: p.titleVerified,
                                       font: UIFont.systemFont(ofSize: 15, weight: .semibold), color: textColor,
                                       width: colW, suffix: " · Poll")
        let tH = lineSizeOf(titleAttr, cap: colW).height
        let titleRect = CGRect(x: x, y: cy, width: colW, height: tH)
        cy += tH + 2
        let qAttr = NSAttributedString(string: qp.question, attributes: [
            .font: UIFont.systemFont(ofSize: 13), .foregroundColor: textColor])
        let qH = cappedHeight(qAttr, width: colW, lines: 2)
        let question = CGRect(x: x, y: cy, width: colW, height: qH)
        cy += qH + 2
        let n = qp.options.count
        let footerAttr = NSAttributedString(string: "\(n) options · fariin.com", attributes: [
            .font: UIFont.systemFont(ofSize: 12), .foregroundColor: textColor.withAlphaComponent(0.6)])
        let fH = lineSizeOf(footerAttr, cap: colW).height
        let footer = CGRect(x: x, y: cy, width: colW, height: fH)
        cy += fH
        let height = max(cy, cardPad + side) + cardPad
        var plan = LinkPreviewPlan(card: .zero, hero: nil, heroTiles: [], avatar: nil,
                                   title: titleRect, titleAttr: titleAttr,
                                   subtitle: question, subtitleAttr: qAttr,
                                   host: nil, hostAttr: nil,
                                   divider: nil, button: nil, buttonLabel: nil, buttonAttr: nil)
        plan.poll = QuotedPollPlan(glyph: glyph, bars: [], more: nil, moreAttr: nil,
                                   footer: footer, footerAttr: footerAttr,
                                   optionCount: n, linkCard: true)
        return (CGSize(width: width, height: height), plan)
    }

    /// The height of an attributed string clamped to `lines` — the card's title and description are
    /// both `lineLimit(2)`, and a plan that measured them unclamped would reserve room for a
    /// paragraph the label will never draw.
    private static func cappedHeight(_ s: NSAttributedString, width: CGFloat, lines: Int) -> CGFloat {
        let full = BubbleText.size(s, width: width).height
        // One line from the FONT, not from measuring the string (owner 2026-11-07, a quoted post with
        // many paragraphs left a big empty card): the unbounded measure still breaks at every newline,
        // so "one line" of a 20-paragraph post was 20 lines tall.
        let font = (s.length > 0 ? s.attribute(.font, at: 0, effectiveRange: nil) as? UIFont : nil)
            ?? UIFont.systemFont(ofSize: 14)
        let one = ceil(font.lineHeight)
        return min(full, one * CGFloat(lines))
    }

    // ── A poll ──

    private static func poll(_ p: BubbleBody.PollBody, row b: BubbleRow,
                             originX: CGFloat, columnX: CGFloat, columnW: CGFloat,
                             maxBubble: CGFloat, textColor: UIColor, metaColor: UIColor,
                             topSpacing: CGFloat, y startY: CGFloat,
                             senderNameAttr: NSAttributedString?, senderNameSize: CGSize,
                             forwardedSize: CGSize, forwardedIconW: CGFloat) -> BubbleResult {
        // owner 2026-11-14: the card look is the one drawn. The two older looks below stay behind
        // the `pollCard` switch (hide, don't delete).
        if AppFeatures.pollCard {
            return pollCard(p, row: b, originX: originX, columnX: columnX, columnW: columnW,
                            textColor: textColor, metaColor: metaColor, topSpacing: topSpacing,
                            y: startY, senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                            forwardedSize: forwardedSize, forwardedIconW: forwardedIconW)
        }
        let y = startY
        // ⛔ TWO LOOKS, ONE PLAN — owner 2026-10-21. Read once here: this plan is both the height the
        // list measures and the rects the cell draws, so the switch can never split the two.
        // Every number below is from his chosen mockups.
        let rows = AppFeatures.pollRows
        let padTop: CGFloat = rows ? 16 : 18
        let pad: CGFloat = rows ? 14 : 16          // sides
        let padBottom: CGFloat = 10
        let bubbleW = min(columnW, rows ? 330 : 320)
        let contentW = max(1, bubbleW - pad * 2)
        // Under an in-bubble name (owner 2026-10-18).
        var innerY = contentTop(b, senderNameSize: senderNameSize, forwardedSize: forwardedSize,
                                otherwise: padTop)

        var quoteRect: CGRect?
        var quoteInner: QuoteInnerPlan?
        if let q = b.quote {
            let (size, inner) = quoteSize(q, textColor: textColor, maxWidth: contentW)
            quoteInner = inner
            quoteRect = CGRect(x: pad, y: innerY, width: contentW, height: size.height)
            innerY += size.height + 8
        }

        let qFont = UIFont.systemFont(ofSize: rows ? 19 : 20, weight: .bold)
        let qLine: CGFloat = rows ? 24 : 25
        let qPara = NSMutableParagraphStyle()
        qPara.minimumLineHeight = qLine
        qPara.maximumLineHeight = qLine
        qPara.lineBreakMode = .byWordWrapping
        let questionAttr = NSAttributedString(string: p.question, attributes: [
            .font: qFont, .foregroundColor: textColor, .paragraphStyle: qPara,
            // A fixed line taller than the font sits the glyphs low; this centres them in it.
            .baselineOffset: max(0, (qLine - qFont.lineHeight) / 4)])
        let qSize = BubbleText.size(questionAttr, width: contentW)
        let question = CGRect(x: pad, y: innerY, width: contentW, height: qSize.height)
        innerY = question.maxY + 4

        let subtitleAttr = NSAttributedString(
            // 2026-10-19: a quiz says so, so nobody votes thinking it is only an opinion.
            string: (p.correct.isEmpty ? "" : "Quiz · ") + (p.multiple ? "Select one or more" : "Select one"),
            attributes: [.font: UIFont.systemFont(ofSize: 13),
                         .foregroundColor: textColor.withAlphaComponent(0.75)])
        let sSize = lineSizeOf(subtitleAttr, cap: contentW)
        let subtitle = CGRect(x: pad, y: innerY, width: contentW, height: sSize.height)
        innerY = subtitle.maxY + (rows ? 14 : 16)

        let labelFont = UIFont.systemFont(ofSize: 17)
        let labelChosenFont = rows ? UIFont.systemFont(ofSize: 17, weight: .semibold) : labelFont
        let percentW: CGFloat = 52, percentH = ceil(UIFont.systemFont(ofSize: 17, weight: .bold).lineHeight)
        var options: [PollPlan.Option] = []
        for (i, opt) in p.options.enumerated() {
            let labelAttr = NSAttributedString(string: opt, attributes: [
                .font: labelFont, .foregroundColor: textColor])
            let labelChosenAttr = NSAttributedString(string: opt, attributes: [
                .font: labelChosenFont, .foregroundColor: textColor])
            if rows {
                // FILLED ROWS: a 48pt rounded row; the fill grows inside it, behind the content.
                let inner: CGFloat = 14, glyphW: CGFloat = 20, gap: CGFloat = 12
                let labelX = pad + inner + glyphW + gap
                let labelW = max(1, contentW - inner - glyphW - gap - 8 - percentW - inner)
                let lH = max(BubbleText.size(labelAttr, width: labelW).height,
                             BubbleText.size(labelChosenAttr, width: labelW).height)
                let rowH = max(48, lH + 24)          // a long option grows the row, never clips
                let row = CGRect(x: pad, y: innerY, width: contentW, height: rowH)
                options.append(PollPlan.Option(
                    glyph: CGRect(x: pad + inner, y: innerY + (rowH - glyphW) / 2, width: glyphW, height: glyphW),
                    label: CGRect(x: labelX, y: innerY + (rowH - lH) / 2, width: labelW, height: lH),
                    labelAttr: labelAttr, labelChosenAttr: labelChosenAttr,
                    percent: CGRect(x: row.maxX - inner - percentW, y: innerY + (rowH - percentH) / 2,
                                    width: percentW, height: percentH),
                    track: row, hit: row))
                innerY += rowH
                if i < p.options.count - 1 { innerY += 10 }
            } else {
                // THICK BARS: the row (circle, words, percentage), then an 8pt bar under the words.
                let glyphW: CGFloat = 22, gap: CGFloat = 12, barGap: CGFloat = 8, barH: CGFloat = 8
                let labelX = pad + glyphW + gap
                let labelW = max(1, contentW - glyphW - gap - 8 - percentW)
                let lH = BubbleText.size(labelAttr, width: labelW).height
                let rowH = max(glyphW, lH)
                let bar = CGRect(x: labelX, y: innerY + rowH + barGap, width: contentW - glyphW - gap, height: barH)
                options.append(PollPlan.Option(
                    glyph: CGRect(x: pad, y: innerY + (rowH - glyphW) / 2, width: glyphW, height: glyphW),
                    label: CGRect(x: labelX, y: innerY + (rowH - lH) / 2, width: labelW, height: lH),
                    labelAttr: labelAttr, labelChosenAttr: labelChosenAttr,
                    percent: CGRect(x: pad + contentW - percentW, y: innerY + (rowH - percentH) / 2,
                                    width: percentW, height: percentH),
                    track: bar,
                    // Half the gap to each neighbour, so every point between two options votes.
                    hit: CGRect(x: pad, y: innerY - 7, width: contentW, height: bar.maxY + 7 - (innerY - 7))))
                innerY = bar.maxY
                if i < p.options.count - 1 { innerY += 14 }
            }
        }

        var hairline: CGRect?
        if rows {
            innerY += 12
        } else {
            innerY += 14
            hairline = CGRect(x: pad, y: innerY, width: contentW, height: 1)
            innerY += 1 + 10
        }

        // FOOTER: "N votes · View results" on the left, the time and ticks on the right, one row.
        let metaAttr = BubbleText.meta(b.meta, isMe: b.isMe, color: metaColor)
        let metaSize = BubbleText.lineSize(metaAttr)
        let totalH = ceil(UIFont.systemFont(ofSize: 13, weight: .semibold).lineHeight)
        let footerH = max(totalH, metaSize.height)
        let metaRect = CGRect(x: pad + contentW - metaSize.width, y: innerY + (footerH - metaSize.height) / 2,
                              width: metaSize.width, height: metaSize.height)
        let total = CGRect(x: pad, y: innerY + (footerH - totalH) / 2,
                           width: max(1, contentW - metaSize.width - 8), height: totalH)
        innerY += footerH + padBottom

        let plan = PollPlan(filledRows: rows, inset: pad,
                            question: question, questionAttr: questionAttr,
                            subtitle: subtitle, subtitleAttr: subtitleAttr,
                            options: options, trackRadius: rows ? 14 : 4,
                            checkColor: b.fill.representative,
                            hairline: hairline, total: total)
        let bubbleRect = CGRect(x: b.isMe ? (columnX + columnW - bubbleW) : columnX,
                                y: y, width: bubbleW, height: innerY)
        var out = BubblePlan(
            // Corner 22 on every corner (owner 2026-10-21 mockups), not the cluster's tail corners.
            bubble: bubbleRect, radii: .uniform(22), isCapsule: false, fill: b.fill, rim: b.rim,
            text: .zero, meta: metaRect, metaOnOwnLine: true,
            quote: quoteRect, quoteInner: quoteInner,
            bodyAttr: NSAttributedString(), links: [], textColor: textColor, metaColor: metaColor,
            tombstoneIcon: nil, mediaPlan: nil, albumPlan: nil, filePlan: nil,
            locationPlan: nil, contactPlan: nil, pollPlan: plan, linkPlan: nil, storyReplyPlan: nil, voicePlan: nil, pillPlan: nil,
            avatar: nil, senderName: nil, senderNameAttr: nil, verifiedMark: nil,
            forwarded: nil, forwardedIcon: nil, reactions: [], reactionAttrs: [], reactionMine: [],
            failBadge: nil)
        let bottom = decorations(b, plan: &out, bubbleRect: bubbleRect, columnX: columnX,
                                 columnW: columnW, originX: originX, topSpacing: topSpacing,
                                 senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                                 forwardedSize: forwardedSize, forwardedIconW: forwardedIconW,
                                 y: bubbleRect.maxY)
        return BubbleResult(plan: out, totalHeight: bottom)
    }

    // ── A shared place ──

    /// ⚠️ THE MAP'S HEIGHT IS STATED, NOT MEASURED. The row is planned before the snapshot exists,
    /// and a height that arrives with the picture is the bloom every note in this file warns about.
    static let locationMapHeight: CGFloat = 140

    private static func location(_ l: BubbleBody.LocationBody, row b: BubbleRow,
                                 originX: CGFloat, columnX: CGFloat, columnW: CGFloat,
                                 maxBubble: CGFloat, textColor: UIColor, metaColor: UIColor,
                                 topSpacing: CGFloat, y startY: CGFloat,
                                 senderNameAttr: NSAttributedString?, senderNameSize: CGSize,
                                 forwardedSize: CGSize, forwardedIconW: CGFloat) -> BubbleResult {
        let y = startY
        let bubbleW = min(columnW, b.plain ? maxBubble : maxBubble * 0.85)
        // Under an in-bubble name (owner 2026-10-18), as in `media`.
        var innerY: CGFloat = contentTop(b, senderNameSize: senderNameSize,
                                         forwardedSize: forwardedSize, otherwise: 0)
        var quoteRect: CGRect?
        var quoteInner: QuoteInnerPlan?
        if let q = b.quote {
            let (size, inner) = quoteSize(q, textColor: textColor,
                                          maxWidth: max(1, bubbleW - BubbleMetrics.hPad * 2))
            quoteInner = inner
            innerY = contentTop(b, senderNameSize: senderNameSize, forwardedSize: forwardedSize,
                                otherwise: BubbleMetrics.vPad)
            quoteRect = CGRect(x: BubbleMetrics.hPad, y: innerY,
                               width: bubbleW - BubbleMetrics.hPad * 2, height: size.height)
            innerY += size.height + 4
        }

        let map = CGRect(x: 0, y: innerY, width: bubbleW, height: locationMapHeight)
        innerY = map.maxY

        let pad: CGFloat = b.boxless ? 0 : 12, gap: CGFloat = 10
        let labelAttr = NSAttributedString(string: l.label, attributes: [
            .font: UIFont.systemFont(ofSize: 16, weight: .semibold), .foregroundColor: textColor])
        // ⛔ ONE ROW: PIN · PLACE · TIME — owner, 2026-09-29, two location bubbles circled: the time
        // on a row of its own under the place left an empty band beside it. The time now ends the
        // place's own row where the chevron was (the whole card is the tap, so the chevron was
        // only a hint), and the bubble loses that second row.
        // Live location has no mark at all (owner 2026-11-13: the green / red dot read as "AI slop").
        let pinW: CGFloat = l.live == nil ? 22 : 0
        let labelH = lineSizeOf(labelAttr).height
        let metaAttr = BubbleText.meta(b.meta, isMe: b.isMe, color: metaColor)
        let metaSize = BubbleText.lineSize(metaAttr)
        let rowH = max(pinW, labelH, 22)
        let rowTop = innerY + (b.boxless ? 8 : pad)
        let pinGap: CGFloat = pinW > 0 ? gap : 0
        let labelW = max(1, bubbleW - pad * 2 - pinW - pinGap - gap - metaSize.width)
        let plan = LocationPlan(
            map: map,
            pin: CGRect(x: pad, y: rowTop + (rowH - pinW) / 2, width: pinW, height: pinW),
            label: CGRect(x: pad + pinW + pinGap, y: rowTop + (rowH - labelH) / 2,
                          width: labelW, height: labelH),
            labelAttr: labelAttr,
            chevron: .zero)
        var plan2 = plan
        // On the row's baseline side, like a text bubble's footer on its last line.
        let metaRect = CGRect(x: bubbleW - pad - metaSize.width,
                              y: rowTop + rowH - metaSize.height - 1,
                              width: metaSize.width, height: metaSize.height)
        innerY = rowTop + rowH + pad
        if let action = l.action {
            let actionHeight: CGFloat = b.plain ? PlainMetrics.capsuleHeight : 38
            let gapBefore: CGFloat = b.boxless ? PlainMetrics.capsuleSpacing : -2
            plan2.button = CGRect(x: pad, y: innerY + gapBefore, width: bubbleW - pad * 2, height: actionHeight)
            plan2.buttonAttr = NSAttributedString(string: action, attributes: [
                .font: UIFont.systemFont(ofSize: 15, weight: .semibold),
                // Bubble text colour, not red (owner 2026-11-14: red on the blue bubble read badly).
                .foregroundColor: textColor])
            innerY += actionHeight + pad + gapBefore
        }

        let bubbleRect = CGRect(x: b.isMe ? (columnX + columnW - bubbleW) : columnX,
                                y: y, width: bubbleW, height: innerY)
        var out = BubblePlan(
            bubble: bubbleRect, radii: b.radii, isCapsule: false, fill: b.fill, rim: b.rim,
            text: .zero, meta: metaRect, metaOnOwnLine: true,
            quote: quoteRect, quoteInner: quoteInner,
            bodyAttr: NSAttributedString(), links: [], textColor: textColor, metaColor: metaColor,
            tombstoneIcon: nil, mediaPlan: nil, albumPlan: nil, filePlan: nil,
            locationPlan: plan2, contactPlan: nil, pollPlan: nil, linkPlan: nil, storyReplyPlan: nil, voicePlan: nil, pillPlan: nil,
            avatar: nil, senderName: nil, senderNameAttr: nil, verifiedMark: nil,
            forwarded: nil, forwardedIcon: nil, reactions: [], reactionAttrs: [], reactionMine: [],
            failBadge: nil)
        let bottom = decorations(b, plan: &out, bubbleRect: bubbleRect, columnX: columnX,
                                 columnW: columnW, originX: originX, topSpacing: topSpacing,
                                 senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                                 forwardedSize: forwardedSize, forwardedIconW: forwardedIconW,
                                 y: bubbleRect.maxY)
        return BubbleResult(plan: out, totalHeight: bottom)
    }

    // ── A shared contact ──

    private static func contact(_ c: BubbleBody.ContactBody, row b: BubbleRow,
                                originX: CGFloat, columnX: CGFloat, columnW: CGFloat,
                                maxBubble: CGFloat, textColor: UIColor, metaColor: UIColor,
                                topSpacing: CGFloat, y startY: CGFloat,
                                senderNameAttr: NSAttributedString?, senderNameSize: CGSize,
                                forwardedSize: CGSize, forwardedIconW: CGFloat) -> BubbleResult {
        let y = startY
        let bubbleW = min(columnW, maxBubble)
        let pad: CGFloat = b.boxless ? 10 : 12, gap: CGFloat = 10
        let accent: CGFloat = b.boxless ? 3 : 0
        let avatar: CGFloat = b.boxless ? 40 : 44, chevW: CGFloat = 14
        var innerY: CGFloat = 0
        var quoteRect: CGRect?
        var quoteInner: QuoteInnerPlan?
        if let q = b.quote {
            let (size, inner) = quoteSize(q, textColor: textColor, maxWidth: max(1, bubbleW - pad * 2))
            quoteInner = inner
            // Under an in-bubble name (owner 2026-10-18).
            innerY = contentTop(b, senderNameSize: senderNameSize, forwardedSize: forwardedSize,
                                otherwise: pad)
            quoteRect = CGRect(x: pad, y: innerY, width: bubbleW - pad * 2, height: size.height)
            innerY += size.height + 10
        } else {
            innerY = contentTop(b, senderNameSize: senderNameSize, forwardedSize: forwardedSize,
                                otherwise: pad)
        }

        let nameAttr = NSAttributedString(string: c.name, attributes: [
            .font: UIFont.systemFont(ofSize: 17, weight: .semibold), .foregroundColor: textColor])
        let nameH = lineSizeOf(nameAttr).height
        let rowH = max(avatar, nameH)
        let nameW = max(1, bubbleW - pad * 2 - accent - avatar - gap - 6 - chevW)
        var plan = ContactPlan(
            avatar: CGRect(x: pad + accent, y: innerY + (rowH - avatar) / 2, width: avatar, height: avatar),
            name: CGRect(x: pad + accent + avatar + gap, y: innerY + (rowH - nameH) / 2,
                         width: nameW, height: nameH),
            nameAttr: nameAttr,
            chevron: CGRect(x: bubbleW - pad - chevW, y: innerY + (rowH - chevW) / 2,
                            width: chevW, height: chevW),
            button: nil, buttonLabel: nil, buttonAttr: nil)
        innerY += rowH + 10

        let metaAttr = BubbleText.meta(b.meta, isMe: b.isMe, color: metaColor)
        let metaSize = BubbleText.lineSize(metaAttr)
        let metaRect = CGRect(x: bubbleW - pad - metaSize.width, y: innerY,
                              width: metaSize.width, height: metaSize.height)
        innerY = b.meta.isBlank ? metaRect.minY : metaRect.maxY + 10

        if c.canMessage {
            let attr = NSAttributedString(string: b.boxless ? "Message" : "message", attributes: [
                .font: UIFont.systemFont(ofSize: 16, weight: .medium), .foregroundColor: textColor])
            let size = lineSizeOf(attr)
            let button = b.boxless
                ? CGRect(x: accent, y: innerY, width: bubbleW - accent, height: 36)
                : CGRect(x: pad, y: innerY, width: bubbleW - pad * 2, height: b.plain ? PlainMetrics.capsuleHeight : 40)
            plan.button = button
            plan.buttonAttr = attr
            plan.buttonLabel = CGRect(x: button.midX - size.width / 2,
                                      y: button.midY - size.height / 2,
                                      width: size.width, height: size.height)
            innerY = button.maxY
        }
        if !b.boxless { innerY += pad }

        let bubbleRect = CGRect(x: b.isMe ? (columnX + columnW - bubbleW) : columnX,
                                y: y, width: bubbleW, height: innerY)
        var out = BubblePlan(
            bubble: bubbleRect, radii: b.radii, isCapsule: false, fill: b.fill, rim: b.rim,
            text: .zero, meta: metaRect, metaOnOwnLine: true,
            quote: quoteRect, quoteInner: quoteInner,
            bodyAttr: NSAttributedString(), links: [], textColor: textColor, metaColor: metaColor,
            tombstoneIcon: nil, mediaPlan: nil, albumPlan: nil, filePlan: nil,
            locationPlan: nil, contactPlan: plan, pollPlan: nil, linkPlan: nil, storyReplyPlan: nil, voicePlan: nil, pillPlan: nil,
            avatar: nil, senderName: nil, senderNameAttr: nil, verifiedMark: nil,
            forwarded: nil, forwardedIcon: nil, reactions: [], reactionAttrs: [], reactionMine: [],
            failBadge: nil)
        let bottom = decorations(b, plan: &out, bubbleRect: bubbleRect, columnX: columnX,
                                 columnW: columnW, originX: originX, topSpacing: topSpacing,
                                 senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                                 forwardedSize: forwardedSize, forwardedIconW: forwardedIconW,
                                 y: bubbleRect.maxY)
        return BubbleResult(plan: out, totalHeight: bottom)
    }

    // ── A channel article (owner 2026-12-01, SPEC 4.4.1 + final card 11.5) ──

    /// The cover (or the channel colour) flush to the bubble's top and sides with the title on it,
    /// the summary and the full-width button under it, then the post's own footer on a line of its
    /// own. The whole bubble is the hero colour (`ArticleCardView` fills it). The reactions, the
    /// share arrow and the Replies bar come from `decorations`, as on every other card, inside the
    /// bubble (there is no `mediaPlan`, so they never hang off the picture).
    private static func article(_ a: BubbleBody.ArticleCardBody, row b: BubbleRow,
                                originX: CGFloat, columnX: CGFloat, columnW: CGFloat,
                                maxBubble: CGFloat, textColor: UIColor, metaColor: UIColor,
                                topSpacing: CGFloat, y startY: CGFloat,
                                senderNameAttr: NSAttributedString?, senderNameSize: CGSize,
                                forwardedSize: CGSize, forwardedIconW: CGFloat) -> BubbleResult {
        let y = startY
        // A channel post's width (`maxBubble` is already the wide one for channels).
        let bubbleW = max(b.plain ? 1 : 200, min(columnW, maxBubble))
        let pad = ArticleCardLayout.sidePad
        var innerY: CGFloat = contentTop(b, senderNameSize: senderNameSize,
                                         forwardedSize: forwardedSize, otherwise: 0)
        var quoteRect: CGRect?
        var quoteInner: QuoteInnerPlan?
        if let q = b.quote {
            let (size, inner) = quoteSize(q, textColor: textColor, maxWidth: max(1, bubbleW - pad * 2))
            quoteInner = inner
            innerY = contentTop(b, senderNameSize: senderNameSize, forwardedSize: forwardedSize,
                                otherwise: BubbleMetrics.vPad)
            quoteRect = CGRect(x: pad, y: innerY, width: bubbleW - pad * 2, height: size.height)
            innerY += size.height + 6
        }

        let measured = ArticleCardLayout.measure(a, width: bubbleW, top: innerY)
        innerY = measured.bottom

        // The footer (views, time, "edited", signature) on its own line, trailing, as a card's, in
        // white @ 60% on the hero colour that fills the whole bubble (11.5).
        let footColor = measured.plan.footer
        let metaAttr = BubbleText.meta(b.meta, isMe: b.isMe, color: footColor)
        let metaSize = BubbleText.lineSize(metaAttr)
        let metaTop = innerY + 8
        let metaRect = CGRect(x: measured.plan.rtl ? pad : bubbleW - pad - metaSize.width, y: metaTop,
                              width: metaSize.width, height: metaSize.height)
        innerY = b.meta.isBlank ? measured.bottom + ArticleCardLayout.buttonInset : metaRect.maxY + 8

        let bubbleRect = CGRect(x: b.isMe ? (columnX + columnW - bubbleW) : columnX,
                                y: y, width: bubbleW, height: innerY)
        var out = BubblePlan(
            bubble: bubbleRect, radii: b.radii, isCapsule: false, fill: b.fill, rim: b.rim,
            text: .zero, meta: metaRect, metaOnOwnLine: true,
            quote: quoteRect, quoteInner: quoteInner,
            bodyAttr: NSAttributedString(), links: [], textColor: textColor, metaColor: footColor,
            tombstoneIcon: nil, mediaPlan: nil, albumPlan: nil, filePlan: nil,
            locationPlan: nil, contactPlan: nil, pollPlan: nil, linkPlan: nil, storyReplyPlan: nil, voicePlan: nil, pillPlan: nil,
            avatar: nil, senderName: nil, senderNameAttr: nil, verifiedMark: nil,
            forwarded: nil, forwardedIcon: nil, reactions: [], reactionAttrs: [], reactionMine: [],
            failBadge: nil)
        out.articlePlan = measured.plan
        let bottom = decorations(b, plan: &out, bubbleRect: bubbleRect, columnX: columnX,
                                 columnW: columnW, originX: originX, topSpacing: topSpacing,
                                 senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                                 forwardedSize: forwardedSize, forwardedIconW: forwardedIconW,
                                 y: bubbleRect.maxY)
        return BubbleResult(plan: out, totalHeight: bottom)
    }

    /// The card look (owner 2026-11-14, from his approved canvas). Padding 18 top, 16 sides, 14
    /// bottom; 10pt between rows; every option a 46pt capsule. Only the fills, percentages, faces
    /// and words are written live; no rect here depends on a vote.
    private static func pollCard(_ p: BubbleBody.PollBody, row b: BubbleRow,
                                 originX: CGFloat, columnX: CGFloat, columnW: CGFloat,
                                 textColor: UIColor, metaColor: UIColor,
                                 topSpacing: CGFloat, y: CGFloat,
                                 senderNameAttr: NSAttributedString?, senderNameSize: CGSize,
                                 forwardedSize: CGSize, forwardedIconW: CGFloat) -> BubbleResult {
        let padTop: CGFloat = 18, pad: CGFloat = 16, padBottom: CGFloat = 14, gap: CGFloat = 10
        let bubbleW = min(columnW, 320)
        let contentW = max(1, bubbleW - pad * 2)
        var innerY = contentTop(b, senderNameSize: senderNameSize, forwardedSize: forwardedSize,
                                otherwise: padTop)

        var quoteRect: CGRect?
        var quoteInner: QuoteInnerPlan?
        if let q = b.quote {
            let (size, inner) = quoteSize(q, textColor: textColor, maxWidth: contentW)
            quoteInner = inner
            quoteRect = CGRect(x: pad, y: innerY, width: contentW, height: size.height)
            innerY += size.height + 8
        }

        let qFont = UIFont.systemFont(ofSize: 17, weight: .bold)
        let qLine: CGFloat = 22
        let qPara = NSMutableParagraphStyle()
        qPara.minimumLineHeight = qLine
        qPara.maximumLineHeight = qLine
        qPara.lineBreakMode = .byWordWrapping
        let questionAttr = NSAttributedString(string: p.question, attributes: [
            .font: qFont, .foregroundColor: textColor, .paragraphStyle: qPara,
            .baselineOffset: max(0, (qLine - qFont.lineHeight) / 4)])
        let qSize = BubbleText.size(questionAttr, width: contentW)
        let question = CGRect(x: pad, y: innerY, width: contentW, height: qSize.height)
        innerY = question.maxY + 4

        // The words are written live (the count changes); this is the first paint and the measure.
        let secondary = textColor.withAlphaComponent(b.isMe ? 0.8 : 0.62)
        let subtitleAttr = NSAttributedString(
            string: p.correct.isEmpty ? (p.multiple ? "Multiple choice" : "Single choice") : "Quiz",
            attributes: [.font: UIFont.systemFont(ofSize: 13), .foregroundColor: secondary])
        let subH = ceil(UIFont.systemFont(ofSize: 13).lineHeight)
        let subtitle = CGRect(x: pad, y: innerY, width: contentW, height: subH)
        innerY = subtitle.maxY + gap

        // Option geometry. Before results: 14 inner, an 18pt ring, 10 gap, the words.
        // With results: 14 inner, a 14pt tick slot + 6, the words, faces, the percent, 14 inner.
        let labelFont = UIFont.systemFont(ofSize: 15, weight: .semibold)
        let inner: CGFloat = 14, ring: CGFloat = 18, ringGap: CGFloat = 10
        let markW: CGFloat = 14, markGap: CGFloat = 6
        // Wide enough for "100%" at 14 bold, measured, plus a little air (owner 2026-11-14: a fixed
        // 38 cut it to "10..."). Larger accessibility text is not used on this card.
        let percentW: CGFloat = ceil(("100%" as NSString).size(withAttributes:
            [.font: UIFont.systemFont(ofSize: 14, weight: .bold)]).width) + 4
        let percentH = ceil(UIFont.systemFont(ofSize: 14, weight: .bold).lineHeight)
        // Up to three 24pt faces overlapping by 8.
        let facesW: CGFloat = p.hideVoters ? 0 : (24 + 16 * 2)
        let rightW = inner + percentW + 8 + (facesW > 0 ? facesW + 8 : 0)
        // An option with a picture (owner 2026-11-14 mock): a 54pt capsule, a 38pt thumbnail (r10)
        // 10 in from the edge and 10 before the words. Before voting the ring sits left of it; with
        // results the tick goes after the thumbnail, just before the words.
        let thumbSide: CGFloat = 38, thumbGap: CGFloat = 10, thumbInner: CGFloat = 10
        var options: [PollPlan.Option] = []
        for (i, opt) in p.options.enumerated() {
            let pic = p.image(i) != nil
            let lead = pic ? thumbInner : inner
            let thumbW: CGFloat = pic ? thumbSide + thumbGap : 0
            let w0 = max(1, contentW - lead - ring - ringGap - thumbW - inner)
            let w1 = max(1, contentW - lead - thumbW - markW - markGap - rightW)
            let labelAttr = NSAttributedString(string: opt, attributes: [
                .font: labelFont, .foregroundColor: textColor])
            let lH = max(BubbleText.size(labelAttr, width: w0).height,
                         BubbleText.size(labelAttr, width: w1).height)
            // A long option grows the capsule, never clips.
            let rowH = pic ? max(54, lH + 16) : max(46, lH + 20)
            let row = CGRect(x: pad, y: innerY, width: contentW, height: rowH)
            let labelY = innerY + (rowH - lH) / 2
            let thumbY = innerY + (rowH - thumbSide) / 2
            let x0 = pad + lead + ring + ringGap            // after the ring
            let x1 = pad + lead + thumbW                    // the tick slot, after any thumbnail
            var o = PollPlan.Option(
                glyph: CGRect(x: pad + lead, y: innerY + (rowH - ring) / 2, width: ring, height: ring),
                label: CGRect(x: x0 + thumbW, y: labelY, width: w0, height: lH),
                labelAttr: labelAttr, labelChosenAttr: labelAttr,
                percent: CGRect(x: row.maxX - inner - percentW, y: innerY + (rowH - percentH) / 2,
                                width: percentW, height: percentH),
                track: row,
                // Half the gap to each neighbour, so every point between two options votes.
                hit: row.insetBy(dx: 0, dy: -gap / 2),
                labelResult: CGRect(x: x1 + markW + markGap, y: labelY, width: w1, height: lH),
                mark: CGRect(x: x1, y: innerY + (rowH - markW) / 2, width: markW, height: markW))
            if pic {
                o.thumb = CGRect(x: x0, y: thumbY, width: thumbSide, height: thumbSide)
                o.thumbResult = CGRect(x: pad + thumbInner, y: thumbY, width: thumbSide, height: thumbSide)
            }
            options.append(o)
            innerY += rowH
            if i < p.options.count - 1 { innerY += gap }
        }

        var quizLine: CGRect?
        if !p.correct.isEmpty {
            innerY += gap
            let h = ceil(UIFont.systemFont(ofSize: 13, weight: .semibold).lineHeight)
            quizLine = CGRect(x: pad, y: innerY, width: contentW, height: h)
            innerY += h
        }

        // FOOTER: "Public votes" / "Anonymous" left; "3 days left" then the time and ticks right.
        innerY += gap + 2
        let metaAttr = BubbleText.meta(b.meta, isMe: b.isMe, color: metaColor)
        let metaSize = BubbleText.lineSize(metaAttr)
        let footH = ceil(UIFont.systemFont(ofSize: 12).lineHeight)
        let footerH = max(footH, metaSize.height)
        let metaRect = CGRect(x: pad + contentW - metaSize.width, y: innerY + (footerH - metaSize.height) / 2,
                              width: metaSize.width, height: metaSize.height)
        let leftW: CGFloat = 96
        let total = CGRect(x: pad, y: innerY + (footerH - footH) / 2, width: leftW, height: footH)
        let timeLeft = CGRect(x: total.maxX + 4, y: total.minY,
                              width: max(1, metaRect.minX - 6 - (total.maxX + 4)), height: footH)
        innerY += footerH + padBottom

        let plan = PollPlan(filledRows: false, inset: pad,
                            question: question, questionAttr: questionAttr,
                            subtitle: subtitle, subtitleAttr: subtitleAttr,
                            options: options, trackRadius: 23,
                            checkColor: b.fill.representative,
                            hairline: nil, total: total,
                            card: true, isMe: b.isMe, timeLeft: timeLeft, quizLine: quizLine,
                            facesWidth: facesW)
        let bubbleRect = CGRect(x: b.isMe ? (columnX + columnW - bubbleW) : columnX,
                                y: y, width: bubbleW, height: innerY)
        var out = BubblePlan(
            bubble: bubbleRect, radii: .uniform(22), isCapsule: false, fill: b.fill, rim: b.rim,
            text: .zero, meta: metaRect, metaOnOwnLine: true,
            quote: quoteRect, quoteInner: quoteInner,
            bodyAttr: NSAttributedString(), links: [], textColor: textColor, metaColor: metaColor,
            tombstoneIcon: nil, mediaPlan: nil, albumPlan: nil, filePlan: nil,
            locationPlan: nil, contactPlan: nil, pollPlan: plan, linkPlan: nil, storyReplyPlan: nil, voicePlan: nil, pillPlan: nil,
            avatar: nil, senderName: nil, senderNameAttr: nil, verifiedMark: nil,
            forwarded: nil, forwardedIcon: nil, reactions: [], reactionAttrs: [], reactionMine: [],
            failBadge: nil)
        let bottom = decorations(b, plan: &out, bubbleRect: bubbleRect, columnX: columnX,
                                 columnW: columnW, originX: originX, topSpacing: topSpacing,
                                 senderNameAttr: senderNameAttr, senderNameSize: senderNameSize,
                                 forwardedSize: forwardedSize, forwardedIconW: forwardedIconW,
                                 y: bubbleRect.maxY)
        return BubbleResult(plan: out, totalHeight: bottom)
    }

    // ── Shared pieces of a media-ish bubble ──

    /// One line, capped. `lineSize` never wraps; this is for a label that truncates at a width.
    private static func lineSizeOf(_ s: NSAttributedString, cap: CGFloat = .greatestFiniteMagnitude) -> CGSize {
        let full = BubbleText.lineSize(s)
        return CGSize(width: min(cap, full.width), height: full.height)
    }

    private struct CaptionResult {
        var block: CGRect; var text: CGRect; var attr: NSAttributedString
        var links: [BubbleText.LinkRun]
        var metaOnOwnLine: Bool; var meta: CGRect
    }

    /// The caption under a picture or a mosaic: the media's full width, 12pt insets, and the same
    /// two footer branches the text bubble uses.
    private static func captionBlock(_ caption: BubbleBody.TextBody, meta: MetaChrome,
                                     metaAttr: NSAttributedString, row b: BubbleRow,
                                     textColor: UIColor, accent: UIColor,
                                     bubbleW: CGFloat, top: CGFloat) -> CaptionResult {
        let inset: CGFloat = b.boxless ? 0 : 12   // plain: level with the picture's edge (2026-12-25)
        let avail = max(1, bubbleW - inset * 2)
        let built = BubbleText.build(caption, meta: meta, isMe: b.isMe, textColor: textColor,
                                     accent: accent, textAvail: avail,
                                     linkColor: softLink(b))
        let size = BubbleText.size(built.body, width: avail)
        let metaSize = BubbleText.lineSize(metaAttr)
        // Plain: the caps start 8 under the picture, so the font's own headroom comes off (2026-12-25).
        let f = BubbleMetrics.bodyFont
        let textTop = top + (b.boxless ? max(0, 8 - (f.ascender - f.capHeight)) : 8)
        var bottom = textTop + size.height
        let metaRect: CGRect
        if built.metaOnOwnLine {
            bottom += BubbleMetrics.metaGap   // the text bubble's own-row gap; was a lone 2
            metaRect = CGRect(x: inset + avail - metaSize.width, y: bottom,
                              width: metaSize.width, height: metaSize.height)
            bottom += metaSize.height
        } else {
            metaRect = CGRect(x: inset + avail - metaSize.width, y: bottom - metaSize.height - 1,
                              width: metaSize.width, height: metaSize.height)
        }
        bottom += 10
        return CaptionResult(block: CGRect(x: 0, y: top, width: bubbleW, height: bottom - top),
                             text: CGRect(x: inset, y: textTop, width: avail, height: size.height),
                             attr: built.body, links: built.links,
                             metaOnOwnLine: built.metaOnOwnLine, meta: metaRect)
    }

    private struct QuotedCaptionResult {
        var block: CGRect; var text: CGRect?; var attr: NSAttributedString?
        var links: [BubbleText.LinkRun]
        var meta: CGRect; var link: LinkPreviewPlan
    }

    /// A picture or a mosaic that quotes a channel post (owner 2026-11-07): the caption words (if
    /// any), then the quote card, then the time on its own row, all inside one caption block with
    /// the caption's 12pt insets. The card is the text quote post's (`linkPreview`), 6pt under the
    /// words as there, so the reaction pills land 10pt under it (`decorations`, `cardLast`).
    private static func quotedCaption(_ caption: BubbleBody.TextBody?, card: BubbleBody.LinkPreview,
                                      meta: MetaChrome, metaAttr: NSAttributedString, row b: BubbleRow,
                                      textColor: UIColor, accent: UIColor,
                                      bubbleW: CGFloat, top: CGFloat) -> QuotedCaptionResult {
        let inset: CGFloat = b.boxless ? 0 : 12
        let avail = max(1, bubbleW - inset * 2)
        var y = top + 8
        var textRect: CGRect?
        var attr: NSAttributedString?
        var links: [BubbleText.LinkRun] = []
        if let caption, !caption.text.isEmpty {
            let built = BubbleText.build(caption, meta: meta, isMe: b.isMe, textColor: textColor,
                                         accent: accent, textAvail: avail,
                                         linkColor: softLink(b))
            let size = BubbleText.size(built.body, width: avail)
            textRect = CGRect(x: inset, y: y, width: avail, height: size.height)
            attr = built.body
            links = built.links
            y += size.height + 6
        }
        // A photo post's quote: the compact card, picture beside the words.
        let (size, plan) = linkPreview(card, textColor: textColor, width: avail, plain: b.boxless, compactQuote: true)
        var link = plan
        link.card = CGRect(x: inset, y: y, width: avail, height: size.height)
        y = link.card.maxY + BubbleMetrics.metaGap
        let metaSize = BubbleText.lineSize(metaAttr)
        let metaRect = CGRect(x: inset + avail - metaSize.width, y: y,
                              width: metaSize.width, height: metaSize.height)
        y += metaSize.height + BubbleMetrics.vPad
        return QuotedCaptionResult(block: CGRect(x: 0, y: top, width: bubbleW, height: y - top),
                                   text: textRect, attr: attr, links: links, meta: metaRect, link: link)
    }

    /// The footer floating on a picture in its own dark capsule: 7pt padding inside, 7pt in from
    /// the picture's corner.
    private static func floatingMeta(_ attr: NSAttributedString,
                                     over rect: CGRect) -> (capsule: CGRect, text: CGRect) {
        let size = BubbleText.lineSize(attr)
        // ⚠️ THE HEIGHT COMES FROM THE FONT, NOT FROM THE MEASURED STRING. Anything the footer ever
        // carries — the tick today, whatever is added later — is drawn inside a text line, and a
        // line's height is a property of the font. Taking it from `boundingRect` meant one oversized
        // attachment could grow the pill on one side only, which is exactly the bug this pairs with
        // (see the tick's bounds in `BubbleText.meta`). Fixing that one alone would leave the door
        // open; taking the height from the font closes it.
        let lineH = ceil(BubbleMetrics.metaFont.lineHeight)
        let hPad: CGFloat = 7, vPad: CGFloat = 3
        // ⛔ THE SAME SPACE ON BOTH SIDES — owner, 2026-09-27, a close-up of "8:11 PM ✓" on a GIF with
        // more room after the tick than before the time. `lineSize` adds a point of slack to the
        // width so a label never clips, and the capsule was built around it, but the label draws
        // from its left edge: that point always landed on the right. The capsule is now built
        // around the ink (`size.width - 1`), and the label keeps its slack inside the right pad.
        //
        // ⛔ AND FROM THE INK ITSELF, NOT THE ADVANCE — owner, 2026-09-28 (third report, build 793,
        // a red line through the pill's middle): the time and tick still sat right of centre, with
        // wider gaps than the 7pt pad on both sides. A string's advance width is not where its
        // glyphs are: the "8" begins after its side bearing and the tick image carries clear space
        // of its own, so a pill built from the advance is off by whatever those happen to be.
        // `.usesDeviceMetrics` gives the glyphs' real ink box; the pill is that box plus the pad on
        // each side, and the label is placed so the ink, not the advance, starts at the pad.
        let inkBox = attr.boundingRect(with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
                                       options: [.usesLineFragmentOrigin, .usesDeviceMetrics], context: nil)
        let useInk = inkBox.width > 0 && inkBox.width <= size.width + 4
        let ink = useInk ? ceil(inkBox.width) : max(0, size.width - 1)
        let lead = useInk ? inkBox.minX : 0
        let capsule = CGRect(x: rect.maxX - 7 - (ink + hPad * 2),
                             y: rect.maxY - 7 - (lineH + vPad * 2),
                             width: ink + hPad * 2, height: lineH + vPad * 2)
        // ⛔ UP AND DOWN FROM THE INK TOO — owner 2026-11-15, two zoomed screenshots. Centring the
        // line box left the digits low, and a cap-height formula from the font's ascender (build
        // c0ee63879) was still ~2pt low on device: the font's numbers are not where the label draws.
        // The ink box is measured by the same text system that draws the label, from the top of the
        // line, so its middle goes on the pill's middle, the way `lead` already does left to right.
        // An odd measurement (none, or taller than a line) falls back to the line box.
        // ⛔ REVERTED, owner 2026-11-15 (third zoomed screenshot): both the cap-height formula and the
        // ink-box centring moved the digits LOWER on device, the ink one by ~4pt. Back to the line
        // box that shipped before today (his first zoom: ~2px low), lifted by exactly those 2 device
        // pixels, a correction measured from his screenshot rather than derived from font numbers.
        let scale = UIScreen.main.scale
        // Owner 2026-11-15 (fourth zoom): "fixed a little, still needs more, the same amount again".
        // Lifted 4 device pixels in all (his screenshot: still ~3-4 px below the pill's middle).
        // Owner 2026-11-19 (build 1222, "eye 1 10:15 AM" on a channel photo): better, still low by
        // the same amount; measured on his screenshot the ink sat ~4 px under the pill's middle
        // (pill rows 116-174, ink 138-160). Lifted 8 device pixels in all.
        // ⛔ ONLY WHEN THE LINE CARRIES THE VIEWS EYE (owner 2026-11-19, a group GIF and video: "the
        // time goes up in groups and chats, only channels are good"). The eye's attachment sits the
        // line lower in the label; a plain "7:33 AM" did not need the extra 4 and rode high. A
        // line without the eye keeps the 4 that was right for it.
        var hasEye = false
        attr.enumerateAttribute(BubbleText.viewsEyeKey, in: NSRange(location: 0, length: attr.length)) { v, _, stop in
            if v != nil { hasEye = true; stop.pointee = true }
        }
        // The group replies arrow (owner 2026-12-01) is the same kind of attachment as the eye and
        // sits the line the same way.
        if !hasEye {
            attr.enumerateAttribute(BubbleText.repliesArrowKey, in: NSRange(location: 0, length: attr.length)) { v, _, stop in
                if v != nil { hasEye = true; stop.pointee = true }
            }
        }
        let lift: CGFloat = hasEye ? 8 : 4
        let top = ((capsule.midY - lineH / 2) * scale).rounded() / scale - lift / scale
        // The label's own height is the exact line height: a taller frame makes UILabel centre the
        // line inside it, which would move the ink off the point measured above.
        let text = CGRect(x: capsule.minX + hPad - lead,
                          y: top,
                          width: size.width, height: lineH)   // the height that shipped before today
        return (capsule, text)
    }

    // ── Media boxes ──
    //
    // Three rules, kept apart on purpose. Every constant here was tuned against a report, and the
    // comments say which — a "simplification" that merges them undoes several fixes at once.

    /// A VIDEO's and a GIF's box: the natural aspect inside 240 × 340, never a forced square.
    static func displayBox(width: Double?, height: Double?) -> CGSize {
        let maxW: CGFloat = 240, maxH: CGFloat = 340
        guard let w = width, let h = height, w > 0, h > 0 else {
            return CGSize(width: 220, height: 220)
        }
        let aspect = CGFloat(w / h)
        guard aspect.isFinite, aspect > 0 else { return CGSize(width: 220, height: 220) }   // H-45
        var dw = maxW, dh = dw / aspect
        if dh > maxH { dh = maxH; dw = dh * aspect }
        return CGSize(width: dw, height: dh)
    }

    /// A VIDEO's box: `displayBox` plus the photo path's caption min-width floor.
    ///
    /// ⚠️ Without the floor a portrait video (aspect ~0.46 → ~157pt wide) forced its caption to
    /// 157pt, so a long caption wrapped at roughly one word per line and the bubble became absurdly
    /// tall. The photo path always applied this floor; video never did.
    ///
    /// ⛔ SUPERSEDED 2026-09-26 — owner: "a 9:16 video still uses the old size; size it from the
    /// video's own aspect". The fixed 240 × 340 box above predates the photo rules, so a vertical
    /// video came out narrower than the same frame as a photo. A video's box is the photo's box now:
    /// the same aspect clamp, the same 9:16 comfort width, the same caption floor and no-upscale.
    static func videoBox(_ m: BubbleBody.MediaBody, maxBubbleWidth: CGFloat) -> CGSize {
        photoBox(m, maxBubbleWidth: maxBubbleWidth)
    }

    /// A PHOTO's box. The aspect is clamped to [0.35, 2.857]; the caption reserves only a MIN-WIDTH
    /// floor, so it never stretches or distorts the picture beyond that; tiny originals never
    /// upscale; and the box caps at 350.
    static func photoBox(_ m: BubbleBody.MediaBody, maxBubbleWidth: CGFloat) -> CGSize {
        let boxMax = min(maxBubbleWidth, 350)
        let aspect: CGFloat = {
            guard let w = m.pixelWidth, let h = m.pixelHeight, w > 0, h > 0, (w / h).isFinite else { return 1 }   // H-45
            return min(max(CGFloat(w / h), 0.35), 2.857)
        }()
        // The caption floor is MEASURED AT 17, the size the caption actually renders at. It used to
        // measure at 15, so every floor came out ~12% short and a caption that would have fitted on
        // one line wrapped early, leaving dead space at the end of the line.
        let hasCaption = !(m.caption?.text.isEmpty ?? true)
        let minW: CGFloat = hasCaption
            ? min(boxMax, (m.caption!.text as NSString)
                .size(withAttributes: [.font: BubbleMetrics.bodyFont]).width + 24)
            : 0
        // ⛔ A PORTRAIT PHOTO MAY RUN TALLER THAN THE BOX IS WIDE. `h = boxMax` pinned every image's
        // height to the WIDTH cap, so the taller the picture the narrower the bubble: a phone
        // screenshot at 9:19.5 came out about 140pt across — a stamp.
        //
        // ⚠️ AND THE EXTRA HEIGHT IS EARNED, NOT GIVEN TO EVERY PORTRAIT. The rule is WIDTH, not
        // orientation: start at the height every image has always had, and only grow one that would
        // otherwise be too NARROW to read. `comfortW` is the width a 9:16 has at the 1.3 cap, so
        // 9:16 lands on exactly the approved size, anything taller is capped there, anything between
        // ramps smoothly, and 3:4, square and every landscape ratio are left exactly as they were.
        // ⚠️ 1.2, DOWN FROM 1.3 — his screenshot, 2026-08-27: a 9:16 photo fills most of the screen,
        // "make it zoom out but not too much, only slightly". This multiplier is the whole knob, and
        // because the comfort rule below ties the width to the height, moving it scales a tall photo
        // in both directions at once. At a 272pt max bubble it takes a 9:16 from 199 × 354 to
        // 184 × 326 — about 8% off, which is the "small number" he asked for rather than a resize.
        // Anything that does not reach `comfortW` (3:4, square, every landscape) is untouched either
        // way, so this moves the tall case only.
        let maxH = boxMax * 1.2
        let comfortW = maxH * (9.0 / 16.0)
        var h = boxMax
        var w = h * aspect
        if w < comfortW {
            h = min(maxH, comfortW / aspect)
            w = h * aspect
        }
        w = max(w, minW)
        if w > boxMax { w = boxMax; h = w / aspect }
        // Anti-upscale: never enlarge a tiny original, but never drop below 150pt either.
        if let sw = m.pixelWidth, let sh = m.pixelHeight {
            let srcShort = CGFloat(min(sw, sh)), dispShort = min(w, h)
            if dispShort > srcShort, dispShort > 150 {
                let f = max(150, srcShort) / dispShort
                w *= f; h *= f
            }
        }
        // A quoted post's card under the picture (2026-11-21): the bubble takes the full width, as a
        // text post with a quote does, so the card's words are not cut short beside a narrow
        // portrait. Only the width grows; the picture fills it (aspect fill), as with a caption.
        if m.quoteCard != nil { w = max(w, boxMax) }
        return CGSize(width: w.rounded(), height: h.rounded())
    }

    /// A channel post's photo or video (owner 2026-10-29): the full width, its own shape, a tall
    /// one capped at 1.25 × the width and a wide one at 2.5 : 1. Stickers and bare gifs keep their
    /// size; a gif with words under it (`gifCarriesWords`) takes this box too (2026-11-21).
    static func wideMediaBox(_ m: BubbleBody.MediaBody, width: CGFloat, plain: Bool = false) -> CGSize {
        guard m.kind == .photo || m.kind == .video || (m.kind == .gif && (plain || gifCarriesWords(m))) else {
            return mediaBox(m, maxBubbleWidth: width)
        }
        let aspect: CGFloat = {
            guard let w = m.pixelWidth, let h = m.pixelHeight, w > 0, h > 0, (w / h).isFinite else { return 1 }   // H-45
            return min(max(CGFloat(w / h), 0.8), 2.5)
        }()
        // ⛔ CAPPED FOR A WIDE PANE (2026-11-17). An iPad's chat pane gave a portrait photo
        // 1.25 × a ~650 pt width, taller than the pane itself. The box now stops at
        // `wideMediaMaxWidth` across and `wideMediaMaxHeight` down, keeping its shape. Every iPhone
        // held upright is under both (its column is at most ~396 pt, so ~495 pt tall) and is unchanged.
        var w = min(width, wideMediaMaxWidth)
        var h = w / aspect
        if h > wideMediaMaxHeight { h = wideMediaMaxHeight; w = h * aspect }
        return CGSize(width: w.rounded(), height: h.rounded())
    }
    static let wideMediaMaxWidth: CGFloat = 600
    static let wideMediaMaxHeight: CGFloat = 560

    /// The box for whichever kind this is.
    static func mediaBox(_ m: BubbleBody.MediaBody, maxBubbleWidth: CGFloat) -> CGSize {
        switch m.kind {
        case .photo: return photoBox(m, maxBubbleWidth: maxBubbleWidth)
        case .video: return videoBox(m, maxBubbleWidth: maxBubbleWidth)
        case .gif:   return gifBox(m, maxBubbleWidth: maxBubbleWidth)
        case .sticker: return stickerBox(width: m.pixelWidth, height: m.pixelHeight)
        }
    }

    /// A GIF's box: `displayBox` (its own size, at most 240 across) when it is bare.
    ///
    /// ⛔ A GIF WITH WORDS UNDER IT TAKES THE FULL WIDTH (owner screenshot, 2026-11-21): a channel
    /// GIF with a quote card kept the GIF's own ~240, about two thirds of the post column, so the
    /// card's text cut off where a photo or text post with the same quote used the whole column.
    /// With a caption or a quote card it now takes `wideMediaBox` at the photo's width (the post
    /// column in a channel, which calls `wideMediaBox` itself; here the photo's `min(max, 350)`), and
    /// the picture fills it (`RowGifView` is aspect fill).
    static func gifBox(_ m: BubbleBody.MediaBody, maxBubbleWidth: CGFloat) -> CGSize {
        if gifCarriesWords(m) { return wideMediaBox(m, width: min(maxBubbleWidth, 350)) }
        return displayBox(width: m.pixelWidth, height: m.pixelHeight)
    }

    /// A caption or a quoted post's card under the GIF.
    static func gifCarriesWords(_ m: BubbleBody.MediaBody) -> Bool {
        m.quoteCard != nil || !(m.caption?.text.isEmpty ?? true)
    }

    /// 2026-10-17 chat stickers: the art aspect-fit inside 160 × 160, never upscaled past it.
    static let stickerSide: CGFloat = 160
    static func stickerBox(width: Double?, height: Double?) -> CGSize {
        let side = stickerSide
        guard let w = width, let h = height, w > 0, h > 0, (w / h).isFinite else { return CGSize(width: side, height: side) }   // H-45
        let aspect = CGFloat(w / h)
        if aspect >= 1 { return CGSize(width: side, height: max(40, (side / aspect).rounded())) }
        return CGSize(width: max(40, (side * aspect).rounded()), height: side)
    }

    // ── The reply quote ──
    //
    // ONE HEIGHT, ALWAYS — only the width varies. The accent line is a shape with only a width, and
    // a shape accepts any height offered, so the whole box used to stretch to absorb whatever slack
    // the body left behind (a quote rendering three times taller than its neighbour). 38 is the
    // tallest thing it ever holds (the story thumbnail), so nothing clips.
    private static let quoteBoxHeight: CGFloat = 38
    private static let quoteMinTextWidth: CGFloat = 150

    private static func quoteSize(_ q: QuoteChrome, textColor: UIColor,
                                  maxWidth: CGFloat) -> (CGSize, QuoteInnerPlan) {
        let fg = textColor
        let nameAttr = NSAttributedString(string: q.authorLine, attributes: [
            .font: BubbleMetrics.quoteNameFont, .foregroundColor: fg.withAlphaComponent(0.9)])
        let snippetAttr = NSAttributedString(string: q.snippet, attributes: [
            .font: BubbleMetrics.quoteTextFont, .foregroundColor: fg.withAlphaComponent(0.75)])

        var thumbSize: CGSize = .zero
        switch q.thumb {
        case .none: break
        case .story: thumbSize = CGSize(width: 30, height: 38)
        case .media, .gif: thumbSize = CGSize(width: 34, height: 34)
        }

        let hPad: CGFloat = 8, vPad: CGFloat = 5, gap: CGFloat = 7, accentW: CGFloat = 3
        let fixed = hPad * 2 + accentW + gap + (thumbSize.width > 0 ? thumbSize.width + gap : 0)
        let textAvail = max(1, maxWidth - fixed)
        let nameW = BubbleText.size(nameAttr, width: textAvail).width
        let snippetW = BubbleText.size(snippetAttr, width: .greatestFiniteMagnitude).width
        // The 150pt floor: a one-character quote never renders as a tiny box, even in a bubble with
        // no wide body to stretch to.
        let textW = min(textAvail, max(quoteMinTextWidth, max(nameW, snippetW)))

        // ⛔ THE SNIPPET RUNS TO TWO LINES NOW — his side-by-side, 2026-08-27: the reference app
        // shows two lines of the quoted message where ours cut it to one. A short quote keeps the
        // 38pt box exactly as before; only a snippet that actually wraps grows it by one line.
        let nameH = ceil(BubbleMetrics.quoteNameFont.lineHeight)
        let snippetLineH = ceil(BubbleMetrics.quoteTextFont.lineHeight)
        let snippetH = min(max(snippetLineH, BubbleText.size(snippetAttr, width: textW).height),
                           snippetLineH * 2)
        let stackH = nameH + 1 + snippetH
        let boxH = max(quoteBoxHeight, stackH)

        let outer = CGSize(width: min(maxWidth, ceil(fixed + textW)), height: boxH + vPad * 2)

        // Inner rects, in the quote box's own coordinates. Laid out against the FILLED width by the
        // caller; the text column takes whatever is left, which is how a filled quote keeps its
        // accent line, name and snippet put while only the box grows.
        var x = hPad
        let accent = CGRect(x: x, y: vPad, width: accentW, height: boxH)
        x += accentW + gap
        var thumb: CGRect?
        if thumbSize.width > 0 {
            thumb = CGRect(x: x, y: vPad + (boxH - thumbSize.height) / 2,
                           width: thumbSize.width, height: thumbSize.height)
            x += thumbSize.width + gap
        }
        // The pair is centred inside the box, with the VStack's 1pt spacing.
        let top = vPad + (boxH - stackH) / 2
        let name = CGRect(x: x, y: top, width: max(1, outer.width - hPad - x), height: nameH)
        let snippet = CGRect(x: x, y: top + nameH + 1, width: name.width, height: snippetH)

        return (outer, QuoteInnerPlan(accent: accent, thumb: thumb, name: name, snippet: snippet,
                                      nameAttr: nameAttr, snippetAttr: snippetAttr,
                                      trailingInset: hPad))
    }

    // ── Notices: the day separator, a system event, a pin notice ──

    /// An SF Symbol at the notice's 11pt, or an "ic_" asset-catalog glyph drawn at the same 13pt
    /// box (the Restricted chat notice uses the owner's own icon, 2026-10-04).
    private static func noticeGlyph(_ name: String) -> UIImage? {
        guard name.hasPrefix("ic_") else {
            return UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: 11))
        }
        guard let src = UIImage(named: name) else { return nil }
        let side: CGFloat = 13
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
            src.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        }.withRenderingMode(.alwaysTemplate)
    }

    private static func notice(_ n: NoticeRow, width: CGFloat, plain: Bool = false) -> NoticePlan {
        // A plain chat has no plates: a date or a service line is quiet grey words (2026-12-25).
        let ink: UIColor = plain ? .secondaryLabel : .label
        let attr: NSMutableAttributedString
        switch n.style {
        case .pill:
            attr = NSMutableAttributedString()
            if let symbol = n.symbol, let img = Self.noticeGlyph(symbol) {
                // ⛔ THE GLYPH RIDES THE NOTICE'S FONT AND SITS ON ITS CAP HEIGHT — owner, 2026-09-28,
                // the disappearing-timer pill: the words sat low and their descenders were cut off,
                // while the same pill without a glyph ("You pinned…") was fine. The attachment run
                // had no font, so it was MEASURED in the 12pt default but DRAWN in the label's own
                // font, and `y: -1` hung the glyph past the font's ascent: the drawn line was taller
                // than the capsule built from the measured one, and the text dropped out of its
                // bottom. Same cure as the tick in `BubbleText.meta`: state the font, centre the
                // glyph on the cap height, and the line box is the font's again.
                let f = BubbleMetrics.noticeFont
                let a = NSTextAttachment()
                a.image = img.withTintColor(ink, renderingMode: .alwaysOriginal)
                a.bounds = CGRect(x: 0, y: (f.capHeight - img.size.height) / 2,
                                  width: img.size.width, height: img.size.height)
                let glyph = NSMutableAttributedString(attachment: a)
                glyph.addAttribute(.font, value: f, range: NSRange(location: 0, length: glyph.length))
                attr.append(glyph)
            }
            attr.append(NSAttributedString(string: n.text, attributes: [
                .font: BubbleMetrics.noticeFont, .foregroundColor: ink]))
            Self.boldName(n.boldName, in: attr, size: BubbleMetrics.noticeFont.pointSize)
        case .storyCard:
            let para = NSMutableParagraphStyle(); para.alignment = .center
            attr = NSMutableAttributedString(string: n.text, attributes: [
                .font: UIFont.systemFont(ofSize: 15), .foregroundColor: UIColor.label,
                .paragraphStyle: para])
            Self.boldName(n.boldName, in: attr, size: 15)
        case .unsupported:
            attr = NSMutableAttributedString(string: n.text, attributes: [
                .font: UIFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: UIColor.secondaryLabel])
        }

        switch n.style {
        case .pill:
            let hPad: CGFloat = 12, vPad: CGFloat = 5
            let avail = max(1, width - BubbleMetrics.rowMargin * 2 - hPad * 2)
            // ⛔ ONE LAYOUT FOR THE WORDS AND THEIR GREYS — owner 2026-10-23, build 1014, the "no
            // longer end-to-end encrypted" notice: the first line's words hung out of its grey at
            // both ends. The per-line greys took their tops and bottoms from a bare TextKit layout,
            // while a UILabel drew the words with its own line heights, centred in a frame sized by
            // a third measurement (`boundingRect`). They disagreed by a few points, so the first
            // line was drawn lower than its grey: its lower half sat where only the narrower second
            // line's grey is, and both ends of the line showed bare. The breaks could disagree the
            // same way (the label wraps with UIKit's standard strategy, the layout manager without
            // it). Now the breaks TextKit chose are written into the string, every line is pinned
            // to one fixed height, and the greys are cut on those same lines.
            var drawn: NSAttributedString = attr
            var lineCount = 1
            if let broken = Self.noticeWithLineBreaks(attr, wrapWidth: avail) {
                drawn = broken.text
                lineCount = broken.lines
            }
            let lineH = ceil(BubbleMetrics.noticeFont.lineHeight)
            let multiLine = lineCount > 1
            let measured = BubbleText.size(drawn, width: avail)
            let size = multiLine ? CGSize(width: measured.width, height: lineH * CGFloat(lineCount)) : measured
            let capsuleW = size.width + hPad * 2
            let capsuleH = size.height + vPad * 2
            let rect = CGRect(x: (width - capsuleW) / 2, y: 0, width: capsuleW, height: capsuleH)
            // Centred text in a centred frame draws the same wherever the frame's edges are, so a
            // multi-line label gets the whole available width: a fraction of a point between how
            // TextKit and the label measure a line can then never push a word onto a new line.
            let textRect = multiLine
                ? CGRect(x: ((capsuleW - avail) / 2).rounded(), y: vPad, width: avail, height: size.height)
                : CGRect(x: hPad, y: vPad, width: size.width, height: size.height)
            var plan = NoticePlan(capsule: rect,
                                  text: textRect,
                                  attr: drawn, style: .pill,
                                  onWallpaper: n.onWallpaper, wallpaperBlur: n.wallpaperBlur)
            plan.bare = plain
            plan.buttons = noticeButtons(n.actions, under: rect, rowWidth: width)
            // ⛔ ONE BACKGROUND PER LINE — owner 2026-10-17, the reference app's service message: a
            // two-line notice drew one box around both lines, wide line and short line alike. Each
            // line now gets its own grey hugging its own width. A single line keeps the capsule.
            let single = BubbleMetrics.noticeFont.lineHeight + vPad * 2
            if multiLine {
                // Widths from each line's ink; tops and bottoms from the fixed line height the
                // label draws with, so a grey and its words share their edges exactly.
                var rows = noticeLineRows(drawn, wrapWidth: avail, hPad: hPad, vPad: vPad,
                                          capsule: rect.size, radius: (single / 2).rounded())
                if rows.count == lineCount {
                    for i in rows.indices {
                        let top = i == 0 ? 0 : vPad + lineH * CGFloat(i)
                        let bottom = i == rows.count - 1 ? capsuleH : vPad + lineH * CGFloat(i + 1)
                        rows[i].origin.y = top
                        rows[i].size.height = bottom - top
                    }
                    plan.lineRows = rows
                    let minH = rows.map(\.height).min() ?? single
                    plan.lineRadius = min((single / 2).rounded(), (minH / 2).rounded(.down))
                }
            }
            return plan
        case .storyCard:
            // ⛔ THE STORY MENTION CARD (owner 2026-10-16, the reference app's picture): the story in
            // a ring at the top, the line under it, View Story inside the card at the bottom.
            let cardW = min(236, width - BubbleMetrics.rowMargin * 2), pad: CGFloat = 16
            // ⛔ THE APP'S OWN STORY CARD, NOT A RINGED CIRCLE — owner 2026-10-16: "my story is not a
            // circle, use my card design, no ring". The Stories list's card (`StoryListRow`: 66x94,
            // continuous corner 14), scaled to 100 wide with the same proportions and corner.
            let imgW: CGFloat = 100
            let imgH: CGFloat = (imgW * 94 / 66).rounded()
            let image = CGRect(x: (cardW - imgW) / 2, y: pad, width: imgW, height: imgH)
            let textW = cardW - pad * 2
            let size = BubbleText.size(attr, width: textW)
            let textY = image.maxY + 12
            let text = CGRect(x: (cardW - size.width) / 2, y: textY, width: size.width, height: size.height)
            let buttonH: CGFloat = 38, buttonW = min(textW, 164)
            let buttonY = text.maxY + 14
            let cardH = buttonY + buttonH + pad
            let rect = CGRect(x: (width - cardW) / 2, y: 0, width: cardW, height: cardH)
            var plan = NoticePlan(capsule: rect, text: text, attr: attr, style: .storyCard,
                                  onWallpaper: n.onWallpaper, wallpaperBlur: n.wallpaperBlur)
            plan.image = image
            plan.ring = nil
            plan.storyThumbUrl = n.storyThumbUrl
            plan.flightKey = n.flightKey
            if let a = n.actions.first {
                let battr = NSAttributedString(string: a.title, attributes: [
                    .font: UIFont.systemFont(ofSize: 16, weight: .semibold), .foregroundColor: UIColor.label])
                let bs = BubbleText.size(battr, width: buttonW - 16)
                plan.buttons = [NoticeButtonPlan(
                    id: a.id,
                    rect: CGRect(x: rect.minX + (cardW - buttonW) / 2, y: buttonY, width: buttonW, height: buttonH),
                    text: CGRect(x: (buttonW - bs.width) / 2, y: (buttonH - bs.height) / 2,
                                 width: bs.width, height: bs.height),
                    attr: battr)]
            }
            return plan
        case .unsupported:
            let hPad: CGFloat = 14, vPad: CGFloat = 10
            let boxMax: CGFloat = 300
            let avail = min(boxMax, width - BubbleMetrics.rowMargin * 2) - hPad * 2
            let size = BubbleText.size(attr, width: max(1, avail - 23))   // the leading glyph + gap
            let boxW = min(boxMax, size.width + 23 + hPad * 2)
            let boxH = size.height + vPad * 2
            let rect = CGRect(x: (width - boxW) / 2, y: 0, width: boxW, height: boxH)
            return NoticePlan(capsule: rect,
                              text: CGRect(x: hPad + 23, y: vPad, width: size.width, height: size.height),
                              attr: attr, style: .unsupported,
                              onWallpaper: n.onWallpaper, wallpaperBlur: n.wallpaperBlur)
        }
    }

    /// The notice with a hard break at every place TextKit wraps it at `wrapWidth`, each line's
    /// trailing blanks dropped, and every line pinned to the notice font's line height, centred.
    /// Nil when it fits on one line. The breaks are U+2028 LINE SEPARATOR, so the lines stay one
    /// paragraph; a "\n" already in the text is kept where it was.
    private static func noticeWithLineBreaks(_ attr: NSAttributedString,
                                             wrapWidth: CGFloat) -> (text: NSAttributedString, lines: Int)? {
        guard attr.length > 0 else { return nil }
        let storage = NSTextStorage(attributedString: attr)
        let lm = NSLayoutManager()
        storage.addLayoutManager(lm)
        let tc = NSTextContainer(size: CGSize(width: max(1, wrapWidth), height: .greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        lm.addTextContainer(tc)
        lm.ensureLayout(for: tc)
        var ranges: [NSRange] = []
        lm.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: lm.numberOfGlyphs)) {
            _, _, _, glyphs, _ in
            ranges.append(lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil))
        }
        guard ranges.count > 1 else { return nil }
        let text = attr.string as NSString
        let out = NSMutableAttributedString()
        for (i, r) in ranges.enumerated() {
            var line = r
            var endsInNewline = false
            while line.length > 0,
                  let u = UnicodeScalar(text.character(at: line.location + line.length - 1)),
                  CharacterSet.whitespacesAndNewlines.contains(u) {
                if CharacterSet.newlines.contains(u) { endsInNewline = true }
                line.length -= 1
            }
            out.append(attr.attributedSubstring(from: line))
            guard i < ranges.count - 1 else { break }
            // The break wears the attributes of the line it ends, so its line box keeps the
            // notice's font.
            let at = max(0, min(attr.length - 1, r.location))
            out.append(NSAttributedString(string: endsInNewline ? "\n" : "\u{2028}",
                                          attributes: attr.attributes(at: at, effectiveRange: nil)))
        }
        let lineH = ceil(BubbleMetrics.noticeFont.lineHeight)
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.minimumLineHeight = lineH
        para.maximumLineHeight = lineH
        out.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: out.length))
        return (out, ranges.count)
    }

    /// Each laid-out line of a pill notice as its own background row, centred, in capsule
    /// coordinates (owner 2026-10-17). The first row starts at the capsule's top and the last ends
    /// at its bottom, so the stack covers exactly what the capsule did. Under two lines: empty.
    private static func noticeLineRows(_ attr: NSAttributedString, wrapWidth: CGFloat,
                                       hPad: CGFloat, vPad: CGFloat,
                                       capsule: CGSize, radius: CGFloat) -> [CGRect] {
        guard attr.length > 0 else { return [] }
        let storage = NSTextStorage(attributedString: attr)
        let lm = NSLayoutManager()
        storage.addLayoutManager(lm)
        let tc = NSTextContainer(size: CGSize(width: max(1, wrapWidth), height: .greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        lm.addTextContainer(tc)
        lm.ensureLayout(for: tc)

        // The ink width of each line, without the space or newline it ends on: a centred label
        // centres the words, not the trailing blank, so the grey must not reach for it either.
        let text = storage.string as NSString
        var lines: [(width: CGFloat, top: CGFloat, bottom: CGFloat)] = []
        lm.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: lm.numberOfGlyphs)) {
            rect, _, _, glyphs, _ in
            var chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            while chars.length > 0,
                  let u = UnicodeScalar(text.character(at: chars.location + chars.length - 1)),
                  CharacterSet.whitespacesAndNewlines.contains(u) {
                chars.length -= 1
            }
            var w: CGFloat = 0
            if chars.length > 0 {
                let g = lm.glyphRange(forCharacterRange: chars, actualCharacterRange: nil)
                w = ceil(lm.boundingRect(forGlyphRange: g, in: tc).width)
            }
            lines.append((w, rect.minY, rect.maxY))
        }
        // A blank line (two newlines) has no ink: it borrows the wider neighbour's width below.
        guard lines.count > 1 else { return [] }

        var widths = lines.map { min(capsule.width, $0.width + hPad * 2) }
        for i in widths.indices where lines[i].width == 0 {
            let prev = i > 0 ? widths[i - 1] : 0
            let next = i + 1 < widths.count ? widths[i + 1] : 0
            widths[i] = max(prev, next)
        }
        // Two lines within a few points of each other read as one edge with a dent in it; the
        // reference app squares them up to the wider one. Repeated until nothing moves.
        var changed = true
        while changed {
            changed = false
            for i in 0..<(widths.count - 1) where widths[i] != widths[i + 1]
                && abs(widths[i] - widths[i + 1]) / 2 < radius / 2 {
                let w = max(widths[i], widths[i + 1])
                widths[i] = w; widths[i + 1] = w
                changed = true
            }
        }

        var rows: [CGRect] = []
        for i in lines.indices {
            let top = i == 0 ? 0 : min(capsule.height, (vPad + lines[i].top).rounded())
            let bottom = i == lines.count - 1 ? capsule.height
                                              : min(capsule.height, (vPad + lines[i].bottom).rounded())
            let w = widths[i].rounded()
            rows.append(CGRect(x: ((capsule.width - w) / 2).rounded(), y: top,
                               width: w, height: max(0, bottom - top)))
        }
        return rows
    }

    /// Bolds the first occurrence of `name` (the story mention lines).
    private static func boldName(_ name: String?, in attr: NSMutableAttributedString, size: CGFloat) {
        guard let name, !name.isEmpty else { return }
        let r = (attr.string as NSString).range(of: name)
        guard r.location != NSNotFound else { return }
        attr.addAttribute(.font, value: UIFont.systemFont(ofSize: size, weight: .semibold), range: r)
    }

    /// A row of equal pill buttons centred under a notice: at least as wide as the notice, never
    /// narrower than 240 for two of them, 8pt apart, in the notice's own font and pill shape.
    private static func noticeButtons(_ actions: [NoticeAction], under pill: CGRect,
                                      rowWidth: CGFloat) -> [NoticeButtonPlan] {
        guard !actions.isEmpty else { return [] }
        let gap: CGFloat = 8, height: CGFloat = 34
        let font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        let maxW = rowWidth - BubbleMetrics.rowMargin * 2
        let total = min(maxW, max(pill.width, 120 * CGFloat(actions.count) + gap * CGFloat(actions.count - 1)))
        let each = (total - gap * CGFloat(actions.count - 1)) / CGFloat(actions.count)
        var x = (rowWidth - total) / 2
        let y = pill.maxY + 6
        return actions.map { a in
            let attr = NSAttributedString(string: a.title, attributes: [
                .font: font, .foregroundColor: UIColor.label])
            let s = BubbleText.size(attr, width: each - 16)
            let plan = NoticeButtonPlan(id: a.id, rect: CGRect(x: x, y: y, width: each, height: height),
                                        text: CGRect(x: (each - s.width) / 2, y: (height - s.height) / 2,
                                                     width: s.width, height: s.height),
                                        attr: attr)
            x += each + gap
            return plan
        }
    }

    private static func unreadDivider(width: CGFloat, plain: Bool = false) -> DividerPlan {
        let attr = NSAttributedString(string: "Unread Messages", attributes: [
            .font: plain ? UIFont.systemFont(ofSize: PlainMetrics.unreadFontSize) : BubbleMetrics.noticeFont,
            .foregroundColor: plain ? UIColor.secondaryLabel : BubblePalette.accent])
        let size = BubbleText.size(attr, width: plain ? .greatestFiniteMagnitude : width)
        if plain {
            let trail = PlainMetrics.chevronTrail
            let gap = PlainMetrics.unreadGap
            let labelWidth = min(size.width, max(0, width))
            let x = (width - labelWidth) / 2
            let y = (PlainMetrics.unreadHeight - size.height) / 2
            let top = (PlainMetrics.unreadHeight - trail.height) / 2
            let decorated = x >= gap + trail.width
            return DividerPlan(
                leftLine: decorated ? CGRect(x: x - gap - trail.width, y: top, width: trail.width, height: trail.height) : .zero,
                label: CGRect(x: x, y: y, width: labelWidth, height: size.height),
                rightLine: decorated ? CGRect(x: x + labelWidth + gap, y: top, width: trail.width, height: trail.height) : .zero,
                attr: attr, chevrons: true)
        }
        let inset = BubbleMetrics.rowMargin
        let gap: CGFloat = 8
        let lineW = max(0, (width - inset * 2 - size.width - gap * 2) / 2)
        let midY = size.height / 2
        return DividerPlan(
            leftLine: CGRect(x: inset, y: midY, width: lineW, height: 1),
            label: CGRect(x: inset + lineW + gap, y: 0, width: size.width, height: size.height),
            rightLine: CGRect(x: inset + lineW + gap + size.width + gap, y: midY, width: lineW, height: 1),
            attr: attr)
    }

    // ── The call row ──
    //
    // The width is not a number: `max(titleWidth, labelsWidth) + disc + insets`, with a floor. A
    // fixed width leaves a stretch of empty bubble to the right of a short label, which is exactly
    // what reads as "long".

    private static func call(_ c: CallRow, originX: CGFloat, availableWidth: CGFloat,
                             rowWidth: CGFloat) -> CallPlan {
        let strong = c.mine && !c.plain   // the white ink is for the strong bubble only (2026-12-25)
        let titleFont = UIFont.systemFont(ofSize: 16, weight: c.plain ? .medium : .semibold)
        let statusAttr = NSAttributedString(string: c.status, attributes: [
            .font: titleFont,
            // A Focus-silenced call is grey, as the reference draws it.
            .foregroundColor: strong ? UIColor.white : (c.silenced ? UIColor.secondaryLabel : UIColor.label)])
        let detailAttr = NSAttributedString(string: c.cardDetail ?? c.detail, attributes: [
            .font: UIFont.systemFont(ofSize: 13),
            .foregroundColor: strong ? UIColor.white.withAlphaComponent(0.75) : UIColor.secondaryLabel])

        let discSize: CGFloat = 34
        let hPad: CGFloat = 14, gap: CGFloat = 11
        let statusW = BubbleText.size(statusAttr, width: .greatestFiniteMagnitude).width
        let detailW = BubbleText.size(detailAttr, width: .greatestFiniteMagnitude).width
        let textW = max(122, max(statusW, detailW))           // 122 + 28 padding = 150 at its narrowest
        let ceiling = c.plain ? availableWidth : min(availableWidth, rowWidth * 0.7)
        let bubbleW = min(ceiling, hPad * 2 + discSize + gap + textW)
        let singleLine = c.plain && detailAttr.length == 0
        let bubbleH: CGFloat = singleLine ? 48 : 60
        let x = c.mine ? (originX + availableWidth - bubbleW) : originX

        let disc = CGRect(x: c.plain ? bubbleW - discSize - 8 : hPad, y: (bubbleH - discSize) / 2, width: discSize, height: discSize)
        let textX = c.plain ? hPad : hPad + discSize + gap
        let textW2 = max(1, bubbleW - hPad * 2 - discSize - gap)
        let statusH = ceil(titleFont.lineHeight)
        let detailH = ceil(UIFont.systemFont(ofSize: 13).lineHeight)
        let stackH = singleLine ? statusH : statusH + 2 + detailH
        let top = (bubbleH - stackH) / 2

        let iconColor: UIColor = c.silenced ? .secondaryLabel
            : c.missedIncoming ? .systemRed : (strong ? .white : BubblePalette.accent)
        let discColor: UIColor = strong ? UIColor.white.withAlphaComponent(0.22)
            : c.silenced ? UIColor.secondaryLabel.withAlphaComponent(0.14)
            : (c.missedIncoming ? UIColor.systemRed.withAlphaComponent(0.14)
                                : BubblePalette.accent.withAlphaComponent(0.14))

        return CallPlan(
            plain: c.plain, bubble: CGRect(x: x, y: 0, width: bubbleW, height: bubbleH),
            disc: disc,
            status: CGRect(x: textX, y: top, width: textW2, height: statusH),
            detail: CGRect(x: textX, y: top + statusH + 2, width: textW2, height: detailH),
            statusAttr: statusAttr, detailAttr: detailAttr, symbol: c.symbol,
            iconColor: iconColor, discColor: discColor, fill: c.fill, rim: c.rim)
    }
}

extension BubblePlan {
    /// Shift every rect that lives in ROW coordinates down by `dy`. Rects inside the bubble (text,
    /// meta, quote) are in bubble coordinates and must not move.
    mutating func offsetVertically(by dy: CGFloat) {
        guard dy != 0 else { return }
        bubble.origin.y += dy
        plainColumn?.origin.y += dy
        avatar?.origin.y += dy
        senderName?.origin.y += dy
        verifiedMark?.origin.y += dy
        // owner 2026-10-25: the tag chip was missing here, so under the unread line or a date pill
        // it stayed at the row's top, over the divider, while the name it sits beside moved down.
        roleChip?.origin.y += dy
        plainReply?.frame.origin.y += dy
        forwarded?.origin.y += dy
        forwardedIcon?.origin.y += dy
        failBadge?.origin.y += dy
        for i in reactions.indices { reactions[i].origin.y += dy }
        // ⛔ THE STORY CARD IS IN ROW COORDINATES TOO, and it was missing here — owner 2026-10-13,
        // "a big gap between the reply and its story preview, sometimes". A story reply that was the
        // first message of a day (or under the unread line) had its bubble moved down by the date
        // pill while the card stayed at the top of the row, drawn over the pill: the pill sat beside
        // the caption and the bubble sat a pill-height below the card.
        storyReplyPlan?.caption.origin.y += dy
        storyReplyPlan?.bar?.origin.y += dy
        storyReplyPlan?.thumb?.origin.y += dy
        storyReplyPlan?.unavailable?.origin.y += dy
    }
}

// MARK: - The chat's quote parts, measured for News rows (2026-12-03)

extension MessageRowLayout {
    /// The chat's reply quote box (accent bar, name, one or two lines, thumbnail) at most `maxWidth`
    /// wide, with its inner rects (`BubbleQuoteView` takes them).
    static func newsQuoteStrip(_ q: QuoteChrome, textColor: UIColor, maxWidth: CGFloat) -> (CGSize, QuoteInnerPlan) {
        quoteSize(q, textColor: textColor, maxWidth: maxWidth)
    }
}
