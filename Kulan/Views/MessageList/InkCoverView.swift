import UIKit

/// ⛔ INVISIBLE INK (owner 2026-11-29, send effect id "ink"). A text bubble sent with it keeps its
/// words under drifting, twinkling dust, on both phones, every time it is shown. Touching or rubbing
/// clears the dust under the finger (a soft 20 pt circle) and shows the words there; 1.5 s after the
/// last touch the dust starts coming back and covers everything again by about 4 s.
///
/// How: the words are not drawn over, they are MASKED. `textMask` is the label's mask and holds
/// what has been rubbed clear; the dust has the opposite mask. So it works on every bubble fill
/// (colour, gradient, glass, picture). One small bitmap (half a pixel per point) holds the cleared
/// amount; it is only touched while a finger is on it or the dust is coming back.
///
/// The dust moves on Core Animation's own clock (an emitter) and is paused while the row is off
/// screen (`setOnScreen`). Reduce Motion: still dust, drawn once, that clears on touch the same way.
/// VoiceOver reads the message from the row as usual; this view has no element of its own. Copy,
/// reply and forward use the message itself, never this view.
@MainActor
final class InkCoverView: UIView, UIGestureRecognizerDelegate {
    /// The label's mask: opaque where the words have been rubbed clear. Sized and placed by the row.
    let textMask = CALayer()
    private let dust = CAEmitterLayer()
    private let still = CALayer()
    private let dustMask = CALayer()
    private var key = ""
    private var isStill = false

    /// The cleared amount, 0...1, per bitmap pixel, row by row.
    private var cleared: [Float] = []
    private var bw = 0, bh = 0
    private static let px: CGFloat = 0.5
    private static let radius: CGFloat = 20

    private var dirty = false
    private var lastRub: CFTimeInterval = 0
    private var lastPoint: CGPoint?
    private var lastPointAt: CFTimeInterval = 0
    private var link: CADisplayLink?
    private var lastTick: CFTimeInterval = 0
    private var onScreen = true
    private var paused = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        clipsToBounds = true
        layer.cornerRadius = 8
        layer.cornerCurve = .continuous
        dust.emitterShape = .rectangle
        dust.emitterMode = .surface
        dust.renderMode = .unordered
        dust.mask = dustMask
        still.mask = nil
        layer.addSublayer(dust)
        layer.addSublayer(still)
        dustMask.backgroundColor = UIColor.black.cgColor
        textMask.contentsGravity = .resize
        dustMask.contentsGravity = .resize
        let pan = UIPanGestureRecognizer(target: self, action: #selector(rubPan(_:)))
        pan.delegate = self
        addGestureRecognizer(pan)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Covers `frame` (bubble coordinates) for message `id`, the dust in `color` (the words' own
    /// colour, so it reads on any bubble). The same message at the same size keeps what is cleared.
    func show(id: String, frame: CGRect, color: UIColor, onScreen: Bool) {
        let reduce = UIAccessibility.isReduceMotionEnabled
        let rgba = color.resolvedColor(with: traitCollection).cgColor
        let k = "\(id)|\(Int(frame.width))x\(Int(frame.height))|\(rgba.components ?? [])|\(reduce)"
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.frame = frame
        if k != key {
            key = k
            isStill = reduce
            build(size: frame.size, color: rgba, reduce: reduce)
        }
        CATransaction.commit()
        setOnScreen(onScreen)
    }

    /// No ink on this row any more (a reused row).
    func hide() {
        isHidden = true
        key = ""
        stopTick()
        dust.birthRate = 0
        dust.emitterCells = nil
        still.contents = nil
    }

    /// The row went off screen or came back: the dust stops moving while nobody can see it.
    func setOnScreen(_ on: Bool) {
        onScreen = on
        if on {
            if paused {
                paused = false
                let at = dust.timeOffset
                dust.speed = 1
                dust.timeOffset = 0
                dust.beginTime = 0
                dust.beginTime = dust.convertTime(CACurrentMediaTime(), from: nil) - at
            }
            if dirty { startTick() }
        } else {
            if !paused, !isStill {
                paused = true
                let at = dust.convertTime(CACurrentMediaTime(), from: nil)
                dust.speed = 0
                dust.timeOffset = at
            }
            stopTick()
        }
    }

    private func build(size: CGSize, color: CGColor, reduce: Bool) {
        bw = max(1, Int((size.width * Self.px).rounded(.up)))
        bh = max(1, Int((size.height * Self.px).rounded(.up)))
        cleared = [Float](repeating: 0, count: bw * bh)
        dirty = false
        stopTick()
        let bounds = CGRect(origin: .zero, size: size)
        dust.frame = bounds
        still.frame = bounds
        dustMask.frame = bounds
        // Fully covered: the words are hidden (an empty mask), the dust shows everywhere.
        textMask.contents = nil
        dustMask.contents = nil
        dustMask.backgroundColor = UIColor.black.cgColor
        // About one grain per 8 square points, as in the approved demo, at most 700.
        let count = Float(min(700, max(20, size.width * size.height / 8)))
        if reduce {
            dust.birthRate = 0
            dust.emitterCells = nil
            still.isHidden = false
            still.mask = dustMask
            dust.mask = nil
            still.contents = Self.stillDust(size, color: color, count: Int(count))
            still.contentsScale = traitCollection.displayScale
        } else {
            still.isHidden = true
            still.contents = nil
            still.mask = nil
            dust.mask = dustMask
            let cell = CAEmitterCell()
            cell.contents = Self.grain
            cell.color = color
            cell.lifetime = 1.6
            cell.lifetimeRange = 0.6
            cell.birthRate = count / 1.6
            cell.velocity = 7
            cell.velocityRange = 7
            cell.emissionRange = .pi * 2
            cell.scale = 0.5
            cell.scaleRange = 0.25
            cell.alphaRange = 0.7
            cell.alphaSpeed = -0.45
            dust.emitterPosition = CGPoint(x: size.width / 2, y: size.height / 2)
            dust.emitterSize = size
            dust.birthRate = 1
            dust.speed = 1
            dust.timeOffset = 0
            paused = false
            dust.emitterCells = [cell]
            // Already full when it first shows, not filling up in front of the reader.
            dust.beginTime = CACurrentMediaTime() - 1.6
        }
    }

    // MARK: - Rubbing

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        lastPoint = nil
        if let t = touches.first { rub(at: t.location(in: self)) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        if let t = touches.first { rub(at: t.location(in: self)) }
    }

    @objc private func rubPan(_ g: UIPanGestureRecognizer) {
        if g.state == .began { lastPoint = nil }
        rub(at: g.location(in: self))
    }

    /// A finger that starts on the ink rubs it: the list's scroll and the reply swipe wait for this
    /// to fail, which it does only when the finger never moves (a tap or a long press).
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        other is UIPanGestureRecognizer && other.view !== self
    }

    private func rub(at p: CGPoint) {
        guard !cleared.isEmpty else { return }
        let now = CACurrentMediaTime()
        if let from = lastPoint, now - lastPointAt < 0.12 {
            let dx = p.x - from.x, dy = p.y - from.y
            let steps = min(20, max(1, Int((hypot(dx, dy) / 5).rounded(.up))))
            for i in 1...steps {
                let u = CGFloat(i) / CGFloat(steps)
                dab(CGPoint(x: from.x + dx * u, y: from.y + dy * u))
            }
        } else {
            dab(p)
        }
        lastPoint = p
        lastPointAt = now
        lastRub = now
        dirty = true
        publish()
        if onScreen { startTick() }
    }

    /// A soft circle: fully clear in the middle, 85% at half way, nothing at its edge.
    private func dab(_ p: CGPoint) {
        let r = Self.radius * Self.px
        let cx = p.x * Self.px, cy = p.y * Self.px
        let x0 = max(0, Int(cx - r)), x1 = min(bw - 1, Int(cx + r))
        let y0 = max(0, Int(cy - r)), y1 = min(bh - 1, Int(cy + r))
        guard x0 <= x1, y0 <= y1 else { return }
        for y in y0...y1 {
            for x in x0...x1 {
                let d = hypot(CGFloat(x) + 0.5 - cx, CGFloat(y) + 0.5 - cy) / r
                guard d < 1 else { continue }
                let v = Float(d < 0.55 ? 1 - 0.15 * d / 0.55 : 0.85 * (1 - d) / 0.45)
                let i = y * bw + x
                if v > cleared[i] { cleared[i] = v }
            }
        }
    }

    // MARK: - The dust coming back

    private func startTick() {
        guard link == nil else { return }
        lastTick = CACurrentMediaTime()
        let l = CADisplayLink(target: self, selector: #selector(tick))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        l.add(to: .main, forMode: .common)
        link = l
    }

    private func stopTick() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        let dt = Float(min(max(now - lastTick, 0), 0.05))
        lastTick = now
        guard dirty, window != nil, onScreen else { stopTick(); return }
        let idle = now - lastRub
        if idle > 4.0 {
            for i in cleared.indices { cleared[i] = 0 }
            dirty = false
            publish()
            stopTick()
        } else if idle > 1.5 {
            let k = Float(exp(Double(-2.2 * dt)))
            for i in cleared.indices where cleared[i] > 0 { cleared[i] *= k }
            publish()
        }
    }

    /// Hands the cleared amount to both masks: the words where it is clear, the dust elsewhere.
    private func publish() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard dirty else {
            textMask.contents = nil
            dustMask.contents = nil
            dustMask.backgroundColor = UIColor.black.cgColor
            return
        }
        textMask.contents = Self.image(bw, bh) { cleared[$0] }
        dustMask.contents = Self.image(bw, bh) { 1 - cleared[$0] }
        dustMask.backgroundColor = nil
    }

    /// A white picture whose opacity per pixel is `alpha(index)`.
    private static func image(_ w: Int, _ h: Int, _ alpha: (Int) -> Float) -> CGImage? {
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h) {
            let a = UInt8(max(0, min(1, alpha(i))) * 255)
            bytes[i * 4] = a; bytes[i * 4 + 1] = a; bytes[i * 4 + 2] = a; bytes[i * 4 + 3] = a
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// One grain: a small soft white dot (tinted by the emitter cell's colour).
    private static let grain: CGImage? = {
        let r = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4))
        return r.image { ctx in
            UIColor.white.setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: 0.5, y: 0.5, width: 3, height: 3))
        }.cgImage
    }()

    /// Reduce Motion: the dust drawn once, still.
    private static func stillDust(_ size: CGSize, color: CGColor, count: Int) -> CGImage? {
        guard size.width >= 1, size.height >= 1 else { return nil }
        let r = UIGraphicsImageRenderer(size: size)
        return r.image { ctx in
            let c = ctx.cgContext
            c.setFillColor(color)
            for _ in 0..<count {
                let s: CGFloat = Double.random(in: 0...1) < 0.25 ? 1.6 : 1
                c.setAlpha(.random(in: 0.35...0.8))
                c.fill(CGRect(x: .random(in: 0..<size.width), y: .random(in: 0..<size.height), width: s, height: s))
            }
        }.cgImage
    }
}
