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

    /// Fills `host` with the theme's layers, back to front: the dark veil, the diagonal gradient at
    /// 80%, a soft white shine top-left, the grain. Returns the layers so the caller can lay them out.
    static func tintLayers(for cover: ScratchCover) -> [CALayer] {
        // The Gift cover is opaque wrapping paper (`GiftWrapView`): nothing to tint. The Plain cover's
        // veil, greying and specks are all `ScratchDust` (they follow light/dark): no tint, no grain.
        if cover.isGift || cover == .plain { return [] }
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

    /// The still made `desaturate` (0 to 1) of the way to grey, its brightness kept: a grey wash in
    /// the saturation blend mode. A few hundred pixels, cheap enough for the main thread.
    static func toned(_ still: UIImage, desaturate: CGFloat) -> UIImage {
        let size = still.size
        guard size.width > 0, size.height > 0, desaturate > 0 else { return still }
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = still.scale
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            let rect = CGRect(origin: .zero, size: size)
            still.draw(in: rect)
            ctx.cgContext.setBlendMode(.saturation)
            ctx.cgContext.setFillColor(UIColor(white: 0.5, alpha: min(1, desaturate)).cgColor)
            ctx.cgContext.fill(rect)
        }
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
    /// The blurred still as made (the Plain cover shows it greyed by its dust), and whether the card
    /// wears the Plain cover now.
    private var rawStill: UIImage?
    private var plainShown = false
    /// The Gift cover's wrapping (made on first use). Over the still, under the pill.
    private var gift: GiftWrapView?
    private var giftShown = false
    /// The tap's flying copy only (`ScratchOpenFlight`): the session card's look it turns into on the
    /// way (`setSessionLook`), and whether it wears that look now.
    private var sessionGift: GiftWrapView?
    private var sessionLook = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        // Until the still lands: a grey card, never the photo. Light in light mode, so a Plain card
        // does not first paint a dark slab under the light frost and then pop (follows the trait).
        backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.18, alpha: 1)
                                                                  : UIColor(white: 0.72, alpha: 1) }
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
        // The Gift cover (owner 2026-11-30): the wrapped present, with its idle (glint, then jiggle),
        // and the "Open" pill under the bow. Opaque over the still.
        giftShown = cover.isGift
        if giftShown {
            let g = gift ?? {
                let g = GiftWrapView(style: .bubble)
                g.frame = bounds
                g.onScreen = onScreen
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
        plainShown = cover == .plain
        if plainShown {
            let d = dust ?? {
                let d = ScratchDust(frame: bounds)
                insertSubview(d, belowSubview: pill)
                dust = d
                return d
            }()
            d.isHidden = false
            d.tone(still, raw: rawStill)
            d.setRunning(onScreen && !isHidden)
        } else {
            if let d = dust {
                d.tone(nil, raw: nil)
                d.setRunning(false)
                d.isHidden = true
            }
            still.image = rawStill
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
            showStill(nil)
        }
        let hit = ScratchStill.cached(key)
        if let hit { showStill(hit.image) }
        if hit?.sharp == true { return }
        let land: (UIImage) -> Void = { [weak self] img in
            guard let self, self.stillKey == key else { return }
            self.showStill(img)
        }
        if let s = sharp() {
            ScratchStill.request(key, sharp: true, source: s, done: land)
        } else if hit == nil, let r = rough() {
            ScratchStill.request(key, sharp: false, source: .image(r), done: land)
        }
    }

    /// Every still goes on through here: the Plain cover's dust greys it for light or dark.
    private func showStill(_ img: UIImage?) {
        rawStill = img
        if plainShown, let d = dust {
            d.tone(still, raw: img)
        } else {
            still.image = img
        }
    }

    /// The download badge is up in the middle: the pill steps aside until it has gone.
    func setPillBlocked(_ blocked: Bool) {
        guard pillBlocked != blocked else { return }
        pillBlocked = blocked
        applyPill()
    }

    /// The tap's flying copy only (`ScratchOpenFlight`): the pill drawn at this scale of its own size,
    /// so on a copy scaled down onto the bubble it is the bubble's pill exactly (no size jump at the
    /// tap or at the landing home). Set inside an animation block, it animates. 1 everywhere else.
    var pillScale: CGFloat = 1 {
        didSet { pill.transform = CGAffineTransform(scaleX: pillScale, y: pillScale) }
    }

    /// The tap's flying copy only: the Gift's card has no pill, so its copy's fades out on the way.
    func setPillAlpha(_ a: CGFloat) { pill.alpha = a }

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
        still.frame = stillFrame
        tintHost.frame = bounds
        for t in tints { t.frame = bounds }
        stickerHost.frame = bounds
        dust?.frame = bounds
        gift?.frame = bounds
        sessionGift?.frame = bounds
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
        // `place` sets the frame, which needs the identity transform; the copy's scale goes back after.
        pill.transform = .identity
        if giftShown {
            let h = bounds.height
            pill.place(centeredIn: CGRect(x: 0, y: h * 0.58, width: w, height: h * 0.4))
        } else {
            pill.place(centeredIn: bounds)
        }
        if pillScale != 1 { pill.transform = CGAffineTransform(scaleX: pillScale, y: pillScale) }
        restartDrift()
    }

    /// The gentle drift on the bubble, for a while after the card comes on screen or changes, then
    /// still: an animation that never ends keeps the screen redrawing in a chat nobody touches. Each
    /// sticker goes out and back to its own place twice (about 20 s), so it ends where it rests.
    private func restartDrift() {
        if giftShown, onScreen, let g = gift, !g.isHidden { g.restartBob() }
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

    /// The still as the bubble draws it (its bounds), or as the session card draws it: 8% larger, so
    /// the blur has no soft edge (`ScratchSessionView.build`, `filmImage`).
    private var stillFrame: CGRect {
        let b = bounds
        return sessionLook ? b.insetBy(dx: -b.width * 0.04, dy: -b.height * 0.04) : b
    }

    /// ⛔ THE COPY BECOMES THE CARD ON THE WAY (owner 2026-11-30, build 1283: opening "zooms out" at
    /// the end). The tap's copy is this bubble cover at the card's size, and the session card it hands
    /// over to is drawn its own way: the blurred still 8% larger (the Gift itself now draws the same
    /// at rest in both, `GiftWrapView`, and the copy's idle is off). At the hand-over the bow and the picture
    /// shrank in one frame, which read as the card overshooting and coming back. Called inside the
    /// flight's animation block, the copy turns into the card's look along the flight (and back, for
    /// a copy that flies home), so the hand-over changes nothing on screen. `prepareSessionLook`
    /// first, outside the block.
    func prepareSessionLook() {
        guard giftShown, sessionGift == nil else { return }
        // The copy's bubble gift never glints or jiggles (before it is in the window, so it never
        // starts): the session card it hands over to is still.
        gift?.idleEnabled = false
        let g = GiftWrapView(style: .session)
        g.frame = bounds
        g.alpha = 0
        if let bubbleGift = gift {
            insertSubview(g, aboveSubview: bubbleGift)
        } else {
            insertSubview(g, belowSubview: pill)
        }
        g.layoutIfNeeded()
        sessionGift = g
    }

    func setSessionLook(_ on: Bool) {
        sessionLook = on
        still.frame = stillFrame
        sessionGift?.alpha = on ? 1 : 0
        gift?.alpha = on ? 0 : 1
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
        if let g = gift {
            g.onScreen = on
            if !g.isHidden {
                if on { g.restartBob() } else { g.stopBob() }
            }
        }
    }

    override var isHidden: Bool {
        didSet { if isHidden != oldValue { dust?.setRunning(onScreen && !isHidden) } }
    }
}

/// ⛔ THE PLAIN COVER IS A SPOILER'S DUST, NOT A STILL SMEAR (owner 2026-11-30, two looks he picked
/// from the web demo): over the blurred photo, a veil and a field of tiny specks drifting slowly every
/// way and twinkling. It follows the phone's appearance, live:
/// - LIGHT = "Dust": the still 35% greyer (`tone`), a light grey frost veil, white specks
///   0.6 to 1.4 pt, about one per 55 pt², drifting ~6 pt/s, twinkling 0.35 to 1 at ~2.2 rad/s.
/// - DARK = "Night Smoke": the still 50% greyer, a dark veil, three soft dark smoke blobs circling
///   slowly (40 to 50 s a turn), cool white specks 0.6 to 1.3 pt, about one per 80 pt², ~5 pt/s,
///   ~1.8 rad/s.
/// The specks are not particles: they are 8 layers, each a repeating tile of specks drawn once, each
/// sliding its own way (a whole number of tiles per loop, so the wrap never shows) and twinkling at its
/// own phase. A 260 pt card shows ~1,200 specks for 8 moving layers, all moved by the render server;
/// the main thread does nothing per frame. It moves only on screen (`setRunning`). Reduce Motion: the
/// specks drift and twinkle much slower and the smoke stays put. Low Power Mode: everything still.
/// Themed covers (Like, Love, Poop ...) keep their stickers and have no dust; the Gift has its paper.
final class ScratchDust: UIView {
    enum Look: Hashable {
        case dust, smoke

        var desaturate: CGFloat { self == .dust ? 0.35 : 0.5 }
        var veil: UIColor {
            self == .dust ? UIColor(red: 200 / 255, green: 202 / 255, blue: 206 / 255, alpha: 0.42)
                          : UIColor(red: 10 / 255, green: 12 / 255, blue: 16 / 255, alpha: 0.55)
        }
        var speck: UIColor { self == .dust ? .white : UIColor(red: 235 / 255, green: 240 / 255, blue: 1, alpha: 1) }
        var radius: (lo: CGFloat, hi: CGFloat) { self == .dust ? (0.6, 1.4) : (0.6, 1.3) }
        /// Square points of cover per speck.
        var area: CGFloat { self == .dust ? 55 : 80 }
        /// Drift, points a second.
        var drift: CGFloat { self == .dust ? 6 : 5 }
        /// Twinkle, radians a second.
        var twinkle: Double { self == .dust ? 2.2 : 1.8 }
    }

    /// The speck tile's side in points.
    private static let tile: CGFloat = 96
    /// Each layer's loop, in whole tiles (x, y): 8 ways round the compass, so the field moves every way.
    private static let lattice: [(Int, Int)] = [(1, 0), (2, 1), (-1, 2), (-1, 1), (-1, 0), (-2, -1), (1, -2), (1, -1)]
    /// Each layer's pace against the look's drift.
    private static let pace: [CGFloat] = [1.0, 0.8, 1.15, 0.9, 1.05, 0.75, 1.2, 0.95]
    /// Smoke blobs: one turn, seconds.
    private static let orbitPeriods: [Double] = [40, 45, 50]

    private let veil = CALayer()
    private let smoke: [CAGradientLayer] = (0..<3).map { _ in CAGradientLayer() }
    /// One moving layer per `lattice` way: a column replicator (y) holding a row replicator (x) holding
    /// one 96 pt tile layer. Every copy shares the tile's one bitmap, so a layer costs a tile, not a card.
    private let specks: [CAReplicatorLayer] = (0..<8).map { _ in CAReplicatorLayer() }
    private let speckRows: [CAReplicatorLayer] = (0..<8).map { _ in CAReplicatorLayer() }
    private let speckTiles: [CALayer] = (0..<8).map { _ in CALayer() }
    private var running = false
    private var lookShown: Look?
    private var laidFor: CGSize = .zero
    /// What the moving layers were last started for (look, slow, size): unchanged = left alone.
    private var motionFor: (look: Look, calm: Bool, size: CGSize)?
    private var observers: [NSObjectProtocol] = []

    /// The photo still this cover tones (made greyer for the look), and the toned copy.
    private weak var tonedView: UIImageView?
    private var rawStill: UIImage?
    private var toned: (raw: UIImage, look: Look, image: UIImage)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        clipsToBounds = true
        layer.addSublayer(veil)
        for s in smoke {
            s.type = .radial
            s.colors = [UIColor.black.withAlphaComponent(0.35).cgColor, UIColor.black.withAlphaComponent(0).cgColor]
            s.startPoint = CGPoint(x: 0.5, y: 0.5)
            s.endPoint = CGPoint(x: 1, y: 1)
            s.isHidden = true
            layer.addSublayer(s)
        }
        let t = Self.tile
        for i in specks.indices {
            let col = specks[i], row = speckRows[i], tile = speckTiles[i]
            col.opacity = 0.7
            // The opacity (and its twinkle) goes down to each tile copy, not through an offscreen
            // group pass per layer per frame: the copies sit edge to edge and never overlap, so the
            // look is the same.
            col.allowsGroupOpacity = false
            row.allowsGroupOpacity = false
            col.anchorPoint = .zero
            col.instanceTransform = CATransform3DMakeTranslation(0, t, 0)
            row.anchorPoint = .zero
            row.instanceTransform = CATransform3DMakeTranslation(t, 0, 0)
            tile.anchorPoint = .zero
            tile.frame = CGRect(x: 0, y: 0, width: t, height: t)
            row.addSublayer(tile)
            col.addSublayer(row)
            layer.addSublayer(col)
        }
        let center = NotificationCenter.default
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, UIAccessibility.reduceMotionStatusDidChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            })
        }
        // Back from the background: the render server may have dropped the running animations, so
        // forget what was started and start it again.
        // Foreground only: didBecomeActive also fires after Control Center or a system alert, where
        // the animations are still running and a restart would make the specks jump home.
        for name in [UIApplication.willEnterForegroundNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.motionFor = nil
                    self.apply()
                }
            })
        }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (dust: ScratchDust, _: UITraitCollection) in
            dust.applyLook()
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    private var look: Look { traitCollection.userInterfaceStyle == .dark ? .smoke : .dust }

    /// Whether it should move at all (on screen and wanted). Off = the specks stand still.
    func setRunning(_ on: Bool) {
        guard running != on else { return }
        running = on
        apply()
    }

    /// The host's blurred still: `view` shows `raw` made greyer for the look, and is redone when the
    /// appearance changes. `nil` view = this cover no longer tones anything.
    func tone(_ view: UIImageView?, raw: UIImage?) {
        tonedView = view
        rawStill = raw
        applyTone()
    }

    private func applyTone() {
        guard let v = tonedView else { return }
        guard let raw = rawStill else { v.image = nil; return }
        let l = look
        if let t = toned, t.raw === raw, t.look == l {
            if v.image !== t.image { v.image = t.image }
            return
        }
        let img = ScratchStill.toned(raw, desaturate: l.desaturate)
        toned = (raw, l, img)
        v.image = img
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        applyLook()
        apply()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let s = bounds.size
        guard s != laidFor else { return }
        laidFor = s
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        veil.frame = bounds
        // Each moving layer is whole tiles: enough to cover the card plus the way it slides in one loop
        // (its `lattice` step), starting behind the card on that side so the card is always covered.
        let t = Self.tile
        for (i, sp) in specks.enumerated() {
            sp.removeAllAnimations()
            let (a, b) = Self.lattice[i]
            let nx = Int((s.width / t).rounded(.up)) + abs(a)
            let ny = Int((s.height / t).rounded(.up)) + abs(b)
            sp.instanceCount = max(1, ny)
            speckRows[i].instanceCount = max(1, nx)
            speckRows[i].frame = CGRect(x: 0, y: 0, width: CGFloat(nx) * t, height: t)
            sp.frame = CGRect(x: a > 0 ? -CGFloat(a) * t : 0, y: b > 0 ? -CGFloat(b) * t : 0,
                              width: CGFloat(nx) * t, height: CGFloat(ny) * t)
        }
        let r = max(s.width, s.height) * 0.55
        for (i, b) in smoke.enumerated() {
            b.removeAllAnimations()
            b.bounds = CGRect(x: 0, y: 0, width: r * 2, height: r * 2)
            b.position = orbit(i).home
        }
        CATransaction.commit()
        motionFor = nil
        applyLook()
        apply()
    }

    /// The colours, veil and speck tiles for the phone's appearance.
    private func applyLook() {
        let l = look
        applyTone()
        guard lookShown != l else { return }
        lookShown = l
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        veil.backgroundColor = l.veil.cgColor
        for b in smoke { b.isHidden = l != .smoke }
        let tiles = Self.tiles(for: l)
        for (i, tl) in speckTiles.enumerated() {
            tl.contents = tiles[i].cgImage
            tl.contentsScale = tiles[i].scale
        }
        CATransaction.commit()
        apply()
    }

    /// A smoke blob's circle: its centre, radius, and where it rests.
    private func orbit(_ i: Int) -> (center: CGPoint, radius: CGFloat, start: CGFloat, home: CGPoint) {
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        let r = min(bounds.width, bounds.height) * 0.22
        let a = CGFloat(i) * 2 * .pi / 3 + 0.4
        return (c, r, a, CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a)))
    }

    /// Starts or stops the movement for what is true now.
    private func apply() {
        let live = running && window != nil && bounds.width > 1 && bounds.height > 1
            && !ProcessInfo.processInfo.isLowPowerModeEnabled
        let calm = UIAccessibility.isReduceMotionEnabled
        let l = look
        if live, let m = motionFor, m.look == l, m.calm == calm, m.size == bounds.size,
           specks.first?.animation(forKey: "drift") != nil {
            return
        }
        for s in specks {
            s.removeAnimation(forKey: "drift")
            s.removeAnimation(forKey: "twinkle")
        }
        for b in smoke { b.removeAnimation(forKey: "orbit") }
        motionFor = nil
        guard live else { return }
        motionFor = (l, calm, bounds.size)
        // Half a twinkle: from 0.35 up to 1 (sine-like), then back.
        let half = Double.pi / l.twinkle * (calm ? 2.5 : 1)
        // Every loop is phased on the one clock (its period's share of now), not on when it was
        // added: two covers of the same size (the tap's flying copy and the session card under it)
        // show the same field, so the hand-over does not reshuffle the specks, and a restart goes on
        // where the loop is instead of snapping back to its start.
        let now = CACurrentMediaTime()
        let n = Double(specks.count)
        for (i, s) in specks.enumerated() {
            let (a, b) = Self.lattice[i]
            let d = CGSize(width: CGFloat(a) * Self.tile, height: CGFloat(b) * Self.tile)
            let speed = l.drift * Self.pace[i] * (calm ? 0.2 : 1)
            let p = s.position
            let drift = CABasicAnimation(keyPath: "position")
            drift.fromValue = NSValue(cgPoint: p)
            drift.toValue = NSValue(cgPoint: CGPoint(x: p.x + d.width, y: p.y + d.height))
            drift.duration = Double(hypot(d.width, d.height) / speed)
            drift.repeatCount = .infinity
            drift.timeOffset = now.truncatingRemainder(dividingBy: drift.duration)
            Self.steady(drift)
            s.add(drift, forKey: "drift")
            let tw = CABasicAnimation(keyPath: "opacity")
            tw.fromValue = 0.35
            tw.toValue = 1.0
            tw.duration = half
            tw.autoreverses = true
            tw.repeatCount = .infinity
            tw.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            tw.timeOffset = (now + half * 2 * Double(i) / n).truncatingRemainder(dividingBy: half * 2)
            Self.steady(tw)
            s.add(tw, forKey: "twinkle")
        }
        guard l == .smoke, !calm else { return }
        for (i, b) in smoke.enumerated() {
            let o = orbit(i)
            let cw = i % 2 == 0
            let sweep: CGFloat = cw ? 2 * .pi : -2 * .pi
            let path = UIBezierPath(arcCenter: o.center, radius: o.radius, startAngle: o.start,
                                    endAngle: o.start + sweep, clockwise: cw)
            let a = CAKeyframeAnimation(keyPath: "position")
            a.path = path.cgPath
            a.calculationMode = .paced
            a.duration = Self.orbitPeriods[i]
            a.repeatCount = .infinity
            a.timeOffset = now.truncatingRemainder(dividingBy: a.duration)
            Self.steady(a)
            b.add(a, forKey: "orbit")
        }
    }

    /// A never-ending loop that survives the app going to the background, at a slow frame rate:
    /// specks this small moving a few points a second look the same at 30 fps and cost far less.
    private static func steady(_ a: CAAnimation) {
        a.isRemovedOnCompletion = false
        a.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
    }

    // MARK: Speck tiles

    private static var tileCache: [Look: [UIImage]] = [:]

    /// One tile per moving layer: the look's specks scattered over a 96 pt square, drawn wrapped at the
    /// edges so the tile repeats with no seam. Together the 8 tiles make the look's density.
    private static func tiles(for look: Look) -> [UIImage] {
        if let hit = tileCache[look] { return hit }
        var rng = ScratchArt.SeededRandom(seed: look == .dust ? "scratch-dust-light" : "scratch-dust-dark")
        let t = tile
        let perTile = max(1, Int((t * t / look.area / CGFloat(lattice.count)).rounded()))
        let (lo, hi) = look.radius
        let color = look.speck.cgColor
        var made: [UIImage] = []
        for _ in lattice {
            made.append(UIGraphicsImageRenderer(size: CGSize(width: t, height: t)).image { ctx in
                let c = ctx.cgContext
                c.setFillColor(color)
                for _ in 0..<perTile {
                    let r = lo + CGFloat(rng.next()) * (hi - lo)
                    let x = CGFloat(rng.next()) * t
                    let y = CGFloat(rng.next()) * t
                    for dx in [-t, 0, t] {
                        for dy in [-t, 0, t] {
                            c.fillEllipse(in: CGRect(x: x + dx - r, y: y + dy - r, width: r * 2, height: r * 2))
                        }
                    }
                }
            })
        }
        tileCache[look] = made
        return made
    }
}
