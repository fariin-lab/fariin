import SwiftUI   // Theme hands back SwiftUI Colors; this file is the one place that converts them
import UIKit

// ===== The message list's UIKit vocabulary =====
//
// Every number, colour and shape a row draws lives here, so a text bubble and a call row cannot
// drift apart. Phase 1 of the full UIKit migration: the list container was already UIKit, but each
// row was a SwiftUI view hosted in a cell, with its own layout/animation/render lifecycle running
// DURING scroll. That mixture is what made the list feel fragmented.
//
// ⚠️ ONE RULE GOVERNS THIS WHOLE DIRECTORY: measurement and rendering come from the SAME function.
// `MessageRowLayout.plan` returns every rect in the row; the height is that plan's height and the
// layout is that plan's rects. There is no second code path that could measure a row at one size
// and draw it at another — which is the bug family the SwiftUI sizer kept producing.

enum BubbleMetrics {
    /// ThreadView adds `.padding(.horizontal, 12)` to every row; the UIKit rows own that inset now.
    static let rowMargin: CGFloat = 12
    static let hPad: CGFloat = 15          // bubble text inset, horizontal
    static let vPad: CGFloat = 10          // bubble text inset, vertical
    static let bigCorner: CGFloat = 18
    static let smallCorner: CGFloat = 6        // the interior corner of a fused cluster
    static let metaGap: CGFloat = 8            // gap above a timestamp on its own row
    /// Between the last word and a timestamp sharing its line: the reference app's `leftInset`
    /// for an in-bubble footer.
    static let metaInlineGap: CGFloat = 5
    static let maxWidthFraction: CGFloat = 0.72
    /// A group sender's photo: 34 pt, the reference app's own size (its avatarHeaderSize(), owner
    /// 2026-10-28: "use exactly their size"; was 28).
    static let avatarSize: CGFloat = 34
    static let avatarGap: CGFloat = 6
    static let senderNameGap: CGFloat = 3      // VStack spacing above the bubble
    /// The verified mark beside a sender's name (owner 2026-10-23: 11pt "looks small"): the name's
    /// own height, so mark and name read as one line.
    static let verifiedSide: CGFloat = 15
    /// ⛔ THE GROUP SENDER'S NAME IS INSIDE THE FIRST BUBBLE OF A RUN — owner 2026-10-18, with a
    /// screenshot of "kream" sitting above the bubble: "make it like the reference apps". Their
    /// numbers, read from source (see `MessageRowLayout.nameInBubble`):
    /// - 7pt from the bubble's top to the name (ChatMessageBubbleItemNode.swift:2757-2758)
    /// - the header is name + 8 + badge wide, so the bubble grows to fit it (:2913, :2919)
    /// - 2pt from the name to the forwarded line under it (:2960)
    /// - 1pt from the name to the words, 5pt to a quote or a picture (the second reference app,
    ///   CVComponentMessage.swift:1342-1355 and 1383-1385)
    static let nameTop: CGFloat = 7
    static let nameSlack: CGFloat = 8
    static let nameForwardGap: CGFloat = 2
    static let nameToText: CGFloat = 1
    static let nameToBlock: CGFloat = 5
    /// owner 2026-11-10 "Forwarded from" block: 3pt between its two lines, a 20pt photo, 6pt to the
    /// title, a 14pt chevron, and 2pt of air under it (Android pads the block 2dp) so the photo
    /// does not sit on the words.
    static let fwdLineGap: CGFloat = 3
    static let fwdPhoto: CGFloat = 20
    static let fwdPhotoGap: CGFloat = 6
    /// 0: no arrow after the name (owner 2026-12-01, the reference app's plain block; the whole
    /// bubble opens the source now, so the arrow pointed at nothing special).
    static let fwdChevron: CGFloat = 0
    static let fwdBottomPad: CGFloat = 2
    /// owner 2026-10-18 ROLE: the chip after the name. The second reference app draws the member
    /// label as a capsule in the name's colour right after the name (CVComponentSenderName.swift:
    /// 95-112); these are our own sizes for it. Under `roleMinWidth` of room it is left out.
    static let roleGap: CGFloat = 6
    static let roleHPad: CGFloat = 6
    static let roleVPad: CGFloat = 1.5
    static let roleMinWidth: CGFloat = 30
    static let reactionOverhang: CGFloat = 13  // how far the badge hangs below the bubble
    /// The reactor's face inside a reaction pill. Sized off the emoji beside it rather than picked:
    /// a circle much larger turns the pill into a row of avatars, and much smaller reads as a dot.
    /// See `MessageRowLayout.decorations`.
    static let reactionFace: CGFloat = 24   // theirs, 2026-09-27 (was 18)
    /// ⛔ A PILL WITH A FACE HAS ITS OWN SPACING — owner, 2026-09-27, ringed: the heart sat well in
    /// from the left, the avatar touched the right end, and the gap between them was wide. It was the
    /// emoji's 11pt insets on BOTH sides plus 4, with the face squeezed into the last 3pt. Now: 10 to
    /// the emoji (where it already sat), 6 between emoji and face, 6 after the face.
    static let reactionFaceLead: CGFloat = 10
    static let reactionFaceGap: CGFloat = 6
    static let reactionFaceTrail: CGFloat = 6
    /// The smaller pill that sits on a picture's bottom-left edge (owner, 2026-09-27, "small").
    static let reactionChipHeightSmall: CGFloat = 26
    static let reactionFaceSmall: CGFloat = 20
    static let reactionFaceLeadSmall: CGFloat = 8
    static let reactionFaceGapSmall: CGFloat = 4
    static let reactionFaceTrailSmall: CGFloat = 3
    static let reactionEmojiFontSmall: CGFloat = 15
    /// How far each face after the first slides under the one before it, when two or three people
    /// used the same emoji (owner, 2026-10-03, the reference pill: two faces, overlapping by about a
    /// third).
    static let reactionFaceOverlap: CGFloat = 8
    static let reactionFaceOverlapSmall: CGFloat = 7
    /// The width of `n` overlapped faces.
    static func reactionFaceStack(_ n: Int, small: Bool) -> CGFloat {
        guard n > 0 else { return 0 }
        let d = small ? reactionFaceSmall : reactionFace
        let o = small ? reactionFaceOverlapSmall : reactionFaceOverlap
        return d + CGFloat(n - 1) * (d - o)
    }
    /// ⛔ THE PILL'S OWN GEOMETRY, READ OFF THE REFERENCE APP'S SOURCE — owner, 2026-09-23: "go read
    /// [the reference] react badge then make it like it, size and color".
    ///
    /// Their `ReactionButtonListComponent` lays every chip out from four numbers, and ours had
    /// arrived at three of them by eye: a FIXED 30pt height (ours derived one from the text, landing
    /// near 24), 11pt of inset on each side (ours had 6), a 20×20 box for the emoji (ours drew 14pt
    /// type) and 2pt between chips (ours had 4). The pill reading small and tight is all four of
    /// those at once, which is why it could not be nudged into shape.
    ///
    /// ⚠️ THE HEIGHT IS FIXED, NOT MEASURED, and that is the point of it. A pill whose height comes
    /// from its own contents is a different height on an emoji-only chip than on one carrying a
    /// count, and a row of pills that disagree is exactly the ragged edge he ringed.
    static let reactionChipHeight: CGFloat = 30
    /// Each side. Their `sideInsets`.
    static let reactionChipInset: CGFloat = 11
    /// Between two pills. Their `spacing`.
    static let reactionChipGap: CGFloat = 6   // theirs, 2026-09-27 (was 2)
    /// The emoji's box. Theirs is a 20×20 image; ours is type, and 17pt renders to almost exactly
    /// 20 points tall, so the glyph fills the same square rather than floating in it.
    static let reactionEmojiFont: CGFloat = 17
    /// The failed-send badge outside the bubble, and its gap from it. The reference app's own
    /// numbers: a 24pt box and `messageStackSpacing` = 8.
    static let failBadge: CGFloat = 24
    static let failBadgeGap: CGFloat = 8
    static let hairline: CGFloat = 1 / UIScreen.main.scale
    /// The bubble RIM only — dividers keep `hairline` above. See `Theme.bubbleRimWidth`.
    static let rimWidth: CGFloat = Theme.bubbleRimWidth

    // ⛔ THE CHAT'S TEXT FOLLOWS THE PHONE'S TEXT SIZE, capped. Every size below is the size at the
    // default setting, exactly as it was before; Larger Text scales them with the body style, up to
    // `accessibilityMedium` and never past 1.5x, so a bubble cannot outgrow the screen. The list sets
    // `contentSizeCategory` from its trait collection (see MessageListController), the fonts are
    // rebuilt once on a change, and RowPlanStore keys its plans on the same value.
    static var contentSizeCategory: UIContentSizeCategory = .large {
        didSet { if contentSizeCategory != oldValue { fonts = ChatFonts(contentSizeCategory) } }
    }
    private static var fonts = ChatFonts(.large)

    private struct ChatFonts {
        let body, meta, metaItalic, senderName, forwarded, quoteName, quoteText, notice, role: UIFont
        let fwdFrom, fwdTitle: UIFont
        init(_ category: UIContentSizeCategory) {
            var c: UIContentSizeCategory = category == .unspecified ? .large : category
            if c > .accessibilityMedium { c = .accessibilityMedium }
            let traits = UITraitCollection(preferredContentSizeCategory: c)
            let metrics = UIFontMetrics(forTextStyle: .body)
            func s(_ base: CGFloat) -> CGFloat {
                min(base * 1.5, metrics.scaledValue(for: base, compatibleWith: traits))
            }
            body = UIFont.systemFont(ofSize: s(17))
            // ⛔ 11pt — owner, 2026-09-26, "my timestamp looks small". The reference app's date font
            // is floor(chat font × 11/17): 11 at its default 17, which is our body size.
            meta = UIFont.systemFont(ofSize: s(11))
            metaItalic = UIFont.italicSystemFont(ofSize: s(11))
            // owner 2026-10-18: the name moved INSIDE the bubble, at the reference app's size:
            // semibold floor(chat font x 14/17) = 14 at our 17 (ChatMessageBubbleItemNode.swift:1629-1630).
            senderName = UIFont.systemFont(ofSize: s(14), weight: .semibold)
            forwarded = UIFont.italicSystemFont(ofSize: s(11))
            quoteName = UIFont.systemFont(ofSize: s(12), weight: .semibold)
            quoteText = UIFont.systemFont(ofSize: s(12))
            notice = UIFont.systemFont(ofSize: s(12), weight: .semibold)   // .caption.weight(.semibold)
            role = UIFont.systemFont(ofSize: s(11), weight: .medium)       // owner 2026-10-18, the Role chip
            // owner 2026-11-10: the two-line "Forwarded from" block, the same sizes Android draws.
            fwdFrom = UIFont.systemFont(ofSize: s(12))
            fwdTitle = UIFont.systemFont(ofSize: s(14), weight: .semibold)
        }
    }

    static var bodyFont: UIFont { fonts.body }
    static var metaFont: UIFont { fonts.meta }
    static var metaItalicFont: UIFont { fonts.metaItalic }
    static var senderNameFont: UIFont { fonts.senderName }
    static var forwardedFont: UIFont { fonts.forwarded }
    static var quoteNameFont: UIFont { fonts.quoteName }
    static var quoteTextFont: UIFont { fonts.quoteText }
    static var noticeFont: UIFont { fonts.notice }
    static var roleFont: UIFont { fonts.role }
    static var fwdFromFont: UIFont { fonts.fwdFrom }
    static var fwdTitleFont: UIFont { fonts.fwdTitle }

    /// The width a row is laid out at. Never `UIScreen` inside a cell: on an iPad in Stage Manager
    /// the list is narrower than the screen, and the sizer and the cell must be handed one number.
    static func maxBubbleWidth(in rowWidth: CGFloat) -> CGFloat {
        max(1, rowWidth * maxWidthFraction)
    }
}

enum BubblePalette {
    static func hex(_ v: UInt32) -> UIColor {
        UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
    /// Theme.defaultBubble — the sent bubble when the chat has no custom colour.
    static let myFill = UIColor { $0.userInterfaceStyle == .dark ? hex(0x0A84FF) : hex(0x007AFF) }
    /// Theme.received — the flat incoming surface with no wallpaper behind it.
    static let receivedFill = UIColor { $0.userInterfaceStyle == .dark ? hex(0x26262B) : hex(0xF2F2F2) }
    /// Theme.bg — the page background, used by the Reduce Transparency surface.
    static let background = UIColor { $0.userInterfaceStyle == .dark ? hex(0x121214) : hex(0xFFFFFF) }
    static let myText = UIColor.white
    static let receivedText = UIColor { $0.userInterfaceStyle == .dark ? .white : .black }
    static let myMeta = UIColor.white.withAlphaComponent(0.7)
    static let receivedMeta = UIColor.secondaryLabel
    /// The footer when it floats on a dark capsule over a photo or a gif. NOT direction-based: that
    /// capsule is `black at 0.35` in both themes, so the only thing behind the text is dark and the
    /// text must be light whoever sent the message. See `MessageRowLayout`'s floating-meta branch.
    static let metaOnMedia = UIColor.white.withAlphaComponent(0.95)

    /// Stable per-sender colour for a group name label — the same arithmetic the SwiftUI bubble
    /// used (sum of unicode scalars into a fixed palette), so a name does not change colour when
    /// its row changes render path.
    static let senderPalette: [UIColor] = [.systemBlue, .systemPurple, .systemPink, .systemOrange,
                                           .systemGreen, .systemTeal, .systemIndigo, .systemRed]
    static func senderColor(_ uid: String) -> UIColor {
        let sum = uid.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        return senderPalette[sum % senderPalette.count]
    }

    static func rim(_ dark: Bool) -> UIColor { UIColor(Theme.bubbleRim(dark)) }
    /// The hairline round this fill: a card in a plain chat is the page's own colour and lives by its
    /// outline (2026-12-25); anything else wears the wallpaper rim.
    static func rim(_ dark: Bool, over fill: BubbleFill) -> UIColor {
        fill == .solid(PlainMetrics.page(dark: dark))
            ? PlainMetrics.cardStroke.resolvedColor(with: UITraitCollection(userInterfaceStyle: dark ? .dark : .light))
            : rim(dark)
    }

    /// ⚠️ THE APP'S ACCENT IS `.primary`, WHICH IS WHITE AT NIGHT — and `UIColor.tintColor` is NOT
    /// the same thing. KulanApp sets `.tint(.primary)`, a SwiftUI value that never reaches a UIKit
    /// view's `tintColor`; a UIKit row asking for `.tintColor` would get the window's default blue
    /// and every reaction count, mention and divider in the chat would change colour on the day it
    /// moved to this path. `.primary` is `UIColor.label`, so that is what the SwiftUI rows were
    /// actually drawing and that is what these draw.
    static let accent = UIColor.label
    /// The failed-send badge. The reference app's `ows_accentRed`, 0xF44336 — a warmer red than
    /// `.systemRed`, and the one their (!) is drawn in.
    static let failRed = UIColor(red: 0xF4 / 255, green: 0x43 / 255, blue: 0x36 / 255, alpha: 1)
}

/// What paints behind a bubble. Resolved by ThreadView (which owns the wallpaper and the chat
/// colour) and carried in the model, so a cell never reaches into app state to decide its own look.
enum BubbleFill: Equatable {
    case solid(UInt)                 // RGB hex — a chat colour or the default blue
    case gradient([UInt])            // 2+ stops, top → bottom (2026-09-27; was topLeading → bottomTrailing)
    /// A Fariin Plus bubble style (owner 2026-11-19, `PlusBubbles`): the whole run inside EACH
    /// bubble, top-leading to bottom-trailing, as the approved preview draws it. Unlike `.gradient`
    /// it does not belong to the screen, so it is set once when the row is configured and is never
    /// re-cut on a scroll tick (not in `liveGradients`): no per-frame work.
    case diagonal([UInt])
    case received                    // the flat incoming grey
    /// The page background. `Theme.receivedSurface` returns THIS, not the incoming grey, when
    /// Reduce Transparency is on over a wallpaper — collapsing the two flats into one was a real
    /// difference for anyone with that setting turned on.
    case background
    case wallpaperSlice(WallpaperBlurState)   // ⚠️ nothing builds this any more — see `.material`
    /// INCOMING ON A WALLPAPER: the system's own blur, `UIBlurEffect(Theme.receivedBlurStyle)`.
    ///
    /// Owner, 2026-09-02. This case existed before and meant "we wanted a blur and could not make
    /// one, so paint the flat grey" — the honest fallback for a wallpaper that failed to render.
    /// It is the real surface now, and `.wallpaperSlice` is the one nothing builds.
    ///
    /// ⚠️ Carries no associated value ON PURPOSE, which is what makes it cheap here. The slice had
    /// to carry a `WallpaperBlurState` because every bubble showed a different part of one picture
    /// and had to be told which part; a live blur samples whatever is behind it, so the row model
    /// no longer has to know anything about the wallpaper except that there is one.
    case material
    /// A borderless bubble. The reference app's own `isBubbleTransparent`: the bubble VIEW stays and
    /// only the fill is dropped, so the text insets and the footer position are unchanged. Used by
    /// jumbomoji, which is why an emoji message lines up with an ordinary one exactly.
    case clear

    /// Does this bubble wear a blurred picture of the wallpaper — EITHER recipe? True for the
    /// hand-built slice and for the system material alike.
    ///
    /// ⛔ Owner, 2026-09-02, the SAME screenshot twice in one day: "play button inside the voice
    /// bubble now is only fixed color, make it using blur of the bubble". The first fix keyed the
    /// voice disc off `== .material`, which was true that morning and became false the moment he
    /// restored the slice — so his own restore silently switched the disc back to a flat colour and
    /// the report came straight back. The disc's question was never "is this a material"; it is
    /// "is there a blurred wallpaper under me that a second blur would read as a lighter patch of".
    /// Both surfaces answer yes, and whichever way that family flips next, this stays true.
    var isWallpaperBlur: Bool {
        if case .wallpaperSlice = self { return true }
        if case .material = self { return true }
        return false
    }

    /// A representative colour, for the places that need one number. Never used to paint a gradient.
    var representative: UIColor {
        switch self {
        case .solid(let v): return BubblePalette.hex(UInt32(truncatingIfNeeded: v))
        case .gradient(let v), .diagonal(let v): return BubblePalette.hex(UInt32(truncatingIfNeeded: v.first ?? 0))
        case .received, .wallpaperSlice, .material: return BubblePalette.receivedFill
        case .background: return BubblePalette.background
        case .clear: return .clear
        }
    }
}

// ===== Geometry =====

struct BubbleRadii: Equatable {
    var topLeading: CGFloat
    var topTrailing: CGFloat
    var bottomLeading: CGFloat
    var bottomTrailing: CGFloat

    static func uniform(_ r: CGFloat) -> BubbleRadii {
        BubbleRadii(topLeading: r, topTrailing: r, bottomLeading: r, bottomTrailing: r)
    }

    /// The fused-cluster shape: full 18pt outer corners, and the interior corner on the sending
    /// side shrinks to 6 so a same-sender run reads as one block.
    static func cluster(isMe: Bool, first: Bool, last: Bool) -> BubbleRadii {
        let big = BubbleMetrics.bigCorner, small = BubbleMetrics.smallCorner
        if isMe {
            return BubbleRadii(topLeading: big, topTrailing: first ? big : small,
                               bottomLeading: big, bottomTrailing: last ? big : small)
        }
        return BubbleRadii(topLeading: first ? big : small, topTrailing: big,
                           bottomLeading: last ? big : small, bottomTrailing: big)
    }
}

enum BubbleShape {
    /// The bubble's outline: a CIRCULAR arc per corner, so the cluster's squared-off side is
    /// honoured.
    ///
    /// ⛔ THIS WAS A HAND-ROLLED SQUIRCLE AND IT WAS WRONG — owner, 2026-08-26, with two
    /// screenshots: "message bubbles and call bubbles and reply bubbles is using wrong corners…
    /// make it like before".
    ///
    /// The squircle approximation extends the curve 1.528·r from each corner. That is the right
    /// EXTENT, but flattening the curve over that distance makes the corner READ far rounder than
    /// its radius: a 16pt call bubble looked like 24, and on a one-line text bubble the two curves
    /// on a ~37pt edge met in the middle and the whole thing collapsed into a capsule — which is
    /// exactly what he circled.
    ///
    /// ⚠️ AND THE HISTORY SAID SO FIRST. The UIKit text bubble that shipped for weeks before this
    /// migration used `addArc`, and nobody ever reported its corners. The squircle was introduced
    /// by this rewrite on the theory that it matched SwiftUI's `.continuous` more closely; the
    /// theory was wrong and the proven shape was already there.
    ///
    /// ⛔ **2026-09-16: `continuous` IS ON FOR EVERY BUBBLE, and everything above is now history.**
    /// He asked for Apple's corners by name — "message bubble corners, call bubble corners, voice
    /// message bubble corners ... use apple rounded corners looks smooth". The three callers in
    /// `MessageRowView` all pass `continuous: true`; a capsule is the only shape left on the arc
    /// path, because it has no corners to curve.
    ///
    /// ⚠️ **WHAT MAKES IT SAFE THIS TIME IS THE EXTENT CAP, NOT A TUNED NUMBER.** Both faults above
    /// came from one defect — the reach was squeezed while the control points kept dividing by the
    /// full extent — and it is fixed at that cause below. If he reports over-rounding a second time,
    /// `saturation` is the dial, and the arc path is still one argument away.
    ///
    /// ⚠️ Apple's OWN continuous corner (`CALayer.cornerCurve`) is not available here and that is
    /// not an oversight: every bubble surface in this file is path-masked — the shape fill, the
    /// gradient's mask and the wallpaper blur slice all take a `CGPath` — and `cornerCurve` only
    /// exists on a layer's own `cornerRadius`. Using it would mean re-masking all three.
    static func path(_ size: CGSize, _ r: BubbleRadii, continuous: Bool = false) -> UIBezierPath {
        let w = size.width, h = size.height
        // A radius can never exceed half the shorter side, or opposite corners overlap and the
        // path folds in on itself (a one-line bubble with an 18pt radius is 34 tall — close).
        let cap = min(w, h) / 2
        let tl = min(r.topLeading, cap), tr = min(r.topTrailing, cap)
        let bl = min(r.bottomLeading, cap), br = min(r.bottomTrailing, cap)
        let p = UIBezierPath()
        guard continuous else {
            p.move(to: CGPoint(x: tl, y: 0))
            p.addLine(to: CGPoint(x: w - tr, y: 0))
            p.addArc(withCenter: CGPoint(x: w - tr, y: tr), radius: tr, startAngle: -.pi / 2, endAngle: 0, clockwise: true)
            p.addLine(to: CGPoint(x: w, y: h - br))
            p.addArc(withCenter: CGPoint(x: w - br, y: h - br), radius: br, startAngle: 0, endAngle: .pi / 2, clockwise: true)
            p.addLine(to: CGPoint(x: bl, y: h))
            p.addArc(withCenter: CGPoint(x: bl, y: h - bl), radius: bl, startAngle: .pi / 2, endAngle: .pi, clockwise: true)
            p.addLine(to: CGPoint(x: 0, y: tl))
            p.addArc(withCenter: CGPoint(x: tl, y: tl), radius: tl, startAngle: .pi, endAngle: .pi * 1.5, clockwise: true)
            p.close()
            return p
        }
        // ⛔ THE RADIUS IS CAPPED BY THE CURVE'S EXTENT, NOT ONLY BY OVERLAP — 2026-09-16, and this
        // is the whole of why continuous corners were switched off after being built.
        //
        // ⚠️ BOTH FAULTS RECORDED ABOVE HAVE ONE CAUSE, which is why they are fixable rather than a
        // matter of taste. `reach` used to SQUEEZE the curve's span when two corners would overflow
        // an edge, and the control points were then derived from the squeezed span (`c` divides by
        // the same 1.528 the squeeze had already eaten). So:
        //
        //   · a partial squeeze flattened the cubic over a longer relative distance — the corner
        //     "reads far rounder than its radius", the 16pt call bubble that looked like 24;
        //   · a total squeeze left NO straight section on the edge at all, which is not a rounded
        //     rectangle any more. That is the one-line bubble collapsing into a capsule.
        //
        // The cap above (`min(w, h) / 2`) only ever prevented opposite corners from crossing. A
        // continuous corner reaches 1.528·r along each edge, so a 37pt-tall bubble asking for 18
        // wants 27.5pt of reach from each end of a 37pt edge. It was always going to saturate.
        //
        // Capping the RADIUS by what the edge can actually carry means the squeeze never has to
        // happen: reach is exactly 1.528·r, the control points keep the true squircle ratio, and a
        // straight section always survives. A short bubble simply gets a smaller corner, which is
        // what the system does to `cornerRadius` in the same situation.
        // ⛔ THE RADIUS COMES DOWN WHEN THE SHAPE CHANGES — his report, 2026-09-16, with iMessage
        // beside our build 748: "bubble corners looks too much rounded, make it like imessage".
        //
        // ⚠️ A CONTINUOUS CORNER AT RADIUS R READS ROUNDER THAN A CIRCULAR ONE AT THE SAME R, and
        // that is arithmetic rather than taste: a circular corner turns within R of the vertex, a
        // continuous one begins turning 1.528·R away from it. Switching the shape on while keeping
        // the 18 that was tuned for circular corners therefore added weight to every bubble in the
        // app — which is exactly the complaint, and the same one the first attempt at this drew.
        //
        // So the radius is scaled to hold the VISUAL weight he already approved at 18 circular. The
        // shape is Apple's; the read stays his.
        //
        // ⚠️ THIS IS THE DIAL. If he says too round again, lower it; too square, raise it toward 1.
        // Nothing else in the corner maths needs touching, and the arc path is still one argument
        // away (`continuous: false`) if he ever wants the old shape back outright.
        let continuousRadiusScale: CGFloat = 0.78
        let extent: CGFloat = 1.528
        /// How much of one edge the two corners on it may claim between them. Below 1 on purpose —
        /// at exactly 1 the straight section is zero length and the capsule is back.
        let saturation: CGFloat = 0.92
        func fit(_ r: CGFloat, _ other: CGFloat, _ edge: CGFloat) -> CGFloat {
            let budget = edge * saturation / extent      // total reach allowed, in radius units
            guard r + other > budget, r + other > 0 else { return r }
            return budget * r / (r + other)              // shared in proportion to what each asked for
        }
        // Each corner is capped against BOTH edges it sits on — a corner that fits the top may still
        // be too big for a short side.
        // Scaled FIRST, then capped against the edges, so a short bubble is still protected by the
        // extent cap and never saturates.
        let stl = tl * continuousRadiusScale, str = tr * continuousRadiusScale
        let sbr = br * continuousRadiusScale, sbl = bl * continuousRadiusScale
        let ctl = min(stl, fit(stl, str, w), fit(stl, sbl, h))
        let ctr = min(str, fit(str, stl, w), fit(str, sbr, h))
        let cbr = min(sbr, fit(sbr, sbl, w), fit(sbr, str, h))
        let cbl = min(sbl, fit(sbl, sbr, w), fit(sbl, stl, h))

        let tlTop = ctl * extent, trTop = ctr * extent
        let trRight = ctr * extent, brRight = cbr * extent
        let brBottom = cbr * extent, blBottom = cbl * extent
        let blLeft = cbl * extent, tlLeft = ctl * extent
        // Control points sit at 0.667·r from the corner along each edge — the cubic that makes the
        // curvature continuous rather than jumping from straight to circular. Safe to derive from the
        // reach again now, because the reach is once more exactly `extent · r`.
        func c(_ v: CGFloat) -> CGFloat { v * 0.667 / extent }

        p.move(to: CGPoint(x: tlTop, y: 0))
        p.addLine(to: CGPoint(x: w - trTop, y: 0))
        p.addCurve(to: CGPoint(x: w, y: trRight),
                   controlPoint1: CGPoint(x: w - c(trTop), y: 0),
                   controlPoint2: CGPoint(x: w, y: c(trRight)))
        p.addLine(to: CGPoint(x: w, y: h - brRight))
        p.addCurve(to: CGPoint(x: w - brBottom, y: h),
                   controlPoint1: CGPoint(x: w, y: h - c(brRight)),
                   controlPoint2: CGPoint(x: w - c(brBottom), y: h))
        p.addLine(to: CGPoint(x: blBottom, y: h))
        p.addCurve(to: CGPoint(x: 0, y: h - blLeft),
                   controlPoint1: CGPoint(x: c(blBottom), y: h),
                   controlPoint2: CGPoint(x: 0, y: h - c(blLeft)))
        p.addLine(to: CGPoint(x: 0, y: tlLeft))
        p.addCurve(to: CGPoint(x: tlTop, y: 0),
                   controlPoint1: CGPoint(x: 0, y: c(tlLeft)),
                   controlPoint2: CGPoint(x: c(tlTop), y: 0))
        p.close()
        return p
    }

    static func capsulePath(_ size: CGSize) -> UIBezierPath {
        UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2)
    }
}

// ===== The tick glyphs =====

enum BubbleTicks {
    /// 2026-09-25, the standard three: `sent` one tick (the server has it), `delivered` two faded
    /// ticks (it reached their phone), `read` two solid ticks. See `BubbleText.meta` for the ink.
    enum Kind: Equatable { case none, sending, failed, sent, delivered, read }

    /// The pair of overlapping checks the chat list draws. `checkmark.circle.fill` was a single
    /// glyph at the same size and colour, which is why an arriving read receipt looked identical to
    /// a plain delivered tick.
    private static var doubleCheckCache: [CGFloat: UIImage] = [:]
    /// The layout now runs on a background queue for a chat's first open (see
    /// `MessageListController.planFirstLandOffMain`) while the main thread may be laying out
    /// another row, so the one piece of shared state it touches is locked.
    private static let doubleCheckLock = NSLock()

    static func image(_ kind: Kind) -> UIImage? {
        let cfg = UIImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        switch kind {
        case .none: return nil
        case .sending: return UIImage(systemName: "clock", withConfiguration: cfg)
        case .failed:
            return UIImage(systemName: "exclamationmark.circle.fill",
                           withConfiguration: UIImage.SymbolConfiguration(pointSize: 10))
        // The one drawn check, alone or paired, so sent and read are visibly the same mark.
        case .sent: return drawnChecks(1)
        case .delivered, .read: return drawnChecks(2)
        }
    }

    /// ⛔ DRAWN, NOT TWO SF CHECKS — owner, 2026-09-26, with the reference app's bubble: "double
    /// mark redesign, make exactly like this". Two thin round-capped checks, the second starting
    /// halfway along the first, so its short stroke lands on the first one's long stroke. The two
    /// semibold symbols side by side read heavy and cramped next to the time.
    ///
    /// ⛔ HIS OWN SVGs — owner, 2026-09-27, "use the SVG I sent you": `checkmark-svgrepo-com.svg`
    /// (`M6.5 17l6 6 13-13`) and `checkmark-double-svgrepo-com.svg` (`M4 17l5 5 12-12M16 20l2
    /// 2 12-12`), both on a 32-unit box with a 2-unit round stroke. The points below are those
    /// paths verbatim, cropped to their own bounds and scaled so the double mark is 8pt tall, the
    /// height the old drawn ticks had, so the footer's measured width barely moves.
    private static func drawnChecks(_ count: Int) -> UIImage? {
        let key = CGFloat(count)
        doubleCheckLock.lock(); defer { doubleCheckLock.unlock() }
        if let hit = doubleCheckCache[key] { return hit }
        let strokes: [[CGPoint]] = count == 1
            ? [[CGPoint(x: 6.5, y: 17), CGPoint(x: 12.5, y: 23), CGPoint(x: 25.5, y: 10)]]
            : [[CGPoint(x: 4, y: 17), CGPoint(x: 9, y: 22), CGPoint(x: 21, y: 10)],
               [CGPoint(x: 16, y: 20), CGPoint(x: 18, y: 22), CGPoint(x: 30, y: 10)]]
        let all = strokes.flatMap { $0 }
        let minX = all.map(\.x).min()!, maxX = all.map(\.x).max()!
        let minY = all.map(\.y).min()!, maxY = all.map(\.y).max()!
        // ⛔ SMALLER — owner, 2026-09-27, both ringed, "the tick in the chat list and in the chat
        // still looks big". It was 8pt tall and the double mark ~19pt wide, heavier than the 11pt
        // time beside it. Now 6.5pt tall (~15pt wide doubled) on a 1.2pt stroke.
        let scale: CGFloat = 6.5 / 12                    // the double mark's 12 units → 6.5pt
        let line: CGFloat = 1.2, pad = line / 2
        let size = CGSize(width: (maxX - minX) * scale + line, height: (maxY - minY) * scale + line)
        let img = UIGraphicsImageRenderer(size: size).image { _ in
            let p = UIBezierPath()
            for s in strokes {
                for (i, pt) in s.enumerated() {
                    let q = CGPoint(x: pad + (pt.x - minX) * scale, y: pad + (pt.y - minY) * scale)
                    if i == 0 { p.move(to: q) } else { p.addLine(to: q) }
                }
            }
            p.lineWidth = line
            p.lineCapStyle = .round
            p.lineJoinStyle = .round
            UIColor.black.setStroke()
            p.stroke()
        }.withRenderingMode(.alwaysTemplate)
        doubleCheckCache[key] = img
        return img
    }
}

// ===== A fill that can be a gradient =====

/// The layer that paints a bubble. One class for all three fills because cells recycle: the very
/// next message this view draws may be the other kind.
///
/// ⚠️ A `CAGradientLayer` cannot be masked by a path the way a `CAShapeLayer` fills one, so the
/// gradient rides inside a shape-layer MASK rather than replacing it. Both live here so callers
/// hand over a `BubbleFill` and a path and never think about which mechanism is in play.
final class BubbleFillView: UIView {
    private let shape = CAShapeLayer()
    private let gradient = CAGradientLayer()
    private let gradientMask = CAShapeLayer()
    private var sliceView: WallpaperBlurSliceView?
    /// Built the first time a bubble on a wallpaper draws, then reused. Lazy for the same reason the
    /// slice view is: most chats have no wallpaper and would otherwise pay for a visual-effect view
    /// per recycled cell that never becomes visible.
    private var blurView: UIVisualEffectView?
    private let blurMask = CAShapeLayer()
    private var current: BubbleFill?

    // ⛔ A GRADIENT BELONGS TO THE SCREEN, NOT TO THE BUBBLE — owner, 2026-09-27, two screenshots on
    // the same wallpaper: ours drew the whole orange-to-red run inside every bubble; the reference
    // app's bubbles are orange near the top of the screen and dark red near the bottom, each almost
    // one colour. Its `CVColorOrGradientView` spans the gradient over the conversation controller's
    // view (`referenceView`) and gives each bubble its slice, redone on every scroll
    // (`updateScrollingContent`). Same here: the start and end points are that math, verbatim,
    // against the message list's own view, re-cut per scroll tick by `repositionGradients`.
    private static let liveGradients = NSHashTable<BubbleFillView>.weakObjects()
    private var gradientAngle: Double = 180
    /// A `.diagonal` fill: fixed start and end points, never re-cut against the screen.
    private var gradientFixed = false

    /// Called per scroll tick by the message list, beside `WallpaperBlurSliceView.repositionAll`.
    static func repositionGradients() {
        for v in liveGradients.allObjects { v.positionGradient() }
    }

    /// The gradients inside one cell the list has just placed — the same stale-measure case as
    /// `WallpaperBlurSliceView.reposition(in:)`.
    static func repositionGradients(in root: UIView) {
        for v in liveGradients.allObjects where v.isDescendant(of: root) { v.positionGradient() }
    }

    /// The view the whole gradient spans: the message list's own view, which fills the screen and
    /// slides with the chat, as theirs is the conversation controller's view. Off the list (a preview,
    /// a sheet), the window.
    private var gradientReference: UIView? {
        var v = superview
        while let s = v, !(s is UICollectionView) { v = s.superview }
        return v?.superview ?? window
    }

    private func positionGradient() {
        guard !gradient.isHidden, !gradientFixed, bounds.width > 0, bounds.height > 0, window != nil,
              let ref = gradientReference, ref.window === window else { return }
        // Their numbers: 180° spec is 0 rad with the first colour north; the control points sit on
        // the edge of the unit square along that direction, then map from the reference frame's
        // units into this view's.
        let a = (gradientAngle - 180) / 180 * Double.pi
        let v = CGPoint(x: sin(a), y: -cos(a))
        let scale = 0.5 / max(abs(v.x), abs(v.y))
        let start = CGPoint(x: 0.5 + v.x * scale, y: 0.5 + v.y * scale)
        let end = CGPoint(x: 0.5 - v.x * scale, y: 0.5 - v.y * scale)
        let r = convert(ref.bounds, from: ref)
        func local(_ p: CGPoint) -> CGPoint {
            CGPoint(x: (r.minX + p.x * r.width - bounds.minX) / bounds.width,
                    y: (r.minY + p.y * r.height - bounds.minY) / bounds.height)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.startPoint = local(start)
        gradient.endPoint = local(end)
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        positionGradient()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        positionGradient()
    }

    private(set) var path = UIBezierPath()

    /// The outline as it is drawn right now: mid-way through a reaction growth that is the shape's
    /// in-flight path, not the final one `path` holds. A second change landing during the growth
    /// starts from here, so the bubble carries on from where it is instead of jumping back to the
    /// old final shape first (owner 2026-10-25, grow, shrink and grow again on a group reaction).
    var shownPath: UIBezierPath {
        guard shape.animation(forKey: "reactionGrow.path") != nil,
              let p = shape.presentation()?.path else { return path }
        return UIBezierPath(cgPath: p)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.addSublayer(shape)
        gradient.startPoint = CGPoint(x: 0.5, y: 0)   // top → bottom, as `ChatColorSpec.gradient` draws it
        gradient.endPoint = CGPoint(x: 0.5, y: 1)
        gradient.mask = gradientMask
        gradient.isHidden = true
        layer.addSublayer(gradient)
        // The flat fills are baked to CGColors, so a light/dark change re-resolves them here, from
        // this view's own traits (the blur and its wash are dynamic and follow them by themselves).
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: BubbleFillView, _) in
            self.resolveFlatFill()
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// ⚠️ `.cgColor` on a dynamic colour answers for `UITraitCollection.current`, which outside a
    /// draw or layout pass is not this view's. Resolved against the view's own traits instead.
    private func resolveFlatFill() {
        let color: UIColor
        switch current {
        case .received?: color = BubblePalette.receivedFill
        case .background?: color = BubblePalette.background
        default: return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.fillColor = color.resolvedColor(with: traitCollection).cgColor
        CATransaction.commit()
    }

    func apply(_ fill: BubbleFill, path p: UIBezierPath, bounds b: CGRect) {
        current = fill
        path = p
        frame = b
        // ⚠️ Every geometry write here is inside a disabled transaction. A CALayer's `path`,
        // `frame` and `colors` are IMPLICITLY animated, so a bubble whose height changed would
        // otherwise morph over a quarter second while its cell was already at the new size — the
        // "bubble catches up late" family of glitches.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        shape.frame = CGRect(origin: .zero, size: b.size)
        shape.path = p.cgPath
        gradient.frame = CGRect(origin: .zero, size: b.size)
        gradientMask.frame = CGRect(origin: .zero, size: b.size)
        gradientMask.path = p.cgPath

        // ⚠️ BOTH OPTIONAL SURFACES GO DOWN BEFORE THE SWITCH, and only the branch that wants one
        // raises it again. They used to be lowered branch by branch, which is five places to
        // remember on every new fill — this file recycles its views, so a surface left up is the
        // previous message's bubble showing through the current one.
        gradient.isHidden = true
        gradientFixed = false
        sliceView?.isHidden = true
        blurView?.isHidden = true
        Self.liveGradients.remove(self)

        switch fill {
        case .solid(let hex):
            shape.fillColor = BubblePalette.hex(UInt32(truncatingIfNeeded: hex)).cgColor
        case .gradient(let hexes):
            shape.fillColor = UIColor.clear.cgColor
            gradient.colors = hexes.map { BubblePalette.hex(UInt32(truncatingIfNeeded: $0)).cgColor }
            gradient.isHidden = false
            gradientAngle = ChatColorSpec.angleDegrees(forStops: hexes)
            Self.liveGradients.add(self)
            positionGradient()
        case .diagonal(let hexes):
            shape.fillColor = UIColor.clear.cgColor
            gradient.colors = hexes.map { BubblePalette.hex(UInt32(truncatingIfNeeded: $0)).cgColor }
            gradientFixed = true
            gradient.startPoint = CGPoint(x: 0, y: 0)
            gradient.endPoint = CGPoint(x: 1, y: 1)
            gradient.isHidden = false
        case .received:
            shape.fillColor = BubblePalette.receivedFill.resolvedColor(with: traitCollection).cgColor
        case .background:
            shape.fillColor = BubblePalette.background.resolvedColor(with: traitCollection).cgColor
        case .clear:
            shape.fillColor = UIColor.clear.cgColor
        case .material:
            // ⚠️ THE FILL MUST GO TO CLEAR. A blur samples what is behind it, so an opaque grey left
            // underneath means the blur reads the grey and resolves to it — you pay for a blur and
            // get the flat bubble back. This exact mistake is written up from the first attempt at
            // this surface.
            shape.fillColor = UIColor.clear.cgColor
            let v = blurView ?? {
                let bv = UIVisualEffectView(effect: UIBlurEffect(style: Theme.receivedBlurStyle))
                bv.isUserInteractionEnabled = false
                // ⚠️ Masked by the bubble's OWN path, never a corner radius. These bubbles square
                // off the side a cluster continues, and a rounded-rect mask would round the two
                // corners the shape deliberately keeps sharp.
                bv.layer.mask = blurMask
                bv.contentView.backgroundColor = Theme.receivedMaterialWash   // light mode reads light
                insertSubview(bv, at: 0)
                blurView = bv
                return bv
            }()
            v.isHidden = false
            // ⛔ A REPEAT PASS WITH THE SAME GEOMETRY LEAVES A RUNNING GROWTH ALONE. Owner,
            // 2026-10-25, a frozen frame of a group reaction: a bubble of the old height with the
            // text in it, and a bigger one behind it reaching further down. The row is configured
            // again while its growth runs (the listener's echo of my own reaction, a reactor's face
            // resolving), and this used to cancel the follower and put the blur at its final shape
            // at once while the rim, the text and the box were still small. When the follower is
            // already heading to exactly this frame and path, it writes them itself when it ends.
            let finalFrame = CGRect(origin: .zero, size: b.size)
            if !BlurFollower.isFollowing(v, to: finalFrame, path: p.cgPath) {
                // A growth still being followed belongs to the previous geometry (a reused row, or a
                // second reaction): stop it before writing this one, or it would write its old final
                // frame over this one when it ends. `animateGeometry` starts a new one when it animates.
                BlurFollower.cancel(v)
                v.frame = finalFrame
                blurMask.frame = finalFrame
                blurMask.path = p.cgPath
            }
        case .wallpaperSlice(let state):
            // The fill goes to CLEAR, not left underneath: the slice is opaque and would cover it,
            // but a fill that is still there is a fill somebody will one day see at an edge.
            shape.fillColor = UIColor.clear.cgColor
            let v = sliceView ?? {
                let s = WallpaperBlurSliceView()
                insertSubview(s, at: 0)
                sliceView = s
                return s
            }()
            v.isHidden = false
            SliceFollower.cancel(v)   // a new layout wins over a growth still being followed
            v.frame = CGRect(origin: .zero, size: b.size)
            v.state = state
            v.maskPath = p
            v.reposition()
        }
    }

    /// The geometry `apply` just wrote, animated FROM an earlier shape. Explicit layer animations,
    /// because `apply` writes every value with actions disabled (see there) and a shape layer's path
    /// never follows a UIView animation. Used by a reaction arriving or leaving (`MessageRowView`),
    /// with the reference app's numbers. A wallpaper slice keeps its own mask and simply lands.
    func animateGeometry(fromPath old: UIBezierPath, fromSize size: CGSize,
                         duration: CFTimeInterval, timing: CAMediaTimingFunction) {
        func add(_ layer: CALayer, _ key: String, _ from: Any) {
            let a = CABasicAnimation(keyPath: key)
            a.fromValue = from
            a.duration = duration
            a.timingFunction = timing
            layer.add(a, forKey: "reactionGrow.\(key)")
        }
        let oldBox = CGRect(origin: .zero, size: size)
        for l in [shape, gradient, gradientMask] as [CALayer] {
            add(l, "bounds", NSValue(cgRect: oldBox))
            add(l, "position", NSValue(cgPoint: CGPoint(x: oldBox.midX, y: oldBox.midY)))
        }
        add(shape, "path", old.cgPath)
        add(gradientMask, "path", old.cgPath)
        if let bv = blurView, !bv.isHidden {
            // ⛔ THE BLUR FOLLOWS THE SHAPE FRAME BY FRAME — owner, 2026-10-06 (second report, after
            // 49808dc5 did not cure it): reacting to an incoming bubble over a wallpaper still drew a
            // bigger dark bubble behind the bordered one while it grew. The blur is a
            // UIVisualEffectView clipped by `blurMask`, and the effect view honours only the MODEL
            // value of that mask: an animation added to the mask (path, bounds) is ignored, so the blur
            // sat at the FINAL shape for the whole growth while the rim and the text were still small.
            // Animating the effect view's frame (the 10-05 attempt) could not help with that.
            //
            // What IS honoured is a plain model write. `shape` animates correctly, so for the length of
            // the growth a display link copies the shape's in-flight frame and path onto the blur and
            // its mask every frame, with actions off, then writes the final values. One clock, the
            // shape's own, so the two can never disagree. Outgoing, gradient and plain received
            // bubbles have no blur view and never come here.
            BlurFollower.start(shape: shape, blur: bv, mask: blurMask, duration: duration)
        }
        // ⛔ AND THE WALLPAPER SLICE TOO (owner 2026-10-29, frames of a reaction on a captioned photo
        // in a wallpapered channel: lines where the card and its outline did not match, growing and
        // shrinking). The slice "simply landed" at the final shape while the rim eased, so for the
        // whole growth the card and the outline were two different sizes. Same cure as the blur:
        // follow the shape's in-flight frame and path every frame, then land.
        if let sv = sliceView, !sv.isHidden {
            SliceFollower.start(shape: shape, slice: sv, duration: duration)
        }
    }
}

/// `BlurFollower` for a wallpaper slice: drives its frame and mask from the shape layer's
/// presentation for one reaction growth, re-cutting the wallpaper under it each frame.
@MainActor private final class SliceFollower: NSObject {
    private weak var shape: CAShapeLayer?
    private weak var slice: WallpaperBlurSliceView?
    private let finalFrame: CGRect
    private let finalPath: UIBezierPath?
    private let endsAt: CFTimeInterval
    private var link: CADisplayLink?
    private static var live: [ObjectIdentifier: SliceFollower] = [:]

    static func cancel(_ slice: UIView) { live[ObjectIdentifier(slice)]?.stop() }

    static func start(shape: CAShapeLayer, slice: WallpaperBlurSliceView, duration: CFTimeInterval) {
        let key = ObjectIdentifier(slice)
        live[key]?.stop()
        let f = SliceFollower(shape: shape, slice: slice, duration: duration)
        live[key] = f
        f.tick()
        let link = CADisplayLink(target: f, selector: #selector(SliceFollower.tick))
        link.add(to: .main, forMode: .common)
        f.link = link
    }

    private init(shape: CAShapeLayer, slice: WallpaperBlurSliceView, duration: CFTimeInterval) {
        self.shape = shape; self.slice = slice
        finalFrame = slice.frame
        finalPath = slice.maskPath
        endsAt = CACurrentMediaTime() + duration + 0.02
        super.init()
    }

    @objc private func tick() {
        guard let shape, let slice else { stop(); return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if CACurrentMediaTime() >= endsAt || shape.animation(forKey: "reactionGrow.path") == nil {
            slice.frame = finalFrame
            slice.maskPath = finalPath
            slice.reposition()
            CATransaction.commit()
            stop()
            return
        }
        let pres = shape.presentation() ?? shape
        slice.frame = pres.frame
        if let path = pres.path { slice.maskPath = UIBezierPath(cgPath: path) }
        slice.reposition()
        CATransaction.commit()
    }

    private func stop() {
        link?.invalidate(); link = nil
        if let slice { Self.live[ObjectIdentifier(slice)] = nil }
    }
}

/// Drives a blurred bubble's effect view and mask from its shape layer's presentation, once per
/// frame, for one reaction growth (see `BubbleFillView.animateGeometry`).
private final class BlurFollower: NSObject {
    private weak var shape: CAShapeLayer?
    private weak var blur: UIView?
    private weak var mask: CAShapeLayer?
    private let finalFrame: CGRect
    private let finalPath: CGPath?
    private let endsAt: CFTimeInterval
    private var link: CADisplayLink?
    /// One follower per blur view: a second reaction mid-growth replaces the first.
    private static var live: [ObjectIdentifier: BlurFollower] = [:]

    static func cancel(_ blur: UIView) { live[ObjectIdentifier(blur)]?.stop() }

    /// True while a follower is moving this blur towards exactly `frame` and `path`.
    static func isFollowing(_ blur: UIView, to frame: CGRect, path: CGPath) -> Bool {
        guard let f = live[ObjectIdentifier(blur)], f.link != nil else { return false }
        return f.finalFrame == frame && f.finalPath == path
    }

    static func start(shape: CAShapeLayer, blur: UIView, mask: CAShapeLayer, duration: CFTimeInterval) {
        let key = ObjectIdentifier(blur)
        live[key]?.stop()
        let f = BlurFollower(shape: shape, blur: blur, mask: mask, duration: duration)
        live[key] = f
        f.tick()   // the first frame now, so the blur never shows the final shape even once
        let link = CADisplayLink(target: f, selector: #selector(BlurFollower.tick))
        link.add(to: .main, forMode: .common)
        f.link = link
    }

    private init(shape: CAShapeLayer, blur: UIView, mask: CAShapeLayer, duration: CFTimeInterval) {
        self.shape = shape; self.blur = blur; self.mask = mask
        finalFrame = blur.frame
        finalPath = mask.path
        endsAt = CACurrentMediaTime() + duration + 0.02
        super.init()
    }

    @objc private func tick() {
        guard let shape, let blur, let mask else { stop(); return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if CACurrentMediaTime() >= endsAt || shape.animation(forKey: "reactionGrow.path") == nil {
            blur.frame = finalFrame
            mask.frame = CGRect(origin: .zero, size: finalFrame.size)
            mask.path = finalPath
            CATransaction.commit()
            stop()
            return
        }
        let pres = shape.presentation() ?? shape
        blur.frame = pres.frame
        mask.frame = CGRect(origin: .zero, size: pres.bounds.size)
        mask.path = pres.path
        CATransaction.commit()
    }

    private func stop() {
        link?.invalidate(); link = nil
        if let blur { Self.live[ObjectIdentifier(blur)] = nil }
    }
}
