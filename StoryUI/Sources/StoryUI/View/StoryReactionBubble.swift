import SwiftUI

// ⛔ THE REACTION STICKER'S BUBBLE, ONE DRAWING FOR THE EDITOR, THE BAKE AND THE VIEWER (2026-11-30).
//
// It lives in this package, not in the app, because the viewer draws it too (a live copy laid over
// the baked one) and the app already imports this package. One drawing is what keeps the live
// bubble exactly on top of the baked one: two copies would drift a point apart the first time one
// of them was tuned.
//
// ⛔ REDRAWN TO THE REFERENCE APP'S NUMBERS (owner 2026-12-01, his screenshot: the moving emoji was
// far too big and spilled out of the bubble). Full notes: scratchpad searchref/story-reaction.md.
// - The outline is a 120-unit drawing laid on the sticker's square with the box stretched to
//   1.07 x 1.09 of the side and moved up-left by 0.05 / 0.08. Body centre (0.485, 0.465), radius
//   about 0.45; a round lobe joined to it at the bottom right, and one small dot past the lobe.
// - Shadow: near-black at 0.1, a band just outside the edge with a short soft fade, no offset.
//   Light and dark both have it.
// - The emoji lives in a box 0.65 of the side, centred at (0.49, 0.47). With a count the emoji
//   shrinks to 0.8 and rises to 0.42, and the number sits under it at 0.765, 0.18s ease in and out.
// - Dark is the same bubble in black at half opacity. Flipped mirrors the bubble about the body's
//   own centre line (x 0.485) so the tail sits bottom left; the emoji is never mirrored.
//
// ⚠️ iOS 16 APIs ONLY in this file: the package's floor is 16 (see Package.swift).

/// The bubble's outline in a square: the body with its tail lobe, and the small dot, as one path.
public struct StoryReactionBubbleShape: Shape {
    public init() {}
    public func path(in rect: CGRect) -> Path {
        let w = min(rect.width, rect.height)
        let o = CGPoint(x: rect.midX - w / 2, y: rect.midY - w / 2)
        // A point of the 120-unit drawing, on the sticker's square.
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: o.x + w * (-0.05 + x / 120 * 1.07), y: o.y + w * (-0.08 + y / 120 * 1.09))
        }
        var path = Path()
        // The body: a circle of radius 50 round (60, 60) that bulges into a radius-12 lobe round
        // (93, 93), with short rounded joins either side of the lobe.
        path.move(to: p(110, 60))
        path.addCurve(to: p(60, 10), control1: p(110, 32.386), control2: p(87.614, 10))
        path.addCurve(to: p(10, 60), control1: p(32.386, 10), control2: p(10, 32.386))
        path.addCurve(to: p(60, 110), control1: p(10, 87.614), control2: p(32.386, 110))
        path.addCurve(to: p(85.977, 102.731), control1: p(69.513, 110), control2: p(78.406, 107.343))
        path.addCurve(to: p(93, 105), control1: p(87.951, 104.158), control2: p(90.377, 105))
        path.addCurve(to: p(105, 93), control1: p(99.627, 105), control2: p(105, 99.627))
        path.addCurve(to: p(102.731, 85.976), control1: p(105, 90.377), control2: p(104.159, 87.951))
        path.addCurve(to: p(110, 60), control1: p(107.343, 78.406), control2: p(110, 69.513))
        path.closeSubpath()
        // The small dot: radius 5 round (108, 108).
        let c = p(108, 108)
        let rx = w * 5 / 120 * 1.07, ry = w * 5 / 120 * 1.09
        path.addEllipse(in: CGRect(x: c.x - rx, y: c.y - ry, width: 2 * rx, height: 2 * ry))
        return path
    }
}

/// The whole sticker at any size. Square: give it a square frame.
///
/// `opaqueDark` is for the viewer only: a live bubble laid over the BAKED one has to hide it, and a
/// half-transparent black would let the baked emoji show through beside the moved one.
public struct StoryReactionBubble: View {
    public var emoji: String
    public var dark: Bool
    public var flipped: Bool
    public var count: Int
    public var opaqueDark: Bool
    /// The viewer's press (`StoryReactionLive`): the emoji alone scales, the bubble stays.
    public var emojiScale: CGFloat
    /// 0 while the app's moving copy of the emoji plays in its place.
    public var emojiOpacity: Double
    /// The editor's flip: the emoji squeezes thin and comes back (it is never mirrored).
    public var emojiSqueezeX: CGFloat
    /// False for the viewer's live copy: the baked bubble under it already carries the shadow, and
    /// two of them on top of each other would be twice as dark.
    public var drawsShadow: Bool

    public init(emoji: String, dark: Bool = false, flipped: Bool = false, count: Int = 0,
                opaqueDark: Bool = false, emojiScale: CGFloat = 1, emojiOpacity: Double = 1,
                emojiSqueezeX: CGFloat = 1, drawsShadow: Bool = true) {
        self.emoji = emoji; self.dark = dark; self.flipped = flipped
        self.count = count; self.opaqueDark = opaqueDark
        self.emojiScale = emojiScale; self.emojiOpacity = emojiOpacity
        self.emojiSqueezeX = emojiSqueezeX; self.drawsShadow = drawsShadow
    }

    /// The emoji's box against the sticker's side (the reference app's 0.65).
    public static let emojiBox: CGFloat = 0.65
    /// The body's centre in the sticker's square; the emoji sits a hair right of and below it.
    public static let bodyCentre = UnitPoint(x: 0.485, y: 0.465)

    /// Where the emoji's box is centred, as fractions of the side.
    public static func emojiCentre(counted: Bool) -> CGPoint {
        CGPoint(x: 0.49, y: counted ? 0.42 : 0.47)
    }

    /// The count as the reference shows it: plain up to 9999, then 10K, 1.2M.
    public static func countText(_ n: Int) -> String {
        if n < 10_000 { return "\(n)" }
        if n < 1_000_000 {
            let k = Double(n) / 1000
            return k < 100 ? String(format: "%.1fK", k).replacingOccurrences(of: ".0K", with: "K") : "\(n / 1000)K"
        }
        let m = Double(n) / 1_000_000
        return String(format: "%.1fM", m).replacingOccurrences(of: ".0M", with: "M")
    }

    private var fill: Color {
        if !dark { return .white }
        return opaqueDark ? Color(white: 0.08) : Color.black.opacity(0.5)
    }

    public var body: some View {
        GeometryReader { g in
            let w = min(g.size.width, g.size.height)
            let showCount = count > 0
            let box = w * Self.emojiBox
            let centre = Self.emojiCentre(counted: showCount)
            let shrink: CGFloat = showCount ? 0.8 : 1
            ZStack {
                ZStack {
                    if drawsShadow {
                        // A band about 3 units of 120 wide just outside the edge, softly faded.
                        StoryReactionBubbleShape()
                            .fill(Color.black.opacity(0.1))
                            .scaleEffect(1.07, anchor: Self.bodyCentre)
                            .blur(radius: w * 0.012)
                    }
                    StoryReactionBubbleShape()
                        .fill(fill)
                }
                .frame(width: w, height: w)
                // A turn about the vertical axis through the body's centre, so the flip ANIMATES as
                // a turn (0.25s at the call site) and the body does not slide. At 180 degrees it is
                // an exact mirror, which is what is baked.
                .rotation3DEffect(.degrees(flipped ? 180 : 0), axis: (x: 0, y: 1, z: 0),
                                  anchor: UnitPoint(x: Self.bodyCentre.x, y: 0.5))
                .position(x: g.size.width / 2, y: g.size.height / 2)
                // The emoji in its own container so a new one can be swapped in with a transition
                // (the editor's picker: the old shrinks to 0.1 and fades, the new grows from 0.1).
                // An Apple emoji glyph stands about 1.2x its point size, so the box is a point size
                // of box / 1.2: the whole glyph inside the box, the box well inside the body.
                ZStack {
                    Text(emoji)
                        .font(.system(size: max(1, box / 1.2)))
                        .lineLimit(1)
                        .fixedSize()
                        .id(emoji)
                        .transition(.scale(scale: 0.1).combined(with: .opacity))
                }
                .frame(width: box, height: box)
                .scaleEffect(x: emojiScale * shrink * emojiSqueezeX, y: emojiScale * shrink)
                .opacity(emojiOpacity)
                .position(x: g.size.width / 2 - w / 2 + w * centre.x,
                          y: g.size.height / 2 - w / 2 + w * centre.y)
                if showCount {
                    // 17pt semibold at a 140pt sticker, scaled with it (never past 1.8x).
                    Text(Self.countText(count))
                        .font(.system(size: max(1, 17 * min(1.8, w / 140)), weight: .semibold).monospacedDigit())
                        .foregroundColor(dark ? .white : .black)
                        .lineLimit(1)
                        .fixedSize()
                        .contentTransition(.numericText())
                        .position(x: g.size.width / 2 - w / 2 + w * 0.50,
                                  y: g.size.height / 2 - w / 2 + w * 0.765)
                        .transition(.scale(scale: 0.001).combined(with: .opacity))
                }
            }
            // The count coming, going or changing: 0.18s ease in and out, the emoji moving with it.
            .animation(.easeInOut(duration: 0.18), value: count)
        }
    }
}

/// ⛔ THE VIEWER'S LIVE REACTION STICKER (owner 2026-12-01: "use exact animation like the reference
/// app, why using something ugly"). A copy of the bubble laid exactly over the baked one, because the
/// baked emoji cannot move.
///
/// - Up only while it has something to do: a count to carry, a press playing, or (white only) the
///   app's moving version of the emoji (`StoryReactionEffectSeam`), which loops INSIDE the bubble in
///   the emoji's own box, the way the reference app plays its reaction there. Never bigger than the
///   box, never over the bubble's edge. Otherwise the baked bubble alone shows (a story baked before
///   2026-12-01 has the older tail, which a live copy would not hide).
/// - Dark: the baked bubble is half see-through, which an opaque copy would not be, so no moving
///   emoji on a dark one; its copy is up only for a count or a press.
/// - A tap (`taps` going up by one): the emoji dips to 0.9 and springs back past 1 (the reference
///   app's press: 0.9 over a short ease, then a stiff spring, damping ratio 0.66), and the moving
///   emoji starts again from its first frame. Nothing is drawn outside the bubble.
/// Not hit-testable.
struct StoryReactionLive: View {
    let reaction: StoryTapReaction
    let size: CGSize
    let rotation: Double
    /// Goes up by one on every tap of this sticker.
    let taps: Int

    @State private var emojiScale: CGFloat = 1
    /// The copy is up while this is set, whatever else it carries (see above).
    @State private var pressing = false
    /// Which press is the latest: an earlier one's timer must not end a later one.
    @State private var pressGen = 0
    /// Bumped on a tap: a new player, so the moving emoji starts from its first frame.
    @State private var playID = 0
    @State private var moving: AnyView?
    @State private var askedForMoving = false

    var body: some View {
        let w = min(size.width, size.height)
        let counted = reaction.count > 0
        let animated: AnyView? = reaction.dark ? nil : moving
        let up = counted || pressing || animated != nil
        let centre = StoryReactionBubble.emojiCentre(counted: counted)
        ZStack {
            if up {
                StoryReactionBubble(emoji: reaction.emoji, dark: reaction.dark, flipped: reaction.flipped,
                                    count: reaction.count, opaqueDark: true,
                                    emojiScale: emojiScale, emojiOpacity: animated == nil ? 1 : 0,
                                    drawsShadow: false)
                    .frame(width: size.width, height: size.height)
                if let animated {
                    animated
                        .id(playID)
                        .frame(width: w * StoryReactionBubble.emojiBox, height: w * StoryReactionBubble.emojiBox)
                        .scaleEffect(emojiScale * (counted ? 0.8 : 1))
                        .position(x: size.width / 2 - w / 2 + w * centre.x,
                                  y: size.height / 2 - w / 2 + w * centre.y)
                        .animation(.easeInOut(duration: 0.18), value: counted)
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .rotationEffect(.radians(rotation))
        .allowsHitTesting(false)
        .onAppear {
            askForMoving()
            // The app's emoji names can land a moment after a cold start: ask once more.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { askForMoving() }
        }
        .onChange(of: size) { _ in askForMoving() }
        .onChange(of: taps) { _ in press() }
    }

    /// Until there is an answer, and only with a real size: a zero box would make a zero player.
    private func askForMoving() {
        guard !askedForMoving else { return }
        let w = min(size.width, size.height)
        guard w > 1 else { return }
        guard let next = StoryReactionEffectSeam.animated?(reaction.emoji, w * StoryReactionBubble.emojiBox) else { return }
        askedForMoving = true
        moving = next
    }

    private func press() {
        pressGen += 1
        let gen = pressGen
        pressing = true
        playID += 1
        // One main turn later, so a dark copy that was not up yet is on screen at 1 before it dips.
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.1)) { emojiScale = 0.9 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                withAnimation(.spring(response: 0.24, dampingFraction: 0.66)) { emojiScale = 1 }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            guard pressGen == gen else { return }
            pressing = false
        }
    }
}
