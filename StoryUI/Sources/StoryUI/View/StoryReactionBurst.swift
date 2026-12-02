import SwiftUI

/// The burst that plays around a story reaction sticker when a viewer taps it.
///
/// Owner order, 2026-12-02 (screen recording of the reference app): "when a user taps the reaction
/// badge in a story, use exactly the animation the reference app uses, copy 100%". What is copied is
/// the BEHAVIOUR only: the timings, distances and counts below were measured frame by frame from
/// that recording at 60 fps (see the story reaction SPEC, section 4). No code and no art came from
/// the reference app: every shape here (hearts, butterflies, bubbles, stars, sparkles, teardrops,
/// flames, confetti) is our own vector Path, and the colours are our own picks.
///
/// Choreography (T0 = the tap, R = side / 2, distances from the sticker centre):
/// - A   0-300 ms  glow inside the bubble (0.95 R, rim 0.06 R): in 0-50, hold to 120, out by 300.
/// - B  60-330 ms  spiky splash ring, 14 spikes: 0.9 R -> 1.7 R at 117 -> 2.0 R at 230, breaks up.
/// - C 130-420 ms  9 glossy blobs from 1.5 R to 2.2-2.5 R by 300, fade 330-420; 6 pink dots inside.
/// - D 230-1100 ms 14 particles drift out (1.2-1.8 R -> 2.6-3.6 R), turn, sway, cloud rises 1.1 R
///                 (the sad family falls 1.0 R instead); 4 of them peek at the rim from 0 ms.
/// - E 1100-1300   each particle shrinks to 0.35 and turns into a 4-point sparkle.
/// - F 1300-1480   sparkles twinkle twice and fade. Removed at 1480 ms, hard cap 2000 ms.
///
/// Layout is fixed per emoji family (seeded), so every tap looks the same, as in the recording.
/// A re-tap fades the running burst out over 200 ms while a new one starts from 0; at most 2 run.
/// Nothing ticks while idle: the TimelineView exists only while a burst is playing.
///
/// The view's frame is `side * 3.4` square (the contract with the caller); the canvas inside it is
/// larger (`side * 5.2`) and overflows that frame, because the measured drift (3.6 R plus the 1.1 R
/// rise) reaches past 3.4 R. Do not put `.clipped()` on this view.
struct StoryReactionBurst: View {
    let emoji: String
    let side: CGFloat
    let fire: Int

    init(emoji: String, side: CGFloat, fire: Int) {
        self.emoji = emoji
        self.side = side
        self.fire = fire
    }

    @State private var plays: [BurstPlay] = []
    @State private var playSerial: Int = 0
    /// Reduce Motion on: no burst at all (the tap still ticks and still reacts).
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let lifeMs: CGFloat = 1480
    static let hardCapMs: CGFloat = 2000
    static let fadeOutMs: CGFloat = 200
    static let maxPlays: Int = 2

    var body: some View {
        let s: CGFloat = max(side, 0)
        let r: CGFloat = s / 2
        let theme: BurstTheme = BurstTheme.forFamily(Self.family(for: emoji))
        let active: [BurstPlay] = plays
        ZStack {
            if !active.isEmpty {
                TimelineView(.animation) { timeline in
                    Canvas { gc, size in
                        BurstPainter.paint(&gc, size: size, now: timeline.date, plays: active, theme: theme, r: r)
                    }
                }
                .frame(width: s * 5.2, height: s * 5.2)
            }
        }
        .frame(width: s * 3.4, height: s * 3.4)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: fire) { _ in startPlay() }
        .onDisappear { plays = [] }
    }

    // MARK: Plays

    private func startPlay() {
        guard !reduceMotion else { return }
        let now = Date()
        let life: TimeInterval = TimeInterval(Self.lifeMs / 1000)
        var list: [BurstPlay] = plays.filter { now.timeIntervalSince($0.start) < life }
        for i in list.indices where list[i].fadeStart == nil {
            list[i].fadeStart = now
        }
        while list.count >= Self.maxPlays {
            list.removeFirst()
        }
        let serial: Int = playSerial &+ 1
        playSerial = serial
        list.append(BurstPlay(id: serial, start: now, fadeStart: nil))
        plays = list

        let fade: TimeInterval = TimeInterval(Self.fadeOutMs / 1000)
        let cap: TimeInterval = TimeInterval(Self.hardCapMs / 1000)
        DispatchQueue.main.asyncAfter(deadline: .now() + fade) { prune() }
        DispatchQueue.main.asyncAfter(deadline: .now() + life) { prune() }
        DispatchQueue.main.asyncAfter(deadline: .now() + cap) { prune() }
    }

    /// Drops finished plays (age 1480 ms, or 200 ms after being told to fade). Never called from a
    /// draw path; the painter also skips anything past its time, so a late prune shows nothing.
    private func prune() {
        let now = Date()
        let life: TimeInterval = TimeInterval(Self.lifeMs / 1000) - 0.005
        let fade: TimeInterval = TimeInterval(Self.fadeOutMs / 1000) - 0.005
        let kept: [BurstPlay] = plays.filter { p in
            if now.timeIntervalSince(p.start) >= life { return false }
            if let f = p.fadeStart, now.timeIntervalSince(f) >= fade { return false }
            return true
        }
        if kept.count != plays.count {
            plays = kept
        }
    }

    // MARK: Families

    enum Family {
        case love, fire, party, sad, standard
    }

    /// Which burst an emoji gets. Compared with U+FE0F stripped. Love is checked first, so the
    /// heart on fire is love, not fire. Everything not listed is `.standard`.
    static func family(for emoji: String) -> Family {
        let key: String = burstStripVS16(emoji)
        if loveSet.contains(key) { return .love }
        if fireSet.contains(key) { return .fire }
        if partySet.contains(key) { return .party }
        if sadSet.contains(key) { return .sad }
        return .standard
    }

    private static let loveSet: Set<String> = burstKeySet(["😍", "❤️", "🥰", "😘", "💘", "💋", "❤️‍🔥", "🤗", "😇"])
    private static let fireSet: Set<String> = burstKeySet(["🔥", "⚡️", "😡", "🤬", "😈", "🌶️"])
    private static let partySet: Set<String> = burstKeySet(["🎉", "🥳", "🍾", "🏆", "🤩", "🎅", "🎄", "🎃", "☃️", "🦄"])
    private static let sadSet: Set<String> = burstKeySet(["😢", "😭", "💔", "😨", "😱", "🥺"])
}

// MARK: - Helpers (file private)

private func burstStripVS16(_ s: String) -> String {
    var out = String.UnicodeScalarView()
    for u in s.unicodeScalars where u.value != 0xFE0F {
        out.append(u)
    }
    return String(out)
}

private func burstKeySet(_ list: [String]) -> Set<String> {
    var set = Set<String>()
    for e in list {
        set.insert(burstStripVS16(e))
    }
    return set
}

private extension Color {
    /// 0xRRGGBB, sRGB. Labelled `burstHex` so it can never clash with a `Color(hex:)` elsewhere.
    init(burstHex hex: UInt32) {
        let r: Double = Double((hex >> 16) & 0xFF) / 255.0
        let g: Double = Double((hex >> 8) & 0xFF) / 255.0
        let b: Double = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1)
    }
}

private func burstClamp01(_ x: CGFloat) -> CGFloat {
    return min(max(x, 0), 1)
}

/// 1 - (1 - t)^3, input clamped to 0...1.
private func burstEaseOut(_ x: CGFloat) -> CGFloat {
    let t: CGFloat = burstClamp01(x)
    let k: CGFloat = 1 - t
    return 1 - k * k * k
}

private func burstLerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
    return a + (b - a) * t
}

private func bpt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
    return CGPoint(x: x, y: y)
}

/// Tiny fixed-seed generator so each family's layout is the same on every tap and every device.
private struct BurstLCG {
    var state: UInt64

    mutating func next() -> CGFloat {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        let top: UInt64 = state >> 11
        return CGFloat(Double(top) / 9007199254740992.0)
    }
}

// MARK: - Model

private struct BurstPlay: Equatable {
    let id: Int
    let start: Date
    var fadeStart: Date?
}

private enum BurstKind {
    case loveHeart, heart, butterfly, bubble, star, teardrop, flame, confetti, ember
}

private struct BurstParticle {
    let kind: BurstKind
    let color: Color
    let spark: Color
    let angle: CGFloat
    let startR: CGFloat
    let endR: CGFloat
    let size: CGFloat
    let turn: CGFloat
    let phase: CGFloat
    let early: Bool
}

private struct BurstBlob {
    let angle: CGFloat
    let size: CGFloat
    let endR: CGFloat
    let color: Color
}

private struct BurstDot {
    let angle: CGFloat
    let r0: CGFloat
}

private struct BurstSpec {
    let kind: BurstKind
    let color: UInt32
    let minSize: CGFloat
    let maxSize: CGFloat
}

private struct BurstTheme {
    let glowGradient: Gradient
    let glow: Color
    let rim: Color
    let ring: Color
    let blobs: [BurstBlob]
    let dots: [BurstDot]
    let particles: [BurstParticle]
    let falls: Bool

    static func forFamily(_ f: StoryReactionBurst.Family) -> BurstTheme {
        switch f {
        case .love: return love
        case .fire: return fire
        case .party: return party
        case .sad: return sad
        case .standard: return standard
        }
    }

    static let love: BurstTheme = make(
        seed: 0x4C4F5645, glow: 0xFF7AB6, rim: 0xFFD84D, ring: 0x8BE04E,
        blobColors: [0xFF9F2E, 0xFF4D4D, 0xFF6FA8],
        specs: repeatSpec(BurstSpec(kind: .loveHeart, color: 0xFF6FA8, minSize: 0.38, maxSize: 0.46), 7)
            + repeatSpec(BurstSpec(kind: .butterfly, color: 0x4DA3FF, minSize: 0.32, maxSize: 0.32), 3)
            + repeatSpec(BurstSpec(kind: .butterfly, color: 0xD65CFF, minSize: 0.32, maxSize: 0.32), 2)
            + [BurstSpec(kind: .bubble, color: 0xFF9F2E, minSize: 0.2, maxSize: 0.26),
               BurstSpec(kind: .bubble, color: 0xFF6FA8, minSize: 0.2, maxSize: 0.26)],
        falls: false)

    static let fire: BurstTheme = make(
        seed: 0x46495245, glow: 0xFFB347, rim: 0xFFE066, ring: 0xFF7A00,
        blobColors: [0xFF7A00, 0xFF3B30, 0xFFD23F],
        specs: repeatSpec(BurstSpec(kind: .flame, color: 0xFF5A1F, minSize: 0.36, maxSize: 0.44), 8)
            + repeatSpec(BurstSpec(kind: .ember, color: 0xFFD25A, minSize: 0.16, maxSize: 0.22), 6),
        falls: false)

    static let party: BurstTheme = make(
        seed: 0x50415254, glow: 0xFFE27A, rim: 0xFFFFFF, ring: 0xFFC400,
        blobColors: [0xFF4D6D, 0x4DA3FF, 0xFFD23F, 0x7BE07B, 0xB46CFF],
        specs: [BurstSpec(kind: .confetti, color: 0xFF4D6D, minSize: 0.3, maxSize: 0.36),
                BurstSpec(kind: .confetti, color: 0x4DA3FF, minSize: 0.3, maxSize: 0.36),
                BurstSpec(kind: .confetti, color: 0xFFD23F, minSize: 0.3, maxSize: 0.36),
                BurstSpec(kind: .confetti, color: 0x7BE07B, minSize: 0.3, maxSize: 0.36),
                BurstSpec(kind: .confetti, color: 0xB46CFF, minSize: 0.3, maxSize: 0.36),
                BurstSpec(kind: .confetti, color: 0xFF4D6D, minSize: 0.3, maxSize: 0.36),
                BurstSpec(kind: .confetti, color: 0x4DA3FF, minSize: 0.3, maxSize: 0.36),
                BurstSpec(kind: .confetti, color: 0xFFD23F, minSize: 0.3, maxSize: 0.36),
                BurstSpec(kind: .confetti, color: 0x7BE07B, minSize: 0.3, maxSize: 0.36),
                BurstSpec(kind: .confetti, color: 0xB46CFF, minSize: 0.3, maxSize: 0.36)]
            + repeatSpec(BurstSpec(kind: .star, color: 0xFFD23F, minSize: 0.3, maxSize: 0.36), 4),
        falls: false)

    static let sad: BurstTheme = make(
        seed: 0x53414421, glow: 0x9CD3FF, rim: 0xFFFFFF, ring: 0x5AB8FF,
        blobColors: [0x5AB8FF, 0x9CD3FF, 0x3D8BFF],
        specs: repeatSpec(BurstSpec(kind: .teardrop, color: 0x5AB8FF, minSize: 0.28, maxSize: 0.34), 8)
            + repeatSpec(BurstSpec(kind: .bubble, color: 0x9CD3FF, minSize: 0.16, maxSize: 0.22), 6),
        falls: true)

    static let standard: BurstTheme = make(
        seed: 0x44454641, glow: 0xFFF3A0, rim: 0xFFFFFF, ring: 0x8BE04E,
        blobColors: [0xFF9F2E, 0xFF4D4D, 0x4DA3FF, 0xB46CFF],
        specs: [BurstSpec(kind: .bubble, color: 0xFF9F2E, minSize: 0.22, maxSize: 0.28),
                BurstSpec(kind: .bubble, color: 0xFF4D4D, minSize: 0.22, maxSize: 0.28),
                BurstSpec(kind: .bubble, color: 0x4DA3FF, minSize: 0.22, maxSize: 0.28),
                BurstSpec(kind: .bubble, color: 0xB46CFF, minSize: 0.22, maxSize: 0.28),
                BurstSpec(kind: .bubble, color: 0xFF9F2E, minSize: 0.22, maxSize: 0.28),
                BurstSpec(kind: .bubble, color: 0x4DA3FF, minSize: 0.22, maxSize: 0.28)]
            + repeatSpec(BurstSpec(kind: .star, color: 0xFFD23F, minSize: 0.3, maxSize: 0.36), 6)
            + repeatSpec(BurstSpec(kind: .heart, color: 0xFF4D6D, minSize: 0.3, maxSize: 0.36), 2),
        falls: false)

    private static func repeatSpec(_ spec: BurstSpec, _ count: Int) -> [BurstSpec] {
        return [BurstSpec](repeating: spec, count: count)
    }

    /// Builds one family's fixed layout. Particle slot `i` (evenly spaced round the circle) takes
    /// spec `(i * 5) % n`, which mixes the kinds round the ring (5 and 14 share no factor).
    private static func make(seed: UInt64, glow: UInt32, rim: UInt32, ring: UInt32,
                             blobColors: [UInt32], specs: [BurstSpec], falls: Bool) -> BurstTheme {
        var rng = BurstLCG(state: seed)
        let twoPi: CGFloat = CGFloat.pi * 2

        var particles: [BurstParticle] = []
        let n: Int = specs.count
        for i in 0..<n {
            let spec: BurstSpec = specs[(i * 5) % n]
            let step: CGFloat = twoPi / CGFloat(n)
            let jitter: CGFloat = (rng.next() - 0.5) * 0.5 * step
            let angle: CGFloat = (CGFloat(i) + 0.5) * step - CGFloat.pi / 2 + jitter
            let startR: CGFloat = 1.2 + rng.next() * 0.6
            let endR: CGFloat = 2.6 + rng.next() * 1.0
            let size: CGFloat = burstLerp(spec.minSize, spec.maxSize, rng.next())
            let turnDeg: CGFloat = (rng.next() * 2 - 1) * 25
            let phase: CGFloat = rng.next() * twoPi
            let color: Color = spec.kind == .loveHeart ? Color(burstHex: 0x3A1020) : Color(burstHex: spec.color)
            particles.append(BurstParticle(kind: spec.kind, color: color, spark: Color(burstHex: spec.color),
                                           angle: angle, startR: startR, endR: endR, size: size,
                                           turn: turnDeg * CGFloat.pi / 180, phase: phase,
                                           early: i % 4 == 0))
        }

        var blobs: [BurstBlob] = []
        for i in 0..<9 {
            let step: CGFloat = twoPi / 9
            let angle: CGFloat = (CGFloat(i) + 0.5) * step + (rng.next() - 0.5) * 0.6 * step
            let size: CGFloat = 0.07 + rng.next() * 0.07
            let endR: CGFloat = 2.2 + rng.next() * 0.3
            let hex: UInt32 = blobColors.isEmpty ? 0xFFFFFF : blobColors[i % blobColors.count]
            blobs.append(BurstBlob(angle: angle, size: size, endR: endR, color: Color(burstHex: hex)))
        }

        var dots: [BurstDot] = []
        for i in 0..<6 {
            let angle: CGFloat = CGFloat(i) / 6 * twoPi + rng.next() * 0.8
            let r0: CGFloat = 0.3 + rng.next() * 0.4
            dots.append(BurstDot(angle: angle, r0: r0))
        }

        let glowColor: Color = Color(burstHex: glow)
        let gradient = Gradient(colors: [glowColor.opacity(0.85), glowColor.opacity(0)])
        return BurstTheme(glowGradient: gradient, glow: glowColor, rim: Color(burstHex: rim),
                          ring: Color(burstHex: ring), blobs: blobs, dots: dots,
                          particles: particles, falls: falls)
    }
}

// MARK: - Art (our own unit paths, centred on 0,0, about 1 x 1)

private enum BurstArt {
    static let heart: Path = {
        var p = Path()
        p.move(to: bpt(0, 0.38))
        p.addCurve(to: bpt(-0.5, -0.06), control1: bpt(-0.12, 0.28), control2: bpt(-0.5, 0.12))
        p.addCurve(to: bpt(0, -0.24), control1: bpt(-0.5, -0.44), control2: bpt(-0.06, -0.46))
        p.addCurve(to: bpt(0.5, -0.06), control1: bpt(0.06, -0.46), control2: bpt(0.5, -0.44))
        p.addCurve(to: bpt(0, 0.38), control1: bpt(0.5, 0.12), control2: bpt(0.12, 0.28))
        p.closeSubpath()
        return p
    }()

    static let heartShine: Path = Path(ellipseIn: CGRect(x: -0.34, y: -0.3, width: 0.18, height: 0.11))

    static let wings: Path = {
        var p = Path()
        p.addEllipse(in: CGRect(x: -0.5, y: -0.44, width: 0.46, height: 0.46))
        p.addEllipse(in: CGRect(x: 0.04, y: -0.44, width: 0.46, height: 0.46))
        p.addEllipse(in: CGRect(x: -0.4, y: -0.02, width: 0.36, height: 0.36))
        p.addEllipse(in: CGRect(x: 0.04, y: -0.02, width: 0.36, height: 0.36))
        return p
    }()

    static let wingShine: Path = {
        var p = Path()
        p.addEllipse(in: CGRect(x: -0.4, y: -0.36, width: 0.14, height: 0.1))
        p.addEllipse(in: CGRect(x: 0.26, y: -0.36, width: 0.14, height: 0.1))
        return p
    }()

    static let butterflyBody: Path = Path(roundedRect: CGRect(x: -0.045, y: -0.34, width: 0.09, height: 0.66),
                                          cornerRadius: 0.045)

    static let disc: Path = Path(ellipseIn: CGRect(x: -0.5, y: -0.5, width: 1, height: 1))
    static let discShine: Path = Path(ellipseIn: CGRect(x: -0.3, y: -0.32, width: 0.26, height: 0.2))

    static let star: Path = {
        var p = Path()
        for i in 0..<10 {
            let rad: CGFloat = i % 2 == 0 ? 0.5 : 0.21
            let a: CGFloat = CGFloat(i) * CGFloat.pi / 5 - CGFloat.pi / 2
            let pt: CGPoint = bpt(cos(a) * rad, sin(a) * rad + 0.04)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        return p
    }()

    static let sparkle: Path = {
        var p = Path()
        p.move(to: bpt(0, -0.5))
        p.addQuadCurve(to: bpt(0.5, 0), control: bpt(0.07, -0.07))
        p.addQuadCurve(to: bpt(0, 0.5), control: bpt(0.07, 0.07))
        p.addQuadCurve(to: bpt(-0.5, 0), control: bpt(-0.07, 0.07))
        p.addQuadCurve(to: bpt(0, -0.5), control: bpt(-0.07, -0.07))
        p.closeSubpath()
        return p
    }()

    static let teardrop: Path = {
        var p = Path()
        p.move(to: bpt(0, -0.5))
        p.addCurve(to: bpt(0.32, 0.15), control1: bpt(0.12, -0.25), control2: bpt(0.32, -0.05))
        p.addCurve(to: bpt(0, 0.47), control1: bpt(0.32, 0.33), control2: bpt(0.18, 0.47))
        p.addCurve(to: bpt(-0.32, 0.15), control1: bpt(-0.18, 0.47), control2: bpt(-0.32, 0.33))
        p.addCurve(to: bpt(0, -0.5), control1: bpt(-0.32, -0.05), control2: bpt(-0.12, -0.25))
        p.closeSubpath()
        return p
    }()

    static let flame: Path = {
        var p = Path()
        p.move(to: bpt(0.04, -0.5))
        p.addCurve(to: bpt(0.3, 0.18), control1: bpt(0.1, -0.22), control2: bpt(0.38, -0.08))
        p.addCurve(to: bpt(0, 0.48), control1: bpt(0.3, 0.38), control2: bpt(0.16, 0.48))
        p.addCurve(to: bpt(-0.3, 0.18), control1: bpt(-0.16, 0.48), control2: bpt(-0.3, 0.38))
        p.addCurve(to: bpt(-0.08, -0.16), control1: bpt(-0.3, 0.02), control2: bpt(-0.18, -0.08))
        p.addCurve(to: bpt(0.04, -0.5), control1: bpt(-0.02, -0.26), control2: bpt(0.06, -0.36))
        p.closeSubpath()
        return p
    }()

    static let confetti: Path = Path(roundedRect: CGRect(x: -0.12, y: -0.5, width: 0.24, height: 1.0),
                                     cornerRadius: 0.05)

    static let rainbow: Gradient = Gradient(colors: [
        Color(burstHex: 0xFF3B30), Color(burstHex: 0xFF9500), Color(burstHex: 0xFFD60A),
        Color(burstHex: 0x34C759), Color(burstHex: 0x0A84FF), Color(burstHex: 0xFF6FA8),
        Color(burstHex: 0xFF3B30),
    ])

    static let flameFill: Gradient = Gradient(colors: [Color(burstHex: 0xFF5A1F), Color(burstHex: 0xFFC23D)])

    static let shine: Color = Color.white.opacity(0.55)
    static let bodyColor: Color = Color(burstHex: 0x2A2340)
}

// MARK: - Painter (pure function of time)

private enum BurstPainter {
    static func paint(_ gc: inout GraphicsContext, size: CGSize, now: Date, plays: [BurstPlay],
                      theme: BurstTheme, r: CGFloat) {
        guard r > 0 else { return }
        for p in plays {
            let ms: CGFloat = CGFloat(now.timeIntervalSince(p.start) * 1000)
            if ms < 0 || ms >= StoryReactionBurst.lifeMs || ms >= StoryReactionBurst.hardCapMs { continue }
            var alpha: CGFloat = 1
            if let f = p.fadeStart {
                let fm: CGFloat = CGFloat(now.timeIntervalSince(f) * 1000)
                alpha = 1 - burstClamp01(fm / StoryReactionBurst.fadeOutMs)
                if alpha <= 0 { continue }
            }
            var g = gc
            g.opacity = Double(alpha)
            g.translateBy(x: size.width / 2, y: size.height / 2)
            paintPlay(&g, t: ms, theme: theme, r: r)
        }
    }

    private static func paintPlay(_ gc: inout GraphicsContext, t: CGFloat, theme: BurstTheme, r: CGFloat) {
        glow(&gc, t: t, theme: theme, r: r)
        ring(&gc, t: t, theme: theme, r: r)
        blobs(&gc, t: t, theme: theme, r: r)
        particles(&gc, t: t, theme: theme, r: r)
    }

    // A: glow inside the bubble.
    private static func glow(_ gc: inout GraphicsContext, t: CGFloat, theme: BurstTheme, r: CGFloat) {
        if t >= 300 { return }
        let a: CGFloat
        if t < 50 {
            a = t / 50
        } else if t < 120 {
            a = 1
        } else {
            a = 1 - (t - 120) / 180
        }
        if a <= 0 { return }
        var g = gc
        g.opacity *= Double(a)
        let rr: CGFloat = 0.95 * r
        let disc = Path(ellipseIn: CGRect(x: -rr, y: -rr, width: rr * 2, height: rr * 2))
        g.fill(disc, with: .radialGradient(theme.glowGradient, center: .zero, startRadius: 0, endRadius: rr))
        g.stroke(disc, with: .color(theme.rim), lineWidth: 0.06 * r)
    }

    // B: spiky splash ring.
    private static func ring(_ gc: inout GraphicsContext, t: CGFloat, theme: BurstTheme, r: CGFloat) {
        if t < 60 || t >= 330 { return }
        let radR: CGFloat
        if t < 117 {
            radR = burstLerp(0.9, 1.7, burstEaseOut((t - 60) / 57))
        } else if t < 230 {
            radR = burstLerp(1.7, 2.0, burstEaseOut((t - 117) / 113))
        } else {
            radR = 2.0
        }
        let ringR: CGFloat = radR * r
        let lw: CGFloat = burstLerp(0.16, 0.05, burstClamp01((t - 60) / 270)) * r
        let breakUp: CGFloat = t < 230 ? 0 : burstClamp01((t - 230) / 100)
        let a: CGFloat = 1 - breakUp
        if a <= 0 { return }

        var g = gc
        g.opacity *= Double(a)

        let circle = Path(ellipseIn: CGRect(x: -ringR, y: -ringR, width: ringR * 2, height: ringR * 2))
        if breakUp > 0 {
            let period: CGFloat = CGFloat.pi * 2 * ringR / 14
            let gap: CGFloat = period * 0.75 * breakUp
            let style = StrokeStyle(lineWidth: lw, lineCap: .round, dash: [max(period - gap, 0.01), max(gap, 0.01)])
            g.stroke(circle, with: .color(theme.ring), style: style)
        } else {
            g.stroke(circle, with: .color(theme.ring), lineWidth: lw)
        }

        var spikes = Path()
        let halfAngle: CGFloat = (lw * 0.9 + 0.03 * r) / max(ringR, 0.001)
        for i in 0..<14 {
            let ang: CGFloat = CGFloat(i) / 14 * CGFloat.pi * 2
            let baseLen: CGFloat = i % 2 == 0 ? 0.22 : 0.12
            let len: CGFloat = baseLen * r * (1 - 0.5 * breakUp)
            let tipR: CGFloat = ringR + len
            spikes.move(to: bpt(cos(ang - halfAngle) * ringR, sin(ang - halfAngle) * ringR))
            spikes.addLine(to: bpt(cos(ang) * tipR, sin(ang) * tipR))
            spikes.addLine(to: bpt(cos(ang + halfAngle) * ringR, sin(ang + halfAngle) * ringR))
            spikes.closeSubpath()
        }
        g.fill(spikes, with: .color(theme.ring))
    }

    // C: glossy blobs on the ring, and pink dots inside the bubble.
    private static func blobs(_ gc: inout GraphicsContext, t: CGFloat, theme: BurstTheme, r: CGFloat) {
        if t < 130 || t >= 420 { return }
        let a: CGFloat
        if t < 160 {
            a = (t - 130) / 30
        } else if t < 330 {
            a = 1
        } else {
            a = 1 - (t - 330) / 90
        }
        if a > 0 {
            var g = gc
            g.opacity *= Double(a)
            let u: CGFloat = burstEaseOut((t - 130) / 170)
            for b in theme.blobs {
                let d: CGFloat = burstLerp(1.5, b.endR, u) * r
                let rad: CGFloat = b.size * r
                glossyDisc(&g, at: bpt(cos(b.angle) * d, sin(b.angle) * d), radius: rad, color: b.color)
            }
        }

        if t < 230 {
            let k: CGFloat = burstClamp01((t - 130) / 100)
            let da: CGFloat = k < 0.3 ? k / 0.3 : 1 - (k - 0.3) / 0.7
            if da > 0 {
                var g = gc
                g.opacity *= Double(da)
                let dr: CGFloat = 0.04 * r
                var dotsPath = Path()
                for d in theme.dots {
                    let dist: CGFloat = burstLerp(d.r0, d.r0 + 0.2, k) * r
                    let c: CGPoint = bpt(cos(d.angle) * dist, sin(d.angle) * dist)
                    dotsPath.addEllipse(in: CGRect(x: c.x - dr, y: c.y - dr, width: dr * 2, height: dr * 2))
                }
                g.fill(dotsPath, with: .color(theme.glow))
            }
        }
    }

    // D, E, F: drifting particles, sparkle morph, twinkle and fade.
    private static func particles(_ gc: inout GraphicsContext, t: CGFloat, theme: BurstTheme, r: CGFloat) {
        let secs: CGFloat = t / 1000
        let riseK: CGFloat = t < 300 ? 0 : burstEaseOut((t - 300) / 900)
        let lift: CGFloat = riseK * (theme.falls ? 1.0 : -1.1) * r
        let twoPi: CGFloat = CGFloat.pi * 2

        var sparkA: CGFloat = 0
        var morph: CGFloat = 0
        if t >= 1100 {
            morph = burstClamp01((t - 1100) / 200)
            sparkA = morph
            if t >= 1300 {
                let f: CGFloat = burstClamp01((t - 1300) / 180)
                let flicker: CGFloat = 0.6 + 0.4 * cos(twoPi * 2 * f)
                sparkA = (1 - f) * flicker
            }
        }

        for p in theme.particles {
            var scale: CGFloat
            var alpha: CGFloat
            let dist: CGFloat
            var turn: CGFloat = 0
            var sway: CGFloat = 0
            var yOff: CGFloat = 0
            if t < 230 {
                if !p.early { continue }
                let k: CGFloat = t / 230
                scale = burstLerp(0.25, 0.5, k)
                alpha = burstClamp01(t / 50)
                dist = burstLerp(1.0, p.startR, burstEaseOut(k)) * r
            } else {
                let u: CGFloat = burstClamp01((t - 230) / 870)
                dist = burstLerp(p.startR, p.endR, burstEaseOut(u)) * r
                scale = burstLerp(0.5, 1.0, burstEaseOut((t - 230) / 170))
                alpha = p.early ? 1 : burstClamp01((t - 230) / 50)
                turn = p.turn * burstEaseOut(u)
                sway = 0.08 * r * sin(twoPi * (t - 230) / 1200 + p.phase)
                yOff = lift
            }
            if morph > 0 {
                scale = burstLerp(1.0, 0.35, morph)
                alpha = 1 - morph
            }

            let at: CGPoint = bpt(cos(p.angle) * dist + sway, sin(p.angle) * dist + yOff)
            if alpha > 0.01 {
                drawParticle(&gc, p, at: at, size: p.size * r * scale, rotation: turn, alpha: alpha, secs: secs)
            }
            if sparkA > 0.01 {
                drawSparkle(&gc, at: at, size: 0.28 * r, color: p.spark, alpha: sparkA, spin: turn)
            }
        }
    }

    private static func glossyDisc(_ gc: inout GraphicsContext, at c: CGPoint, radius: CGFloat, color: Color) {
        if radius <= 0 { return }
        var g = gc
        g.translateBy(x: c.x, y: c.y)
        g.scaleBy(x: radius * 2, y: radius * 2)
        g.fill(BurstArt.disc, with: .color(color))
        g.fill(BurstArt.discShine, with: .color(BurstArt.shine))
    }

    private static func drawParticle(_ gc: inout GraphicsContext, _ p: BurstParticle, at: CGPoint, size: CGFloat,
                                     rotation: CGFloat, alpha: CGFloat, secs: CGFloat) {
        if size <= 0.01 { return }
        var g = gc
        g.opacity *= Double(alpha)
        g.translateBy(x: at.x, y: at.y)
        g.rotate(by: .radians(Double(rotation)))
        g.scaleBy(x: size, y: size)
        let twoPi: CGFloat = CGFloat.pi * 2

        switch p.kind {
        case .loveHeart:
            g.fill(BurstArt.heart, with: .color(p.color))
            g.stroke(BurstArt.heart,
                     with: .conicGradient(BurstArt.rainbow, center: .zero, angle: .radians(Double(secs * 2 + p.phase))),
                     lineWidth: 0.09)
            g.fill(BurstArt.heartShine, with: .color(BurstArt.shine))
        case .heart:
            g.fill(BurstArt.heart, with: .color(p.color))
            g.fill(BurstArt.heartShine, with: .color(BurstArt.shine))
        case .butterfly:
            // Wing flap: scaleX 1 -> 0.4 -> 1 at 6 Hz.
            let flap: CGFloat = 0.7 + 0.3 * cos(twoPi * 6 * secs + p.phase)
            var w = g
            w.scaleBy(x: flap, y: 1)
            w.fill(BurstArt.wings, with: .color(p.color))
            w.fill(BurstArt.wingShine, with: .color(BurstArt.shine))
            g.fill(BurstArt.butterflyBody, with: .color(BurstArt.bodyColor))
        case .bubble, .ember:
            g.fill(BurstArt.disc, with: .color(p.color))
            g.fill(BurstArt.discShine, with: .color(BurstArt.shine))
        case .star:
            g.fill(BurstArt.star, with: .color(p.color))
        case .teardrop:
            g.fill(BurstArt.teardrop, with: .color(p.color))
            g.fill(BurstArt.discShine, with: .color(BurstArt.shine))
        case .flame:
            g.fill(BurstArt.flame,
                   with: .linearGradient(BurstArt.flameFill, startPoint: bpt(0, 0.5), endPoint: bpt(0, -0.5)))
        case .confetti:
            // Flip by scaleY; never exactly 0 so the transform stays invertible.
            let raw: CGFloat = cos(twoPi * 2.5 * secs + p.phase)
            let flip: CGFloat = raw >= 0 ? max(raw, 0.08) : min(raw, -0.08)
            var c = g
            c.scaleBy(x: 1, y: flip)
            c.fill(BurstArt.confetti, with: .color(p.color))
        }
    }

    private static func drawSparkle(_ gc: inout GraphicsContext, at: CGPoint, size: CGFloat, color: Color,
                                    alpha: CGFloat, spin: CGFloat) {
        if size <= 0.01 { return }
        var g = gc
        g.opacity *= Double(alpha)
        g.translateBy(x: at.x, y: at.y)
        g.rotate(by: .radians(Double(spin * 0.5)))
        g.scaleBy(x: size, y: size)
        g.fill(BurstArt.sparkle, with: .color(color))
        var core = g
        core.scaleBy(x: 0.5, y: 0.5)
        core.fill(BurstArt.sparkle, with: .color(Color.white))
    }
}

// MARK: - Preview

#if DEBUG
struct StoryReactionBurstPreviewHost: View {
    @State private var fire: Int = 0
    @State private var pick: Int = 0
    private let samples: [String] = ["😍", "🔥", "🎉", "😢", "👍"]

    var body: some View {
        VStack(spacing: 24) {
            ZStack {
                Circle().fill(Color.white).frame(width: 110, height: 110)
                Text(samples[pick]).font(.system(size: 60))
                StoryReactionBurst(emoji: samples[pick], side: 110, fire: fire)
            }
            .frame(width: 374, height: 374)
            HStack(spacing: 16) {
                ForEach(0..<samples.count, id: \.self) { i in
                    Button(samples[i]) {
                        pick = i
                        fire += 1
                    }
                    .font(.system(size: 30))
                }
            }
            Button("Fire") { fire += 1 }
                .font(.headline)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.15))
    }
}

struct StoryReactionBurst_Previews: PreviewProvider {
    static var previews: some View {
        StoryReactionBurstPreviewHost()
    }
}
#endif
