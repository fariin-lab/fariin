import UIKit
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO

// SCRATCH CARD: THE COVER (owner 2026-11-29). Shared by the chat bubble (`ScratchBubbleCover`) and the
// scratch session (`ScratchSessionView`), so the card that springs out of the bubble looks like the
// bubble it came from: the same blurred still of the photo (`ScratchStill`), gradient, grain and
// sticker layout (seeded by the message id).

@MainActor enum ScratchArt {
    // MARK: Stickers

    /// One sticker's resting place, in fractions of the card (x of width, y of height), its size as
    /// a fraction of the card's width, its turn in radians and its drift phase.
    struct Spot {
        var x: CGFloat
        var y: CGFloat
        var size: CGFloat
        var rotation: CGFloat
        var phase: CGFloat
        var emoji: String
    }

    /// 16 to 20 stickers on a staggered 4 x 5 grid, jittered. The same seed gives the same layout.
    static func spots(for cover: ScratchCover, seed: String) -> [Spot] {
        let set = cover.emoji
        guard !set.isEmpty else { return [] }
        var rng = SeededRandom(seed: seed)
        var cells: [(row: Int, col: Int)] = []
        for row in 0..<5 { for col in 0..<4 { cells.append((row, col)) } }
        let count = 16 + Int(rng.next() * 5)
        while cells.count > count { cells.remove(at: Int(rng.next() * Double(cells.count)) % cells.count) }
        return cells.map { cell in
            let stagger: CGFloat = cell.row % 2 == 1 ? 0.72 : 0.28
            let x = (CGFloat(cell.col) + stagger) / 4 + CGFloat(rng.next() - 0.5) * 0.08
            let y = (CGFloat(cell.row) + 0.5) / 5 + CGFloat(rng.next() - 0.5) * 0.08
            let size = 0.09 + CGFloat(rng.next()) * 0.09
            let rotation = CGFloat(rng.next() - 0.5) * 44 * .pi / 180
            let phase = CGFloat(rng.next()) * 6.28
            let emoji = set[Int(rng.next() * Double(set.count)) % set.count]
            return Spot(x: x, y: y, size: size, rotation: rotation, phase: phase, emoji: emoji)
        }
    }

    /// Small, stable random numbers for the layout (not for anything secret).
    struct SeededRandom {
        private var state: UInt64
        init(seed: String) {
            var h: UInt64 = 0xcbf29ce484222325   // FNV-1a over the seed's bytes
            for b in seed.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
            state = h == 0 ? 0x9E3779B97F4A7C15 : h
        }
        /// 0 ..< 1
        mutating func next() -> Double {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Double(state >> 11) / Double(1 << 53)
        }
    }

    // MARK: Emoji pictures

    private static let emojiCache = NSCache<NSString, UIImage>()

    /// The emoji drawn once at `side` points with a soft drop shadow baked in, so a sticker layer is a
    /// plain bitmap (no text layout and no live shadow per frame).
    static func emojiImage(_ emoji: String, side: CGFloat) -> UIImage {
        let side = max(8, (side / 8).rounded(.up) * 8)   // a few sizes, not one per sticker
        let key = "\(emoji)|\(side)" as NSString
        if let hit = emojiCache.object(forKey: key) { return hit }
        let pad = side * 0.12
        let box = CGSize(width: side + pad * 2, height: side + pad * 2)
        let img = UIGraphicsImageRenderer(size: box).image { ctx in
            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black.withAlphaComponent(0.18)
            shadow.shadowOffset = CGSize(width: 0, height: 1)
            shadow.shadowBlurRadius = 1.5
            let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: side * 0.86), .shadow: shadow]
            let s = NSAttributedString(string: emoji, attributes: attrs)
            let m = s.size()
            s.draw(at: CGPoint(x: (box.width - m.width) / 2, y: (box.height - m.height) / 2))
            _ = ctx
        }
        emojiCache.setObject(img, forKey: key)
        return img
    }

    // MARK: Grain

    /// A 128 x 128 tile of grey noise with low alpha, as the demo's grain.
    static let grainTile: UIImage = {
        let n = 128
        var bytes = [UInt8](repeating: 0, count: n * n * 4)
        var rng = SeededRandom(seed: "scratch-grain")
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let a = rng.next() * 40 / 255
            let v = rng.next()
            // Premultiplied RGBA.
            let c = UInt8(max(0, min(255, v * a * 255)))
            bytes[i] = c; bytes[i + 1] = c; bytes[i + 2] = c
            bytes[i + 3] = UInt8(max(0, min(255, a * 255)))
        }
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let cg = CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4,
                               space: space, bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider,
                               decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return UIImage() }
        return UIImage(cgImage: cg, scale: 2, orientation: .up)
    }()

    // MARK: The tint over the blurred photo

    /// Fills `host` with the theme's layers, back to front: the dark veil (themed) or light veil
    /// (Plain), the diagonal gradient at 80%, a soft white shine top-left, the grain.
    /// Returns the layers so the caller can lay them out.
    static func tintLayers(for cover: ScratchCover) -> [CALayer] {
        // The Gift cover is opaque wrapping paper (`GiftWrapView`): nothing to tint.
        if cover.isGift { return [] }
        var out: [CALayer] = []
        let veil = CALayer()
        veil.backgroundColor = cover.themed ? UIColor.black.withAlphaComponent(0.28).cgColor
                                            : UIColor.white.withAlphaComponent(0.2).cgColor
        out.append(veil)
        if cover.themed {
            let g = CAGradientLayer()
            g.colors = cover.gradient.map(\.cgColor)
            g.locations = [0, 0.55, 1]
            g.startPoint = CGPoint(x: 0, y: 0)
            g.endPoint = CGPoint(x: 1, y: 1)
            g.opacity = 0.8
            out.append(g)
            let shine = CAGradientLayer()
            shine.type = .radial
            shine.colors = [UIColor.white.withAlphaComponent(0.4).cgColor, UIColor.white.withAlphaComponent(0).cgColor]
            shine.startPoint = CGPoint(x: 0.25, y: 0.2)
            shine.endPoint = CGPoint(x: 0.25 + 0.7, y: 0.2 + 0.7)
            out.append(shine)
        }
        let grain = CALayer()
        grain.backgroundColor = UIColor(patternImage: grainTile).cgColor
        out.append(grain)
        return out
    }

    /// The reduce-motion answer, read where it matters.
    static var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }
}

/// THE COVER'S BLURRED PHOTO, ONE BITMAP PER MESSAGE (2026-11-29 check). The bubble used a live
/// material over the real photo: a live blur in every bubble kept the GPU busy while the chat sat
/// still, a mask on the bubble can stop it rendering, and the long-press lift copy (a snapshot, which
/// cannot draw a blur) showed the photo nearly sharp. Now the bubble and the session both draw this
/// still: the photo shrunk to 96 px wide and blurred hard (the demo's heavy blur), made off the main
/// thread and kept by message id. Nothing of the photo is readable in it at any size, and a snapshot
/// copies it like any picture.
enum ScratchStill {
    /// Where the still is made from: a decoded photo, or bytes still to decode.
    enum Source {
        case image(UIImage)
        case data(Data)
    }

    /// The still's width in pixels; the blur radius is fixed against it, so it looks the same in a
    /// small bubble and on the big card.
    static let pixelWidth: CGFloat = 96
    private static let radius: Float = 6

    private final class Entry {
        let image: UIImage
        /// Made from the photo itself (not from the tiny thumbnail the message carries).
        let sharp: Bool
        init(image: UIImage, sharp: Bool) { self.image = image; self.sharp = sharp }
    }
    private static let cache: NSCache<NSString, Entry> = {
        let c = NSCache<NSString, Entry>()
        c.countLimit = 400   // ~ 96 x 150 px each: a few MB at most
        return c
    }()
    /// One context for every still (a CIContext is costly to make and is meant to be reused).
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let queue = DispatchQueue(label: "fariin.scratch.still", qos: .userInitiated)

    static func cached(_ key: String) -> (image: UIImage, sharp: Bool)? {
        guard let e = cache.object(forKey: key as NSString) else { return nil }
        return (e.image, e.sharp)
    }

    /// Keeps a still for `key`. A rough one never replaces a sharp one.
    static func store(_ image: UIImage, sharp: Bool, for key: String) {
        if !sharp, cached(key)?.sharp == true { return }
        cache.setObject(Entry(image: image, sharp: sharp), forKey: key as NSString)
    }

    /// Makes the still. Real work (a decode, a draw, a blur): call it off the main thread.
    static func make(from source: Source) -> UIImage? {
        let photo: UIImage
        switch source {
        case .image(let i):
            photo = i
        case .data(let d):
            // Decoded straight to a small size: the full photo is never decoded for a 96 px still.
            let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let src = CGImageSourceCreateWithData(d as CFData, opts as CFDictionary) else { return nil }
            let thumb: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                          kCGImageSourceCreateThumbnailWithTransform: true,
                                          kCGImageSourceShouldCacheImmediately: true,
                                          kCGImageSourceThumbnailMaxPixelSize: 320]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumb as CFDictionary) else { return nil }
            photo = UIImage(cgImage: cg)
        }
        let s = photo.size
        guard s.width > 0, s.height > 0 else { return nil }
        let aspect = min(2.857, max(0.35, s.height / s.width))   // the bubble's own clamp
        let small = CGSize(width: pixelWidth, height: max(8, (pixelWidth * aspect).rounded()))
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = 1
        fmt.opaque = true
        let down = UIGraphicsImageRenderer(size: small, format: fmt).image { _ in
            let k = max(small.width / s.width, small.height / s.height)
            let w = s.width * k, h = s.height * k
            photo.draw(in: CGRect(x: (small.width - w) / 2, y: (small.height - h) / 2, width: w, height: h))
        }
        // No blur, no still: the 96 px copy is still a readable photo, so on any failure nothing of
        // it leaves here and the cover draws its theme gradient only.
        guard let ci = CIImage(image: down) else { return nil }
        let f = CIFilter.gaussianBlur()
        f.inputImage = ci.clampedToExtent()
        f.radius = radius
        guard let out = f.outputImage?.cropped(to: ci.extent),
              let cg = context.createCGImage(out, from: ci.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// Callers waiting for a still on its way, and whether that one is sharp. Main thread only.
    @MainActor private static var waiting: [String: (sharp: Bool, done: [(UIImage) -> Void])] = [:]

    /// Makes and keeps the still for `key` in the background, then hands it to `done` on the main
    /// thread. A request no better than one already on its way joins that one instead.
    @MainActor static func request(_ key: String, sharp: Bool, source: Source,
                                   done: @escaping (UIImage) -> Void) {
        if let w = waiting[key], w.sharp || !sharp {
            waiting[key]?.done.append(done)
            return
        }
        waiting[key] = (sharp, (waiting[key]?.done ?? []) + [done])
        queue.async {
            let img = ScratchStill.make(from: source)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // A sharper request took over: it hands its own still to everyone waiting.
                    guard let w = ScratchStill.waiting[key], w.sharp == sharp else { return }
                    ScratchStill.waiting[key] = nil
                    if let img { ScratchStill.store(img, sharp: sharp, for: key) }
                    guard let best = ScratchStill.cached(key)?.image ?? img else { return }
                    w.done.forEach { $0(best) }
                }
            }
        }
    }
}

/// The small glass pill on a covered photo: a hand and the word "Scratch". The word follows the
/// text size setting (capped, so the pill still fits a small bubble).
final class ScratchPill: UIView {
    private let glass = UIVisualEffectView(effect: {
        let g = UIGlassEffect(style: .regular)
        g.tintColor = UIColor(white: 0.08, alpha: 0.35)
        return g
    }())
    private let icon = UIImageView(image: UIImage(systemName: "hand.draw",
                                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)))
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        addSubview(glass)
        icon.tintColor = .white
        icon.contentMode = .center
        label.text = "Scratch"
        label.textColor = .white
        label.font = UIFontMetrics(forTextStyle: .subheadline)
            .scaledFont(for: .systemFont(ofSize: 14, weight: .semibold), maximumPointSize: 19)
        label.adjustsFontForContentSizeCategory = true
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.75
        glass.contentView.addSubview(icon)
        glass.contentView.addSubview(label)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (pill: ScratchPill, _: UITraitCollection) in
            pill.invalidateIntrinsicContentSize()
            pill.superview?.setNeedsLayout()
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize {
        let w = label.intrinsicContentSize.width
        return CGSize(width: 11 + 18 + 6 + w + 14, height: max(32, (label.font.lineHeight + 14).rounded(.up)))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        glass.layer.cornerRadius = bounds.height / 2
        glass.clipsToBounds = true
        icon.frame = CGRect(x: 11, y: (bounds.height - 18) / 2, width: 18, height: 18)
        let x = icon.frame.maxX + 6
        label.frame = CGRect(x: x, y: 0, width: max(0, bounds.width - x - 14), height: bounds.height)
    }

    /// The Gift cover's pill (owner 2026-11-30): a gift and the word "Open", so the wrapped photo is
    /// plainly something to tap. The others say "Scratch" with a hand.
    func setGift(_ gift: Bool) {
        guard isGift != gift else { return }
        isGift = gift
        icon.image = UIImage(systemName: gift ? "gift.fill" : "hand.draw",
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
        label.text = gift ? "Open" : "Scratch"
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }
    private var isGift = false

    /// Centred in `rect`, at its natural size (narrower when the rect is small).
    func place(centeredIn rect: CGRect) {
        let s = intrinsicContentSize
        let w = min(s.width, max(s.height, rect.width - 12))
        frame = CGRect(x: rect.midX - w / 2, y: rect.midY - s.height / 2, width: w, height: s.height)
    }
}

/// The cover on a Scratch Card photo in the chat (owner 2026-11-29): the photo's blurred still
/// (`ScratchStill`), the theme's tint, grain and stickers, and the "Scratch" pill on a card I still
/// have to scratch. Opaque: the real picture under it never shows, in the chat or in a snapshot of
/// the bubble. Sits right above the bubble's picture, under the time and the download badge. Takes
/// no touches.
final class ScratchBubbleCover: UIView {
    private let still = UIImageView()
    private let tintHost = CALayer()
    private var tints: [CALayer] = []
    private let stickerHost = CALayer()
    private var stickers: [(layer: CALayer, spot: ScratchArt.Spot)] = []
    private let pill = ScratchPill()
    private var shown: (cover: ScratchCover, seed: String)?
    private var stillKey: String?
    /// The pill belongs on this card (received, not mine, not uploading) ...
    private var pillWanted = false
    /// ... and nothing else is drawn in the middle (the download badge).
    private var pillBlocked = false
    /// The Plain cover's moving specks (made on first use), and whether the row is on screen.
    private var dust: ScratchDust?
    private var onScreen = true
    /// The Gift cover's wrapping (made on first use). Over the still, under the pill.
    private var gift: GiftWrapView?
    private var giftShown = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        // Until the still lands: a dark card, never the photo.
        backgroundColor = UIColor(white: 0.18, alpha: 1)
        still.contentMode = .scaleAspectFill
        still.clipsToBounds = true
        addSubview(still)
        layer.addSublayer(tintHost)
        layer.addSublayer(stickerHost)
        addSubview(pill)
        isAccessibilityElement = false
    }
    required init?(coder: NSCoder) { fatalError() }

    /// `showsPill`: the "Scratch" pill is for the receiver's card only. My own card wears the cover
    /// with no pill (a tap on it opens the photo, there is nothing to scratch), and so does a card
    /// still uploading (its ring sits in the middle).
    /// Every message id a cover has been drawn on (the seed is the message id). The photo viewer's
    /// close reads it: landing the photo on a covered bubble fades the photo out over the cover
    /// instead of swapping in one frame (owner 2026-11-29, the sender's own card: "no transition").
    /// A revealed card also stays listed; fading onto its own photo looks the same as a swap.
    static var coveredIds = Set<String>()

    func configure(cover: ScratchCover, seed: String, showsPill: Bool) {
        Self.coveredIds.insert(seed)
        pillWanted = showsPill
        // The Gift cover (owner 2026-11-30): the wrapped present, with its idle wiggle and sparkles,
        // and the "Open" pill under the bow. Opaque over the still.
        giftShown = cover.isGift
        if giftShown {
            let g = gift ?? {
                let g = GiftWrapView(style: .bubble)
                g.frame = bounds
                insertSubview(g, belowSubview: pill)
                gift = g
                return g
            }()
            g.isHidden = false
        } else if let g = gift {
            g.stopBob()
            g.isHidden = true
        }
        applyPill()
        // The Plain cover's dust (owner 2026-11-30), above the tint and under the pill.
        if cover == .plain {
            let d = dust ?? {
                let d = ScratchDust(frame: bounds)
                insertSubview(d, belowSubview: pill)
                dust = d
                return d
            }()
            d.isHidden = false
            d.setRunning(onScreen && !isHidden)
        } else if let d = dust {
            d.setRunning(false)
            d.isHidden = true
        }
        if shown?.cover == cover, shown?.seed == seed { restartDrift(); return }
        shown = (cover, seed)
        tints.forEach { $0.removeFromSuperlayer() }
        tints = ScratchArt.tintLayers(for: cover)
        for t in tints { tintHost.addSublayer(t) }
        stickers.forEach { $0.layer.removeFromSuperlayer() }
        stickers = ScratchArt.spots(for: cover, seed: seed).map { spot in
            let l = CALayer()
            l.contentsGravity = .resizeAspect
            l.setAffineTransform(CGAffineTransform(rotationAngle: spot.rotation))
            stickerHost.addSublayer(l)
            return (l, spot)
        }
        setNeedsLayout()
    }

    /// The blurred still for message `key`. `sharp` gives the photo itself when the phone has it
    /// (my own bytes, the decoded photo in memory); `rough` the tiny picture the message carries.
    /// Both are asked only when the kept still is not already made from the photo.
    func setStill(key: String, sharp: () -> ScratchStill.Source?, rough: () -> UIImage?) {
        if stillKey != key {
            stillKey = key
            still.image = nil
        }
        let hit = ScratchStill.cached(key)
        if let hit { still.image = hit.image }
        if hit?.sharp == true { return }
        let land: (UIImage) -> Void = { [weak self] img in
            guard let self, self.stillKey == key else { return }
            self.still.image = img
        }
        if let s = sharp() {
            ScratchStill.request(key, sharp: true, source: s, done: land)
        } else if hit == nil, let r = rough() {
            ScratchStill.request(key, sharp: false, source: .image(r), done: land)
        }
    }

    /// The download badge is up in the middle: the pill steps aside until it has gone.
    func setPillBlocked(_ blocked: Bool) {
        guard pillBlocked != blocked else { return }
        pillBlocked = blocked
        applyPill()
    }

    /// The Gift cover wears the "Open" pill (owner 2026-11-30: it must read as something to open).
    private func applyPill() {
        pill.setGift(giftShown)
        pill.isHidden = !pillWanted || pillBlocked
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        still.frame = bounds
        tintHost.frame = bounds
        for t in tints { t.frame = bounds }
        stickerHost.frame = bounds
        dust?.frame = bounds
        gift?.frame = bounds
        let w = bounds.width, h = bounds.height
        for (l, spot) in stickers {
            let side = max(10, spot.size * w)
            let img = ScratchArt.emojiImage(spot.emoji, side: side)
            l.contents = img.cgImage
            l.contentsScale = img.scale
            l.bounds = CGRect(x: 0, y: 0, width: side * 1.24, height: side * 1.24)
            l.position = CGPoint(x: spot.x * w, y: spot.y * h)
        }
        CATransaction.commit()
        // ⛔ THE PILL IS PLACED FROM THE BOUNDS ON EVERY LAYOUT, AT ITS OWN SIZE (never scaled): the
        // Gift's sits low, under the bow and its tails; the others in the middle.
        if giftShown {
            let h = bounds.height
            pill.place(centeredIn: CGRect(x: 0, y: h * 0.58, width: w, height: h * 0.4))
        } else {
            pill.place(centeredIn: bounds)
        }
        restartDrift()
    }

    /// The gentle drift on the bubble, for a while after the card comes on screen or changes, then
    /// still: an animation that never ends keeps the screen redrawing in a chat nobody touches. Each
    /// sticker goes out and back to its own place twice (about 20 s), so it ends where it rests.
    private func restartDrift() {
        if giftShown, let g = gift, !g.isHidden { g.restartBob() }
        guard !ScratchArt.reduceMotion, bounds.width > 0 else {
            stickers.forEach { $0.layer.removeAnimation(forKey: "drift") }
            return
        }
        let w = bounds.width, h = bounds.height
        for (l, spot) in stickers where l.animation(forKey: "drift") == nil {
            let p = spot.phase
            let d = CGSize(width: sin(p) * w * 0.018, height: cos(p * 1.3) * h * 0.015)
            let a = CAKeyframeAnimation(keyPath: "transform.translation")
            a.values = [CGSize.zero, d, CGSize.zero, CGSize(width: -d.width, height: -d.height), CGSize.zero]
                .map { NSValue(cgSize: $0) }
            a.calculationMode = .cubic
            a.duration = 9 + Double(p.truncatingRemainder(dividingBy: 3))
            a.repeatCount = 2
            l.add(a, forKey: "drift")
        }
    }

    func reset() {
        stickers.forEach { $0.layer.removeAnimation(forKey: "drift") }
        dust?.setRunning(false)
        gift?.stopBob()
    }

    /// The row is on screen or not (`MediaBubbleView.setOnScreen`): the Plain cover's dust runs only
    /// while it can be seen.
    func setOnScreen(_ on: Bool) {
        onScreen = on
        dust?.setRunning(on && !isHidden)
        // The Gift's idle life, likewise, only while it can be seen.
        if let g = gift, !g.isHidden {
            if on { g.restartBob() } else { g.stopBob() }
        }
    }

    override var isHidden: Bool {
        didSet { if isHidden != oldValue { dust?.setRunning(onScreen && !isHidden) } }
    }
}

/// ⛔ THE PLAIN COVER IS A SPOILER'S DUST, NOT A STILL SMEAR (owner 2026-11-30, as the reference app's
/// hidden photos look): over the blurred photo, hundreds of tiny light specks (1 to 2 pt) drifting
/// slowly every way and twinkling, each fading as it grows in and out. A `CAEmitterLayer`, so the
/// render server moves them and the main thread does nothing per frame. It runs only on screen, and
/// in Low Power Mode or with Reduce Motion it is a still scatter of the same specks instead.
/// Themed covers (Like, Love, Poop ...) keep their stickers and have no dust.
final class ScratchDust: UIView {
    private let emitter = CAEmitterLayer()
    private let still = CALayer()
    private var running = false
    private var powerToken: NSObjectProtocol?

    /// One speck: a soft white dot, 4 px, drawn once.
    private static let speck: CGImage? = {
        let f = UIGraphicsImageRendererFormat.default()
        f.scale = 1
        f.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4), format: f).image { ctx in
            let c = ctx.cgContext
            let colors = [UIColor.white.cgColor, UIColor.white.withAlphaComponent(0).cgColor] as CFArray
            guard let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.35, 1]) else { return }
            c.drawRadialGradient(g, startCenter: CGPoint(x: 2, y: 2), startRadius: 0,
                                 endCenter: CGPoint(x: 2, y: 2), endRadius: 2, options: [])
        }.cgImage
    }()

    /// The still scatter (Low Power, Reduce Motion): a 96 pt tile of specks, repeated.
    private static let stillTile: UIImage = {
        var rng = ScratchArt.SeededRandom(seed: "scratch-dust")
        let side: CGFloat = 96
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { ctx in
            for _ in 0..<70 {
                let r = 0.5 + CGFloat(rng.next()) * 0.5
                let p = CGPoint(x: CGFloat(rng.next()) * side, y: CGFloat(rng.next()) * side)
                ctx.cgContext.setFillColor(UIColor.white.withAlphaComponent(0.45 + CGFloat(rng.next()) * 0.5).cgColor)
                ctx.cgContext.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
            }
        }
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        clipsToBounds = true
        still.backgroundColor = UIColor(patternImage: Self.stillTile).cgColor
        still.isHidden = true
        layer.addSublayer(still)
        emitter.emitterShape = .rectangle
        emitter.emitterMode = .surface
        emitter.renderMode = .additive
        emitter.birthRate = 0
        layer.addSublayer(emitter)
        powerToken = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.apply() }
        }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (dust: ScratchDust, _: UITraitCollection) in
            dust.configureCell()
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let powerToken { NotificationCenter.default.removeObserver(powerToken) }
    }

    /// Whether it should move at all (on screen and wanted). Off = no specks are born; those in the
    /// air finish their short lives.
    func setRunning(_ on: Bool) {
        guard running != on else { return }
        running = on
        apply()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        apply()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        still.frame = bounds
        emitter.frame = bounds
        emitter.emitterPosition = CGPoint(x: bounds.midX, y: bounds.midY)
        emitter.emitterSize = bounds.size
        CATransaction.commit()
        configureCell()
    }

    private var stillOnly: Bool {
        ProcessInfo.processInfo.isLowPowerModeEnabled || UIAccessibility.isReduceMotionEnabled
    }
    private func apply() {
        let live = running && window != nil && !stillOnly
        still.isHidden = !stillOnly
        emitter.birthRate = live ? 1 : 0
    }

    private var cellFor: CGSize = .zero
    private var cellLight: Bool?

    /// About one speck per 150 square points in the air at once (a little denser in light mode),
    /// so a bubble has a few hundred and the big card about twice that.
    private func configureCell() {
        let s = bounds.size
        let light = traitCollection.userInterfaceStyle != .dark
        guard s.width > 1, s.height > 1, s != cellFor || light != cellLight, let speck = Self.speck else { return }
        cellFor = s
        cellLight = light
        let lifetime: Float = 2.2
        let alive = Float(s.width * s.height) / (light ? 120 : 150)
        let cell = CAEmitterCell()
        cell.contents = speck
        cell.birthRate = alive / lifetime
        cell.lifetime = lifetime
        cell.lifetimeRange = 1.2
        cell.velocity = 4
        cell.velocityRange = 4
        cell.emissionRange = .pi * 2
        cell.scale = 0.35
        cell.scaleRange = 0.15
        cell.scaleSpeed = 0.08
        cell.alphaRange = 0.4
        cell.alphaSpeed = -1 / lifetime
        cell.color = UIColor.white.withAlphaComponent(0.95).cgColor
        cell.spin = 0
        emitter.emitterCells = [cell]
    }
}
