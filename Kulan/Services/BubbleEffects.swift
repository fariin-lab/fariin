import UIKit

extension Notification.Name {
    /// A bubble effect is waiting for its message's row (`BubbleEffects.play`). The object is the
    /// chat id; the list showing that chat plays it on the row if the row is on screen.
    static let bubbleEffectQueued = Notification.Name("bubbleEffectQueued")
}

/// ⛔ BUBBLE EFFECTS (owner 2026-11-29: Slam, Loud, Invisible Ink, added after the first four).
///
/// The screen effects draw over everything in a window of their own (`SendEffects`). These move
/// the message's own bubble in the list instead, so they need the row. The sender's phone and a
/// receiver's phone (once the server confirms it, `SendEffects.consider`) hand the effect here with
/// the message id; the list plays it when that row is on screen (`MessageListController`), at once
/// if it already is, or when the row first shows. An effect whose row never shows within a few
/// seconds is dropped, never played late on scroll-back.
///
/// Reduce Motion: the bubble only fades in.
@MainActor
enum BubbleEffects {
    private struct Waiting {
        let effect: SendEffect
        let cid: String
        let at: CFTimeInterval
    }
    private static var waiting: [String: Waiting] = [:]
    /// Effects taken in the last few seconds, so a caller that asks a moment after the row
    /// already played it (`pendingOrRecent`) still knows the bubble brings itself in.
    private static var recent: [String: Waiting] = [:]
    private static let recentFor: CFTimeInterval = 4
    /// How long an effect waits for its row before it is dropped.
    private static let keepFor: CFTimeInterval = 6

    /// Message `mid` of chat `cid` plays `effect` on its bubble when its row is on screen.
    static func play(_ effect: SendEffect, mid: String, cid: String) {
        guard effect.needsRow, !mid.isEmpty else { return }
        prune()
        waiting[mid] = Waiting(effect: effect, cid: cid, at: CACurrentMediaTime())
        NotificationCenter.default.post(name: .bubbleEffectQueued, object: cid)
    }

    /// The effect message `mid` is waiting to play, if any (not taken).
    static func waitingEffect(_ mid: String, cid: String) -> SendEffect? {
        guard let w = waiting[mid], w.cid == cid, CACurrentMediaTime() - w.at < keepFor else { return nil }
        return w.effect
    }

    /// The effect message `mid` is waiting to play, taken: it plays once.
    static func take(_ mid: String, cid: String) -> SendEffect? {
        guard let e = waitingEffect(mid, cid: cid) else { return nil }
        waiting[mid] = nil
        let now = CACurrentMediaTime()
        recent = recent.filter { now - $0.value.at < recentFor }
        recent[mid] = Waiting(effect: e, cid: cid, at: now)
        return e
    }

    /// The effect message `mid` is waiting to play, or played in the last few seconds.
    static func pendingOrRecent(_ mid: String, cid: String) -> SendEffect? {
        if let e = waitingEffect(mid, cid: cid) { return e }
        guard let r = recent[mid], r.cid == cid, CACurrentMediaTime() - r.at < recentFor else { return nil }
        return r.effect
    }

    static var hasWaiting: Bool {
        guard !waiting.isEmpty else { return false }
        prune()
        return !waiting.isEmpty
    }

    private static func prune() {
        let now = CACurrentMediaTime()
        waiting = waiting.filter { now - $0.value.at < keepFor }
    }

    // MARK: - Motion

    /// Plays `effect` on `box`, a bubble's box in the list. `list` is the scroll view (a slam jolts
    /// it and its dust is drawn in it); `raise` is the row, lifted above its neighbours while the
    /// bubble is bigger than its own row.
    static func run(_ effect: SendEffect, box: UIView, isMe: Bool, list: UIView, raise: UIView?) {
        box.layer.removeAnimation(forKey: "bubbleFx")
        guard box.bounds.width > 1, box.bounds.height > 1 else { return }
        if UIAccessibility.isReduceMotionEnabled {
            if effect.onBubble { fadeIn(box) }
            return
        }
        switch effect {
        case .echo: echo(box)
        case .slam: slam(box, isMe: isMe, list: list, raise: raise)
        case .loud: loud(box, isMe: isMe, raise: raise)
        default: break
        }
    }

    /// Echo: a picture of the bubble as it is now, handed to the screen effect (`SendEffects.playEcho`).
    private static func echo(_ box: UIView) {
        let bounds = box.bounds
        let picture = UIGraphicsImageRenderer(bounds: bounds).image { ctx in
            box.layer.render(in: ctx.cgContext)
        }
        SendEffects.playEcho(picture, from: box.convert(bounds, to: nil))
    }

    /// Reduce Motion: nothing moves, the bubble fades in.
    private static func fadeIn(_ box: UIView) {
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = 0
        a.toValue = 1
        a.duration = 0.3
        box.layer.add(a, forKey: "bubbleFx")
    }

    /// Slam: the bubble drops from 2.7 times its size and 230 pt above, lands at 0.23 s with a puff
    /// of dust under it and a light tap, squashes and settles on a spring; the chat jolts 7 pt.
    private static func slam(_ box: UIView, isMe: Bool, list: UIView, raise: UIView?) {
        let impact: CFTimeInterval = 0.23
        let duration: CFTimeInterval = 0.95
        let size = box.bounds.size
        // Pinned at the bottom corner on its own side; it comes in a little from the middle.
        let pivot = CGPoint(x: isMe ? 1 : 0, y: 1)
        let side: CGFloat = isMe ? -1 : 1
        let anims = sampled(duration) { t in
            if t < impact {
                let p = CGFloat(t / impact), e = p * p
                let s = 2.7 - 1.7 * e
                return (pivoted(size, pivot, tx: side * 24 * (1 - e), ty: -230 * (1 - e), sx: s, sy: s),
                        Float(min(1, p * 2.5)))
            }
            let u = CGFloat(t - impact), d = exp(-u * 11) * cos(u * 38)
            return (pivoted(size, pivot, sx: 1 + 0.07 * d, sy: 1 - 0.1 * d), 1)
        }
        add(anims, to: box, duration: duration, raise: raise)
        DispatchQueue.main.asyncAfter(deadline: .now() + impact) { [weak box, weak list] in
            guard let box, let list, box.window != nil else { return }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            let bottom = box.convert(CGPoint(x: box.bounds.midX, y: box.bounds.maxY), to: list)
            let puff = DustPuff(center: bottom, width: box.bounds.width)
            list.addSubview(puff)
            puff.start()
            jolt(list)
        }
    }

    /// Loud: the bubble swells to 2.2 times its size in 0.17 s, shakes (a 5 degree turn and a few
    /// points side to side, five times, easing off) for 0.8 s, then springs back to its size.
    private static func loud(_ box: UIView, isMe: Bool, raise: UIView?) {
        let duration: CFTimeInterval = 1.42
        let size = box.bounds.size
        let pivot = CGPoint(x: isMe ? 1 : 0, y: 0.5)
        let anims = sampled(duration) { t in
            let opacity = Float(min(1, t / 0.09))
            if t < 0.17 {
                let p = CGFloat(t / 0.17)
                let s = 0.6 + 1.6 * (1 - (1 - p) * (1 - p))
                return (pivoted(size, pivot, sx: s, sy: s), opacity)
            }
            if t < 0.96 {
                let q = CGFloat((t - 0.17) / 0.79), w = q * .pi * 2 * 5, ease = 1 - q * 0.5
                let rot = sin(w) * 5 * .pi / 180 * ease
                let x = sin(w + 1.3) * 3 * ease
                return (pivoted(size, pivot, tx: x, sx: 2.2, sy: 2.2, rot: rot), opacity)
            }
            let s = 1 + 1.2 * (1 - spring(CGFloat(t - 0.96), w: 24, z: 0.55))
            return (pivoted(size, pivot, sx: s, sy: s), opacity)
        }
        add(anims, to: box, duration: duration, raise: raise)
    }

    /// A damped spring's step response, 0 -> 1, at `t` seconds (`w` its speed, `z` its damping).
    private static func spring(_ t: CGFloat, w: CGFloat, z: CGFloat) -> CGFloat {
        guard t > 0 else { return 0 }
        let wd = w * (1 - z * z).squareRoot()
        return 1 - exp(-z * w * t) * (cos(wd * t) + (z * w / wd) * sin(wd * t))
    }

    /// The whole chat dips 7 pt and comes back, 0.34 s (a slam's landing).
    private static func jolt(_ list: UIView) {
        let a = CAKeyframeAnimation(keyPath: "transform.translation.y")
        a.values = [0, 7, -3, 1.5, 0]
        a.keyTimes = [0, 0.22, 0.5, 0.75, 1]
        a.duration = 0.34
        a.timingFunction = CAMediaTimingFunction(name: .easeOut)
        a.isAdditive = true
        list.layer.add(a, forKey: "bubbleFxJolt")
    }

    // MARK: Helpers

    /// A scale (and turn) about `pivot` (in unit coordinates of a box of `size`, whose anchor is its
    /// middle), then a move.
    static func pivoted(_ size: CGSize, _ pivot: CGPoint, tx: CGFloat = 0, ty: CGFloat = 0,
                        sx: CGFloat, sy: CGFloat, rot: CGFloat = 0) -> CATransform3D {
        let px = (pivot.x - 0.5) * size.width, py = (pivot.y - 0.5) * size.height
        var t = CATransform3DMakeTranslation(tx + px, ty + py, 0)
        if rot != 0 { t = CATransform3DRotate(t, rot, 0, 0, 1) }
        t = CATransform3DScale(t, sx, sy, 1)
        return CATransform3DTranslate(t, -px, -py, 0)
    }

    /// The motion `f` (time in seconds -> transform and opacity) sampled 60 times a second, so a
    /// spring keeps its exact shape.
    private static func sampled(_ duration: CFTimeInterval,
                                _ f: (CFTimeInterval) -> (CATransform3D, Float)) -> [CAAnimation] {
        let n = max(2, Int((duration * 60).rounded()))
        var transforms: [NSValue] = [], opacities: [NSNumber] = [], keys: [NSNumber] = []
        for i in 0...n {
            let u = Double(i) / Double(n)
            let (m, o) = f(duration * u)
            transforms.append(NSValue(caTransform3D: m))
            opacities.append(NSNumber(value: o))
            keys.append(NSNumber(value: u))
        }
        let t = CAKeyframeAnimation(keyPath: "transform")
        t.values = transforms
        t.keyTimes = keys
        t.calculationMode = .linear
        let o = CAKeyframeAnimation(keyPath: "opacity")
        o.values = opacities
        o.keyTimes = keys
        o.calculationMode = .linear
        return [t, o]
    }

    private static func add(_ anims: [CAAnimation], to box: UIView, duration: CFTimeInterval, raise: UIView?) {
        let g = CAAnimationGroup()
        g.animations = anims
        g.duration = duration
        box.layer.add(g, forKey: "bubbleFx")
        // Above the rows around it while it is bigger than its own row.
        guard let raise else { return }
        let was = raise.layer.zPosition
        raise.layer.zPosition = 100
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak raise] in
            if raise?.layer.zPosition == 100 { raise?.layer.zPosition = was }
        }
    }
}

/// The dust a slam throws up where the bubble lands: a ring spreading flat under it and thirty
/// grains blown out to both sides, gone in 0.6 s. Drawn in the list, so it scrolls with the chat.
@MainActor
private final class DustPuff: UIView {
    private struct Grain {
        let layer: CALayer
        var x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat
        let r: CGFloat
    }
    private let ring = CAShapeLayer()
    private var grains: [Grain] = []
    private var link: CADisplayLink?
    private var t: CGFloat = 0
    private var last: CFTimeInterval = 0
    private let half: CGFloat
    private let origin: CGPoint
    private static let life: CGFloat = 0.6

    init(center: CGPoint, width: CGFloat) {
        half = width / 2
        let w = width + 560, h: CGFloat = 220
        origin = CGPoint(x: w / 2, y: h / 2)
        super.init(frame: CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h))
        isUserInteractionEnabled = false
        backgroundColor = .clear
        accessibilityElementsHidden = true
        let color = UIColor(white: 0.5, alpha: 0.8).cgColor
        ring.fillColor = nil
        ring.strokeColor = color
        ring.lineWidth = 2
        ring.opacity = 0
        layer.addSublayer(ring)
        for _ in 0..<30 {
            let side: CGFloat = Bool.random() ? -1 : 1
            let l = CALayer()
            l.backgroundColor = color
            l.opacity = 0
            layer.addSublayer(l)
            grains.append(Grain(layer: l, x: origin.x + side * .random(in: 0...1) * half, y: origin.y - 2,
                                vx: side * (50 + .random(in: 0...130)), vy: -(8 + .random(in: 0...45)),
                                r: 1.4 + .random(in: 0...2.8)))
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func start() {
        last = CACurrentMediaTime()
        let l = CADisplayLink(target: self, selector: #selector(step))
        l.add(to: .main, forMode: .common)
        link = l
        step()
    }

    @objc private func step() {
        let now = CACurrentMediaTime()
        let dt = CGFloat(min(max(now - last, 0), 0.05))
        last = now
        t += dt
        let k = 1 - t / Self.life
        guard k > 0, window != nil else {
            link?.invalidate()
            link = nil
            removeFromSuperview()
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let rx = half + t * 150
        ring.path = UIBezierPath(ovalIn: CGRect(x: origin.x - rx, y: origin.y - rx * 0.15,
                                                width: rx * 2, height: rx * 0.3)).cgPath
        ring.opacity = Float(k * 0.45)
        for i in grains.indices {
            grains[i].vx *= CGFloat(exp(Double(-4 * dt)))
            grains[i].vy += 50 * dt
            grains[i].x += grains[i].vx * dt
            grains[i].y += grains[i].vy * dt
            let r = grains[i].r * (1 + t * 2.2)
            let l = grains[i].layer
            l.bounds = CGRect(x: 0, y: 0, width: r * 2, height: r * 2)
            l.cornerRadius = r
            l.position = CGPoint(x: grains[i].x, y: grains[i].y)
            l.opacity = Float(k * 0.7)
        }
        CATransaction.commit()
    }
}
