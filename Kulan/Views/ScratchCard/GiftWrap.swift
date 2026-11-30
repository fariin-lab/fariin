import UIKit

// SCRATCH CARD: THE GIFT COVER (owner 2026-11-30, approved demo gift-cover-demo.html).
//
// The photo arrives wrapped like a present. Not rubbed: in the scratch session the friend pulls the
// ribbon's tail down (`pull` 0...1) and at the end the box shakes, the ribbon and bow fly off and
// the paper tears open (`ScratchSessionView.unwrap`).
//
// ⛔ THE ART AND THE IDLE ARE THE OWNER'S PICK "A + B" (2026-11-30, demo gift-idle.html: 'Satin
// Glint' + 'Spring Jiggle'). Build 1283's flat paper, sheen sweep, sparkles and wiggle are gone.
// The art: red paper on a diagonal (#f2486c, #cf1f48, #9e0f33) with tiny embossed stars (a dark
// star a hair below and right, a light one over it), a soft light from the top left and darker
// corners, a thin rim light on the edge; gold satin ribbons (six-stop gradient across the band,
// faint woven lines, a hard shadow on the paper); a bow of two curved loops with an inner fold, a
// bright rim and a soft shadow, a round knot lit from the top left, two tails cut in a V.
// The idle, one shared 4 s cycle so the two never fight:
//   A (0 to 2.1 s): a highlight runs down the vertical ribbon, then along the horizontal one, each
//     bow loop catches the light in turn, then a four-point star flashes on the knot.
//   B (2.1 to 4 s): the gift hops with a damped spring around its bottom centre (squash and
//     stretch), the bow following 0.12 s late (lifts, tilts, fills out) and settling.
// Cost: the paper, each ribbon and the bow are bitmaps drawn once per size (`GiftArt`, a cost
// limited cache); the idle moves only transforms, two small gradient strips and three small
// highlight layers, all on Core Animation. It runs for 5 cycles after the bubble comes on screen,
// only while it is on screen and in a window, never with Reduce Motion or Low Power Mode (the
// still art shows).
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
    static func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    static let wrapTop = color(0xF2486C)
    static let wrapMid = color(0xCF1F48)
    static let wrapDeep = color(0x9E0F33)
    /// The card's own red, under the paper (the demo's card fill).
    static let wrapBottom = color(0xB5163C)
    static let ribbon = color(0xF7D062)
    static let ribbonLight = color(0xFFF1B0)
    static let ribbonEdge = color(0xD39C22)
    static let ribbonDark = color(0x8F620C)

    /// Where the ribbons cross, as a fraction of the height (the demo's 0.36).
    static let crossY: CGFloat = 0.36

    /// The crossing in points, on whole points so the four flaps meet with no seam.
    static func cross(_ s: CGSize) -> CGPoint {
        CGPoint(x: (s.width / 2).rounded(), y: (s.height * crossY).rounded())
    }

    /// The vertical ribbon's width (the demo's 13% of the width), on whole points.
    static func ribbonWidth(_ w: CGFloat) -> CGFloat { max(6, (w * 0.13).rounded()) }

    /// The horizontal ribbon's height (the demo's 0.8 of the vertical one).
    static func bandHeight(_ w: CGFloat) -> CGFloat { max(5, (ribbonWidth(w) * 0.8).rounded()) }

    /// How far the ribbons' hard shadow falls on the paper.
    static func ribbonShadow(_ w: CGFloat) -> CGFloat { max(0.75, w * 0.01) }

    /// The bow's size `s` (the demo's 62% of the width), never more than 85% of the height: on a
    /// short wide gift (a panorama) the width alone made a bow that filled the card.
    static func bowSize(_ s: CGSize) -> CGFloat { max(8, min(s.width * 0.62, s.height * 0.85)) }

    /// The knot's centre: a little above the crossing (the demo's 4% of the width, taken from the
    /// bow's size so a short wide gift keeps its loops inside the card).
    static func bowCenter(_ s: CGSize) -> CGPoint {
        let c = cross(s)
        return CGPoint(x: c.x, y: c.y - (bowSize(s) * 0.065).rounded())
    }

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
        let key = "paper3 \(size.width)x\(size.height)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let fmt = UIGraphicsImageRendererFormat.preferred()
        fmt.opaque = true
        let img = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            drawPaper(ctx.cgContext, size: size)
        }
        cache.setObject(img, forKey: key, cost: cost(img))
        return img
    }

    /// The still picture under everything that moves: the paper with both ribbons and their
    /// shadows, no bow (the tile's drawing without it). When the jiggle squashes the moving copy,
    /// the strip it uncovers shows the same ribbons in place, never a ribbon broken off the edge.
    static func backing(_ size: CGSize) -> UIImage {
        let size = CGSize(width: max(1, size.width.rounded()), height: max(1, size.height.rounded()))
        let key = "backing \(size.width)x\(size.height)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let fmt = UIGraphicsImageRendererFormat.preferred()
        fmt.opaque = true
        let img = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            let c = ctx.cgContext
            drawPaper(c, size: size)
            drawRibbons(c, size: size)
        }
        cache.setObject(img, forKey: key, cost: cost(img))
        return img
    }

    /// Both ribbons on the paper: their hard shadows first, then the satin (vertical, then
    /// horizontal over it), so neither shadow ever falls on the other ribbon.
    private static func drawRibbons(_ c: CGContext, size: CGSize) {
        let w = size.width, h = size.height
        let p = cross(size)
        let rb = ribbonWidth(w), hb = bandHeight(w)
        let v = CGRect(x: p.x - rb / 2, y: 0, width: rb, height: h)
        let hr = CGRect(x: 0, y: p.y - hb / 2, width: w, height: hb)
        let off = ribbonShadow(w)
        c.setFillColor(color(0x3C000F, 0.28).cgColor)
        c.fill(v.offsetBy(dx: off, dy: 0))
        c.fill(hr.offsetBy(dx: 0, dy: off))
        drawSatin(c, in: v, vertical: true)
        drawSatin(c, in: hr, vertical: false)
    }

    /// The thin rim light on the card's edge (a still layer over the moving paper, so it stays on
    /// the edge while the paper squashes).
    static func rimPath(_ size: CGSize) -> CGPath? {
        let w = size.width, h = size.height
        guard w > 4, h > 4 else { return nil }
        let rr = min(w, h) * 0.09
        return CGPath(roundedRect: CGRect(x: 0.5, y: 0.5, width: w - 1, height: h - 1),
                      cornerWidth: rr, cornerHeight: rr, transform: nil)
    }
    static let rimColor = UIColor.white.withAlphaComponent(0.18)

    /// One satin ribbon band of `size`. `vertical`: the band goes top to bottom (its light runs
    /// across it, left to right).
    static func ribbonStrip(_ size: CGSize, vertical: Bool) -> UIImage {
        let size = CGSize(width: max(1, size.width.rounded()), height: max(1, size.height.rounded()))
        let key = "satin \(vertical) \(size.width)x\(size.height)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let fmt = UIGraphicsImageRendererFormat.preferred()
        fmt.opaque = true
        let img = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            drawSatin(ctx.cgContext, in: CGRect(origin: .zero, size: size), vertical: vertical)
        }
        cache.setObject(img, forKey: key, cost: cost(img))
        return img
    }

    /// The bow's pieces, back to front. Each is its own bitmap around the knot, drawn once per size
    /// at rest: the pull only scales them (the left tail down, the loops about the knot), no redraw.
    enum BowPart: Int, CaseIterable { case tailL, tailR, loops, knot }

    /// One bow piece's bitmap, around the knot at (0, 0) of `bowPartRect`.
    static func bowPart(_ part: BowPart, s: CGFloat) -> UIImage {
        let rect = bowPartRect(part, s: s)
        let key = "bowpart \(part.rawValue) \(s)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let fmt = UIGraphicsImageRendererFormat.preferred()
        fmt.opaque = false
        let img = UIGraphicsImageRenderer(size: rect.size, format: fmt).image { ctx in
            let c = ctx.cgContext
            c.translateBy(x: -rect.minX, y: -rect.minY)
            drawBowPart(c, part, s: s)
        }
        cache.setObject(img, forKey: key, cost: cost(img))
        return img
    }

    /// The box a bow piece's bitmap covers around the knot, with room for its soft shadow.
    static func bowPartRect(_ part: BowPart, s: CGFloat) -> CGRect {
        let r: CGRect
        switch part {
        case .tailL: r = CGRect(x: -s * 0.36, y: -s * 0.1, width: s * 0.5, height: s * 0.88)
        case .tailR: r = CGRect(x: -s * 0.14, y: -s * 0.1, width: s * 0.5, height: s * 0.88)
        case .loops: r = CGRect(x: -s * 0.64, y: -s * 0.52, width: s * 1.28, height: s * 0.9)
        case .knot: r = CGRect(x: -s * 0.2, y: -s * 0.2, width: s * 0.4, height: s * 0.4)
        }
        return r.integral
    }

    // MARK: Drawing

    private static func drawPaper(_ c: CGContext, size: CGSize) {
        let w = size.width, h = size.height
        let space = CGColorSpaceCreateDeviceRGB()
        // The paper's red on a diagonal, light top left to deep bottom right.
        if let g = CGGradient(colorsSpace: space, colors: [wrapTop.cgColor, wrapMid.cgColor, wrapDeep.cgColor] as CFArray,
                              locations: [0, 0.55, 1]) {
            c.drawLinearGradient(g, start: .zero, end: CGPoint(x: w * 0.4, y: h),
                                 options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        } else {
            c.setFillColor(wrapMid.cgColor)
            c.fill(CGRect(origin: .zero, size: size))
        }
        // The embossed stars: nine across, rows offset by half a step; a dark star a hair below and
        // right, a light one over it.
        let step = max(4, w / 9)
        let r = step * 0.13
        let off = max(0.3, r * 0.19)
        let dark = CGMutablePath(), light = CGMutablePath()
        var y = step / 2
        while y < h {
            var x = CGFloat(Int((y / step).rounded()) % 2) * step / 2 + step / 4
            while x < w {
                addStar(dark, at: CGPoint(x: x + off, y: y + off), r: r)
                addStar(light, at: CGPoint(x: x, y: y), r: r)
                x += step
            }
            y += step
        }
        c.addPath(dark)
        c.setFillColor(color(0x460014, 0.35).cgColor)
        c.fillPath()
        c.addPath(light)
        c.setFillColor(color(0xFFBECD, 0.38).cgColor)
        c.fillPath()
        // A soft light from the top left, the far corners darker.
        if let g = CGGradient(colorsSpace: space,
                              colors: [UIColor.white.withAlphaComponent(0.28).cgColor, UIColor.white.withAlphaComponent(0.05).cgColor,
                                       UIColor.black.withAlphaComponent(0.25).cgColor] as CFArray,
                              locations: [0, 0.5, 1]) {
            let p = CGPoint(x: w * 0.2, y: h * 0.08)
            c.drawRadialGradient(g, startCenter: p, startRadius: 0, endCenter: p, endRadius: h * 0.9,
                                 options: [.drawsAfterEndLocation])
        }
        // (The rim light on the edge is its own still layer: `rimPath`.)
    }

    /// A five-point star of radius `r` at `p` (inner points at 45%).
    private static func addStar(_ path: CGMutablePath, at p: CGPoint, r: CGFloat) {
        for i in 0..<10 {
            let a = -CGFloat.pi / 2 + CGFloat(i) * CGFloat.pi / 5
            let rr = i % 2 == 1 ? r * 0.45 : r
            let q = CGPoint(x: p.x + cos(a) * rr, y: p.y + sin(a) * rr)
            if i == 0 { path.move(to: q) } else { path.addLine(to: q) }
        }
        path.closeSubpath()
    }

    private static func drawSatin(_ c: CGContext, in rect: CGRect, vertical: Bool) {
        c.saveGState()
        c.clip(to: rect)
        let colors = [color(0xA8740F), color(0xE9B73A), color(0xFFF1B0), color(0xF7D062), color(0xD39C22), color(0x8F620C)]
            .map(\.cgColor) as CFArray
        if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.18, 0.42, 0.52, 0.8, 1]) {
            let a = vertical ? CGPoint(x: rect.minX, y: rect.midY) : CGPoint(x: rect.midX, y: rect.minY)
            let b = vertical ? CGPoint(x: rect.maxX, y: rect.midY) : CGPoint(x: rect.midX, y: rect.maxY)
            c.drawLinearGradient(g, start: a, end: b, options: [])
        } else {
            c.setFillColor(ribbon.cgColor)
            c.fill(rect)
        }
        // The weave: faint slanted lines across the band.
        let n = vertical ? rect.height : rect.width
        var i: CGFloat = 0
        while i < n {
            if vertical {
                c.move(to: CGPoint(x: rect.minX, y: rect.minY + i))
                c.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + i + 1))
            } else {
                c.move(to: CGPoint(x: rect.minX + i, y: rect.minY))
                c.addLine(to: CGPoint(x: rect.minX + i + 1, y: rect.maxY))
            }
            i += 1.5
        }
        c.setStrokeColor(UIColor.white.withAlphaComponent(0.07).cgColor)
        c.setLineWidth(0.5)
        c.strokePath()
        c.restoreGState()
    }

    /// `path` filled with a gradient, with a soft dark-red shadow under it when `shadow` is given
    /// (blur and drop, in points, and its strength).
    private static func fill(_ c: CGContext, _ path: CGPath, _ colors: [UIColor], _ locations: [CGFloat],
                             from: CGPoint, to: CGPoint, radial: CGFloat? = nil,
                             shadow: (blur: CGFloat, dy: CGFloat, alpha: CGFloat)? = nil) {
        c.saveGState()
        if let sh = shadow {
            c.setShadow(offset: CGSize(width: 0, height: sh.dy), blur: sh.blur, color: color(0x3C000A, sh.alpha).cgColor)
            c.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        c.saveGState()
        c.addPath(path)
        c.clip()
        if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors.map(\.cgColor) as CFArray,
                              locations: locations) {
            if let r = radial {
                c.drawRadialGradient(g, startCenter: from, startRadius: 0, endCenter: to, endRadius: r,
                                     options: [.drawsAfterEndLocation])
            } else {
                c.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
        }
        c.restoreGState()
        if shadow != nil { c.endTransparencyLayer() }
        c.restoreGState()
    }

    // MARK: The bow, around the knot (0, 0); `s` is its size

    /// One tail from the knot, cut in a V at its end; `k` stretches it down (the pull).
    static func tailPath(s: CGFloat, side: CGFloat, k: CGFloat) -> CGPath {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: side * x * s, y: y * s * k) }
        let path = CGMutablePath()
        path.move(to: p(0.04, 0.02))
        path.addCurve(to: p(0.26, 0.58), control1: p(0.12, 0.25), control2: p(0.2, 0.4))
        path.addLine(to: p(0.19, 0.52))
        path.addLine(to: p(0.15, 0.62))
        path.addCurve(to: p(-0.03, 0.04), control1: p(0.1, 0.42), control2: p(0.02, 0.25))
        path.closeSubpath()
        return path
    }

    /// The middle of a tail's V end, from the knot.
    static func tailEnd(s: CGFloat, side: CGFloat, k: CGFloat) -> CGPoint {
        CGPoint(x: side * 0.205 * s, y: 0.6 * s * k)
    }

    private static func loopSize(s: CGFloat, loopK: CGFloat) -> (l: CGFloat, h: CGFloat) {
        (s * 0.5 * loopK, s * 0.315 * loopK)
    }

    /// One loop, out to its `side`.
    static func loopPath(s: CGFloat, side: CGFloat, loopK: CGFloat) -> CGPath {
        let (L, H) = loopSize(s: s, loopK: loopK)
        let t = CGAffineTransform(scaleX: side, y: 1)
        let p = CGMutablePath()
        p.move(to: .zero, transform: t)
        p.addCurve(to: CGPoint(x: L, y: -H * 0.2), control1: CGPoint(x: L * 0.25, y: -H * 1.5),
                   control2: CGPoint(x: L * 1.05, y: -H * 1.25), transform: t)
        p.addCurve(to: .zero, control1: CGPoint(x: L * 0.98, y: H * 0.55), control2: CGPoint(x: L * 0.35, y: H * 0.6), transform: t)
        p.closeSubpath()
        return p
    }

    /// The inside of a loop (its hole), shaded.
    static func loopFoldPath(s: CGFloat, side: CGFloat, loopK: CGFloat) -> CGPath {
        let (L, H) = loopSize(s: s, loopK: loopK)
        let t = CGAffineTransform(scaleX: side, y: 1)
        let p = CGMutablePath()
        p.move(to: CGPoint(x: L * 0.12, y: -H * 0.05), transform: t)
        p.addCurve(to: CGPoint(x: L * 0.78, y: -H * 0.15), control1: CGPoint(x: L * 0.3, y: -H * 0.85),
                   control2: CGPoint(x: L * 0.82, y: -H * 0.75), transform: t)
        p.addCurve(to: CGPoint(x: L * 0.12, y: -H * 0.05), control1: CGPoint(x: L * 0.7, y: H * 0.15),
                   control2: CGPoint(x: L * 0.35, y: H * 0.2), transform: t)
        p.closeSubpath()
        return p
    }

    /// The bright rim along a loop's top (stroked; the idle's loop glint strokes it again).
    static func loopRimPath(s: CGFloat, side: CGFloat, loopK: CGFloat) -> CGPath {
        let (L, H) = loopSize(s: s, loopK: loopK)
        let t = CGAffineTransform(scaleX: side, y: 1)
        let p = CGMutablePath()
        p.move(to: CGPoint(x: L * 0.18, y: -H * 0.9), transform: t)
        p.addCurve(to: CGPoint(x: L * 0.95, y: -H * 0.4), control1: CGPoint(x: L * 0.45, y: -H * 1.25),
                   control2: CGPoint(x: L * 0.85, y: -H * 1.05), transform: t)
        return p
    }

    /// The knot: a small oval.
    static func knotPath(s: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: -s * 0.1, y: -s * 0.09, width: s * 0.2, height: s * 0.18), transform: nil)
    }

    /// Where the idle's star flashes, from the knot (its top right).
    static func flashSpot(s: CGFloat) -> CGPoint { CGPoint(x: s * 0.065, y: -s * 0.01) }

    /// The flash's radius (the demo's 4% of the width).
    static func flashRadius(s: CGFloat) -> CGFloat { max(2, s * 0.065) }

    /// The flash: two thin crossed spikes, `r * 2.2` long each way.
    static func flashStarPath(_ r: CGFloat) -> CGPath {
        let p = CGMutablePath()
        for rot: CGFloat in [0, .pi / 2] {
            let t = CGAffineTransform(rotationAngle: rot)
            p.move(to: CGPoint(x: -r * 2.2, y: 0), transform: t)
            p.addQuadCurve(to: CGPoint(x: r * 2.2, y: 0), control: CGPoint(x: 0, y: -r * 0.18), transform: t)
            p.addQuadCurve(to: CGPoint(x: -r * 2.2, y: 0), control: CGPoint(x: 0, y: r * 0.18), transform: t)
            p.closeSubpath()
        }
        return p
    }

    /// The whole bow at rest: the tails, the two loops (each with its fold and rim), the knot.
    static func drawBow(_ c: CGContext, s: CGFloat) {
        for part in BowPart.allCases { drawBowPart(c, part, s: s) }
    }

    /// One bow piece at rest, around the knot (0, 0).
    private static func drawBowPart(_ c: CGContext, _ part: BowPart, s: CGFloat) {
        switch part {
        case .tailL, .tailR:
            let side: CGFloat = part == .tailL ? -1 : 1
            fill(c, tailPath(s: s, side: side, k: 1), [color(0xF5CC55), color(0xFFE99A), color(0xB8840F)], [0, 0.5, 1],
                 from: CGPoint(x: side * s * 0.02, y: 0), to: CGPoint(x: side * s * 0.24, y: s * 0.6),
                 shadow: (blur: s * 0.06, dy: s * 0.03, alpha: 0.35))
        case .loops:
            let (L, H) = loopSize(s: s, loopK: 1)
            for side: CGFloat in [-1, 1] {
                fill(c, loopPath(s: s, side: side, loopK: 1),
                     [color(0xFFEEB0), color(0xF6CD57), color(0xD9A021), color(0x9A6C0B)], [0, 0.35, 0.75, 1],
                     from: CGPoint(x: 0, y: -H), to: CGPoint(x: side * L, y: H * 0.5),
                     shadow: (blur: s * 0.08, dy: s * 0.04, alpha: 0.4))
                fill(c, loopFoldPath(s: s, side: side, loopK: 1), [color(0x784600, 0.55), color(0x784600, 0.1)], [0, 1],
                     from: CGPoint(x: side * L * 0.2, y: -H * 0.8), to: CGPoint(x: side * L * 0.7, y: H * 0.2))
                c.saveGState()
                c.addPath(loopRimPath(s: s, side: side, loopK: 1))
                c.setStrokeColor(color(0xFFFFEB, 0.75).cgColor)
                c.setLineWidth(max(0.5, s * 0.025))
                c.setLineCap(.round)
                c.strokePath()
                c.restoreGState()
            }
        case .knot:
            fill(c, knotPath(s: s), [color(0xFFF3C0), color(0xEBB63A), color(0xA3730E)], [0, 0.6, 1],
                 from: CGPoint(x: -s * 0.03, y: -s * 0.03), to: .zero, radial: s * 0.11,
                 shadow: (blur: s * 0.05, dy: 0, alpha: 0.4))
        }
    }

    /// The picker's tile: paper, ribbons and bow in one picture, drawn as the bubble draws them.
    static func tile(_ size: CGSize) -> UIImage {
        let fmt = UIGraphicsImageRendererFormat.preferred()
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            let c = ctx.cgContext
            drawPaper(c, size: size)
            drawRibbons(c, size: size)
            c.saveGState()
            let b = bowCenter(size)
            c.translateBy(x: b.x, y: b.y)
            drawBow(c, s: bowSize(size))
            c.restoreGState()
            // The rim light last, over everything (the bubble's rim layer sits on top too).
            if let rim = rimPath(size) {
                c.addPath(rim)
                c.setStrokeColor(rimColor.cgColor)
                c.setLineWidth(1)
                c.strokePath()
            }
        }
    }

    /// A four-point sparkle of radius `r` around (0, 0) (the session's burst).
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
}

/// The wrapped present over a Scratch Card photo: the paper as four flaps (one quadrant each, meeting
/// at the ribbon crossing) over a still copy of it, the two satin ribbons with their glint strips,
/// and the bow (four bitmaps: two tails, the loops, the knot) with its loop glints and knot flash on top. `.bubble`: the chat's cover,
/// with its idle (glint, then jiggle). `.session`: the big card, whose pulled tail follows the
/// finger and which opens (`unwrap`). At rest both draw the same picture at the same size, so the
/// tap's flight from bubble to card changes nothing on the way.
/// Opaque until it opens. Takes no touches.
final class GiftWrapView: UIView {
    enum Style { case bubble, session }

    let style: Style
    /// The paper again, still, under everything that moves: the jiggle's squash shows paper, never
    /// a band of flat red (and never the photo). It goes with the red on the tear.
    private let backing = CALayer()
    /// Everything that hops (the backing stays put). Its sublayers fold in 3D on the tear.
    private let content = CALayer()
    private let flaps: [CALayer] = (0..<4).map { _ in CALayer() }
    private let ribbonV = CALayer()
    private let ribbonH = CALayer()
    /// The glint strips, each clipped to its ribbon (the ribbon itself keeps its shadow).
    private let glintBoxV = CALayer()
    private let glintBoxH = CALayer()
    private let glintV = CAGradientLayer()
    private let glintH = CAGradientLayer()
    /// The bow: no size, at the knot; its bitmap and highlights hang around it.
    private let bow = CALayer()
    /// The bow's pieces (`GiftArt.BowPart` order), each hung at the knot: the pull scales them.
    private let bowParts: [CALayer] = GiftArt.BowPart.allCases.map { _ in CALayer() }
    private let rims: [CAShapeLayer] = (0..<2).map { _ in CAShapeLayer() }
    private let flash = CALayer()
    private let flashGlow = CAGradientLayer()
    private let flashStar = CAShapeLayer()
    /// The rim light on the card's edge: still, over the moving paper (the squash never pulls it
    /// off the edge). Goes with the backing on the tear.
    private let rimLight = CAShapeLayer()
    private var laidOut: CGSize = .zero
    private(set) var pull: CGFloat = 0
    private var unwrapped = false
    private var observers: [NSObjectProtocol] = []

    init(style: Style) {
        self.style = style
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        // Under the flaps: the paper's own red, so no seam between them ever shows the photo.
        backgroundColor = GiftArt.wrapBottom
        let scale = UIScreen.main.scale
        backing.contentsGravity = .resize
        layer.addSublayer(backing)
        layer.addSublayer(content)
        var p = CATransform3DIdentity
        p.m34 = -1 / 600   // the tear's flaps fold in perspective
        content.sublayerTransform = p
        for f in flaps {
            f.contentsGravity = .resize
            content.addSublayer(f)
        }
        // The vertical ribbon first, the horizontal one over it (the demo's order).
        for (r, box, glint, vertical) in [(ribbonV, glintBoxV, glintV, true), (ribbonH, glintBoxH, glintH, false)] {
            r.contentsGravity = .resize
            r.shadowColor = GiftArt.color(0x3C000F).cgColor
            r.shadowOpacity = 0.28
            r.shadowRadius = 0
            box.masksToBounds = true
            glint.colors = [GiftArt.color(0xFFFFF0, 0).cgColor, GiftArt.color(0xFFFFF0, 0.85).cgColor,
                            GiftArt.color(0xFFFFF0, 0).cgColor]
            glint.startPoint = vertical ? CGPoint(x: 0.5, y: 0) : CGPoint(x: 0, y: 0.5)
            glint.endPoint = vertical ? CGPoint(x: 0.5, y: 1) : CGPoint(x: 1, y: 0.5)
            box.addSublayer(glint)
            r.addSublayer(box)
            content.addSublayer(r)
        }
        for part in bowParts {
            part.contentsGravity = .resize
            bow.addSublayer(part)
        }
        for r in rims {
            r.fillColor = nil
            r.strokeColor = UIColor.white.cgColor
            r.lineCap = .round
            r.contentsScale = scale
            r.opacity = 0
            bow.addSublayer(r)
        }
        flashGlow.type = .radial
        flashGlow.colors = [GiftArt.color(0xFFFADC, 0.9).cgColor, GiftArt.color(0xFFF0B4, 0).cgColor]
        flashGlow.startPoint = CGPoint(x: 0.5, y: 0.5)
        flashGlow.endPoint = CGPoint(x: 1, y: 1)
        flash.addSublayer(flashGlow)
        flashStar.fillColor = UIColor.white.cgColor
        flashStar.contentsScale = scale
        flash.addSublayer(flashStar)
        flash.opacity = 0
        bow.addSublayer(flash)
        content.addSublayer(bow)
        rimLight.fillColor = nil
        rimLight.strokeColor = GiftArt.rimColor.cgColor
        rimLight.lineWidth = 1
        rimLight.contentsScale = scale
        layer.addSublayer(rimLight)
        // Low Power Mode or Reduce Motion turned on while it plays: back to the still art at once.
        // (Turned off again, the next time the bubble comes on screen starts it.)
        let center = NotificationCenter.default
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, UIAccessibility.reduceMotionStatusDidChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if !GiftWrapView.motionAllowed { self?.stopBob() }
                }
            })
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    /// The idle may move: neither Reduce Motion nor Low Power Mode.
    static var motionAllowed: Bool {
        !UIAccessibility.isReduceMotionEnabled && !ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    /// The crossing, in this view's points.
    var crossing: CGPoint { GiftArt.cross(bounds.size) }

    /// The pulled (left) tail's stretch: on the card it grows with the pull, by up to 32% of the height.
    private var tailStretch: CGFloat {
        let s = GiftArt.bowSize(bounds.size)
        return 1 + pull * bounds.height * 0.32 / max(1, s * 0.6)
    }

    /// The pulled tail's tip, in this view's points (where the hint hand sits).
    var tailTip: CGPoint {
        let b = GiftArt.bowCenter(bounds.size)
        let e = GiftArt.tailEnd(s: GiftArt.bowSize(bounds.size), side: -1, k: tailStretch)
        return CGPoint(x: b.x + e.x, y: b.y + e.y)
    }

    /// How long the glint's bright stretch is, either side of its middle.
    private var glintReach: CGFloat { max(14, bounds.width * 0.17) }

    override func layoutSubviews() {
        super.layoutSubviews()
        let s = bounds.size
        guard s.width > 1, s.height > 1, s != laidOut else { return }
        laidOut = s
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.frame = bounds
        backing.frame = bounds
        let still = GiftArt.backing(s)
        backing.contents = still.cgImage
        backing.contentsScale = still.scale
        rimLight.frame = bounds
        rimLight.path = GiftArt.rimPath(s)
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
        let rb = GiftArt.ribbonWidth(w), hb = GiftArt.bandHeight(w)
        let v = CGRect(x: c.x - rb / 2, y: 0, width: rb, height: h)
        let hr = CGRect(x: 0, y: c.y - hb / 2, width: w, height: hb)
        ribbonV.frame = v
        ribbonH.frame = hr
        let vi = GiftArt.ribbonStrip(v.size, vertical: true)
        let hi = GiftArt.ribbonStrip(hr.size, vertical: false)
        ribbonV.contents = vi.cgImage
        ribbonV.contentsScale = vi.scale
        ribbonH.contents = hi.cgImage
        ribbonH.contentsScale = hi.scale
        let off = GiftArt.ribbonShadow(w)
        ribbonV.shadowOffset = CGSize(width: off, height: 0)
        ribbonH.shadowOffset = CGSize(width: 0, height: off)
        ribbonV.shadowPath = CGPath(rect: CGRect(origin: .zero, size: v.size), transform: nil)
        // The band casts no shadow on the vertical ribbon under it (the demo draws both shadows
        // before either satin): two pieces, either side of it.
        let hs = CGMutablePath()
        hs.addRect(CGRect(x: 0, y: 0, width: max(0, v.minX), height: hr.height))
        hs.addRect(CGRect(x: v.maxX, y: 0, width: max(0, w - v.maxX), height: hr.height))
        ribbonH.shadowPath = hs
        // The glints wait off their ribbons until the idle runs them along.
        let reach = glintReach
        glintBoxV.frame = CGRect(origin: .zero, size: v.size)
        glintBoxH.frame = CGRect(origin: .zero, size: hr.size)
        glintV.bounds = CGRect(x: 0, y: 0, width: rb, height: reach * 2)
        glintV.position = CGPoint(x: rb / 2, y: -reach * 2)
        glintH.bounds = CGRect(x: 0, y: 0, width: reach * 2, height: hb)
        glintH.position = CGPoint(x: -reach * 2, y: hb / 2)
        bow.bounds = .zero
        bow.position = GiftArt.bowCenter(s)
        let bs = GiftArt.bowSize(s)
        let fr = GiftArt.flashRadius(s: bs)
        flash.bounds = .zero
        flash.position = GiftArt.flashSpot(s: bs)
        flashGlow.bounds = CGRect(x: 0, y: 0, width: fr * 3.2, height: fr * 3.2)
        flashGlow.position = .zero
        flashStar.bounds = .zero
        flashStar.position = .zero
        flashStar.path = GiftArt.flashStarPath(fr)
        CATransaction.commit()
        drawBow()
        if style == .bubble {
            // A new size: the jiggle's keyframes are made for the old one.
            stopBob()
            restartBob()
        }
    }

    /// How far the ribbon is pulled, 0...1 (the session). In 50 steps. Nothing is redrawn: the left
    /// tail's bitmap stretches down and the loops' bitmap shrinks about the knot.
    func setPull(_ p: CGFloat) {
        let p = (max(0, min(1, p)) * 50).rounded() / 50
        guard p != pull else { return }
        pull = p
        applyPull()
    }

    /// The bow's pieces for this size, drawn once and kept (`GiftArt.bowPart`), each hung at the knot.
    private func drawBow() {
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }
        let s = GiftArt.bowSize(size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (part, l) in zip(GiftArt.BowPart.allCases, bowParts) {
            let rect = GiftArt.bowPartRect(part, s: s)
            let img = GiftArt.bowPart(part, s: s)
            l.transform = CATransform3DIdentity
            l.bounds = CGRect(origin: .zero, size: rect.size)
            l.anchorPoint = CGPoint(x: -rect.minX / max(1, rect.width), y: -rect.minY / max(1, rect.height))
            l.position = .zero
            l.contents = img.cgImage
            l.contentsScale = img.scale
        }
        for (i, r) in rims.enumerated() {
            r.transform = CATransform3DIdentity
            r.path = GiftArt.loopRimPath(s: s, side: i == 0 ? -1 : 1, loopK: 1)
            r.lineWidth = max(1, s * 0.05)
        }
        CATransaction.commit()
        applyPull()
    }

    /// The pull on the drawn pieces: the left tail stretched down, the loops (and their glint
    /// rims) shrunk about the knot. Matches `GiftArt.tailPath` (`k` scales y only) and
    /// `loopPath` (`loopK` scales both).
    private func applyPull() {
        let loopK = 1 - pull * 0.5
        let shrink = CATransform3DMakeScale(loopK, loopK, 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bowParts[GiftArt.BowPart.tailL.rawValue].transform = CATransform3DMakeScale(1, tailStretch, 1)
        bowParts[GiftArt.BowPart.loops.rawValue].transform = shrink
        for r in rims { r.transform = shrink }
        CATransaction.commit()
    }

    // MARK: The bubble's idle life

    private static let cycle: CFTimeInterval = 4
    /// The jiggle's start in the cycle, after the glint and the flash.
    private static let jiggleAt: CFTimeInterval = 2.1

    /// The demo's damped spring: 1 at `t` = 0, swinging down to rest.
    private static func spring(_ t: Double, freq: Double, decay: Double) -> Double {
        t < 0 ? 0 : exp(-decay * t) * cos(2 * Double.pi * freq * t)
    }

    /// Whether the bubble is on screen (`ScratchBubbleCover.setOnScreen`): the idle runs only then.
    var onScreen = true

    /// The idle (the owner's "A + B"), one 4 s cycle repeated 5 times after the bubble comes on
    /// screen or changes, then it rests: an endless animation would keep a still chat redrawing.
    /// Only on screen, in a window; never with Reduce Motion or Low Power Mode. (The name is the
    /// old bob's, kept for the callers.)
    func restartBob() {
        guard idleEnabled else { stopBob(); return }
        guard style == .bubble, !unwrapped else { return }
        guard Self.motionAllowed, onScreen, bounds.width > 1, bounds.height > 1, window != nil else {
            stopBob()
            return
        }
        guard content.animation(forKey: "idle") == nil else { return }
        let w = bounds.width, h = bounds.height
        let cycle = Self.cycle
        func repeating(_ anims: [CAAnimation]) -> CAAnimationGroup {
            let g = CAAnimationGroup()
            g.animations = anims
            g.duration = cycle
            g.repeatCount = 5
            return g
        }
        func times(_ t: [Double]) -> [NSNumber] { t.map { NSNumber(value: $0 / cycle) } }
        /// 0 until `peak - half`, 1 at `peak`, 0 again from `peak + half`.
        func pulse(_ path: String, peak: Double, half: Double, values: [CGFloat] = [0, 0, 1, 0, 0]) -> CAKeyframeAnimation {
            let a = CAKeyframeAnimation(keyPath: path)
            a.values = values.map { NSNumber(value: Double($0)) }
            a.keyTimes = times([0, peak - half, peak, peak + half, cycle])
            a.duration = cycle
            return a
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // A. The glint: down the vertical ribbon (0 to 1.3 s), along the horizontal one (0.45 to
        // 1.75 s), the left loop (0.5 s) and the right loop (0.85 s) catching it, the knot's star (1.85 s).
        let reach = glintReach
        let smooth = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.6, 1)
        let downV = CABasicAnimation(keyPath: "position.y")
        downV.fromValue = -reach
        downV.toValue = h + reach
        downV.duration = 1.3
        downV.timingFunction = smooth
        glintV.add(repeating([downV]), forKey: "idle")
        let alongH = CABasicAnimation(keyPath: "position.x")
        alongH.fromValue = -reach
        alongH.toValue = w + reach
        alongH.beginTime = 0.45
        alongH.duration = 1.3
        alongH.timingFunction = smooth
        glintH.add(repeating([alongH]), forKey: "idle")
        for (r, peak) in zip(rims, [0.5, 0.85]) {
            r.add(repeating([pulse("opacity", peak: peak, half: 0.3)]), forKey: "idle")
        }
        flash.add(repeating([pulse("opacity", peak: 1.85, half: 0.25),
                             pulse("transform.scale", peak: 1.85, half: 0.25, values: [0.3, 0.3, 1, 0.3, 0.3]),
                             pulse("transform.rotation.z", peak: 1.85, half: 0.25, values: [0, 0, 0.4, 0.8, 0.8])]),
                  forKey: "idle")

        // B. The jiggle: squash and stretch round the bottom centre, the bow 0.12 s behind.
        let fps = 60.0
        let span = cycle - Self.jiggleAt
        let n = Int(span * fps)
        let lift = min(6, w * 0.03)
        var hop: [NSValue] = [], follow: [NSValue] = []
        hop.reserveCapacity(n + 1)
        follow.reserveCapacity(n + 1)
        for i in 0...n {
            let t = Double(i) / fps
            // The last frame exactly at rest, so the next cycle starts from where this one ends.
            let a = i == n ? 0 : CGFloat(Self.spring(t, freq: 2.6, decay: 3.6))
            let b = i == n ? 0 : CGFloat(Self.spring(t - 0.12, freq: 2.6, decay: 3.2))
            var m = CATransform3DMakeTranslation(0, h / 2, 0)
            m = CATransform3DScale(m, 1 + a * 0.05, 1 - a * 0.06, 1)
            m = CATransform3DTranslate(m, 0, -h / 2, 0)
            hop.append(NSValue(caTransform3D: m))
            var k = CATransform3DMakeTranslation(0, -lift * b, 0)
            k = CATransform3DRotate(k, 0.12 * b, 0, 0, 1)
            k = CATransform3DScale(k, 1 + 0.06 * b, 1 - 0.05 * b, 1)
            follow.append(NSValue(caTransform3D: k))
        }
        let hopAnim = CAKeyframeAnimation(keyPath: "transform")
        hopAnim.values = hop
        hopAnim.beginTime = Self.jiggleAt
        hopAnim.duration = span
        content.add(repeating([hopAnim]), forKey: "idle")
        let followAnim = CAKeyframeAnimation(keyPath: "transform")
        followAnim.values = follow
        followAnim.beginTime = Self.jiggleAt
        followAnim.duration = span
        bow.add(repeating([followAnim]), forKey: "idle")
        CATransaction.commit()
    }

    /// Off: no idle life at all, whatever calls `restartBob` later (layout, the window, the row
    /// coming on screen). The tap's flying copy (`ScratchBubbleCover.prepareSessionLook`): a jiggle
    /// there flew with it and was cut off at the hand-over to the still session card.
    var idleEnabled = true {
        didSet { if !idleEnabled { stopBob() } }
    }

    func stopBob() {
        let moving: [CALayer] = [content, bow, flash, glintV, glintH, rims[0], rims[1]]
        for l in moving { l.removeAnimation(forKey: "idle") }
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
    /// (0.5 s), the paper and red under them going as they lift. Reduce Motion: nothing here (the
    /// session crossfades the whole cover). Timed from the commit that carries it (`GiftTimeline`).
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
        // The still paper and the red under the flaps go as they lift (they stay through the shake:
        // no corner of the photo shows while the box moves).
        backing.opacity = 0
        let still = CABasicAnimation(keyPath: "opacity")
        still.fromValue = 1
        still.toValue = 0
        backing.add(GiftTimeline.wrap(still, start: Self.tearAt, duration: 0.12), forKey: "under")
        rimLight.opacity = 0
        let rimGo = CABasicAnimation(keyPath: "opacity")
        rimGo.fromValue = 1
        rimGo.toValue = 0
        rimLight.add(GiftTimeline.wrap(rimGo, start: Self.tearAt, duration: 0.12), forKey: "under")
        let red = GiftArt.wrapBottom.cgColor
        backgroundColor = .clear
        let under = CABasicAnimation(keyPath: "backgroundColor")
        under.fromValue = red
        under.toValue = UIColor.clear.cgColor
        layer.add(GiftTimeline.wrap(under, start: Self.tearAt, duration: 0.12), forKey: "under")
        CATransaction.commit()
    }
}
