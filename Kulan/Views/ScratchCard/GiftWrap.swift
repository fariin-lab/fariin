import UIKit

// SCRATCH CARD: THE GIFT COVER (owner 2026-11-30, approved demo gift-cover-demo.html).
//
// The photo arrives wrapped like a present: red wrapping paper with a soft light from above, a faint
// white dot pattern and a darker edge, a gold satin ribbon cross a little above the middle (light
// along its middle, darker at its edges, a small shadow on the paper beside it), and a bow at the
// crossing (two loops lit on top and shaded inside, a knot, two tails cut in a V, a soft shadow
// under it). Not rubbed: in the scratch session the friend pulls the ribbon's tail down (`pull`
// 0...1) and at the end the box shakes, the ribbon and bow fly off and the paper tears open
// (`ScratchSessionView.unwrap`).
//
// ⛔ IT MUST READ AS A PRESENT, NOT A PICTURE (owner 2026-11-30, build 1282: "it just looks like an
// image, the user doesn't feel it's a gift"). Build 1282 drew flat colours. Now the paper has depth,
// a foil sheen sweeps across it every 3 s, the gift gives a little wiggle every 4 s with a few
// sparkles twinkling round the bow, and the bubble wears a glass "Open" pill with a gift icon. The
// idle life runs for a while after the bubble is shown, only while it is in a window, never with
// Reduce Motion.
// The paper is opaque: nothing of the photo shows under it, in the chat, in a snapshot or a tile.
// Our own drawing (the reference the owner sent has no license: only the idea was taken).

/// ⛔ THE UNWRAP RUNS ON ITS OWN CLOCK (owner 2026-11-30, build 1283: the bow dropped, then the photo
/// sat at 85% in a dark frame for about two seconds with no tear, flash or confetti, then jumped to
/// full size). Every step used to be timed from `CACurrentMediaTime()` read in `unwrap`, as an
/// absolute `beginTime`. Those times only mean something if the transaction carrying them reaches the
/// render server at once; any hold-up on the main thread before that commit (the reveal's own
/// bookkeeping ran in the same turn) put the whole sequence in the past, so it arrived already over:
/// the flaps, bow and ribbons at their end (gone), the flash and rays faded, the photo's spring lost.
/// Now each step is a group with no `beginTime` (Core Animation sets it to the commit's own time),
/// holding its real step `start` seconds into that, so the sequence starts when it is on screen,
/// whatever ran before.
enum GiftTimeline {
    /// `anims` played together for `duration`, starting `start` s after the commit that carries them,
    /// held at their first values before and their last values after.
    static func step(_ anims: [CAAnimation], start: CFTimeInterval, duration: CFTimeInterval,
                     timing: CAMediaTimingFunction? = nil) -> CAAnimationGroup {
        let inner = CAAnimationGroup()
        inner.animations = anims
        inner.beginTime = start   // in the outer group's time
        inner.duration = duration
        inner.fillMode = .both
        inner.timingFunction = timing
        return wrap(inner, start: start, duration: duration)
    }

    /// One animation (a spring keeps its own curve) on the same clock.
    static func wrap(_ a: CAAnimation, start: CFTimeInterval, duration: CFTimeInterval) -> CAAnimationGroup {
        a.beginTime = start
        a.duration = duration
        a.fillMode = .both
        let outer = CAAnimationGroup()
        outer.animations = [a]
        outer.duration = start + duration
        outer.fillMode = .forwards
        outer.isRemovedOnCompletion = false
        return outer
    }
}

enum GiftArt {
    static let wrapTop = UIColor(red: 0xF2 / 255, green: 0x4D / 255, blue: 0x65 / 255, alpha: 1)
    static let wrapMid = UIColor(red: 0xE8 / 255, green: 0x34 / 255, blue: 0x4E / 255, alpha: 1)
    static let wrapBottom = UIColor(red: 0xC2 / 255, green: 0x1F / 255, blue: 0x3A / 255, alpha: 1)
    static let ribbon = UIColor(red: 0xFF / 255, green: 0xD3 / 255, blue: 0x4D / 255, alpha: 1)
    static let ribbonLight = UIColor(red: 0xFF / 255, green: 0xEE / 255, blue: 0xA6 / 255, alpha: 1)
    static let ribbonEdge = UIColor(red: 0xE5 / 255, green: 0xA9 / 255, blue: 0x1A / 255, alpha: 1)
    static let ribbonDark = UIColor(red: 0xB9 / 255, green: 0x7C / 255, blue: 0x0C / 255, alpha: 1)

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

    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 48
        // A byte budget too: each paper is a full-size bitmap at screen scale (a bubble about 3 MB, a
        // session card about 6 MB), so 48 by count alone could keep 100+ MB of sizes no bubble shows.
        c.totalCostLimit = 32 * 1024 * 1024
        return c
    }()

    /// An image's bytes in memory (4 per pixel), the cache's cost for it.
    private static func cost(_ i: UIImage) -> Int {
        Int(i.size.width * i.scale) * Int(i.size.height * i.scale) * 4
    }

    /// The paper alone for a cover of `size` (the ribbons and the bow are their own layers: they
    /// fly off). Kept by size: the bubbles of one chat share a few.
    static func paper(_ size: CGSize) -> UIImage {
        let size = CGSize(width: max(1, size.width.rounded()), height: max(1, size.height.rounded()))
        let key = "paper \(size.width)x\(size.height)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let fmt = UIGraphicsImageRendererFormat.preferred()
        fmt.opaque = true
        let img = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            drawPaper(ctx.cgContext, size: size)
        }
        cache.setObject(img, forKey: key, cost: cost(img))
        return img
    }

    /// One satin ribbon band of `size`, lit along its middle and darker at its edges. `vertical`:
    /// the light runs down it (the band goes top to bottom).
    static func ribbonStrip(_ size: CGSize, vertical: Bool) -> UIImage {
        let size = CGSize(width: max(1, size.width.rounded()), height: max(1, size.height.rounded()))
        let key = "ribbon \(vertical) \(size.width)x\(size.height)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let fmt = UIGraphicsImageRendererFormat.preferred()
        fmt.opaque = true
        let img = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            drawRibbon(ctx.cgContext, in: CGRect(origin: .zero, size: size), vertical: vertical)
        }
        cache.setObject(img, forKey: key, cost: cost(img))
        return img
    }

    private static func drawPaper(_ c: CGContext, size: CGSize) {
        let w = size.width, h = size.height
        let space = CGColorSpaceCreateDeviceRGB()
        // The light from above: lighter at the top, deeper at the bottom.
        if let g = CGGradient(colorsSpace: space, colors: [wrapTop.cgColor, wrapMid.cgColor, wrapBottom.cgColor] as CFArray,
                              locations: [0, 0.45, 1]) {
            c.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: h),
                                 options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        } else {
            c.setFillColor(wrapMid.cgColor)
            c.fill(CGRect(origin: .zero, size: size))
        }
        // The dots: radius 3 every 26 pt, rows offset by half a step (the demo's pattern), 14% white.
        let k = dotScale(w)
        let r = 3 * k, step = 26 * k
        c.setFillColor(UIColor.white.withAlphaComponent(0.14).cgColor)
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
        // A soft glow top left, where the light falls.
        if let g = CGGradient(colorsSpace: space, colors: [UIColor.white.withAlphaComponent(0.2).cgColor,
                                                           UIColor.white.withAlphaComponent(0).cgColor] as CFArray,
                              locations: [0, 1]) {
            let p = CGPoint(x: w * 0.25, y: h * 0.12)
            c.drawRadialGradient(g, startCenter: p, startRadius: 0, endCenter: p, endRadius: max(w, h) * 0.7, options: [])
        }
        // The edges a little darker, as a box's sides turning away (the inner shadow).
        if let g = CGGradient(colorsSpace: space, colors: [UIColor.black.withAlphaComponent(0).cgColor,
                                                           UIColor.black.withAlphaComponent(0.24).cgColor] as CFArray,
                              locations: [0, 1]) {
            let p = CGPoint(x: w / 2, y: h / 2)
            c.drawRadialGradient(g, startCenter: p, startRadius: min(w, h) * 0.38, endCenter: p,
                                 endRadius: hypot(w, h) / 2, options: [.drawsAfterEndLocation])
        }
    }

    private static func drawRibbon(_ c: CGContext, in rect: CGRect, vertical: Bool) {
        c.saveGState()
        c.clip(to: rect)
        let colors = [ribbonDark.cgColor, ribbon.cgColor, ribbonLight.cgColor, ribbon.cgColor, ribbonEdge.cgColor] as CFArray
        if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.22, 0.5, 0.78, 1]) {
            let a = vertical ? CGPoint(x: rect.minX, y: rect.midY) : CGPoint(x: rect.midX, y: rect.minY)
            let b = vertical ? CGPoint(x: rect.maxX, y: rect.midY) : CGPoint(x: rect.midX, y: rect.maxY)
            c.drawLinearGradient(g, start: a, end: b, options: [])
        } else {
            c.setFillColor(ribbon.cgColor)
            c.fill(rect)
        }
        // Two fine lines a little in from the edges, the woven border of a satin ribbon.
        let t = vertical ? rect.width : rect.height
        let line = max(0.5, t * 0.05)
        c.setFillColor(UIColor.white.withAlphaComponent(0.35).cgColor)
        if vertical {
            c.fill(CGRect(x: rect.minX + t * 0.16, y: rect.minY, width: line, height: rect.height))
            c.fill(CGRect(x: rect.maxX - t * 0.16 - line, y: rect.minY, width: line, height: rect.height))
        } else {
            c.fill(CGRect(x: rect.minX, y: rect.minY + t * 0.16, width: rect.width, height: line))
            c.fill(CGRect(x: rect.minX, y: rect.maxY - t * 0.16 - line, width: rect.width, height: line))
        }
        c.restoreGState()
    }

    // MARK: The bow, drawn around the crossing (0, 0)

    /// Each loop's place: shifted out to its side, turned up and out.
    private static func loopTransform(_ side: CGFloat, loop: CGFloat) -> CGAffineTransform {
        CGAffineTransform(translationX: side * loop * 0.8, y: -loop * 0.2).rotated(by: side * -0.5)
    }

    /// The bow's two loops. `loop` is the demo's w * 0.13, smaller as the ribbon is pulled.
    static func loopsPath(loop: CGFloat) -> CGPath {
        let p = CGMutablePath()
        for s: CGFloat in [-1, 1] {
            p.addEllipse(in: CGRect(x: -loop, y: -loop * 0.55, width: loop * 2, height: loop * 1.1),
                         transform: loopTransform(s, loop: loop))
        }
        return p
    }

    /// The inside of each loop, toward the knot: the shade that makes it a loop, not a disc.
    static func loopHolesPath(loop: CGFloat) -> CGPath {
        let p = CGMutablePath()
        for s: CGFloat in [-1, 1] {
            let t = loopTransform(s, loop: loop)
            p.addEllipse(in: CGRect(x: -s * loop * 0.25 - loop * 0.42, y: -loop * 0.2, width: loop * 0.84, height: loop * 0.42),
                         transform: t)
        }
        return p
    }

    /// The light along the top of each loop (stroked).
    static func loopShinePath(loop: CGFloat) -> CGPath {
        let p = CGMutablePath()
        for s: CGFloat in [-1, 1] {
            let t = loopTransform(s, loop: loop)
            p.move(to: CGPoint(x: -loop * 0.55, y: -loop * 0.36), transform: t)
            p.addQuadCurve(to: CGPoint(x: loop * 0.55, y: -loop * 0.36), control: CGPoint(x: 0, y: -loop * 0.62), transform: t)
        }
        return p
    }

    /// The knot in the middle of the bow: a rounded wrap of ribbon.
    static func knotPath(rb: CGFloat) -> CGPath {
        CGPath(roundedRect: CGRect(x: -rb * 0.72, y: -rb * 0.78, width: rb * 1.44, height: rb * 1.56),
               cornerWidth: rb * 0.48, cornerHeight: rb * 0.48, transform: nil)
    }

    /// The light on the knot.
    static func knotShinePath(rb: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: -rb * 0.45, y: -rb * 0.55, width: rb * 0.55, height: rb * 0.32), transform: nil)
    }

    /// Where a tail ends, from the knot: down and out to its side; the pulled one leans as it goes.
    static func tailEnd(length: CGFloat, side: CGFloat, pull: CGFloat) -> CGPoint {
        CGPoint(x: side * length * 0.3 * (1 - pull * 0.6) + (side < 0 ? pull * 6 : 0), y: length)
    }

    /// One tail from the knot, `length` down, its end cut in a V.
    static func tailPath(rb: CGFloat, length: CGFloat, side: CGFloat, pull: CGFloat) -> CGPath {
        let end = tailEnd(length: length, side: side, pull: pull)
        let len = max(1, hypot(end.x, end.y))
        let ux = end.x / len, uy = end.y / len
        let nx = -uy, ny = ux
        let half = rb * 0.45
        let a = CGPoint(x: nx * half * 0.7, y: ny * half * 0.7)
        let b = CGPoint(x: -nx * half * 0.7, y: -ny * half * 0.7)
        let a2 = CGPoint(x: end.x + nx * half, y: end.y + ny * half)
        let b2 = CGPoint(x: end.x - nx * half, y: end.y - ny * half)
        let notch = CGPoint(x: end.x - ux * half * 1.1, y: end.y - uy * half * 1.1)
        let bow = CGPoint(x: -side * rb * 0.35, y: 0)   // the tail curves a little as it hangs
        let p = CGMutablePath()
        p.move(to: a)
        p.addQuadCurve(to: a2, control: CGPoint(x: (a.x + a2.x) / 2 + bow.x, y: (a.y + a2.y) / 2))
        p.addLine(to: notch)
        p.addLine(to: b2)
        p.addQuadCurve(to: b, control: CGPoint(x: (b.x + b2.x) / 2 + bow.x, y: (b.y + b2.y) / 2))
        p.closeSubpath()
        return p
    }

    /// A four-point sparkle of radius `r` around (0, 0).
    static func sparklePath(_ r: CGFloat) -> CGPath {
        let p = CGMutablePath()
        let k = r * 0.22
        p.move(to: CGPoint(x: 0, y: -r))
        p.addQuadCurve(to: CGPoint(x: r, y: 0), control: CGPoint(x: k, y: -k))
        p.addQuadCurve(to: CGPoint(x: 0, y: r), control: CGPoint(x: k, y: k))
        p.addQuadCurve(to: CGPoint(x: -r, y: 0), control: CGPoint(x: -k, y: k))
        p.addQuadCurve(to: CGPoint(x: 0, y: -r), control: CGPoint(x: -k, y: -k))
        p.closeSubpath()
        return p
    }

    /// The picker's tile: paper, ribbon and bow in one picture, drawn as the bubble draws them.
    static func tile(_ size: CGSize) -> UIImage {
        let fmt = UIGraphicsImageRendererFormat.preferred()
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            let c = ctx.cgContext
            drawPaper(c, size: size)
            let p = cross(size)
            let rb = ribbonWidth(size.width)
            let v = CGRect(x: p.x - rb / 2, y: 0, width: rb, height: size.height)
            let h = CGRect(x: 0, y: p.y - rb / 2, width: size.width, height: rb)
            for (r, vertical) in [(h, false), (v, true)] {
                c.saveGState()
                c.setShadow(offset: CGSize(width: 0.5, height: 1), blur: 2, color: UIColor.black.withAlphaComponent(0.3).cgColor)
                c.setFillColor(ribbon.cgColor)
                c.fill(r)
                c.restoreGState()
                drawRibbon(c, in: r, vertical: vertical)
            }
            c.translateBy(x: p.x, y: p.y)
            let loop = max(9, size.width * 0.16)
            let tail = size.height * 0.2
            let parts = [tailPath(rb: rb, length: tail, side: -1, pull: 0), tailPath(rb: rb, length: tail, side: 1, pull: 0),
                         loopsPath(loop: loop), knotPath(rb: rb)]
            // The bow's soft shadow, then each part lit from above.
            c.saveGState()
            c.setShadow(offset: CGSize(width: 0, height: 1.5), blur: 3, color: UIColor.black.withAlphaComponent(0.35).cgColor)
            c.setFillColor(ribbon.cgColor)
            for part in parts { c.addPath(part) }
            c.fillPath()
            c.restoreGState()
            let space = CGColorSpaceCreateDeviceRGB()
            let lit = CGGradient(colorsSpace: space, colors: [ribbonLight.cgColor, ribbon.cgColor, ribbonEdge.cgColor] as CFArray,
                                 locations: [0, 0.5, 1])
            for part in parts {
                let box = part.boundingBoxOfPath
                c.saveGState()
                c.addPath(part)
                c.clip()
                if let lit {
                    c.drawLinearGradient(lit, start: CGPoint(x: box.midX, y: box.minY), end: CGPoint(x: box.midX, y: box.maxY), options: [])
                }
                c.restoreGState()
                c.addPath(part)
                c.setStrokeColor(ribbonEdge.cgColor)
                c.setLineWidth(1)
                c.strokePath()
            }
            c.addPath(loopHolesPath(loop: loop))
            c.setFillColor(ribbonDark.withAlphaComponent(0.45).cgColor)
            c.fillPath()
            c.addPath(loopShinePath(loop: loop))
            c.setStrokeColor(UIColor.white.withAlphaComponent(0.6).cgColor)
            c.setLineWidth(max(1, loop * 0.09))
            c.setLineCap(.round)
            c.strokePath()
        }
    }
}

/// A ribbon part lit from above: a gradient cut to `path`, with a thin darker outline.
private final class SatinShape {
    let fill = CAGradientLayer()
    let outline = CAShapeLayer()
    private let mask = CAShapeLayer()

    init(colors: [UIColor], horizontal: Bool) {
        fill.colors = colors.map(\.cgColor)
        fill.startPoint = horizontal ? CGPoint(x: 0, y: 0.5) : CGPoint(x: 0.5, y: 0)
        fill.endPoint = horizontal ? CGPoint(x: 1, y: 0.5) : CGPoint(x: 0.5, y: 1)
        fill.mask = mask
        outline.fillColor = nil
        outline.strokeColor = GiftArt.ribbonEdge.cgColor
        outline.lineJoin = .round
    }

    func add(to parent: CALayer, scale: CGFloat) {
        mask.contentsScale = scale
        outline.contentsScale = scale
        parent.addSublayer(fill)
        parent.addSublayer(outline)
    }

    func set(_ path: CGPath, line: CGFloat) {
        let box = path.boundingBoxOfPath.insetBy(dx: -1, dy: -1)
        fill.frame = box
        mask.frame = fill.bounds
        var t = CGAffineTransform(translationX: -box.minX, y: -box.minY)
        mask.path = path.copy(using: &t)
        outline.path = path
        outline.lineWidth = line
    }
}

/// The wrapped present over a Scratch Card photo: the paper as four flaps (one quadrant each, meeting
/// at the ribbon crossing), the two satin ribbons, a foil sheen, and the bow (loops, knot, two tails)
/// on top. `.bubble`: the chat's cover, with its idle wiggle and sparkles. `.session`: the big card,
/// whose pulled tail follows the finger and which opens (`unwrap`).
/// Opaque until it opens. Takes no touches.
final class GiftWrapView: UIView {
    enum Style { case bubble, session }

    let style: Style
    /// Everything that shakes and wiggles (the paper's red under it stays put, so no corner of the
    /// photo ever shows while it moves). Its sublayers fold in 3D on the tear.
    private let content = CALayer()
    private let flaps: [CALayer] = (0..<4).map { _ in CALayer() }
    private let ribbonV = CALayer()
    private let ribbonH = CALayer()
    private let sheen = CAGradientLayer()
    private let bow = CALayer()
    private let tailL = SatinShape(colors: [GiftArt.ribbonEdge, GiftArt.ribbonLight, GiftArt.ribbonEdge], horizontal: true)
    private let tailR = SatinShape(colors: [GiftArt.ribbonEdge, GiftArt.ribbonLight, GiftArt.ribbonEdge], horizontal: true)
    private let loops = SatinShape(colors: [GiftArt.ribbonLight, GiftArt.ribbon, GiftArt.ribbonEdge], horizontal: false)
    private let loopShade = CAShapeLayer()
    private let loopShine = CAShapeLayer()
    private let knot = SatinShape(colors: [GiftArt.ribbonLight, GiftArt.ribbon, GiftArt.ribbonDark], horizontal: false)
    private let knotShine = CAShapeLayer()
    private let sparkles: [CAShapeLayer] = (0..<4).map { _ in CAShapeLayer() }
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
        let scale = UIScreen.main.scale
        layer.addSublayer(content)
        var p = CATransform3DIdentity
        p.m34 = -1 / 600   // the tear's flaps fold in perspective
        content.sublayerTransform = p
        for f in flaps {
            f.contentsGravity = .resize
            content.addSublayer(f)
        }
        for r in [ribbonH, ribbonV] {
            r.contentsGravity = .resize
            r.shadowColor = UIColor.black.cgColor
            r.shadowOpacity = 0.28
            r.shadowRadius = 2
            r.shadowOffset = CGSize(width: 0.5, height: 1.5)
            content.addSublayer(r)
        }
        sheen.colors = [UIColor.white.withAlphaComponent(0).cgColor, UIColor.white.withAlphaComponent(0.38).cgColor,
                        UIColor.white.withAlphaComponent(0).cgColor]
        sheen.startPoint = CGPoint(x: 0, y: 0.2)
        sheen.endPoint = CGPoint(x: 1, y: 0.8)
        sheen.locations = [-0.5, -0.4, -0.3]   // off the paper until it sweeps
        content.addSublayer(sheen)
        // The bow: the tails, then the loops, their shade and light, the knot over them.
        bow.shadowColor = UIColor.black.cgColor
        bow.shadowOpacity = 0.35
        bow.shadowRadius = 3
        bow.shadowOffset = CGSize(width: 0, height: 2)
        tailL.add(to: bow, scale: scale)
        tailR.add(to: bow, scale: scale)
        loops.add(to: bow, scale: scale)
        loopShade.fillColor = GiftArt.ribbonDark.withAlphaComponent(0.45).cgColor
        loopShade.contentsScale = scale
        bow.addSublayer(loopShade)
        loopShine.fillColor = nil
        loopShine.strokeColor = UIColor.white.withAlphaComponent(0.6).cgColor
        loopShine.lineCap = .round
        loopShine.contentsScale = scale
        bow.addSublayer(loopShine)
        knot.add(to: bow, scale: scale)
        knotShine.fillColor = UIColor.white.withAlphaComponent(0.5).cgColor
        knotShine.contentsScale = scale
        bow.addSublayer(knotShine)
        content.addSublayer(bow)
        for (i, s) in sparkles.enumerated() {
            s.fillColor = (i % 2 == 0 ? UIColor.white : GiftArt.ribbonLight).cgColor
            s.contentsScale = scale
            s.opacity = 0
            content.addSublayer(s)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The crossing, in this view's points.
    var crossing: CGPoint { GiftArt.cross(bounds.size) }

    /// The shortest a tail is drawn: out from under the knot (half its height) plus a stub that
    /// shows. On a short wide gift 15% of the height is less than the knot, and the tails hid.
    private var minTail: CGFloat { GiftArt.ribbonWidth(bounds.width) * (0.78 + 0.9) }

    /// The pulled tail's length: on the card it grows with the pull (the demo's 18% to 50% of the height).
    private var tailLength: CGFloat {
        let h = bounds.height
        return style == .session ? max(h * 0.18, minTail) + pull * h * 0.32 : max(h * 0.15, minTail)
    }

    /// The other tail, which stays.
    private var restTailLength: CGFloat { max(bounds.height * (style == .session ? 0.16 : 0.15), minTail) }

    /// The bow's loop, from the width, but never more than 24% of the height: on a short wide gift
    /// (a panorama) the width alone made a bow that filled the card and ran under the Open pill.
    private var loopSize: CGFloat {
        min(bounds.width * (style == .session ? 0.13 : 0.15), bounds.height * 0.24) * (1 - pull * 0.5)
    }

    /// The pulled tail's tip, in this view's points (where the hint hand sits).
    var tailTip: CGPoint {
        let c = crossing
        let e = GiftArt.tailEnd(length: tailLength, side: -1, pull: pull)
        return CGPoint(x: c.x + e.x, y: c.y + e.y)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let s = bounds.size
        guard s.width > 1, s.height > 1, s != laidOut else { return }
        laidOut = s
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.frame = bounds
        let img = GiftArt.paper(s)
        let c = crossing
        let w = s.width, h = s.height
        let quads = [CGRect(x: 0, y: 0, width: c.x, height: c.y),
                     CGRect(x: c.x, y: 0, width: w - c.x, height: c.y),
                     CGRect(x: 0, y: c.y, width: c.x, height: h - c.y),
                     CGRect(x: c.x, y: c.y, width: w - c.x, height: h - c.y)]
        for (i, (f, r)) in zip(flaps, quads).enumerated() {
            // Hinged on its outer edge (top flaps on the top, bottom flaps on the bottom) for the tear.
            f.anchorPoint = CGPoint(x: 0.5, y: i < 2 ? 0 : 1)
            f.bounds = CGRect(origin: .zero, size: r.size)
            f.position = CGPoint(x: r.midX, y: i < 2 ? r.minY : r.maxY)
            f.contents = img.cgImage
            f.contentsScale = img.scale
            f.contentsRect = CGRect(x: r.minX / w, y: r.minY / h, width: r.width / w, height: r.height / h)
        }
        let rb = GiftArt.ribbonWidth(w)
        let v = CGRect(x: c.x - rb / 2, y: 0, width: rb, height: h)
        let hr = CGRect(x: 0, y: c.y - rb / 2, width: w, height: rb)
        ribbonV.frame = v
        ribbonH.frame = hr
        let vi = GiftArt.ribbonStrip(v.size, vertical: true)
        let hi = GiftArt.ribbonStrip(hr.size, vertical: false)
        ribbonV.contents = vi.cgImage
        ribbonV.contentsScale = vi.scale
        ribbonH.contents = hi.cgImage
        ribbonH.contentsScale = hi.scale
        ribbonV.shadowPath = CGPath(rect: CGRect(origin: .zero, size: v.size), transform: nil)
        ribbonH.shadowPath = CGPath(rect: CGRect(origin: .zero, size: hr.size), transform: nil)
        sheen.frame = bounds
        bow.bounds = .zero
        bow.position = c
        let line: CGFloat = w >= 150 ? (style == .session ? 1.5 : 1) : 0.75
        for sh in [tailL, tailR, loops, knot] { sh.outline.lineWidth = line }
        // The sparkles round the bow (bubble only).
        let loop = loopSize
        let spots = [CGPoint(x: -loop * 1.9, y: -loop * 0.9), CGPoint(x: loop * 2.0, y: -loop * 1.1),
                     CGPoint(x: loop * 2.2, y: loop * 0.7), CGPoint(x: -loop * 2.1, y: loop * 0.8)]
        for (i, (sp, p)) in zip(sparkles, spots).enumerated() {
            let r = max(3, loop * (i % 2 == 0 ? 0.32 : 0.24))
            sp.bounds = CGRect(x: -r, y: -r, width: r * 2, height: r * 2)
            sp.path = GiftArt.sparklePath(r)   // the bounds are centred on (0, 0)
            // Kept inside the card (a short gift put the top ones on its edge).
            sp.position = CGPoint(x: max(r, min(w - r, c.x + p.x)), y: max(r, min(h - r, c.y + p.y)))
            sp.isHidden = style != .bubble
        }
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
        let loop = loopSize
        let line = loops.outline.lineWidth
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let tl = GiftArt.tailPath(rb: rb, length: tailLength, side: -1, pull: pull)
        let tr = GiftArt.tailPath(rb: rb, length: restTailLength, side: 1, pull: 0)
        let lp = GiftArt.loopsPath(loop: loop)
        let kp = GiftArt.knotPath(rb: rb)
        tailL.set(tl, line: line)
        tailR.set(tr, line: line)
        loops.set(lp, line: line)
        knot.set(kp, line: line)
        loopShade.path = GiftArt.loopHolesPath(loop: loop)
        loopShine.path = GiftArt.loopShinePath(loop: loop)
        loopShine.lineWidth = max(1, loop * 0.09)
        knotShine.path = GiftArt.knotShinePath(rb: rb)
        let all = CGMutablePath()
        for p in [tl, tr, lp, kp] { all.addPath(p) }
        bow.shadowPath = all
        CATransaction.commit()
    }

    // MARK: The bubble's idle life

    private static let idleKeys = ["wiggle", "sheen", "twinkle"]

    /// A gentle wiggle of the whole gift every 4 s (turns ±2°, grows 2%), the foil sheen sweeping
    /// across every 3 s, the sparkles twinkling. For 20 s after the bubble comes on screen or
    /// changes, then it rests: an endless animation would keep a still chat redrawing. Only in a
    /// window. None with Reduce Motion. (The name is the old bob's, kept for the callers.)
    func restartBob() {
        guard idleEnabled else { stopBob(); return }
        guard style == .bubble, !unwrapped else { return }
        guard !UIAccessibility.isReduceMotionEnabled, bounds.width > 1, window != nil else {
            stopBob()
            return
        }
        guard content.animation(forKey: "wiggle") == nil else { return }
        let deg = CGFloat.pi / 180
        let rot = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        rot.values = [0, 2 * deg, -2 * deg, 1.5 * deg, -1 * deg, 0].map { NSNumber(value: Double($0)) }
        rot.keyTimes = [0, 0.2, 0.45, 0.65, 0.85, 1]
        let sc = CAKeyframeAnimation(keyPath: "transform.scale")
        sc.values = [1, 1.02, 1.02, 1.015, 1.005, 1]
        sc.keyTimes = rot.keyTimes
        let move = CAAnimationGroup()
        move.animations = [rot, sc]
        move.duration = 0.7
        move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        let wiggle = CAAnimationGroup()
        wiggle.animations = [move]
        wiggle.duration = 4
        wiggle.repeatCount = 5
        content.add(wiggle, forKey: "wiggle")

        let sweep = CABasicAnimation(keyPath: "locations")
        sweep.fromValue = [-0.5, -0.4, -0.3]
        sweep.toValue = [1.3, 1.4, 1.5]
        sweep.duration = 1.1
        sweep.beginTime = 0.8
        sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        let foil = CAAnimationGroup()
        foil.animations = [sweep]
        foil.duration = 3
        foil.repeatCount = 7
        sheen.add(foil, forKey: "sheen")

        for (i, s) in sparkles.enumerated() {
            let op = CAKeyframeAnimation(keyPath: "opacity")
            op.values = [0, 1, 0, 0]
            op.keyTimes = [0, 0.15, 0.32, 1]
            let sc = CAKeyframeAnimation(keyPath: "transform.scale")
            sc.values = [0.3, 1, 0.3, 0.3]
            sc.keyTimes = op.keyTimes
            let rz = CABasicAnimation(keyPath: "transform.rotation.z")
            rz.fromValue = 0
            rz.toValue = CGFloat.pi / 2
            let g = CAAnimationGroup()
            g.animations = [op, sc, rz]
            g.duration = 2
            g.repeatCount = 10
            g.timeOffset = Double(i) * 0.5   // one after the other round the bow
            s.add(g, forKey: "twinkle")
        }
    }

    /// Off: no idle life at all, whatever calls `restartBob` later (layout, the window, the row
    /// coming on screen). The tap's flying copy (`ScratchBubbleCover.prepareSessionLook`): a wiggle
    /// there flew with it and was cut off at the hand-over to the still session card.
    var idleEnabled = true {
        didSet { if !idleEnabled { stopBob() } }
    }

    func stopBob() {
        content.removeAnimation(forKey: "wiggle")
        sheen.removeAnimation(forKey: "sheen")
        sparkles.forEach { $0.removeAnimation(forKey: "twinkle") }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Nothing moves off screen.
        if window == nil { stopBob() } else if style == .bubble { restartBob() }
    }

    // MARK: Unwrap (the session)

    /// When the paper tears, from the start of `unwrap` (the session times its burst on it).
    static let tearAt: CFTimeInterval = 0.45

    /// The present opens, all on Core Animation from the commit that carries it: the box shakes three times (0 to 0.3 s),
    /// the bow pops up and spins away while the two ribbons slide out to the sides (0.3 s), the
    /// paper tears at `tearAt`: the four flaps fold out on their outer edges in perspective and fade
    /// (0.5 s), the red under them going as they lift. Reduce Motion: nothing here (the session
    /// crossfades the whole cover). Timed from the commit that carries it (`GiftTimeline`).
    func unwrap(reduceMotion: Bool) {
        guard !unwrapped else { return }
        unwrapped = true
        stopBob()
        guard !reduceMotion else { return }
        let w = bounds.width, h = bounds.height
        func kf(_ path: String, _ values: [CGFloat], _ times: [NSNumber]? = nil) -> CAKeyframeAnimation {
            let a = CAKeyframeAnimation(keyPath: path)
            a.values = values.map { NSNumber(value: Double($0)) }
            a.keyTimes = times
            return a
        }
        func group(_ anims: [CAAnimation], begin: CFTimeInterval, duration: CFTimeInterval,
                   timing: CAMediaTimingFunction? = nil) -> CAAnimationGroup {
            GiftTimeline.step(anims, start: begin, duration: duration, timing: timing)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 1. The shake, as the ribbon gives.
        content.add(group([kf("transform.rotation.z", [0, -0.06, 0.06, -0.06, 0.06, -0.05, 0.03, 0]),
                           kf("transform.scale", [1, 1.03, 0.98, 1.03, 0.98, 1.02, 0.99, 1])],
                          begin: 0, duration: 0.3), forKey: "shake")
        // 2. The bow pops up and spins away; the ribbons slide out to the sides.
        let pop: [NSNumber] = [0, 0.3, 1]
        bow.opacity = 0
        bow.add(group([kf("transform.translation.y", [0, -h * 0.12, -h * 0.75], pop),
                       kf("transform.translation.x", [0, w * 0.03, w * 0.35], pop),
                       kf("transform.rotation.z", [0, 1.2, 5.5], pop),
                       kf("transform.scale", [1, 1.35, 0.7], pop),
                       kf("opacity", [1, 1, 0], [0, 0.55, 1])],
                      begin: 0.3, duration: 0.45, timing: CAMediaTimingFunction(name: .easeOut)), forKey: "pop")
        let slides: [(CALayer, CGFloat, CGFloat, CGFloat)] = [(ribbonH, -w * 1.1, h * 0.04, -0.12), (ribbonV, w * 1.1, -h * 0.03, 0.1)]
        for (r, dx, dy, rz) in slides {
            r.opacity = 0
            r.add(group([kf("transform.translation.x", [0, dx]), kf("transform.translation.y", [0, dy]),
                         kf("transform.rotation.z", [0, rz]), kf("opacity", [1, 1, 0], [0, 0.7, 1])],
                        begin: 0.32, duration: 0.35, timing: CAMediaTimingFunction(name: .easeIn)), forKey: "slide")
        }
        sheen.opacity = 0
        sparkles.forEach { $0.opacity = 0 }
        // 3. The tear: each flap folds out on its outer edge, turning a little away to its side.
        let dirs: [(CGFloat, CGFloat)] = [(-1, -1), (1, -1), (-1, 1), (1, 1)]
        for (f, d) in zip(flaps, dirs) {
            var t = CATransform3DIdentity
            t = CATransform3DTranslate(t, d.0 * w * 0.16, d.1 * h * 0.04, 0)
            t = CATransform3DRotate(t, d.1 < 0 ? 1.9 : -1.9, 1, 0, 0)   // toward the viewer, over its hinge
            t = CATransform3DRotate(t, d.0 * 0.35, 0, 1, 0)
            t = CATransform3DRotate(t, d.0 * d.1 * 0.12, 0, 0, 1)
            let fold = CABasicAnimation(keyPath: "transform")
            fold.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
            fold.toValue = NSValue(caTransform3D: t)
            f.opacity = 0
            f.add(group([fold, kf("opacity", [1, 1, 0], [0, 0.55, 1])],
                        begin: Self.tearAt, duration: 0.5, timing: CAMediaTimingFunction(controlPoints: 0.4, 0, 0.8, 0.6)),
                  forKey: "tear")
        }
        // The red under the flaps goes as they lift (it stays through the shake: no corner of the
        // photo shows while the box moves).
        let red = GiftArt.wrapBottom.cgColor
        backgroundColor = .clear
        let under = CABasicAnimation(keyPath: "backgroundColor")
        under.fromValue = red
        under.toValue = UIColor.clear.cgColor
        layer.add(GiftTimeline.wrap(under, start: Self.tearAt, duration: 0.12), forKey: "under")
        CATransaction.commit()
    }
}
