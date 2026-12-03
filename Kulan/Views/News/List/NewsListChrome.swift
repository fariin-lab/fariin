import UIKit

// The news list's own chrome (newsfeed SPEC 8.4, 8.5, 6.3; ANIMATIONS 5, 6, 9): the loading skeleton
// with its shimmer, the pull-to-refresh drop, and the "New posts" pill. Pure numbers are in
// `NewsPullMath` (unit-tested); the motion constants are `NewsMotion`'s.

// MARK: - Pull maths (ANIMATIONS 5.1-5.3, 5.10, 5.11)

/// Pure (not main-actor), so the numbers are spelled here; they are `NewsMotion`'s pull numbers.
enum NewsPullMath {
    static let threshold: CGFloat = 76
    static let hold: CGFloat = 60
    static let dropDiameter: CGFloat = 44
    static let dropMinDiameter: CGFloat = 10
    static let growDistance: CGFloat = 56

    /// 0 below `lo`, 1 above `hi`, linear between.
    static func ramp(_ x: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat {
        guard hi > lo else { return x >= hi ? 1 : 0 }
        return min(1, max(0, (x - lo) / (hi - lo)))
    }

    static func smoothstep(_ t: CGFloat) -> CGFloat {
        let x = min(1, max(0, t))
        return x * x * (3 - 2 * x)
    }

    static func outQuad(_ t: CGFloat) -> CGFloat {
        let x = min(1, max(0, t))
        return 1 - (1 - x) * (1 - x)
    }

    static func mix(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }

    static func inOutCubic(_ t: CGFloat) -> CGFloat {
        let x = min(1, max(0, t))
        if x < 0.5 { return 4 * x * x * x }
        let y = 2 - 2 * x
        return 1 - y * y * y / 2
    }

    // Loading (ANIMATIONS 5.6-5.8), `t` = seconds since loading began.
    /// The drop moves from its pull pose to its loading place over 0.3 s inOutCubic.
    static let centreDuration: CGFloat = 0.3
    static func centreProgress(_ t: CGFloat) -> CGFloat { inOutCubic(ramp(t, 0, centreDuration)) }
    /// Bob: 1.5 pt on a 1.6 s sine, faded in between 0.2 and 0.6 s.
    static func bob(_ t: CGFloat) -> CGFloat {
        1.5 * sin(2 * .pi * t / 1.6) * smoothstep(ramp(t, 0.2, 0.6))
    }
    /// Wobble: the icon turns 4 deg on a 1.5 s sine, faded in between 0.3 and 0.8 s (radians).
    static func wobble(_ t: CGFloat) -> CGFloat {
        (4 * .pi / 180) * sin(2 * .pi * t / 1.5) * smoothstep(ramp(t, 0.3, 0.8))
    }

    /// The pull: how far the list is below its resting top (0 when not pulled).
    static func gap(offsetY: CGFloat, restingTop: CGFloat) -> CGFloat { max(0, -(offsetY + restingTop)) }

    /// The drop grows out of the search field: mix(10, 44, outQuad(min(g / 56, 1))).
    static func diameter(gap g: CGFloat) -> CGFloat {
        mix(dropMinDiameter, dropDiameter, outQuad(min(g / growDistance, 1)))
    }

    /// Where the drop sits under the field: from hidden (-d) to 8 pt under the field at the threshold,
    /// then it follows at 0.45 of the extra pull. While loading it rests at 8, centred in the 60 pt hold.
    static let restTop: CGFloat = 8
    static func top(gap g: CGFloat, diameter d: CGFloat) -> CGFloat {
        let t = threshold
        if g <= t { return -d + (restTop + d) * min(g / t, 1) }
        return restTop + (g - t) * 0.45
    }

    /// The icon fades in between 12 % and 45 % of the threshold.
    static func iconAlpha(gap g: CGFloat) -> CGFloat { ramp(g / threshold, 0.12, 0.45) }

    /// How far the icon has played with the pull (ANIMATIONS 5.3): smooth(ramp(p, 0.3, 1)), p = g / 76.
    static func iconProgress(gap g: CGFloat) -> CGFloat { smoothstep(ramp(g / threshold, 0.3, 1)) }

    /// Our loader's arc: its length (a share of the ring) grows from 0.08 to 0.72 with the progress,
    /// and it turns half a turn on the way, so the icon visibly plays with the finger.
    static func arcLength(progress p: CGFloat) -> CGFloat { mix(0.08, 0.72, min(1, max(0, p))) }
    static func arcTurn(progress p: CGFloat) -> CGFloat { .pi * min(1, max(0, p)) }

    /// The retract (ANIMATIONS 5.10, 5.11): `e` = smooth(ramp(t, 0, 0.3)).
    static func retractProgress(_ t: CGFloat) -> CGFloat { smoothstep(ramp(t, 0, 0.3)) }

    /// The hold put on at the finger's lift (5.5): 60 pt, or the pull left when it is less, so the
    /// list's place under the bar does not change at the lift (a lift under 60 pt no longer reads as
    /// "scrolled into the list" and folds the search field). Nothing when the list is not pulled.
    static func holdAtLift(gap g: CGFloat) -> CGFloat { g > 0.5 ? min(g, hold) : 0 }
}

// MARK: - Pull rules (refresh check 2026-12-03)

/// When a pull may show its drop and start a refresh. Pure, so it is unit-tested.
struct NewsPullGate: Equatable {
    /// The drop gives up loading after this long and says "Couldn't refresh"; the fetch carries on
    /// and its posts go in when they come.
    static let deadline: TimeInterval = 12

    /// A feed with posts, no shutter, the search field open (not folded) and not in use.
    static func allowed(isFeed: Bool, shutterRunning: Bool, postCount: Int, fieldOpen: Bool,
                        searchLive: Bool) -> Bool {
        isFeed && !shutterRunning && postCount > 0 && fieldOpen && !searchLive
    }

    /// One refresh per touch: after a refresh starts, the finger has to lift before another can.
    private(set) var needsLift = false

    /// A drag began. A pull still out (loading, going back, or its posts still waiting) means this
    /// touch may not start the next refresh when that one ends.
    mutating func dragBegan(pullOut: Bool) { if pullOut { needsLift = true } }
    mutating func started() { needsLift = true }
    mutating func lifted() { needsLift = false }

    /// 5.5: the finger is down past 76 pt, this touch has not refreshed yet, no reveal is pending.
    func mayStart(fingerDown: Bool, gap: CGFloat, revealPending: Bool) -> Bool {
        fingerDown && !needsLift && !revealPending && gap >= NewsPullMath.threshold
    }
}

/// 5.12: the pulled posts go in once the list has rested 0.38 s after the hold let go; a finger
/// lift (or a fling ending) starts the 0.38 s again; at 0.9 s they go in whatever the finger does.
/// Pure (seconds in, answers out); the numbers are `NewsMotion.insertWait` / `insertFallback`.
struct NewsInsertWait: Equatable {
    static let rest: TimeInterval = 0.38
    static let fallback: TimeInterval = 0.9

    let began: TimeInterval
    private(set) var restFrom: TimeInterval

    init(now: TimeInterval) {
        began = now
        restFrom = now
    }

    /// The finger lifted or a fling stopped: the rest is counted again from here.
    mutating func cameToRest(now: TimeInterval) { restFrom = max(restFrom, now) }

    func ready(now: TimeInterval, atRest: Bool) -> Bool {
        let eps = 0.000_5
        if now - began >= Self.fallback - eps { return true }
        return atRest && now - restFrom >= Self.rest - eps
    }

    /// Seconds until the next look: the end of the rest wait, or the fallback once that has passed.
    func nextCheck(now: TimeInterval) -> TimeInterval {
        let toRest = restFrom + Self.rest - now
        let toFallback = began + Self.fallback - now
        return max(0, toRest > 0 ? min(toRest, toFallback) : toFallback)
    }
}

// MARK: - Skeleton (SPEC 8.4, ANIMATIONS 9.1-9.4)

/// Placeholder compact rows while the first network page loads. Only for network loads: a cached
/// feed shows at once. A sweep of light runs across the shapes (none under Reduce Motion). Hidden
/// from VoiceOver. Placed in the collection view at the feed's top, so it rides overscroll.
final class NewsSkeletonView: UIView {
    private let fill = CAShapeLayer()
    private let lines = CAShapeLayer()
    private let shimmerHost = CALayer()
    private let shimmerMask = CAShapeLayer()
    private let band = CAGradientLayer()
    private var builtSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        // VoiceOver: the grey rows read as one "Loading posts" element while they show.
        isAccessibilityElement = true
        accessibilityLabel = "Loading posts"
        accessibilityTraits = .staticText
        clipsToBounds = true
        layer.addSublayer(fill)
        layer.addSublayer(lines)
        shimmerHost.mask = shimmerMask
        shimmerHost.addSublayer(band)
        layer.addSublayer(shimmerHost)
        _ = registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: NewsSkeletonView, _: UITraitCollection) in
            view.builtSize = .zero
            view.setNeedsLayout()
        }
        // Reduce Motion can change while the skeleton is up: stop or restart the sweep then.
        NotificationCenter.default.addObserver(self, selector: #selector(reduceMotionChanged),
                                               name: UIAccessibility.reduceMotionStatusDidChangeNotification,
                                               object: nil)
    }

    @objc private func reduceMotionChanged() {
        startShimmer()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != builtSize, bounds.width > 0 else { return }
        builtSize = bounds.size
        rebuild()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Animations are dropped when a layer leaves the window; put the sweep back on return.
        if window != nil { startShimmer() }
    }

    private func rebuild() {
        let w = bounds.width
        let rowH = NewsSkeletonMetrics.rowHeight
        let count = Int(ceil(bounds.height / rowH)) + 1
        let shapes = UIBezierPath()
        let seps = UIBezierPath()
        let hair = 1 / max(1, traitCollection.displayScale)
        for i in 0..<count {
            let y0 = CGFloat(i) * rowH
            for s in NewsSkeletonMetrics.shapes(index: i, width: w) {
                let r = s.rect.offsetBy(dx: 0, dy: y0)
                shapes.append(UIBezierPath(roundedRect: r, cornerRadius: s.radius))
            }
            seps.append(UIBezierPath(rect: CGRect(x: NewsRowMetrics.side, y: y0 + rowH - hair,
                                                  width: max(0, w - 2 * NewsRowMetrics.side), height: hair)))
        }
        let tc = traitCollection
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.frame = bounds
        fill.path = shapes.cgPath
        fill.fillColor = UIColor.secondarySystemFill.resolvedColor(with: tc).cgColor
        lines.frame = bounds
        lines.path = seps.cgPath
        // Separators at two thirds of the separator's own alpha.
        let sep = UIColor.separator.resolvedColor(with: tc)
        lines.fillColor = sep.withAlphaComponent(sep.cgColor.alpha * 2 / 3).cgColor
        shimmerHost.frame = bounds
        shimmerMask.frame = bounds
        shimmerMask.path = shapes.cgPath
        // Light: white 0.85; dark: the grouped block background at 0.4 (ANIMATIONS 9.2).
        let dark = tc.userInterfaceStyle == .dark
        let c = dark ? UIColor.secondarySystemGroupedBackground.resolvedColor(with: tc).withAlphaComponent(0.4)
                     : UIColor.white.withAlphaComponent(0.85)
        band.colors = [c.withAlphaComponent(0).cgColor, c.cgColor, c.withAlphaComponent(0).cgColor]
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        band.bounds = CGRect(x: 0, y: 0, width: NewsMotion.shimmerBandWidth, height: bounds.height + 400)
        band.position = CGPoint(x: -NewsMotion.shimmerOvershoot, y: bounds.height / 2)
        band.setAffineTransform(CGAffineTransform(rotationAngle: NewsMotion.shimmerAngleDegrees * .pi / 180))
        CATransaction.commit()
        startShimmer()
    }

    private func startShimmer() {
        band.removeAnimation(forKey: "sweep")
        guard !UIAccessibility.isReduceMotionEnabled, bounds.width > 0 else {
            shimmerHost.isHidden = true
            return
        }
        shimmerHost.isHidden = false
        let a = CABasicAnimation(keyPath: "position.x")
        a.fromValue = -NewsMotion.shimmerOvershoot
        a.toValue = bounds.width + NewsMotion.shimmerOvershoot
        a.duration = NewsMotion.shimmerPeriod
        a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: .linear)
        a.isRemovedOnCompletion = false
        band.add(a, forKey: "sweep")
    }
}

// MARK: - Pull-to-refresh drop (SPEC 8.5, ANIMATIONS 5)

/// The 44 pt glass drop under the search field, an overlay on the page (never part of the list). The
/// controller poses it on every scroll and display-link frame; it never moves the list itself.
final class NewsPullDropView: UIView {
    private let glass: UIVisualEffectView = {
        let g = UIGlassEffect(style: .regular)
        g.isInteractive = false
        let v = UIVisualEffectView(effect: g)
        v.cornerConfiguration = .capsule()
        return v
    }()
    private let glyph = NewsPullLoaderGlyph()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        addSubview(glass)
        addSubview(glyph)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// `center x`, top (in the superview), diameter, icon alpha, the icon's pull progress (0...1,
    /// ANIMATIONS 5.3) and its wobble (radians, 5.8). The icon box is 28 pt, scaled by d / 44.
    func pose(centerX: CGFloat, top: CGFloat, diameter d: CGFloat, iconAlpha: CGFloat,
              iconProgress: CGFloat = 1, rotation: CGFloat = 0) {
        frame = CGRect(x: centerX - d / 2, y: top, width: d, height: d)
        glass.frame = bounds
        let s = d / NewsMotion.dropDiameter
        glyph.bounds = CGRect(x: 0, y: 0, width: NewsPullLoaderGlyph.box, height: NewsPullLoaderGlyph.box)
        glyph.center = CGPoint(x: d / 2, y: d / 2)
        glyph.transform = CGAffineTransform(rotationAngle: rotation).scaledBy(x: max(0.01, s), y: max(0.01, s))
        glyph.alpha = iconAlpha
        glyph.setProgress(iconProgress)
        isHidden = d <= NewsMotion.dropMinDiameter + 0.01 && iconAlpha <= 0.001 && top < 0
    }

    func setSpinning(_ on: Bool) { glyph.setSpinning(on) }
}

/// Our own loader, drawn in code: a round-capped arc in the secondary label colour. While pulling the
/// arc grows and turns with the pull (ANIMATIONS 5.3); while loading it keeps its length and turns
/// once every 0.9 s (5.9).
final class NewsPullLoaderGlyph: UIView {
    static let box: CGFloat = 28
    private static let ring: CGFloat = 17
    private static let line: CGFloat = 2.5
    /// One full turn while loading (ANIMATIONS 5.9).
    static let loopPeriod: CFTimeInterval = 0.9
    private static let spinKey = "news.pull.spin"

    private let arc = CAShapeLayer()
    private var spinning = false

    override init(frame: CGRect) {
        super.init(frame: CGRect(x: 0, y: 0, width: Self.box, height: Self.box))
        isUserInteractionEnabled = false
        arc.fillColor = nil
        arc.lineWidth = Self.line
        arc.lineCap = .round
        arc.strokeStart = 0
        arc.strokeEnd = NewsPullMath.arcLength(progress: 0)
        layer.addSublayer(arc)
        updateColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (v: NewsPullLoaderGlyph, _: UITraitCollection) in
            v.updateColors()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = CGRect(x: 0, y: 0, width: Self.box, height: Self.box)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arc.bounds = b
        arc.position = CGPoint(x: bounds.midX, y: bounds.midY)
        let r = Self.ring / 2
        // Starts at 12 o'clock and runs clockwise.
        arc.path = UIBezierPath(arcCenter: CGPoint(x: b.midX, y: b.midY), radius: r,
                                startAngle: -.pi / 2, endAngle: 1.5 * .pi, clockwise: true).cgPath
        CATransaction.commit()
    }

    /// Made before the page is on screen: take the window's light/dark the moment it joins one.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { updateColors() }
    }

    private func updateColors() {
        arc.strokeColor = UIColor.secondaryLabel.resolvedColor(with: traitCollection).cgColor
    }

    /// Pull progress 0...1: the arc's length and its turn follow it 1:1 (no implicit animation).
    func setProgress(_ p: CGFloat) {
        guard !spinning else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arc.strokeEnd = NewsPullMath.arcLength(progress: p)
        arc.setAffineTransform(CGAffineTransform(rotationAngle: NewsPullMath.arcTurn(progress: p)))
        CATransaction.commit()
    }

    func setSpinning(_ on: Bool) {
        guard on != spinning else { return }
        spinning = on
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if on {
            // From the pull pose: full length, turning on from where the pull left it.
            let from = NewsPullMath.arcTurn(progress: 1)
            arc.strokeEnd = NewsPullMath.arcLength(progress: 1)
            arc.setAffineTransform(.identity)
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = from
            spin.toValue = from + 2 * .pi
            spin.duration = Self.loopPeriod
            spin.repeatCount = .infinity
            spin.isRemovedOnCompletion = false
            arc.add(spin, forKey: Self.spinKey)
        } else {
            arc.removeAnimation(forKey: Self.spinKey)
            arc.strokeEnd = NewsPullMath.arcLength(progress: 0)
            arc.setAffineTransform(.identity)
        }
        CATransaction.commit()
    }
}

// MARK: - New posts pill (SPEC 6.3, ANIMATIONS 6.1-6.5)

/// "New posts" / "N new posts" with an up arrow: 36 tall, label 15 semibold accent, arrow 13 semibold,
/// 16 pt side padding, glass capsule. Stage 2 (the owner's design): up to 3 stacked 20 pt avatars of
/// the newest channels before the label (overlapping 6 pt), and the arrow after it. Shows and hides
/// instantly (`NewsMotion.pillFade` = 0); the count changes in place (ANIMATIONS 6.3).
final class NewsNewPostsPill: UIView {
    private let glass: UIVisualEffectView = {
        let g = UIGlassEffect(style: .regular)
        g.isInteractive = true
        let v = UIVisualEffectView(effect: g)
        v.cornerConfiguration = .capsule()
        return v
    }()
    private let arrow = UIImageView()
    private let label = UILabel()
    private var avatarViews: [UIImageView] = []
    private var avatarRefs: [String] = []
    private var avatarTasks: [Task<Void, Never>] = []
    var onTap: (() -> Void)?

    static let height: CGFloat = 36
    static let sidePadding: CGFloat = 16
    static let avatarPadding: CGFloat = 8
    static let arrowGap: CGFloat = 6
    static let avatar: CGFloat = 20
    static let avatarOverlap: CGFloat = 6
    static let maxAvatars = 3

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(glass)
        arrow.image = UIImage(systemName: "arrow.up",
                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        arrow.tintColor = .fariinAction
        arrow.contentMode = .center
        glass.contentView.addSubview(arrow)
        // 15 semibold at the default size, scaling with Dynamic Type up to accessibility2 (SPEC 6.3 [m21]);
        // the capsule grows taller with it (`pillHeight`).
        label.font = UIFontMetrics(forTextStyle: .subheadline)
            .scaledFont(for: UIFont.systemFont(ofSize: 15, weight: .semibold))
        label.adjustsFontForContentSizeCategory = true
        label.maximumContentSizeCategory = .accessibilityLarge
        glass.contentView.addSubview(label)
        for _ in 0..<Self.maxAvatars {
            let v = UIImageView()
            v.contentMode = .scaleAspectFill
            v.clipsToBounds = true
            v.layer.cornerRadius = Self.avatar / 2
            v.layer.borderWidth = 2
            v.backgroundColor = .secondarySystemFill
            v.isHidden = true
            glass.contentView.addSubview(v)
            avatarViews.append(v)
        }
        // Later avatars sit under the earlier ones.
        for v in avatarViews.reversed() { glass.contentView.bringSubviewToFront(v) }
        setText("New posts", spoken: "New posts")
        isAccessibilityElement = true
        accessibilityTraits = .button
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        _ = registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: NewsNewPostsPill, _: UITraitCollection) in
            view.updateBorders()
        }
        // A text size change resizes the capsule: the list places it again on its next layout.
        _ = registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: NewsNewPostsPill, _: UITraitCollection) in
            view.setNeedsLayout()
            view.superview?.setNeedsLayout()
        }
        updateBorders()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setText(_ text: String, spoken: String) {
        guard label.text != text || accessibilityLabel != spoken else { return }
        label.text = text
        accessibilityLabel = spoken
        setNeedsLayout()
    }

    /// The channels whose avatars lead the label (newest first, at most 3, one per channel).
    func setAvatars(_ channels: [NewsChannelRef]) {
        let list = Array(channels.prefix(Self.maxAvatars))
        let refs = list.map { $0.cid + "|" + ($0.photoRef ?? "") }
        guard refs != avatarRefs else { return }
        avatarRefs = refs
        avatarTasks.forEach { $0.cancel() }
        avatarTasks.removeAll()
        let size = CGSize(width: Self.avatar, height: Self.avatar)
        for (i, v) in avatarViews.enumerated() {
            guard i < list.count else {
                v.isHidden = true
                v.image = nil
                continue
            }
            v.isHidden = false
            v.image = nil
            let ch = list[i]
            guard let ref = ch.photoRef, !ref.isEmpty else { continue }
            if let hit = NewsMediaLoader.shared.cached(ref: ref, size: size) {
                v.image = hit
                continue
            }
            let key = refs[i]
            avatarTasks.append(Task { @MainActor [weak self, weak v] in
                let img = await NewsMediaLoader.shared.avatar(ref: ref, size: size, cid: ch.cid, direct: ch.photoUrl)
                guard !Task.isCancelled, let self, let v, i < self.avatarRefs.count, self.avatarRefs[i] == key else { return }
                v.image = img
            })
        }
        setNeedsLayout()
    }

    private func updateBorders() {
        let c = UIColor.systemBackground.resolvedColor(with: traitCollection).cgColor
        for v in avatarViews { v.layer.borderColor = c }
    }

    @objc private func tapped() { onTap?() }

    private var shownAvatars: Int { avatarViews.filter { !$0.isHidden }.count }

    private var avatarsWidth: CGFloat {
        let n = CGFloat(shownAvatars)
        return n > 0 ? n * Self.avatar - (n - 1) * Self.avatarOverlap : 0
    }

    /// 36 at the default text size; taller when Dynamic Type makes the label taller (8 pt above and below).
    private var pillHeight: CGFloat {
        max(Self.height, ceil(label.font.lineHeight) + 16)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let h = pillHeight
        let lw = ceil(label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: h)).width)
        let aw = ceil(arrow.image?.size.width ?? 12)
        let lead = shownAvatars > 0 ? Self.avatarPadding + avatarsWidth + Self.arrowGap : Self.sidePadding
        let w = lead + lw + Self.arrowGap + aw + Self.sidePadding
        // Never wider than the screen allows (16 pt each side); the label truncates inside.
        return CGSize(width: size.width > 32 ? min(w, size.width - 32) : w, height: h)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        var x: CGFloat
        if shownAvatars > 0 {
            x = Self.avatarPadding
            for v in avatarViews where !v.isHidden {
                v.frame = CGRect(x: x, y: (bounds.height - Self.avatar) / 2, width: Self.avatar, height: Self.avatar)
                x += Self.avatar - Self.avatarOverlap
            }
            x += Self.avatarOverlap + Self.arrowGap
        } else {
            x = Self.sidePadding
        }
        let aw = ceil(arrow.image?.size.width ?? 12)
        let lw = max(0, bounds.width - x - Self.arrowGap - aw - Self.sidePadding)
        label.frame = CGRect(x: x, y: 0, width: lw, height: bounds.height)
        arrow.frame = CGRect(x: label.frame.maxX + Self.arrowGap, y: 0, width: aw, height: bounds.height)
    }
}
