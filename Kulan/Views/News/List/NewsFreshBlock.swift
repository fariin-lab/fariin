import UIKit

// Stage 5 polish (newsfeed SPEC 16 stage 5; ANIMATIONS 7 and 9.5): the fresh-posts block after a pull
// (an accent card behind the new rows with a breathing, drifting glow ring, the rows lensing in) and
// the loaded-rows cascade after the skeleton. Pure numbers in `NewsFreshMath` (unit-testable); the
// views here are posed by `NewsFeedListController`.

// MARK: - Numbers (ANIMATIONS 7.1-7.7, 9.5)

/// Pure, not main-actor.
enum NewsFreshMath {
    // Block envelope (7.1): hidden until 0.14 s, smoothstep up over 0.35 s, full until 3.54 s,
    // smoothstep down to 0 at 5.6 s. Marks dropped at 5.9 s (7.7).
    static let hiddenStart: Double = 0.14
    static let fadeIn: Double = 0.35
    static let fullUntil: Double = 3.54
    static let envelopeEnd: Double = 5.6
    static let marksDropped: Double = 5.9
    /// The envelope is sampled at 30 fps into linear keyframes.
    static let sampleRate: Double = 30

    // Card (7.2): accent 5 %, corner 20, inset 8 pt at the sides, 3 pt at the top of the first and the
    // bottom of the last row.
    static let fillAlpha: CGFloat = 0.05
    static let cornerRadius: CGFloat = 20
    static let sideInset: CGFloat = 8
    static let endInset: CGFloat = 3

    // Glow ring (7.3-7.5): an 8 pt accent 0.42 outline blurred 7 pt, inside the card only, plus a
    // 1.2 pt accent 0.5 contour, seen through a radial mask (300 pt: white, white 0.55 at 0.45, clear).
    static let glowStroke: CGFloat = 8
    static let glowAlpha: Float = 0.42
    static let glowBlur: CGFloat = 7
    static let contourWidth: CGFloat = 1.2
    static let contourAlpha: CGFloat = 0.5
    static let maskRadius: CGFloat = 300
    static let maskMidAlpha: CGFloat = 0.55
    static let maskMidLocation: Double = 0.45
    /// Drift and breathe: 2.8 s easeInEaseOut, autoreverse, forever, from the reveal.
    static let cycle: Double = 2.8
    static let breatheLow: Float = 0.78

    // Lens-in (7.6): p = critically damped response 0.45 (1 - (1 + wt) e^-wt, w = 2π/0.45),
    // 42 keyframes over 0.7 s; scale 1 + 0.3(1 - p), blur 6(1 - p), alpha min(1, p / 0.7).
    // Delay 0.14 s + 0.06 s per row of the block; only rows made within 0.3 s of the reveal.
    static let lensDuration: Double = 0.7
    static let lensKeyframes = 42
    static let lensResponse: Double = 0.45
    static let lensScale: CGFloat = 0.3
    static let lensBlur: CGFloat = 6
    static let lensAlphaDivisor: Double = 0.7
    static let lensStep: Double = 0.06
    static let lensWindow: Double = 0.3

    static func smoothstep(_ t: Double) -> Double {
        let x = min(1, max(0, t))
        return x * x * (3 - 2 * x)
    }

    /// Fill and glow alpha at `t` seconds after the reveal.
    static func envelope(_ t: Double) -> Double {
        if t < hiddenStart { return 0 }
        if t < hiddenStart + fadeIn { return smoothstep((t - hiddenStart) / fadeIn) }
        if t < fullUntil { return 1 }
        if t < envelopeEnd { return 1 - smoothstep((t - fullUntil) / (envelopeEnd - fullUntil)) }
        return 0
    }

    /// The envelope's keyframe values, 30 per second over 5.6 s (both ends included).
    static func envelopeSamples() -> [Double] {
        let n = Int((envelopeEnd * sampleRate).rounded())
        return (0...n).map { envelope(Double($0) / sampleRate) }
    }

    /// The lens progress at `t` seconds into the 0.7 s run.
    static func lensProgress(_ t: Double) -> Double {
        let w = 2 * Double.pi / lensResponse
        let x = max(0, t)
        return 1 - (1 + w * x) * exp(-w * x)
    }

    static func lensDelay(index: Int) -> Double { hiddenStart + lensStep * Double(max(0, index)) }

    /// The card over the block's rows (`rows` = the union of their frames).
    static func card(rows: CGRect) -> CGRect {
        CGRect(x: rows.minX + sideInset, y: rows.minY + endInset,
               width: max(0, rows.width - 2 * sideInset), height: max(0, rows.height - 2 * endInset))
    }

    /// The glow mask's two drift ends in the card's own space (7.4).
    static func driftEnds(size: CGSize) -> (CGPoint, CGPoint) {
        (CGPoint(x: 8, y: min(0.62 * size.height, 120)), CGPoint(x: min(0.46 * size.width, 190), y: 2))
    }
}

// MARK: - The block (7.1-7.5)

/// One fresh block: the 5 % accent card behind the rows (a collection view subview under the cells)
/// and the glow over them (above the cells, under the floating avatars). Both live in the collection
/// view's content space, so they scroll with the rows; the list re-poses them when frames change.
/// Every timeline starts at the reveal time, so a re-pose continues in phase.
@MainActor final class NewsFreshBlockView {
    let fill = UIView()
    let glow = UIView()
    /// The reveal time on the media clock.
    let revealAt: CFTimeInterval
    /// The block's post ids, in list order.
    let ids: [String]

    private let ring = CALayer()          // card-clipped; breathes
    private let ringClip = CAShapeLayer() // the card shape, mask of `ring`
    private let blurred = CALayer()       // the blurred 8 pt outline (a shadow of the stroked path)
    private let contour = CAShapeLayer()  // the 1.2 pt contour
    private let spot = CAGradientLayer()  // the radial mask of `glow`, drifting
    private var size: CGSize = .zero

    init(ids: [String], revealAt: CFTimeInterval, accent: UIColor) {
        self.ids = ids
        self.revealAt = revealAt
        fill.isUserInteractionEnabled = false
        fill.accessibilityElementsHidden = true
        fill.backgroundColor = accent.withAlphaComponent(NewsFreshMath.fillAlpha)
        fill.layer.cornerRadius = NewsFreshMath.cornerRadius
        fill.layer.cornerCurve = .continuous
        fill.layer.zPosition = -1
        glow.isUserInteractionEnabled = false
        glow.accessibilityElementsHidden = true
        glow.layer.zPosition = 9   // under the floating avatars (10)

        let cg = accent.cgColor
        blurred.shadowColor = cg
        blurred.shadowOpacity = NewsFreshMath.glowAlpha
        blurred.shadowRadius = NewsFreshMath.glowBlur
        blurred.shadowOffset = .zero
        contour.fillColor = nil
        contour.strokeColor = accent.withAlphaComponent(NewsFreshMath.contourAlpha).cgColor
        contour.lineWidth = NewsFreshMath.contourWidth
        ringClip.fillColor = UIColor.white.cgColor
        ring.addSublayer(blurred)
        ring.addSublayer(contour)
        ring.mask = ringClip
        glow.layer.addSublayer(ring)

        spot.type = .radial
        spot.startPoint = CGPoint(x: 0.5, y: 0.5)
        spot.endPoint = CGPoint(x: 1, y: 1)
        spot.colors = [UIColor.white.cgColor, UIColor(white: 1, alpha: NewsFreshMath.maskMidAlpha).cgColor,
                       UIColor.clear.cgColor]
        spot.locations = [NSNumber(value: 0.0), NSNumber(value: NewsFreshMath.maskMidLocation), NSNumber(value: 1.0)]
        let r = NewsFreshMath.maskRadius
        spot.bounds = CGRect(x: 0, y: 0, width: 2 * r, height: 2 * r)
        glow.layer.mask = spot

        // The model ends hidden: the envelope's keyframes run from the reveal, and when they end the
        // block is already gone (5.9 s).
        fill.layer.opacity = 0
        glow.layer.opacity = 0
        let env = Self.envelopeAnimation(revealAt: revealAt)
        fill.layer.add(env, forKey: "newsFreshEnvelope")
        glow.layer.add(env, forKey: "newsFreshEnvelope")
        let breathe = CABasicAnimation(keyPath: "opacity")
        breathe.fromValue = NewsFreshMath.breatheLow
        breathe.toValue = Float(1)
        breathe.duration = NewsFreshMath.cycle
        breathe.autoreverses = true
        breathe.repeatCount = .infinity
        breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        breathe.beginTime = revealAt
        breathe.fillMode = .backwards
        breathe.isRemovedOnCompletion = false
        ring.add(breathe, forKey: "newsFreshBreathe")
    }

    private static func envelopeAnimation(revealAt: CFTimeInterval) -> CAKeyframeAnimation {
        let a = CAKeyframeAnimation(keyPath: "opacity")
        a.values = NewsFreshMath.envelopeSamples().map { NSNumber(value: Float($0)) }
        a.calculationMode = .linear
        a.duration = NewsFreshMath.envelopeEnd
        a.beginTime = revealAt
        a.fillMode = .both
        a.isRemovedOnCompletion = false
        return a
    }

    /// Puts the card over `rows` (the union of the block's row frames, content coordinates).
    func pose(rows: CGRect) {
        let card = NewsFreshMath.card(rows: rows)
        // Posed inside a list update's animation block too: never animated.
        UIView.performWithoutAnimation { self.poseNow(card) }
    }

    private func poseNow(_ card: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.frame = card
        glow.frame = card
        let local = CGRect(origin: .zero, size: card.size)
        ring.frame = local
        blurred.frame = local
        contour.frame = local
        ringClip.frame = local
        let path = UIBezierPath(roundedRect: local, cornerRadius: NewsFreshMath.cornerRadius).cgPath
        ringClip.path = path
        // The outline inside the card only: the clip keeps the inner half of the 8 pt band and its blur.
        blurred.shadowPath = path.copy(strokingWithWidth: NewsFreshMath.glowStroke, lineCap: .butt,
                                       lineJoin: .round, miterLimit: 10)
        let half = NewsFreshMath.contourWidth / 2
        contour.path = UIBezierPath(roundedRect: local.insetBy(dx: half, dy: half),
                                    cornerRadius: max(0, NewsFreshMath.cornerRadius - half)).cgPath
        if card.size != size {
            size = card.size
            addDrift()
        }
        CATransaction.commit()
    }

    /// The mask centre drifts between its two ends (they depend on the card's size); begun at the
    /// reveal, so a new size carries on in phase.
    private func addDrift() {
        let (a, b) = NewsFreshMath.driftEnds(size: size)
        spot.position = a
        // Reduce Motion: the glow's light holds still at its start (the card and ring still fade).
        guard !NewsMotion.reduceMotion else {
            spot.removeAnimation(forKey: "newsFreshDrift")
            return
        }
        let drift = CABasicAnimation(keyPath: "position")
        drift.fromValue = NSValue(cgPoint: a)
        drift.toValue = NSValue(cgPoint: b)
        drift.duration = NewsFreshMath.cycle
        drift.autoreverses = true
        drift.repeatCount = .infinity
        drift.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        drift.beginTime = revealAt
        drift.fillMode = .backwards
        drift.isRemovedOnCompletion = false
        spot.add(drift, forKey: "newsFreshDrift")
    }

    func remove() {
        fill.layer.removeAllAnimations()
        glow.layer.removeAllAnimations()
        fill.removeFromSuperview()
        glow.removeFromSuperview()
    }
}

// MARK: - Row entrances (7.6, 9.5)

@MainActor enum NewsRowEntrance {
    /// The blurred copy a lensing row carries.
    static let lensCoverTag = 0x4E_4C_49

    /// Fresh row lens-in (7.6), `delay` from now. Scale 1.3 to 1 (none under Reduce Motion), blur
    /// 6 to 0 and alpha p / 0.7 over 0.7 s. The blur is a 6 pt blurred copy of the row fading out over
    /// the sharp one (iOS has no public blur filter for one view); rows of No Screenshots channels get
    /// no copy (never drawn outside the secure canvas).
    static func lensIn(_ root: UIView, delay: TimeInterval, protected: Bool) {
        root.viewWithTag(lensCoverTag)?.removeFromSuperview()
        let rm = NewsMotion.reduceMotion
        var cover: UIImageView?
        if !protected {
            // A cell just made has not laid its row out yet: the cell sizes `root` in layoutSubviews.
            var host: UIView? = root
            while let v = host, !(v is UICollectionViewCell) { host = v.superview }
            (host ?? root).layoutIfNeeded()
            if let img = NewsMorphRender.blurred(NewsMorphRender.image(of: root, scale: 1),
                                                 radius: NewsFreshMath.lensBlur) {
                let v = UIImageView(image: img)
                v.tag = lensCoverTag
                v.frame = root.bounds
                v.isUserInteractionEnabled = false
                v.isAccessibilityElement = false
                root.addSubview(v)
                cover = v
            }
        }
        let n = NewsFreshMath.lensKeyframes
        let ps: [Double] = (0..<n).map {
            NewsFreshMath.lensProgress(NewsFreshMath.lensDuration * Double($0) / Double(n - 1))
        }
        let begin = CACurrentMediaTime() + max(0, delay)
        func keyframes(_ path: String, _ values: [Any]) -> CAKeyframeAnimation {
            let a = CAKeyframeAnimation(keyPath: path)
            a.values = values
            a.calculationMode = .linear
            a.duration = NewsFreshMath.lensDuration
            a.beginTime = begin
            a.fillMode = .backwards
            return a
        }
        UIView.performWithoutAnimation {
            root.alpha = 1
            root.transform = .identity
            cover?.alpha = 0
        }
        root.layer.add(keyframes("opacity", ps.map { NSNumber(value: Float(min(1, $0 / NewsFreshMath.lensAlphaDivisor))) }),
                       forKey: "opacity")
        if !rm {
            root.layer.add(keyframes("transform", ps.map { p -> NSValue in
                let s = 1 + NewsFreshMath.lensScale * CGFloat(1 - p)
                return NSValue(caTransform3D: CATransform3DMakeScale(s, s, 1))
            }), forKey: "transform")
        }
        if let cover {
            cover.layer.add(keyframes("opacity", ps.map { NSNumber(value: Float(1 - $0)) }), forKey: "opacity")
            let end = max(0, delay) + NewsFreshMath.lensDuration + 0.05
            DispatchQueue.main.asyncAfter(deadline: .now() + end) { [weak cover] in
                cover?.removeFromSuperview()
            }
        }
    }

    /// Loaded-rows cascade (9.5): opacity 0 to 1 and a 12 pt rise on the 0.45 s smooth spring
    /// (`NewsMotion.appear`), `delay` from now. Reduce Motion: fade only.
    static func cascadeIn(_ root: UIView, delay: TimeInterval) {
        let rm = NewsMotion.reduceMotion
        UIView.performWithoutAnimation {
            root.alpha = 0
            root.transform = rm ? .identity : CGAffineTransform(translationX: 0, y: NewsMotion.cascadeRise)
        }
        UIView.animate(springDuration: 0.45, bounce: 0, initialSpringVelocity: 0, delay: max(0, delay),
                       options: [.allowUserInteraction], animations: {
            root.alpha = 1
            root.transform = .identity
        }, completion: nil)
    }
}
