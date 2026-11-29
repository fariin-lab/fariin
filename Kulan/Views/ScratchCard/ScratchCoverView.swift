import UIKit

// SCRATCH CARD: THE COVER (owner 2026-11-29). Shared by the chat bubble (`ScratchBubbleCover`) and the
// scratch session (`ScratchSessionView`), so the card that springs out of the bubble looks like the
// bubble it came from: the same gradient, grain and sticker layout (seeded by the message id).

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

/// The small glass pill on a covered photo: a hand and the word "Scratch".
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
        label.text = "Scratch"
        label.textColor = .white
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        glass.contentView.addSubview(icon)
        glass.contentView.addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize {
        let w = label.intrinsicContentSize.width
        return CGSize(width: 11 + 18 + 6 + w + 14, height: 32)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        glass.layer.cornerRadius = bounds.height / 2
        glass.clipsToBounds = true
        icon.frame = CGRect(x: 11, y: (bounds.height - 18) / 2, width: 18, height: 18)
        let lw = label.intrinsicContentSize.width
        label.frame = CGRect(x: icon.frame.maxX + 6, y: 0, width: lw, height: bounds.height)
    }

    /// Centred in `rect`, at its natural size.
    func place(centeredIn rect: CGRect) {
        let s = intrinsicContentSize
        frame = CGRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2, width: s.width, height: s.height)
    }
}

/// The cover on a Scratch Card photo in the chat (owner 2026-11-29): the photo under it blurred by a
/// material, the theme's tint, grain and stickers drifting gently, and the "Scratch" pill. Sits right
/// above the bubble's picture, under the time and the download badge. Takes no touches.
final class ScratchBubbleCover: UIView {
    private let blur = UIVisualEffectView()
    private var tints: [CALayer] = []
    private let stickerHost = CALayer()
    private var stickers: [(layer: CALayer, spot: ScratchArt.Spot)] = []
    private let pill = ScratchPill()
    private var shown: (cover: ScratchCover, seed: String)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        addSubview(blur)
        layer.addSublayer(stickerHost)
        addSubview(pill)
        isAccessibilityElement = false
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(cover: ScratchCover, seed: String) {
        if shown?.cover == cover, shown?.seed == seed { restartDrift(); return }
        shown = (cover, seed)
        blur.effect = UIBlurEffect(style: cover.themed ? .systemMaterialDark : .systemUltraThinMaterial)
        tints.forEach { $0.removeFromSuperlayer() }
        tints = ScratchArt.tintLayers(for: cover)
        for t in tints { blur.contentView.layer.addSublayer(t) }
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

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        blur.frame = bounds
        for t in tints { t.frame = bounds }
        stickerHost.frame = bounds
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
        pill.place(centeredIn: bounds)
        restartDrift()
    }

    /// The gentle drift on the bubble: one cheap repeating animation per sticker, nothing per frame.
    private func restartDrift() {
        guard !ScratchArt.reduceMotion, bounds.width > 0 else {
            stickers.forEach { $0.layer.removeAnimation(forKey: "drift") }
            return
        }
        let w = bounds.width, h = bounds.height
        for (l, spot) in stickers where l.animation(forKey: "drift") == nil {
            let p = spot.phase
            let a = CABasicAnimation(keyPath: "transform.translation")
            a.fromValue = NSValue(cgSize: CGSize(width: sin(p) * w * 0.018, height: cos(p * 1.3) * h * 0.015))
            a.toValue = NSValue(cgSize: CGSize(width: -sin(p) * w * 0.018, height: -cos(p * 1.3) * h * 0.015))
            a.duration = 4.5 + Double(p.truncatingRemainder(dividingBy: 1.5))
            a.autoreverses = true
            a.repeatCount = .infinity
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            a.timeOffset = Double(p)
            a.isRemovedOnCompletion = false
            l.add(a, forKey: "drift")
        }
    }

    func reset() {
        stickers.forEach { $0.layer.removeAnimation(forKey: "drift") }
    }
}
