import SwiftUI
import UIKit

/// The burst that plays around a story reaction sticker when a viewer taps it.
///
/// Owner order, 2026-12-03, second pass ("the effect is still not the same, go deep, copy that
/// 100%"): the first version drew 10-17 pt flat shapes that flew out to the top of the screen. This
/// one was re-measured frame by frame at 60 fps from his recording of the reference app (spec:
/// scratchpad badgefx/SPEC.md). What is copied is the BEHAVIOUR only (timing, size, distance,
/// density). Every shape is our own drawing, made in code below; no art or animation file came from
/// the reference app.
///
/// Units: w = the sticker's side; the white bubble body is 0.89 w across. Reference: w = 125 pt.
/// T0 = the tap. Radii are from the sticker centre. Everything is drawn OVER the bubble.
/// - A   17-300 ms  glow over the bubble and emoji: radius 0.28 w -> 0.5 w by 83, out by 300.
/// - B   90-420 ms  jagged 16-spike ring, green -> teal (tips 0.64 w @133 -> 0.8 w @200), then a
///                  thin wavy line, teal -> blue -> purple, 0.82 w -> 1.08 w, gone at 420.
/// - C  170-460 ms  18 soft blobs, olive -> orange -> red, 0.13-0.17 w, out to ~1.05 w, shrinking.
///                  10 purple dots 0.05 w, 0.8 w -> 1.3 w, 330-620 ms.
/// - D  150-1350 ms 20 big particles: hearts 0.30-0.37 w (dark glossy body, rainbow rim), blue
///                  butterflies 0.36-0.42 w (flapping), magenta butterflies and glass hearts on the
///                  bubble rim. Pop in 0.2 -> 1.08 -> 1.0 over 170 ms, drift out to 0.8-1.45 w while
///                  the cloud rises 0.25 w. Hearts turn to glass 1000-1180 and fade by 1300.
/// - E  980-1450 ms 26 four-point sparkles, 0.04-0.1 w, twinkle once and go.
/// Removed at 1550 ms. A re-tap fades the running one over 200 ms; at most 2 run at once.
///
/// Built from Core Animation layers with one animation group each: nothing is redrawn per frame and
/// nothing ticks while idle. Reduce Motion: the glow only (the "press"), no movement.
///
/// The view's frame is `side * 3.4` square (the contract with the caller); the layers overflow it
/// (the far particles reach about 1.8 w). Do not put `.clipped()` on this view.
struct StoryReactionBurst: View {
    let emoji: String
    let side: CGFloat
    let fire: Int

    init(emoji: String, side: CGFloat, fire: Int) {
        self.emoji = emoji
        self.side = side
        self.fire = fire
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let s: CGFloat = max(side, 0)
        BurstLayerHost(emoji: emoji, side: s, fire: fire, reduceMotion: reduceMotion)
            .frame(width: s * 3.4, height: s * 3.4)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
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

// MARK: - Host

/// Plays one burst per change of `fire`. The first value seen is only remembered, so a first
/// appear or a story change never plays one.
private struct BurstLayerHost: UIViewRepresentable {
    let emoji: String
    let side: CGFloat
    let fire: Int
    let reduceMotion: Bool

    final class Coordinator {
        var lastFire: Int?
    }

    func makeCoordinator() -> Coordinator {
        return Coordinator()
    }

    func makeUIView(context: Context) -> BurstHostView {
        let v = BurstHostView(frame: .zero)
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.isOpaque = false
        v.clipsToBounds = false
        context.coordinator.lastFire = fire
        return v
    }

    func updateUIView(_ uiView: BurstHostView, context: Context) {
        let c = context.coordinator
        guard let last = c.lastFire else {
            c.lastFire = fire
            return
        }
        guard fire != last else { return }
        c.lastFire = fire
        uiView.play(family: StoryReactionBurst.family(for: emoji), side: side, reduceMotion: reduceMotion)
    }

    static func dismantleUIView(_ uiView: BurstHostView, coordinator: Coordinator) {
        uiView.stopAll()
    }
}

final class BurstHostView: UIView {
    /// The running bursts, oldest first. Each is one container layer at this view's centre.
    private var plays: [CALayer] = []

    static let lifeMs: Double = 1500
    static let removeAfter: TimeInterval = 1.55
    static let retapFade: TimeInterval = 0.2
    static let maxPlays: Int = 2

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        for p in plays {
            p.position = c
        }
        CATransaction.commit()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            stopAll()
        }
    }

    func stopAll() {
        for p in plays {
            p.removeAllAnimations()
            p.removeFromSuperlayer()
        }
        plays = []
    }

    func play(family: StoryReactionBurst.Family, side: CGFloat, reduceMotion: Bool) {
        guard side > 1, window != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // A re-tap: the one still running fades out over 200 ms while the new one starts from 0.
        for old in plays where old.value(forKey: "burstFading") == nil {
            old.setValue(true, forKey: "burstFading")
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.duration = Self.retapFade
            old.opacity = 0
            old.add(fade, forKey: "burstRetapFade")
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.retapFade) { [weak self, weak old] in
                guard let self, let old else { return }
                self.remove(old)
            }
        }
        while plays.count >= Self.maxPlays {
            let first = plays.removeFirst()
            first.removeAllAnimations()
            first.removeFromSuperlayer()
        }

        let container = CALayer()
        container.bounds = .zero
        container.position = CGPoint(x: bounds.midX, y: bounds.midY)
        layer.addSublayer(container)
        plays.append(container)
        let t0: CFTimeInterval = container.convertTime(CACurrentMediaTime(), from: nil)
        BurstBuilder.build(into: container, family: family, side: side, reduceMotion: reduceMotion, t0: t0)
        CATransaction.commit()

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.removeAfter) { [weak self, weak container] in
            guard let self, let container else { return }
            self.remove(container)
        }
    }

    private func remove(_ p: CALayer) {
        p.removeAllAnimations()
        p.removeFromSuperlayer()
        plays.removeAll { $0 === p }
    }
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

private func bcolor(_ hex: UInt32, _ alpha: CGFloat = 1) -> UIColor {
    let r: CGFloat = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g: CGFloat = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b: CGFloat = CGFloat(hex & 0xFF) / 255.0
    return UIColor(red: r, green: g, blue: b, alpha: alpha)
}

private func bclamp01(_ x: CGFloat) -> CGFloat {
    return min(max(x, 0), 1)
}

/// 1 - (1 - t)^3.
private func bEaseOut(_ x: CGFloat) -> CGFloat {
    let k: CGFloat = 1 - bclamp01(x)
    return 1 - k * k * k
}

/// Smoothstep.
private func bEaseInOut(_ x: CGFloat) -> CGFloat {
    let t: CGFloat = bclamp01(x)
    return t * t * (3 - 2 * t)
}

private func blerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
    return a + (b - a) * t
}

/// Tiny fixed-seed generator so each family's layout is the same on every tap and every device.
private struct BurstLCG {
    var state: UInt64

    mutating func next() -> CGFloat {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        let top: UInt64 = state >> 11
        return CGFloat(Double(top) / 9007199254740992.0)
    }

    mutating func range(_ r: ClosedRange<CGFloat>) -> CGFloat {
        return blerp(r.lowerBound, r.upperBound, next())
    }
}

// MARK: - Keyframes

/// One keyframe track over the whole burst life. `ms` are times after the tap; they are clamped to
/// the life and made non-decreasing, and the track is padded to start at 0 and end at the life
/// holding its first and last values, so every track has keyTimes 0...1 as Core Animation expects.
private func bkf(_ keyPath: String, _ values: [Any], _ ms: [Double]) -> CAKeyframeAnimation {
    let life: Double = BurstHostView.lifeMs
    var vals: [Any] = values
    var times: [Double] = []
    var prev: Double = 0
    for m in ms {
        let c: Double = max(prev, min(max(m, 0), life))
        times.append(c)
        prev = c
    }
    if let first = times.first, first > 0, let v0 = vals.first {
        times.insert(0, at: 0)
        vals.insert(v0, at: 0)
    }
    if let last = times.last, last < life, let vl = vals.last {
        times.append(life)
        vals.append(vl)
    }
    let a = CAKeyframeAnimation(keyPath: keyPath)
    a.values = vals
    a.keyTimes = times.map { NSNumber(value: $0 / life) }
    a.duration = life / 1000
    a.calculationMode = .linear
    return a
}

/// Adds the tracks to `layer` as one group that starts at `t0` and holds its last frame.
private func brun(_ layer: CALayer, _ tracks: [CAAnimation], t0: CFTimeInterval) {
    let g = CAAnimationGroup()
    g.animations = tracks
    g.duration = BurstHostView.lifeMs / 1000
    g.beginTime = t0
    g.fillMode = .both
    g.isRemovedOnCompletion = false
    layer.add(g, forKey: "burst")
}

// MARK: - Art (our own drawings)

private enum BurstShape {
    case heart, star, flame, tear, bubble, butterfly, confetti
}

/// How one shape is painted: a vertical body gradient, an optional glow low inside, a gradient rim
/// and a white shine at the top left.
private struct BurstStyle {
    let name: String
    let top: UIColor
    let bottom: UIColor
    let glow: UIColor?
    let rim: [UIColor]
    let rimWidth: CGFloat
    let shine: CGFloat
    let core: UIColor?

    static let rainbowRim: [UIColor] = [bcolor(0x39D5FF), bcolor(0xFFE45C), bcolor(0xFF4FD8), bcolor(0x7B61FF)]

    /// The dark glossy body with the rainbow rim (the hearts of the love burst).
    static let dark = BurstStyle(name: "dark", top: bcolor(0x3A1450), bottom: bcolor(0x0E0A16),
                                 glow: bcolor(0xFF3FD0, 0.6), rim: rainbowRim, rimWidth: 0.075,
                                 shine: 0.55, core: nil)
    /// What a particle turns into before it goes: see-through, faint rim.
    static let glass = BurstStyle(name: "glass", top: UIColor(white: 1, alpha: 0.30),
                                  bottom: UIColor(white: 1, alpha: 0.06), glow: bcolor(0xFF7FE0, 0.25),
                                  rim: [UIColor(white: 1, alpha: 0.75), bcolor(0xFF9FE8, 0.55), bcolor(0x9FE8FF, 0.55)],
                                  rimWidth: 0.05, shine: 0.6, core: nil)
    static let lavender = BurstStyle(name: "lavender", top: bcolor(0xF1E4FF, 0.9), bottom: bcolor(0xC7A6FF, 0.65),
                                     glow: nil, rim: [UIColor.white, bcolor(0xE0C3FF)], rimWidth: 0.06,
                                     shine: 0.7, core: nil)
    static let blueWing = BurstStyle(name: "blueWing", top: bcolor(0x5AC8FA), bottom: bcolor(0x0A6CFF),
                                     glow: nil, rim: [bcolor(0xBFEFFF), bcolor(0x64D2FF)], rimWidth: 0.05,
                                     shine: 0, core: bcolor(0x0B2A66))
    static let magentaWing = BurstStyle(name: "magentaWing", top: bcolor(0xFF7AF5), bottom: bcolor(0xC724E8),
                                        glow: nil, rim: [bcolor(0xFFD0FA), bcolor(0xF05CFF)], rimWidth: 0.05,
                                        shine: 0, core: bcolor(0x5A0A6B))
    static let flame = BurstStyle(name: "flame", top: bcolor(0xFFE066), bottom: bcolor(0xFF4D1A),
                                  glow: bcolor(0xFFF3A0, 0.55), rim: [bcolor(0xFFF3A0), bcolor(0xFF9F2E), bcolor(0xFF3B30)],
                                  rimWidth: 0.07, shine: 0.45, core: nil)
    static let gold = BurstStyle(name: "gold", top: bcolor(0xFFE680), bottom: bcolor(0xFFB300),
                                 glow: nil, rim: [UIColor.white, bcolor(0xFFD23F), bcolor(0xFF8A00)],
                                 rimWidth: 0.07, shine: 0.6, core: nil)
    static let tear = BurstStyle(name: "tear", top: bcolor(0x9CE0FF), bottom: bcolor(0x2F80ED),
                                 glow: nil, rim: [UIColor.white, bcolor(0x7FD8FF), bcolor(0x2F80ED)],
                                 rimWidth: 0.07, shine: 0.65, core: nil)

    static func confetti(_ hex: UInt32) -> BurstStyle {
        return BurstStyle(name: "confetti\(hex)", top: bcolor(hex), bottom: bcolor(hex).withAlphaComponent(0.85),
                          glow: nil, rim: [UIColor(white: 1, alpha: 0.7), bcolor(hex)], rimWidth: 0.06,
                          shine: 0.35, core: nil)
    }
}

private enum BurstArt {
    /// Drawn once per shape and style (72 pt at screen scale) and reused; main thread only.
    private static var cache: [String: CGImage] = [:]
    static let canvas: CGFloat = 72

    static func image(_ shape: BurstShape, _ style: BurstStyle) -> CGImage? {
        let key: String = "\(shape)-\(style.name)"
        if let hit = cache[key] { return hit }
        let made: CGImage? = render(shape, style)
        if let made { cache[key] = made }
        return made
    }

    private static func render(_ shape: BurstShape, _ style: BurstStyle) -> CGImage? {
        let px: CGFloat = canvas
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: px, height: px), format: format)
        let img: UIImage = renderer.image { ctx in
            let cg: CGContext = ctx.cgContext
            let rimW: CGFloat = px * style.rimWidth
            let inset: CGFloat = rimW / 2 + 1
            let box = CGRect(x: inset, y: inset, width: px - 2 * inset, height: px - 2 * inset)
            let path: CGPath = BurstPaths.path(shape, in: box)

            cg.saveGState()
            cg.addPath(path)
            cg.clip()
            linear(cg, [style.top, style.bottom], CGPoint(x: box.midX, y: box.minY), CGPoint(x: box.midX, y: box.maxY))
            if let glow = style.glow {
                let space = CGColorSpaceCreateDeviceRGB()
                let colors = [glow.cgColor, glow.withAlphaComponent(0).cgColor] as CFArray
                if let g = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
                    let c = CGPoint(x: box.midX, y: box.maxY - box.height * 0.3)
                    cg.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c,
                                          endRadius: box.width * 0.42, options: [])
                }
            }
            cg.restoreGState()

            if rimW > 0, !style.rim.isEmpty {
                cg.saveGState()
                cg.addPath(path)
                cg.setLineWidth(rimW)
                cg.setLineJoin(.round)
                cg.replacePathWithStrokedPath()
                cg.clip()
                linear(cg, style.rim, CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.maxY))
                cg.restoreGState()
            }

            if let core = style.core {
                // The butterfly's body: a dark capsule down the middle.
                let body = CGRect(x: box.midX - box.width * 0.045, y: box.minY + box.height * 0.2,
                                  width: box.width * 0.09, height: box.height * 0.62)
                cg.setFillColor(core.cgColor)
                cg.addPath(CGPath(roundedRect: body, cornerWidth: body.width / 2, cornerHeight: body.width / 2,
                                  transform: nil))
                cg.fillPath()
            }

            if style.shine > 0 {
                cg.saveGState()
                cg.addPath(path)
                cg.clip()
                let hl = CGRect(x: box.minX + box.width * 0.17, y: box.minY + box.height * 0.16,
                                width: box.width * 0.26, height: box.height * 0.16)
                cg.setFillColor(UIColor(white: 1, alpha: style.shine).cgColor)
                cg.fillEllipse(in: hl)
                cg.restoreGState()
            }
        }
        return img.cgImage
    }

    private static func linear(_ cg: CGContext, _ colors: [UIColor], _ from: CGPoint, _ to: CGPoint) {
        let space = CGColorSpaceCreateDeviceRGB()
        let list = colors.map { $0.cgColor } as CFArray
        guard let g = CGGradient(colorsSpace: space, colors: list, locations: nil) else { return }
        cg.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
}

private enum BurstPaths {
    static func path(_ shape: BurstShape, in r: CGRect) -> CGPath {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            return CGPoint(x: r.minX + r.width * x, y: r.minY + r.height * y)
        }
        let path = CGMutablePath()
        switch shape {
        case .heart:
            path.move(to: p(0.5, 0.92))
            path.addCurve(to: p(0.04, 0.38), control1: p(0.24, 0.74), control2: p(0.04, 0.6))
            path.addCurve(to: p(0.5, 0.2), control1: p(0.04, 0.06), control2: p(0.42, 0.02))
            path.addCurve(to: p(0.96, 0.38), control1: p(0.58, 0.02), control2: p(0.96, 0.06))
            path.addCurve(to: p(0.5, 0.92), control1: p(0.96, 0.6), control2: p(0.76, 0.74))
            path.closeSubpath()
        case .star:
            let c = p(0.5, 0.54)
            let outer: CGFloat = r.width * 0.5
            let inner: CGFloat = r.width * 0.25
            for i in 0..<10 {
                let a: CGFloat = -CGFloat.pi / 2 + CGFloat(i) * CGFloat.pi / 5
                let rad: CGFloat = i % 2 == 0 ? outer : inner
                let pt = CGPoint(x: c.x + cos(a) * rad, y: c.y + sin(a) * rad)
                if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
            path.closeSubpath()
        case .flame:
            path.move(to: p(0.5, 0.04))
            path.addCurve(to: p(0.86, 0.62), control1: p(0.6, 0.28), control2: p(0.88, 0.4))
            path.addCurve(to: p(0.5, 0.96), control1: p(0.86, 0.84), control2: p(0.7, 0.96))
            path.addCurve(to: p(0.14, 0.62), control1: p(0.3, 0.96), control2: p(0.14, 0.84))
            path.addCurve(to: p(0.36, 0.3), control1: p(0.14, 0.46), control2: p(0.28, 0.4))
            path.addCurve(to: p(0.5, 0.04), control1: p(0.42, 0.22), control2: p(0.5, 0.14))
            path.closeSubpath()
        case .tear:
            path.move(to: p(0.5, 0.04))
            path.addCurve(to: p(0.84, 0.64), control1: p(0.6, 0.24), control2: p(0.84, 0.44))
            path.addCurve(to: p(0.5, 0.96), control1: p(0.84, 0.84), control2: p(0.68, 0.96))
            path.addCurve(to: p(0.16, 0.64), control1: p(0.32, 0.96), control2: p(0.16, 0.84))
            path.addCurve(to: p(0.5, 0.04), control1: p(0.16, 0.44), control2: p(0.4, 0.24))
            path.closeSubpath()
        case .bubble:
            path.addEllipse(in: r.insetBy(dx: r.width * 0.08, dy: r.height * 0.08))
        case .butterfly:
            // Four wings, each a turned ellipse (filled as one shape; the rim also traces where they
            // overlap, which reads as the wing lines).
            addWing(path, center: p(0.29, 0.36), w: r.width * 0.46, h: r.height * 0.36, angle: -0.5)
            addWing(path, center: p(0.71, 0.36), w: r.width * 0.46, h: r.height * 0.36, angle: 0.5)
            addWing(path, center: p(0.34, 0.68), w: r.width * 0.32, h: r.height * 0.26, angle: 0.45)
            addWing(path, center: p(0.66, 0.68), w: r.width * 0.32, h: r.height * 0.26, angle: -0.45)
        case .confetti:
            let rect = CGRect(x: r.minX + r.width * 0.36, y: r.minY + r.height * 0.1,
                              width: r.width * 0.28, height: r.height * 0.8)
            path.addRoundedRect(in: rect, cornerWidth: r.width * 0.06, cornerHeight: r.width * 0.06)
        }
        return path
    }

    private static func addWing(_ path: CGMutablePath, center: CGPoint, w: CGFloat, h: CGFloat, angle: CGFloat) {
        let t = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: angle)
        path.addEllipse(in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h), transform: t)
    }

    /// A four-point sparkle with concave sides, centred on 0, half-length `s`.
    static func sparkle(_ s: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let k: CGFloat = s * 0.14
        path.move(to: CGPoint(x: 0, y: -s))
        path.addQuadCurve(to: CGPoint(x: s, y: 0), control: CGPoint(x: k, y: -k))
        path.addQuadCurve(to: CGPoint(x: 0, y: s), control: CGPoint(x: k, y: k))
        path.addQuadCurve(to: CGPoint(x: -s, y: 0), control: CGPoint(x: -k, y: k))
        path.addQuadCurve(to: CGPoint(x: 0, y: -s), control: CGPoint(x: -k, y: -k))
        path.closeSubpath()
        return path
    }

    /// The splash ring: 16 uneven spikes outside, a round hole inside (even-odd), tips at about 1.
    static func spikyRing(seed: UInt64) -> CGPath {
        var rng = BurstLCG(state: seed)
        let path = CGMutablePath()
        let n: Int = 32
        for i in 0..<n {
            let a: CGFloat = CGFloat(i) / CGFloat(n) * CGFloat.pi * 2 + (rng.next() - 0.5) * 0.08
            let rad: CGFloat = i % 2 == 0 ? rng.range(0.86...1.08) : rng.range(0.76...0.82)
            let pt = CGPoint(x: cos(a) * rad, y: sin(a) * rad)
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        path.closeSubpath()
        path.addEllipse(in: CGRect(x: -0.66, y: -0.66, width: 1.32, height: 1.32))
        return path
    }

    /// A circle of radius `r` with 24 small waves (the ring as it thins out).
    static func wavyCircle(_ r: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let steps: Int = 96
        for i in 0...steps {
            let a: CGFloat = CGFloat(i) / CGFloat(steps) * CGFloat.pi * 2
            let rad: CGFloat = r * (1 + 0.05 * sin(a * 24))
            let pt = CGPoint(x: cos(a) * rad, y: sin(a) * rad)
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        path.closeSubpath()
        return path
    }
}

// MARK: - Themes

/// One kind of big particle in a family.
private struct BurstParticleSpec {
    let shape: BurstShape
    let style: BurstStyle
    /// The style it turns into before fading (nil: it just shrinks and fades).
    let glass: BurstStyle?
    let count: Int
    /// Side as a fraction of w.
    let size: ClosedRange<CGFloat>
    /// When it pops in, ms after the tap.
    let appear: ClosedRange<CGFloat>
    /// Distance from the centre when it pops in, and where it ends, in w.
    let r0: ClosedRange<CGFloat>
    let r2: ClosedRange<CGFloat>
    let flaps: Bool
    /// Sits on the bubble's rim (drawn as a second, inner ring of slots).
    let inner: Bool
}

private struct BurstTheme {
    let seed: UInt64
    let glow: [UIColor]
    let ring: [UIColor]
    let wave: [UIColor]
    let blobs: [UIColor]
    let dot: UIColor
    let sparks: [UIColor]
    let specs: [BurstParticleSpec]
    /// How far the cloud rises, in w (negative falls).
    let rise: CGFloat

    static func forFamily(_ f: StoryReactionBurst.Family) -> BurstTheme {
        switch f {
        case .love: return love
        case .fire: return fire
        case .party: return party
        case .sad: return sad
        case .standard: return standard
        }
    }

    private static let loveRing: [UIColor] = [bcolor(0xB8E62E), bcolor(0x39FF3A), bcolor(0x2BE36A), bcolor(0x1FB5A5), bcolor(0x1F7FA8)]
    private static let loveWave: [UIColor] = [bcolor(0x1FB5A5), bcolor(0x2340A8), bcolor(0x8A2BE2)]
    private static let colourSparks: [UIColor] = [bcolor(0xF2C94C), bcolor(0x22D3EE), bcolor(0xFF6FD8), UIColor.white]

    static let love = BurstTheme(
        seed: 0x4C4F5645,
        glow: [bcolor(0xFF8FC8, 0.5), bcolor(0xFF5FA8, 0.5), bcolor(0xFFE37A, 0.75)],
        ring: loveRing, wave: loveWave,
        blobs: [bcolor(0xC9A227), bcolor(0xFF8A00), bcolor(0xFF3B1A), bcolor(0xFF1A1A)],
        dot: bcolor(0xA020F0), sparks: colourSparks,
        specs: [
            BurstParticleSpec(shape: .heart, style: .dark, glass: .glass, count: 10, size: 0.30...0.37,
                              appear: 280...420, r0: 0.55...0.8, r2: 0.8...1.45, flaps: false, inner: false),
            BurstParticleSpec(shape: .butterfly, style: .blueWing, glass: nil, count: 5, size: 0.36...0.42,
                              appear: 130...190, r0: 0.6...0.75, r2: 1.0...1.45, flaps: true, inner: false),
            BurstParticleSpec(shape: .butterfly, style: .magentaWing, glass: nil, count: 3, size: 0.34...0.38,
                              appear: 200...260, r0: 0.4...0.45, r2: 0.5...0.6, flaps: true, inner: true),
            BurstParticleSpec(shape: .heart, style: .lavender, glass: .glass, count: 2, size: 0.22...0.25,
                              appear: 220...260, r0: 0.4...0.44, r2: 0.48...0.52, flaps: false, inner: true),
        ],
        rise: 0.25)

    static let fire = BurstTheme(
        seed: 0x46495245,
        glow: [bcolor(0xFFC36B, 0.5), bcolor(0xFF8A3D, 0.5), bcolor(0xFFE37A, 0.75)],
        ring: [bcolor(0xFFE14D), bcolor(0xFFB020), bcolor(0xFF7A00), bcolor(0xE8451C), bcolor(0x9E1B1B)],
        wave: [bcolor(0xFF7A00), bcolor(0xC2261C), bcolor(0x6E1B8F)],
        blobs: [bcolor(0xFFD23F), bcolor(0xFF8A00), bcolor(0xFF4D1A), bcolor(0xE01B1B)],
        dot: bcolor(0xFFB020), sparks: [bcolor(0xFFD23F), bcolor(0xFF8A00), bcolor(0xFFF3A0), UIColor.white],
        specs: [
            BurstParticleSpec(shape: .flame, style: .flame, glass: .glass, count: 11, size: 0.32...0.4,
                              appear: 260...400, r0: 0.55...0.8, r2: 0.8...1.45, flaps: false, inner: false),
            BurstParticleSpec(shape: .star, style: .gold, glass: .glass, count: 5, size: 0.22...0.28,
                              appear: 130...190, r0: 0.6...0.75, r2: 1.0...1.4, flaps: false, inner: false),
            BurstParticleSpec(shape: .flame, style: .flame, glass: nil, count: 3, size: 0.26...0.3,
                              appear: 200...260, r0: 0.4...0.45, r2: 0.5...0.6, flaps: false, inner: true),
        ],
        rise: 0.3)

    static let party = BurstTheme(
        seed: 0x50415254,
        glow: [bcolor(0xFFE9A0, 0.5), bcolor(0xFFC94D, 0.5), UIColor(white: 1, alpha: 0.75)],
        ring: [bcolor(0xFFF07A), bcolor(0xFFD23F), bcolor(0xFFB300), bcolor(0xFF6FD8), bcolor(0x7B61FF)],
        wave: [bcolor(0xFFB300), bcolor(0xFF4D9A), bcolor(0x5B5BFF)],
        blobs: [bcolor(0xFFD23F), bcolor(0xFF8A00), bcolor(0xFF4D9A), bcolor(0x7B61FF)],
        dot: bcolor(0x4DA3FF), sparks: colourSparks,
        specs: [
            BurstParticleSpec(shape: .star, style: .gold, glass: .glass, count: 8, size: 0.3...0.36,
                              appear: 280...420, r0: 0.55...0.8, r2: 0.8...1.45, flaps: false, inner: false),
            BurstParticleSpec(shape: .confetti, style: .confetti(0xFF4D6D), glass: nil, count: 3, size: 0.3...0.36,
                              appear: 130...190, r0: 0.6...0.75, r2: 1.0...1.45, flaps: true, inner: false),
            BurstParticleSpec(shape: .confetti, style: .confetti(0x4DA3FF), glass: nil, count: 3, size: 0.3...0.36,
                              appear: 130...190, r0: 0.6...0.75, r2: 1.0...1.45, flaps: true, inner: false),
            BurstParticleSpec(shape: .confetti, style: .confetti(0x7BE07B), glass: nil, count: 2, size: 0.3...0.36,
                              appear: 130...190, r0: 0.6...0.75, r2: 1.0...1.45, flaps: true, inner: false),
            BurstParticleSpec(shape: .confetti, style: .confetti(0xB46CFF), glass: nil, count: 3, size: 0.28...0.32,
                              appear: 200...260, r0: 0.4...0.45, r2: 0.5...0.6, flaps: true, inner: true),
        ],
        rise: 0.25)

    static let sad = BurstTheme(
        seed: 0x53414421,
        glow: [bcolor(0xBFE6FF, 0.5), bcolor(0x7FC8FF, 0.5), UIColor(white: 1, alpha: 0.75)],
        ring: [bcolor(0xBDF0FF), bcolor(0x7FD8FF), bcolor(0x4FB8FF), bcolor(0x3D8BFF), bcolor(0x2D4FBF)],
        wave: [bcolor(0x4FB8FF), bcolor(0x2D4FBF), bcolor(0x6A5ACD)],
        blobs: [bcolor(0x9CD3FF), bcolor(0x5AB8FF), bcolor(0x3D8BFF), bcolor(0x2D6BEF)],
        dot: bcolor(0x9CD3FF), sparks: [bcolor(0x9CD3FF), bcolor(0x22D3EE), UIColor.white, bcolor(0xC7A6FF)],
        specs: [
            BurstParticleSpec(shape: .tear, style: .tear, glass: .glass, count: 10, size: 0.28...0.34,
                              appear: 280...420, r0: 0.55...0.8, r2: 0.8...1.4, flaps: false, inner: false),
            BurstParticleSpec(shape: .bubble, style: .glass, glass: nil, count: 6, size: 0.22...0.3,
                              appear: 130...190, r0: 0.6...0.75, r2: 1.0...1.4, flaps: false, inner: false),
            BurstParticleSpec(shape: .tear, style: .tear, glass: nil, count: 3, size: 0.24...0.28,
                              appear: 200...260, r0: 0.4...0.45, r2: 0.5...0.6, flaps: false, inner: true),
        ],
        rise: -0.25)

    static let standard = BurstTheme(
        seed: 0x44454641,
        glow: [bcolor(0xFFF3A0, 0.5), bcolor(0xFFD86B, 0.5), UIColor(white: 1, alpha: 0.75)],
        ring: loveRing, wave: loveWave,
        blobs: [bcolor(0xFFD23F), bcolor(0xFF8A00), bcolor(0xFF5A3D), bcolor(0xFF2D55)],
        dot: bcolor(0xA020F0), sparks: colourSparks,
        specs: [
            BurstParticleSpec(shape: .star, style: .gold, glass: .glass, count: 7, size: 0.3...0.36,
                              appear: 280...420, r0: 0.55...0.8, r2: 0.8...1.45, flaps: false, inner: false),
            BurstParticleSpec(shape: .star, style: .dark, glass: .glass, count: 5, size: 0.3...0.36,
                              appear: 280...420, r0: 0.55...0.8, r2: 0.8...1.45, flaps: false, inner: false),
            BurstParticleSpec(shape: .bubble, style: .glass, glass: nil, count: 4, size: 0.22...0.28,
                              appear: 130...190, r0: 0.6...0.75, r2: 1.0...1.4, flaps: false, inner: false),
            BurstParticleSpec(shape: .star, style: .gold, glass: nil, count: 3, size: 0.24...0.28,
                              appear: 200...260, r0: 0.4...0.45, r2: 0.5...0.6, flaps: false, inner: true),
        ],
        rise: 0.25)
}

// MARK: - Builder

private enum BurstBuilder {
    static func build(into root: CALayer, family: StoryReactionBurst.Family, side: CGFloat,
                      reduceMotion: Bool, t0: CFTimeInterval) {
        // The measured sizes are against a 125 pt sticker; a very small or very large one keeps the
        // effect readable instead of shrinking it to dust or filling the screen.
        let w: CGFloat = min(max(side, 80), 180)
        let theme: BurstTheme = BurstTheme.forFamily(family)
        addGlow(root, theme: theme, w: w, reduceMotion: reduceMotion, t0: t0)
        if reduceMotion { return }
        var rng = BurstLCG(state: theme.seed)
        addInnerDots(root, theme: theme, w: w, rng: &rng, t0: t0)
        addRing(root, theme: theme, w: w, t0: t0)
        addBlobs(root, theme: theme, w: w, rng: &rng, t0: t0)
        addParticles(root, theme: theme, w: w, rng: &rng, t0: t0)
        addSparkles(root, theme: theme, w: w, rng: &rng, t0: t0)
    }

    // A. The glow over the bubble (the press).
    private static func addGlow(_ root: CALayer, theme: BurstTheme, w: CGFloat, reduceMotion: Bool,
                                t0: CFTimeInterval) {
        let g = CAGradientLayer()
        g.type = .radial
        g.startPoint = CGPoint(x: 0.5, y: 0.5)
        g.endPoint = CGPoint(x: 1, y: 1)
        let c = theme.glow
        g.colors = [c[0].cgColor, c[1].cgColor, c[2].cgColor, c[2].withAlphaComponent(0).cgColor]
        g.locations = [0, 0.55, 0.82, 1]
        g.bounds = CGRect(x: 0, y: 0, width: w, height: w)
        g.position = .zero
        g.opacity = 0
        root.addSublayer(g)
        if reduceMotion {
            brun(g, [bkf("opacity", [0, 0.7, 0.7, 0], [0, 80, 120, 300])], t0: t0)
        } else {
            brun(g, [
                bkf("opacity", [0, 0, 0.9, 0.9, 0], [0, 10, 50, 120, 300]),
                bkf("transform.scale", [0.56, 0.56, 1.0, 1.0], [0, 17, 83, 300]),
            ], t0: t0)
        }
    }

    /// Six small pink dots inside the bubble while it glows.
    private static func addInnerDots(_ root: CALayer, theme: BurstTheme, w: CGFloat, rng: inout BurstLCG,
                                     t0: CFTimeInterval) {
        let d: CGFloat = w * 0.045
        for i in 0..<6 {
            let a: CGFloat = CGFloat(i) / 6 * CGFloat.pi * 2 + rng.next() * 0.6
            let r: CGFloat = w * rng.range(0.18...0.38)
            let dot = CALayer()
            dot.bounds = CGRect(x: 0, y: 0, width: d, height: d)
            dot.cornerRadius = d / 2
            dot.backgroundColor = theme.glow[1].withAlphaComponent(1).cgColor
            dot.position = CGPoint(x: cos(a) * r, y: sin(a) * r)
            dot.opacity = 0
            root.addSublayer(dot)
            brun(dot, [
                bkf("opacity", [0, 0, 1, 1, 0], [0, 100, 130, 230, 300]),
                bkf("transform.scale", [0.5, 0.5, 1.0, 1.0], [0, 100, 160, 300]),
            ], t0: t0)
        }
    }

    // B. The spiky ring, then the thin wavy line it breaks into.
    private static func addRing(_ root: CALayer, theme: BurstTheme, w: CGFloat, t0: CFTimeInterval) {
        let base: CGFloat = w * 0.8
        let spiky = CAShapeLayer()
        var scale = CGAffineTransform(scaleX: base, y: base)
        spiky.path = BurstPaths.spikyRing(seed: theme.seed ^ 0x5249).copy(using: &scale)
        spiky.fillRule = .evenOdd
        spiky.fillColor = theme.ring[0].cgColor
        spiky.strokeColor = nil
        spiky.bounds = .zero
        spiky.position = .zero
        spiky.opacity = 0
        root.addSublayer(spiky)
        brun(spiky, [
            bkf("opacity", [0, 0, 0.6, 1, 1, 0], [0, 90, 100, 133, 217, 270]),
            bkf("transform.scale", [0.72, 0.72, 0.8, 1.0, 1.04, 1.1], [0, 100, 133, 200, 230, 270]),
            bkf("fillColor", theme.ring.map { $0.cgColor }, [100, 133, 200, 217, 260]),
        ], t0: t0)

        let wave = CAShapeLayer()
        wave.path = BurstPaths.wavyCircle(w * 0.96)
        wave.fillColor = nil
        wave.strokeColor = theme.wave[0].cgColor
        wave.lineWidth = 3
        wave.bounds = .zero
        wave.position = .zero
        wave.opacity = 0
        root.addSublayer(wave)
        brun(wave, [
            bkf("opacity", [0, 0, 0.9, 0.7, 0], [0, 200, 230, 300, 420]),
            bkf("transform.scale", [0.85, 0.85, 1.0, 1.12], [0, 217, 283, 400]),
            bkf("strokeColor", theme.wave.map { $0.cgColor }, [217, 283, 350]),
            bkf("lineWidth", [3.0, 3.0, 1.5], [0, 230, 400]),
        ], t0: t0)
    }

    // C. Soft blobs riding out with the ring, then the purple dots.
    private static func addBlobs(_ root: CALayer, theme: BurstTheme, w: CGFloat, rng: inout BurstLCG,
                                 t0: CFTimeInterval) {
        let n: Int = 18
        let d: CGFloat = w * 0.17
        let colors: [CGColor] = theme.blobs.map { $0.cgColor }
        for i in 0..<n {
            let step: CGFloat = CGFloat.pi * 2 / CGFloat(n)
            let a: CGFloat = CGFloat(i) * step + (rng.next() - 0.5) * step * 0.8
            let b: CGFloat = rng.range(0.44...0.76)
            let k: CGFloat = rng.range(0.75...1.15)
            let ca: CGFloat = cos(a)
            let sa: CGFloat = sin(a)
            func at(_ r: CGFloat) -> NSValue {
                return NSValue(cgPoint: CGPoint(x: ca * r * w, y: sa * r * w))
            }
            let blob = CALayer()
            blob.bounds = CGRect(x: 0, y: 0, width: d, height: d)
            blob.cornerRadius = d / 2
            blob.backgroundColor = colors[0]
            blob.shadowColor = colors[1]
            blob.shadowOpacity = 0.8
            blob.shadowRadius = w * 0.04
            blob.shadowOffset = .zero
            blob.shadowPath = CGPath(ellipseIn: blob.bounds, transform: nil)
            blob.position = .zero
            blob.opacity = 0
            root.addSublayer(blob)
            brun(blob, [
                bkf("position", [at(0.42), at(b), at(b + 0.12), at(b + 0.2), at(b + 0.3), at(b + 0.34)],
                    [170, 217, 283, 317, 400, 460]),
                bkf("transform.scale", [0.76 * k, 0.76 * k, 1.0 * k, 0.76 * k, 0.53 * k, 0.3 * k],
                    [170, 217, 283, 317, 400, 460]),
                bkf("backgroundColor", colors, [200, 283, 317, 400]),
                bkf("opacity", [0, 0, 0.85, 0.95, 0.9, 0], [0, 170, 200, 283, 400, 460]),
            ], t0: t0)
        }

        let dd: CGFloat = w * 0.05
        for _ in 0..<10 {
            let a: CGFloat = rng.next() * CGFloat.pi * 2
            let r0: CGFloat = rng.range(0.75...0.9)
            let r1: CGFloat = r0 + rng.range(0.4...0.55)
            let dot = CALayer()
            dot.bounds = CGRect(x: 0, y: 0, width: dd, height: dd)
            dot.cornerRadius = dd / 2
            dot.backgroundColor = theme.dot.cgColor
            dot.position = .zero
            dot.opacity = 0
            root.addSublayer(dot)
            let p0 = NSValue(cgPoint: CGPoint(x: cos(a) * r0 * w, y: sin(a) * r0 * w))
            let p1 = NSValue(cgPoint: CGPoint(x: cos(a) * r1 * w, y: sin(a) * r1 * w))
            brun(dot, [
                bkf("position", [p0, p0, p1], [0, 330, 620]),
                bkf("opacity", [0, 0, 0.9, 0.9, 0], [0, 330, 370, 520, 620]),
            ], t0: t0)
        }
    }

    // D. The big particles.
    private static func addParticles(_ root: CALayer, theme: BurstTheme, w: CGFloat, rng: inout BurstLCG,
                                     t0: CFTimeInterval) {
        // Slots: the outer kinds share one ring of evenly spaced angles, mixed so that the same
        // kind does not sit side by side; the inner kinds share a second ring on the bubble's rim.
        var outer: [BurstParticleSpec] = []
        var inner: [BurstParticleSpec] = []
        for s in theme.specs {
            for _ in 0..<s.count {
                if s.inner { inner.append(s) } else { outer.append(s) }
            }
        }
        place(root, outer, from: -CGFloat.pi / 2, span: CGFloat.pi * 2, theme: theme, w: w, rng: &rng, t0: t0)
        // On the bubble's rim, upper left round to the right only (as measured: none low left).
        place(root, inner, from: -CGFloat.pi * 5 / 6, span: CGFloat.pi * 19 / 18, theme: theme, w: w, rng: &rng, t0: t0)
    }

    private static func place(_ root: CALayer, _ list: [BurstParticleSpec], from: CGFloat, span: CGFloat, theme: BurstTheme,
                              w: CGFloat, rng: inout BurstLCG, t0: CFTimeInterval) {
        let n: Int = list.count
        guard n > 0 else { return }
        let step: CGFloat = span / CGFloat(n)
        // A stride that shares no factor with n, so `(i * mix) % n` visits every entry once.
        var mix: Int = 1
        for m in [7, 5, 3] where n % m != 0 {
            mix = m
            break
        }
        for i in 0..<n {
            let spec: BurstParticleSpec = list[(i * mix) % n]
            let a: CGFloat = from + (CGFloat(i) + 0.5) * step + (rng.next() - 0.5) * step * 0.6
            addParticle(root, spec, angle: a, theme: theme, w: w, rng: &rng, t0: t0)
        }
    }

    private static func addParticle(_ root: CALayer, _ spec: BurstParticleSpec, angle: CGFloat, theme: BurstTheme,
                                    w: CGFloat, rng: inout BurstLCG, t0: CFTimeInterval) {
        guard let art = BurstArt.image(spec.shape, spec.style) else { return }
        let size: CGFloat = w * rng.range(spec.size)
        let appear: CGFloat = rng.range(spec.appear)
        let r0: CGFloat = w * rng.range(spec.r0)
        let r2: CGFloat = w * rng.range(spec.r2)
        let tilt: CGFloat = (rng.next() - 0.5) * 0.52
        let spin: CGFloat = (rng.next() - 0.5) * 0.4
        let swayAmp: CGFloat = spec.flaps ? w * 0.05 : w * 0.015
        let swayPhase: CGFloat = rng.next() * CGFloat.pi * 2
        let rise: CGFloat = theme.rise * w

        let outerLayer = CALayer()
        outerLayer.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        outerLayer.position = .zero
        outerLayer.opacity = 0
        root.addSublayer(outerLayer)

        let solid = CALayer()
        solid.frame = outerLayer.bounds
        solid.contents = art
        solid.contentsGravity = .resizeAspect
        outerLayer.addSublayer(solid)

        // Path: out with an ease-out from the pop to 1200 ms, a small sideways sway, and the whole
        // cloud rising (smoothstep, 400-1300 ms). Sampled every 50 ms; linear between samples.
        var points: [Any] = []
        var times: [Double] = []
        var t: CGFloat = appear
        while t <= CGFloat(BurstHostView.lifeMs) {
            let u: CGFloat = (t - appear) / max(1200 - appear, 1)
            let r: CGFloat = r0 + (r2 - r0) * bEaseOut(u) + w * 0.04 * max(0, (t - 1200) / 300)
            let lift: CGFloat = rise * bEaseInOut((t - 400) / 900)
            let sway: CGFloat = swayAmp * sin(CGFloat.pi * 2 * 1.3 * t / 1000 + swayPhase)
            let x: CGFloat = cos(angle) * r + sway
            let y: CGFloat = sin(angle) * r - lift
            points.append(NSValue(cgPoint: CGPoint(x: x, y: y)))
            times.append(Double(t))
            t += 50
        }
        let a: Double = Double(appear)

        var tracks: [CAAnimation] = [
            bkf("position", points, times),
            bkf("transform.rotation.z", [tilt, tilt, tilt + spin], [0, a, 1400]),
        ]
        if spec.glass != nil {
            tracks.append(bkf("opacity", [0, 0, 1, 1, 0], [0, a, a + 50, 1150, 1300]))
            tracks.append(bkf("transform.scale", [0.2, 0.2, 1.08, 1.0, 1.0, 0.85], [0, a, a + 100, a + 170, 1050, 1300]))
        } else {
            tracks.append(bkf("opacity", [0, 0, 1, 1, 0], [0, a, a + 50, 1100, 1350]))
            tracks.append(bkf("transform.scale", [0.2, 0.2, 1.08, 1.0, 1.0, 0.6], [0, a, a + 100, a + 170, 1100, 1350]))
        }
        brun(outerLayer, tracks, t0: t0)

        if let glassStyle = spec.glass, let glassArt = BurstArt.image(spec.shape, glassStyle) {
            // 1000-1180 ms: the solid body gives way to see-through glass.
            let glass = CALayer()
            glass.frame = outerLayer.bounds
            glass.contents = glassArt
            glass.contentsGravity = .resizeAspect
            glass.opacity = 0
            outerLayer.addSublayer(glass)
            brun(glass, [bkf("opacity", [0, 0, 0.9, 0.9], [0, 1000, 1120, 1500])], t0: t0)
            brun(solid, [bkf("opacity", [1, 1, 0], [0, 1000, 1180])], t0: t0)
        }

        if spec.flaps {
            // Wings: a horizontal squash 1 -> 0.3 -> 1, 260 ms a beat, from the pop on.
            let flap = CABasicAnimation(keyPath: "transform.scale.x")
            flap.fromValue = 1.0
            flap.toValue = 0.3
            flap.duration = 0.13
            flap.autoreverses = true
            flap.repeatCount = .infinity
            flap.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            flap.beginTime = t0 + Double(appear) / 1000 + Double(rng.next()) * 0.12
            flap.fillMode = .backwards
            solid.add(flap, forKey: "burstFlap")
        }
    }

    // E. Sparkles at the end.
    private static func addSparkles(_ root: CALayer, theme: BurstTheme, w: CGFloat, rng: inout BurstLCG,
                                    t0: CFTimeInterval) {
        let rise: CGFloat = theme.rise * w * 0.8
        for i in 0..<26 {
            let a: CGFloat = rng.next() * CGFloat.pi * 2
            let r: CGFloat = w * rng.range(0.25...1.75)
            let half: CGFloat = w * rng.range(0.02...0.05)
            let start: Double = Double(rng.range(980...1150))
            let color: UIColor = theme.sparks[i % theme.sparks.count]
            let s = CAShapeLayer()
            s.path = BurstPaths.sparkle(half)
            s.fillColor = color.cgColor
            s.strokeColor = nil
            s.bounds = .zero
            s.position = CGPoint(x: cos(a) * r, y: sin(a) * r - rise)
            s.opacity = 0
            root.addSublayer(s)
            let turn: CGFloat = (rng.next() - 0.5) * 0.8
            brun(s, [
                bkf("opacity", [0, 0, 1, 1, 0], [0, start, start + 40, start + 230, start + 300]),
                bkf("transform.scale", [0.01, 0.01, 1.0, 0.55, 1.0, 0.01],
                    [0, start, start + 80, start + 160, start + 230, start + 300]),
                bkf("transform.rotation.z", [0, 0, turn], [0, start, start + 300]),
            ], t0: t0)
        }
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
                Circle().fill(Color.white).frame(width: 111, height: 111)
                Text(samples[pick]).font(.system(size: 60))
                StoryReactionBurst(emoji: samples[pick], side: 125, fire: fire)
            }
            .frame(width: 425, height: 425)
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
