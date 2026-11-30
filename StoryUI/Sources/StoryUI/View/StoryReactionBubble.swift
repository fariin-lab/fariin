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

    public init(emoji: String, dark: Bool = false, flipped: Bool = false, count: Int = 0,
                opaqueDark: Bool = false) {
        self.emoji = emoji; self.dark = dark; self.flipped = flipped
        self.count = count; self.opaqueDark = opaqueDark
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

/// The reaction burst over a sticker that was tapped in the viewer: the emoji pops up big from the
/// sticker and a ring of small ones flies out and fades. Self-contained: it plays once on appear.
/// Not hit-testable; the caller removes it after `StoryReactionBurst.duration`.
struct StoryReactionBurst: View {
    let emoji: String
    /// The sticker's width on screen; the burst is sized from it.
    let size: CGFloat
    static let duration: Double = 1.1

    @State private var go = false
    // State, not lets: a parent redraw must not re-roll where the pieces are flying.
    @State private var angles: [Double] = (0..<12).map { Double($0) / 12 * 2 * .pi + Double.random(in: 0...0.35) }
    @State private var reach: [CGFloat] = (0..<12).map { _ in CGFloat.random(in: 1.0...1.6) }

    var body: some View {
        ZStack {
            ForEach(0..<12, id: \.self) { i in
                Text(emoji)
                    .font(.system(size: max(10, size * 0.22)))
                    .scaleEffect(go ? 1.1 : 0.3)
                    .offset(x: go ? CGFloat(cos(angles[i])) * size * reach[i] : 0,
                            y: go ? CGFloat(sin(angles[i])) * size * reach[i] : 0)
                    .opacity(go ? 0 : 1)
            }
            Text(emoji)
                .font(.system(size: max(20, size * 0.6)))
                .scaleEffect(go ? 2.4 : 0.8)
                .opacity(go ? 0 : 1)
        }
        .allowsHitTesting(false)
        .onAppear {
            withAnimation(.timingCurve(0.15, 0.8, 0.3, 1, duration: 0.9)) { go = true }
        }
    }
}

/// One burst playing in the viewer.
struct ReactionBurstItem: Identifiable {
    let id = UUID()
    let emoji: String
    let point: CGPoint
    let size: CGFloat
}
