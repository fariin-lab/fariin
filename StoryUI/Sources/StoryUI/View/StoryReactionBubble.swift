import SwiftUI

// ⛔ THE REACTION STICKER'S BUBBLE, ONE DRAWING FOR THE EDITOR, THE BAKE AND THE VIEWER (2026-11-30).
//
// It lives in this package, not in the app, because the viewer draws it too (the owner's count over
// the baked bubble) and the app already imports this package. One drawing is what keeps the live
// bubble exactly on top of the baked one: two copies would drift a point apart the first time one
// of them was tuned.
//
// The look follows the reference app's reaction sticker: a round white bubble with two small tail
// dots at its bottom right, a soft shadow, the emoji at 63% of the width centred a little left of
// and above the middle (49%, 47%). Dark is the same bubble in black at half opacity. Flipped turns
// the BUBBLE about its vertical axis so the tail sits bottom left; the emoji is never mirrored.
// With a count the emoji shrinks to 0.8 and rises 5%, and the number sits under it at 76.5%.
//
// ⚠️ iOS 16 APIs ONLY in this file: the package's floor is 16 (see Package.swift).

/// The bubble's outline in a square: the body and the two tail dots, as one path.
public struct StoryReactionBubbleShape: Shape {
    public init() {}
    public func path(in rect: CGRect) -> Path {
        let w = min(rect.width, rect.height)
        let o = CGPoint(x: rect.midX - w / 2, y: rect.midY - w / 2)
        func circle(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat) -> CGRect {
            CGRect(x: o.x + (cx - r) * w, y: o.y + (cy - r) * w, width: 2 * r * w, height: 2 * r * w)
        }
        var p = Path()
        p.addEllipse(in: circle(0.48, 0.46, 0.43))     // the body
        p.addEllipse(in: circle(0.84, 0.85, 0.075))    // the nearer tail dot
        p.addEllipse(in: circle(0.94, 0.955, 0.04))    // the farther one
        return p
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
    /// The viewer's tap squash (`StoryReactionBurst`): the emoji alone scales, the bubble stays.
    public var emojiScale: CGFloat
    /// 0 while the app's animated copy of the emoji plays in its place.
    public var emojiOpacity: Double

    public init(emoji: String, dark: Bool = false, flipped: Bool = false, count: Int = 0,
                opaqueDark: Bool = false, emojiScale: CGFloat = 1, emojiOpacity: Double = 1) {
        self.emoji = emoji; self.dark = dark; self.flipped = flipped
        self.count = count; self.opaqueDark = opaqueDark
        self.emojiScale = emojiScale; self.emojiOpacity = emojiOpacity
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
            // An Apple emoji glyph stands about 1.2x its point size, so 63% of the width is a point
            // size of 0.63 / 1.2 of it.
            let emojiPt = w * 0.63 / 1.2 * (showCount ? 0.8 : 1)
            ZStack {
                StoryReactionBubbleShape()
                    .fill(fill)
                    .shadow(color: .black.opacity(dark ? 0 : 0.18), radius: w * 0.04, x: 0, y: w * 0.015)
                    // A turn about the vertical axis, so the flip ANIMATES as a turn (0.25s at the
                    // call site). At 180 degrees it is an exact mirror, which is what is baked.
                    .rotation3DEffect(.degrees(flipped ? 180 : 0), axis: (x: 0, y: 1, z: 0))
                    .frame(width: w, height: w)
                    .position(x: g.size.width / 2, y: g.size.height / 2)
                // The emoji in its own container so a new one can be swapped in with a transition
                // (the editor's picker: the old shrinks to 0.1 and fades, the new grows from 0.1).
                ZStack {
                    Text(emoji)
                        .font(.system(size: max(1, emojiPt)))
                        .lineLimit(1)
                        .fixedSize()
                        .id(emoji)
                        .transition(.scale(scale: 0.1).combined(with: .opacity))
                }
                .frame(width: w * 0.8, height: w * 0.8)
                .scaleEffect(emojiScale)
                .opacity(emojiOpacity)
                .position(x: g.size.width / 2 - w / 2 + w * 0.49,
                          y: g.size.height / 2 - w / 2 + w * (showCount ? 0.42 : 0.47))
                if showCount {
                    Text(Self.countText(count))
                        .font(.system(size: max(1, 17 * w / 140), weight: .semibold).monospacedDigit())
                        .foregroundColor(dark ? .white : .black)
                        .lineLimit(1)
                        .fixedSize()
                        .position(x: g.size.width / 2 - w / 2 + w * 0.50,
                                  y: g.size.height / 2 - w / 2 + w * 0.765)
                }
            }
        }
    }
}

/// ⛔ THE TAP ON A REACTION STICKER IN THE VIEWER (owner 2026-11-30, his screenshot: a ring of
/// small static emoji and a big faded copy "looks cheap"; do it the way the reference app does).
/// A live copy of the bubble is laid exactly over the baked one (the baked emoji cannot move) and
/// only its emoji squashes: down to 0.85, then a loose spring back that overshoots 1. When the app
/// has a moving version of the emoji (`StoryReactionEffectSeam`) it plays once over the emoji,
/// bigger than the bubble and not clipped by it, while the still emoji steps aside; at the end it
/// fades and the still comes back. No moving version: the squash alone, nothing else drawn.
/// Not hit-testable; the caller removes it after `duration(for:)`.
struct StoryReactionBurst: View {
    let item: ReactionBurstItem

    /// Squash only.
    static let squashDuration: Double = 0.7
    /// With the animated emoji. A fixed time: the app's player does not say how long a file runs.
    static let animatedDuration: Double = 2.2
    static func duration(for item: ReactionBurstItem) -> Double {
        item.animated == nil ? squashDuration : animatedDuration
    }

    @State private var emojiScale: CGFloat = 1
    @State private var animatedOn = false

    var body: some View {
        let size = item.size
        let w = min(size.width, size.height)
        ZStack {
            StoryReactionBubble(emoji: item.emoji, dark: item.dark, flipped: item.flipped,
                                count: item.count, opaqueDark: true,
                                emojiScale: emojiScale, emojiOpacity: animatedOn ? 0 : 1)
                .frame(width: size.width, height: size.height)
            if let animated = item.animated {
                // Centred where the bubble draws its emoji (see `StoryReactionBubble`).
                animated
                    .frame(width: w * Self.animatedSide, height: w * Self.animatedSide)
                    .scaleEffect(emojiScale)
                    .opacity(animatedOn ? 1 : 0)
                    .position(x: size.width / 2 - w / 2 + w * 0.49,
                              y: size.height / 2 - w / 2 + w * (item.count > 0 ? 0.42 : 0.47))
            }
        }
        .frame(width: size.width, height: size.height)
        .rotationEffect(.radians(item.rotation))
        .allowsHitTesting(false)
        .onAppear {
            withAnimation(.easeOut(duration: 0.09)) { emojiScale = 0.85 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
                // Low damping so it passes 1 and settles back: the bounce.
                withAnimation(.spring(response: 0.34, dampingFraction: 0.45)) { emojiScale = 1 }
            }
            guard item.animated != nil else { return }
            // A beat late so the moving copy has drawn its first frame before the still goes.
            withAnimation(.easeOut(duration: 0.12).delay(0.06)) { animatedOn = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.animatedDuration - 0.25) {
                withAnimation(.easeInOut(duration: 0.25)) { animatedOn = false }
            }
        }
    }

    /// The moving emoji's box against the bubble's width: larger than the bubble so it spills out.
    static let animatedSide: CGFloat = 1.5
}

/// One tap playing in the viewer. Carries everything the live bubble copy needs to sit exactly on
/// the baked one (the same rectangle, turn and flip as the owner's count bubble).
struct ReactionBurstItem: Identifiable {
    let id = UUID()
    /// The tap area it plays on: a second tap there replaces it, so it restarts from the top.
    let tapID: String
    let emoji: String
    let dark: Bool
    let flipped: Bool
    let count: Int
    let rotation: Double
    let point: CGPoint
    let size: CGSize
    let animated: AnyView?
}
