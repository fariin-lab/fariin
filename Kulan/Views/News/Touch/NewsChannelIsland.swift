import SwiftUI
import UIKit

/// THE CHANNEL BAR'S ISLAND (newsfeed SPEC 8.8, ANIMATIONS 17). A glass capsule 46 tall (owner
/// 2026-11-16) whose words change by a per-glyph roll, whose width follows its words on a 0.6 s
/// spring, and whose inner paint (the filled "+ Add to News") crossfades over 0.42 s with a two-band
/// shine. No haptic on the change (owner 2026-10-31). Reduce Motion: the words crossfade, nothing else
/// moves. Drawing only: `NewsChannelBar` lays the Button / Menu over it.
struct NewsChannelIsland: View {
    let text: String
    let filled: Bool
    /// Pressed (a Button over it reports it): scale 1.07.
    var pressed = false
    /// Bumped by the bar as a menu opens out of the island (ANIMATIONS 17.11): every running roll and
    /// paint change finishes at once, so the menu grows out of the settled capsule.
    var settle = 0

    static let height: CGFloat = 46
    static let minWidth: CGFloat = 185
    static let sidePad: CGFloat = 20
    static let font = UIFont.systemFont(ofSize: 17, weight: .semibold)

    // ANIMATIONS 17.1-17.8
    static let rollDuration: Double = 0.5
    static let stagger: Double = 0.55
    static let lift: CGFloat = 16
    static let blur: CGFloat = 3.5
    static let paintDuration: Double = 0.42
    static let shineDuration: Double = 0.32

    /// The capsule's width for `text` (never under 185; the bar clamps it to the space it has).
    static func width(for text: String) -> CGFloat {
        let w = (text as NSString).size(withAttributes: [.font: font]).width
        return max(minWidth, ceil(w) + sidePad * 2)
    }

    @State private var fromText = ""
    @State private var toText = ""
    @State private var rollStart: Date?
    @State private var paint: Double = 0          // where the paint was when the change began
    @State private var paintTarget: Double = 0
    @State private var paintStart: Date?
    @State private var token = 0
    @State private var started = false

    /// Read from the environment so a change in Settings redraws the island at once.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var animating: Bool { rollStart != nil || paintStart != nil }

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: !animating)) { ctx in
            island(at: ctx.date)
        }
        .frame(height: Self.height)
        .frame(maxWidth: Self.width(for: started ? toText : text))
        .animation(reduceMotion ? nil : .spring(duration: 0.6, bounce: 0), value: started ? toText : text)
        // 17.5 / 17.6: down 0.14 s damping 0.7, release 0.34 s damping 0.32 (bounce 0.68). Reduce
        // Motion: no scale (fade only), the menu and the tap still work.
        .scaleEffect(pressed && !reduceMotion ? 1.07 : 1)
        .animation(pressed ? .spring(response: 0.14, dampingFraction: 0.7)
                           : .spring(response: 0.34, dampingFraction: 0.32), value: pressed)
        .onAppear {
            guard !started else { return }
            started = true
            fromText = text; toText = text
            paint = filled ? 1 : 0; paintTarget = paint
        }
        .onChange(of: text) { _, new in change(to: new) }
        .onChange(of: filled) { _, new in repaint(new) }
        .onChange(of: settle) { _, _ in settleNow() }
        .task(id: token) {
            // Let go of the timeline once both motions are done.
            try? await Task.sleep(nanoseconds: UInt64(max(Self.rollDuration, Self.paintDuration) * 1_000_000_000) + 50_000_000)
            guard !Task.isCancelled else { return }
            rollStart = nil
            if paintStart != nil { paintStart = nil; paint = paintTarget }
            fromText = toText
        }
        // The Button / Menu laid over it carries the words for VoiceOver.
        .accessibilityHidden(true)
    }

    private func change(to new: String) {
        guard started, new != toText else { return }
        // A change mid-roll rolls on from the label that was arriving (17.1).
        fromText = toText
        rollStart = reduceMotion ? nil : Date()
        if reduceMotion {
            // SPEC 8.8: Reduce Motion is a label crossfade only. The transaction carries the fade to
            // the swapped Text (its `.transition(.opacity)`); the width's own `.animation(nil)` keeps
            // the capsule still.
            withAnimation(.easeInOut(duration: 0.25)) { toText = new }
        } else {
            toText = new
        }
        token &+= 1
    }

    /// 17.11: the island finishes every running motion at once before a menu morphs out of it.
    private func settleNow() {
        guard started, rollStart != nil || paintStart != nil else { return }
        rollStart = nil
        if paintStart != nil { paintStart = nil; paint = paintTarget }
        fromText = toText
        token &+= 1
    }

    private func repaint(_ on: Bool) {
        guard started else { return }
        let now = Date()
        paint = paintValue(at: now)
        paintTarget = on ? 1 : 0
        paintStart = now
        token &+= 1
    }

    // MARK: Drawing

    @ViewBuilder private func island(at now: Date) -> some View {
        let p = paintValue(at: now)
        ZStack {
            // Inner paint, inset 3 (17.7): the app's action colour (black / white), today's Follow
            // button's, which DECISIONS' "blue + Add to News" names (PublicGroupSheet).
            Capsule().fill(Color.fariinAction)
                .padding(3)
                .opacity(p)
            if !reduceMotion, let shine = shineProgress(at: now) {
                NewsIslandShine(t: shine)
            }
            label(at: now, paint: p)
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.height)
        .clipShape(Capsule())
        // Not interactive: the press scale (17.5/17.6) is the only touch response; the system's
        // interactive glass would add a second bounce on top of it.
        .liquidGlass(Capsule(), interactive: false)
        .contentShape(Capsule())
    }

    @ViewBuilder private func label(at now: Date, paint p: Double) -> some View {
        // The words go from the control colour to the paint's ground with the fill (17.9).
        let ink = Color.fariinAction.mix(with: Color.onFariinAction, by: p)
        let shown = started ? toText : text
        if let start = rollStart, !reduceMotion, fromText != toText {
            let u = min(1, max(0, now.timeIntervalSince(start) / Self.rollDuration))
            let prog = 1 - pow(1 - u, 2.2)
            ZStack {
                glyphs(fromText, progress: prog, incoming: false)
                glyphs(toText, progress: prog, incoming: true)
            }
            .foregroundStyle(ink)
        } else if !reduceMotion {
            // Settled, drawn with the roll's own glyph row (each glyph at its end), so the words do
            // not shift by the kerning when the roll hands over to a still label.
            glyphs(shown, progress: 1, incoming: true)
                .foregroundStyle(ink)
        } else {
            // Reduce Motion: one Text whose swap crossfades (`change` animates it).
            Text(shown)
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(ink)
                .id(shown)
                .transition(.opacity)
        }
    }

    private func glyphs(_ s: String, progress: Double, incoming: Bool) -> some View {
        let chars = Array(s)
        let n = chars.count
        return HStack(spacing: 0) {
            ForEach(Array(chars.enumerated()), id: \.offset) { i, c in
                let l = Self.local(progress, index: i, count: n)
                let m = incoming ? Self.incoming(l) : Self.outgoing(l)
                Text(String(c))
                    .font(.system(size: 17, weight: .semibold))
                    .offset(y: m.dy)
                    .opacity(m.alpha)
                    .blur(radius: m.blur)
            }
        }
        .lineLimit(1)
        .fixedSize()
    }

    // MARK: Curves (pure, ANIMATIONS 17.1-17.3, 17.7, 17.8)

    /// Glyph i's own progress in a left-to-right wave.
    static func local(_ p: Double, index i: Int, count n: Int) -> Double {
        let at = n > 1 ? Double(i) / Double(n - 1) : 0
        return min(1, max(0, p * (1 + stagger) - stagger * at))
    }

    static func outgoing(_ l: Double) -> (dy: CGFloat, alpha: Double, blur: CGFloat) {
        (-lift * CGFloat(l * l), 1 - min(1, 1.4 * l), blur * CGFloat(l))
    }

    static func incoming(_ l: Double) -> (dy: CGFloat, alpha: Double, blur: CGFloat) {
        (lift * CGFloat(1 - backOut(l)), min(1, 1.6 * l), blur * CGFloat(1 - l))
    }

    /// Back-out with k = 1.7: a small overshoot.
    static func backOut(_ t: Double, k: Double = 1.7) -> Double {
        let x = t - 1
        return 1 + (k + 1) * x * x * x + k * x * x
    }

    static func ramp(_ t: Double, _ a: Double, _ b: Double) -> Double { min(1, max(0, (t - a) / (b - a))) }
    static func smooth(_ x: Double) -> Double { x * x * (3 - 2 * x) }

    /// The paint's opacity at `now`: to paint smooth(ramp(t, 0.02, 0.3)); to glass 1 - smooth(ramp(t, 0.06, 0.34)).
    private func paintValue(at now: Date) -> Double {
        guard let start = paintStart else { return started ? paintTarget : (filled ? 1 : 0) }
        if reduceMotion {
            let e = Self.ramp(now.timeIntervalSince(start), 0, Self.paintDuration)
            return paint + (paintTarget - paint) * e
        }
        let t = now.timeIntervalSince(start)
        let e = paintTarget > paint ? Self.smooth(Self.ramp(t, 0.02, 0.3)) : Self.smooth(Self.ramp(t, 0.06, 0.34))
        return paint + (paintTarget - paint) * e
    }

    /// The shine's time while it runs (only while the paint changes).
    private func shineProgress(at now: Date) -> Double? {
        guard let start = paintStart else { return nil }
        let t = now.timeIntervalSince(start)
        return t >= 0 && t <= Self.shineDuration ? t : nil
    }
}

/// Two tilted white bands sweeping across the island (ANIMATIONS 17.8).
private struct NewsIslandShine: View {
    let t: Double

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let e = NewsChannelIsland.smooth(NewsChannelIsland.ramp(t, 0, NewsChannelIsland.shineDuration))
            let centre = (-0.25 + 1.5 * e) * w
            let alpha = pow(max(0, sin(Double.pi * t / NewsChannelIsland.shineDuration)), 0.6)
            ZStack {
                band(halfWidth: 0.36 * w, peak: 0.35)
                band(halfWidth: 0.14 * w, peak: 0.95)
            }
            .frame(width: w * 0.8, height: geo.size.height * 3)
            .rotationEffect(.degrees(22))
            .position(x: centre, y: geo.size.height / 2)
            .opacity(alpha)
            .blendMode(.plusLighter)
        }
        .allowsHitTesting(false)
    }

    private func band(halfWidth: CGFloat, peak: Double) -> some View {
        LinearGradient(stops: [.init(color: .white.opacity(0), location: 0),
                               .init(color: .white.opacity(peak), location: 0.5),
                               .init(color: .white.opacity(0), location: 1)],
                       startPoint: .leading, endPoint: .trailing)
            .frame(width: halfWidth * 2)
    }
}
