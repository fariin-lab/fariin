import UIKit

// SCRATCH CARD: THE GIFT COVER (owner 2026-11-30, approved demo gift-cover-demo.html).
//
// The photo arrives wrapped like a present: red wrapping paper (#e8344e -> #c21f3a, a faint white
// dot pattern), a gold ribbon cross (#ffd34d, a #e5a91a edge) a little above the middle, a bow at the
// crossing. Not rubbed: in the scratch session the friend pulls the ribbon's tail down (`pull` 0...1)
// and at the end the paper splits into four flaps that fold away (`ScratchSessionView`).
// The paper is opaque: nothing of the photo shows under it, in the chat, in a snapshot or a tile.
// Our own drawing (the reference the owner sent has no license: only the idea was taken).

enum GiftArt {
    static let wrapTop = UIColor(red: 0xE8 / 255, green: 0x34 / 255, blue: 0x4E / 255, alpha: 1)
    static let wrapBottom = UIColor(red: 0xC2 / 255, green: 0x1F / 255, blue: 0x3A / 255, alpha: 1)
    static let ribbon = UIColor(red: 0xFF / 255, green: 0xD3 / 255, blue: 0x4D / 255, alpha: 1)
    static let ribbonEdge = UIColor(red: 0xE5 / 255, green: 0xA9 / 255, blue: 0x1A / 255, alpha: 1)

    /// Where the ribbons cross, as a fraction of the height (the demo's 0.42).
    static let crossY: CGFloat = 0.42

    /// The crossing in points, on whole points so the four flaps meet with no seam.
    static func cross(_ s: CGSize) -> CGPoint {
        CGPoint(x: (s.width / 2).rounded(), y: (s.height * crossY).rounded())
    }

    /// The ribbon's width (the demo's max(10, 7% of the width)).
    static func ribbonWidth(_ w: CGFloat) -> CGFloat { max(10, w * 0.07) }

    /// The dot pattern is drawn at the demo's size on a bubble or a card, smaller on a small tile.
    private static func dotScale(_ w: CGFloat) -> CGFloat { min(1, max(0.4, w / 200)) }

    private static let paperCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 24
        return c
    }()

    /// The paper with the ribbon cross for a cover of `size` (no bow: the bow is its own layer, it
    /// moves). Kept by size: the bubbles of one chat share a few.
    static func paper(_ size: CGSize) -> UIImage {
        let size = CGSize(width: max(1, size.width.rounded()), height: max(1, size.height.rounded()))
        let key = "\(size.width)x\(size.height)" as NSString
        if let hit = paperCache.object(forKey: key) { return hit }
        let fmt = UIGraphicsImageRendererFormat.preferred()
        fmt.opaque = true
        let img = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            drawPaper(ctx.cgContext, size: size)
        }
        paperCache.setObject(img, forKey: key)
        return img
    }

    private static func drawPaper(_ c: CGContext, size: CGSize) {
        let w = size.width, h = size.height
        let colors = [wrapTop.cgColor, wrapBottom.cgColor] as CFArray
        if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
            c.drawLinearGradient(g, start: .zero, end: CGPoint(x: w, y: h),
                                 options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        } else {
            c.setFillColor(wrapBottom.cgColor)
            c.fill(CGRect(origin: .zero, size: size))
        }
        // The dots: radius 3 every 26 pt, rows offset by half a step (the demo's pattern), 16% white.
        let k = dotScale(w)
        let r = 3 * k, step = 26 * k
        c.setFillColor(UIColor.white.withAlphaComponent(0.16).cgColor)
        var row = 0
        var y = 10 * k
        while y < h + r {
            var x = (row % 2 == 0 ? 5 : 18) * k
            while x < w + r {
                c.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
                x += step
            }
            y += step
            row += 1
        }
        // The ribbon cross, with the darker edge on its left and top.
        let rb = ribbonWidth(w)
        let p = cross(size)
        let edge: CGFloat = w >= 150 ? 2 : 1
        c.setFillColor(ribbon.cgColor)
        c.fill(CGRect(x: p.x - rb / 2, y: 0, width: rb, height: h))
        c.fill(CGRect(x: 0, y: p.y - rb / 2, width: w, height: rb))
        c.setFillColor(ribbonEdge.cgColor)
        c.fill(CGRect(x: p.x - rb / 2, y: 0, width: edge, height: h))
        c.fill(CGRect(x: 0, y: p.y - rb / 2, width: w, height: edge))
    }

    // MARK: The bow, drawn around the crossing (0, 0)

    /// The bow's two loops. `loop` is the demo's w * 0.13, smaller as the ribbon is pulled.
    static func loopsPath(loop: CGFloat) -> CGPath {
        let p = CGMutablePath()
        for s: CGFloat in [-1, 1] {
            let t = CGAffineTransform(translationX: s * loop * 0.8, y: -loop * 0.2).rotated(by: s * -0.5)
            p.addEllipse(in: CGRect(x: -loop, y: -loop * 0.55, width: loop * 2, height: loop * 1.1), transform: t)
        }
        return p
    }

    /// The knot in the middle of the bow.
    static func knotPath(rb: CGFloat) -> CGPath {
        let r = rb * 0.75
        return CGPath(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2), transform: nil)
    }

    /// The ribbon's tail hanging from the knot, `length` down; it leans a little as it is pulled.
    static func tailPath(rb: CGFloat, length: CGFloat, pull: CGFloat) -> CGPath {
        let p = CGMutablePath()
        let lean = pull * 6
        p.move(to: CGPoint(x: -rb * 0.3, y: 0))
        p.addQuadCurve(to: CGPoint(x: -rb * 0.6 + lean, y: length), control: CGPoint(x: -rb * 1.2, y: length * 0.5))
        p.addLine(to: CGPoint(x: rb * 0.4 + lean, y: length + 4))
        p.addQuadCurve(to: CGPoint(x: rb * 0.3, y: 0), control: CGPoint(x: -rb * 0.2, y: length * 0.5))
        p.closeSubpath()
        return p
    }

    /// The picker's tile: paper, ribbon and bow in one picture.
    static func tile(_ size: CGSize) -> UIImage {
        let fmt = UIGraphicsImageRendererFormat.preferred()
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            let c = ctx.cgContext
            drawPaper(c, size: size)
            let p = cross(size)
            let rb = ribbonWidth(size.width)
            c.translateBy(x: p.x, y: p.y)
            c.setFillColor(ribbon.cgColor)
            c.setStrokeColor(ribbonEdge.cgColor)
            c.setLineWidth(1)
            for path in [loopsPath(loop: max(9, size.width * 0.16)), knotPath(rb: rb),
                         tailPath(rb: rb, length: size.height * 0.22, pull: 0)] {
                c.addPath(path)
                c.drawPath(using: .fillStroke)
            }
        }
    }
}

/// The wrapped present over a Scratch Card photo: the paper as four flaps (one quadrant each, meeting
/// at the ribbon crossing) and the bow (loops, knot, tail) on top. `.bubble`: the chat's cover, whose
/// bow bobs now and then. `.session`: the big card, whose tail follows the pull and which unwraps.
/// Opaque until it unwraps. Takes no touches.
final class GiftWrapView: UIView {
    enum Style { case bubble, session }

    let style: Style
    private let flaps: [CALayer] = (0..<4).map { _ in CALayer() }
    private let bow = CALayer()
    private let loops = CAShapeLayer()
    private let knot = CAShapeLayer()
    private let tail = CAShapeLayer()
    private var laidOut: CGSize = .zero
    private(set) var pull: CGFloat = 0
    private var unwrapped = false

    init(style: Style) {
        self.style = style
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        // Under the flaps: the paper's own red, so no seam between them ever shows the photo.
        backgroundColor = GiftArt.wrapBottom
        for f in flaps {
            f.contentsGravity = .resize
            layer.addSublayer(f)
        }
        for s in [loops, knot, tail] {
            s.fillColor = GiftArt.ribbon.cgColor
            s.strokeColor = GiftArt.ribbonEdge.cgColor
            s.lineJoin = .round
            bow.addSublayer(s)
        }
        // The demo's order: loops, then the knot over them, then the tail over the knot.
        layer.addSublayer(bow)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The crossing, in this view's points.
    var crossing: CGPoint { GiftArt.cross(bounds.size) }

    /// The tail's length: on the card it grows with the pull (the demo's 18% to 50% of the height).
    private var tailLength: CGFloat {
        let h = bounds.height
        return style == .session ? h * 0.18 + pull * h * 0.32 : h * 0.14
    }

    /// The tail's tip, in this view's points (where the hint hand sits).
    var tailTip: CGPoint {
        let c = crossing
        return CGPoint(x: c.x, y: c.y + tailLength)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let s = bounds.size
        guard s.width > 1, s.height > 1, s != laidOut else { return }
        laidOut = s
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let img = GiftArt.paper(s)
        let c = crossing
        let w = s.width, h = s.height
        let quads = [CGRect(x: 0, y: 0, width: c.x, height: c.y),
                     CGRect(x: c.x, y: 0, width: w - c.x, height: c.y),
                     CGRect(x: 0, y: c.y, width: c.x, height: h - c.y),
                     CGRect(x: c.x, y: c.y, width: w - c.x, height: h - c.y)]
        for (f, r) in zip(flaps, quads) {
            f.frame = r
            f.contents = img.cgImage
            f.contentsScale = img.scale
            f.contentsRect = CGRect(x: r.minX / w, y: r.minY / h, width: r.width / w, height: r.height / h)
        }
        bow.bounds = .zero
        bow.position = c
        let line: CGFloat = w >= 150 ? (style == .session ? 2 : 1.5) : 1
        for l in [loops, knot, tail] { l.lineWidth = line }
        CATransaction.commit()
        drawBow()
        if style == .bubble { restartBob() }
    }

    /// How far the ribbon is pulled, 0...1 (the session).
    func setPull(_ p: CGFloat) {
        let p = max(0, min(1, p))
        guard p != pull else { return }
        pull = p
        drawBow()
    }

    private func drawBow() {
        let w = bounds.width
        guard w > 1 else { return }
        let rb = GiftArt.ribbonWidth(w)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        loops.path = GiftArt.loopsPath(loop: w * 0.13 * (1 - pull * 0.5))
        knot.path = GiftArt.knotPath(rb: rb)
        tail.path = GiftArt.tailPath(rb: rb, length: tailLength, pull: pull)
        CATransaction.commit()
    }

    // MARK: The bubble's bob

    /// The bow hops a little at the start of every 4 s (the demo's sin(2.2 t) e^-t, 4 pt), for 20 s
    /// after the bubble comes on screen or changes, then rests: an endless animation would keep a
    /// still chat redrawing. None with Reduce Motion.
    func restartBob() {
        guard style == .bubble, !unwrapped else { return }
        guard !UIAccessibility.isReduceMotionEnabled, bounds.width > 1 else {
            bow.removeAnimation(forKey: "bob")
            return
        }
        guard bow.animation(forKey: "bob") == nil else { return }
        let a = CAKeyframeAnimation(keyPath: "transform.translation.y")
        let n = 40
        a.values = (0...n).map { i -> NSNumber in
            let t = Double(i) / Double(n) * 4
            return NSNumber(value: -max(0, sin(t * 2.2)) * exp(-t) * 4)
        }
        a.duration = 4
        a.repeatCount = 5
        bow.add(a, forKey: "bob")
    }

    func stopBob() { bow.removeAnimation(forKey: "bob") }

    // MARK: Unwrap (the session)

    /// The bow loosens (grows a little and goes), the four flaps slide out from the crossing, turning
    /// as they fold away, and fade, over `duration` (the demo's 0.55 s). The red under them goes at
    /// once, so the photo shows between the flaps as they part.
    func unwrap(duration: CFTimeInterval = 0.55) {
        guard !unwrapped else { return }
        unwrapped = true
        let w = bounds.width, h = bounds.height
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backgroundColor = .clear
        let dirs: [(CGFloat, CGFloat)] = [(-1, -1), (1, -1), (-1, 1), (1, 1)]
        for (f, d) in zip(flaps, dirs) {
            let tx = CABasicAnimation(keyPath: "transform.translation.x")
            tx.fromValue = 0
            tx.toValue = d.0 * w * 0.9
            let ty = CABasicAnimation(keyPath: "transform.translation.y")
            ty.fromValue = 0
            ty.toValue = d.1 * h * 0.6
            let rz = CABasicAnimation(keyPath: "transform.rotation.z")
            rz.fromValue = 0
            rz.toValue = d.0 * d.1 * 0.35
            let op = CABasicAnimation(keyPath: "opacity")
            op.fromValue = 1
            op.toValue = 0
            let g = CAAnimationGroup()
            g.animations = [tx, ty, rz, op]
            g.duration = duration
            g.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0, 0.6, 1)
            g.fillMode = .forwards
            g.isRemovedOnCompletion = false
            f.opacity = 0
            f.add(g, forKey: "unwrap")
        }
        bow.removeAnimation(forKey: "bob")
        let sc = CABasicAnimation(keyPath: "transform.scale")
        sc.fromValue = 1
        sc.toValue = 1.25
        let op = CABasicAnimation(keyPath: "opacity")
        op.fromValue = 1
        op.toValue = 0
        let g = CAAnimationGroup()
        g.animations = [sc, op]
        g.duration = min(0.25, duration)
        g.timingFunction = CAMediaTimingFunction(name: .easeOut)
        g.fillMode = .forwards
        g.isRemovedOnCompletion = false
        bow.opacity = 0
        bow.add(g, forKey: "loosen")
        CATransaction.commit()
    }
}
