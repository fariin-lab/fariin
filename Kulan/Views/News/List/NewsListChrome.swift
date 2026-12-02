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

    /// The spinner fades in between 12 % and 45 % of the threshold.
    static func iconAlpha(gap g: CGFloat) -> CGFloat { ramp(g / threshold, 0.12, 0.45) }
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
        isAccessibilityElement = false
        accessibilityElementsHidden = true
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

/// The 44 pt glass drop under the search field. The controller poses it every frame.
final class NewsPullDropView: UIView {
    private let glass: UIVisualEffectView = {
        let g = UIGlassEffect(style: .regular)
        g.isInteractive = false
        let v = UIVisualEffectView(effect: g)
        v.cornerConfiguration = .capsule()
        return v
    }()
    private let spinner = UIActivityIndicatorView(style: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        addSubview(glass)
        spinner.hidesWhenStopped = false
        spinner.color = .secondaryLabel
        addSubview(spinner)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// `center x`, top (in the superview), diameter and spinner alpha.
    func pose(centerX: CGFloat, top: CGFloat, diameter d: CGFloat, iconAlpha: CGFloat) {
        frame = CGRect(x: centerX - d / 2, y: top, width: d, height: d)
        glass.frame = bounds
        let s = d / NewsMotion.dropDiameter
        spinner.bounds = CGRect(x: 0, y: 0, width: 28, height: 28)
        spinner.center = CGPoint(x: d / 2, y: d / 2)
        spinner.transform = CGAffineTransform(scaleX: max(0.01, s), y: max(0.01, s))
        spinner.alpha = iconAlpha
        isHidden = d <= NewsMotion.dropMinDiameter + 0.01 && iconAlpha <= 0.001 && top < 0
    }

    func setSpinning(_ on: Bool) {
        if on { spinner.startAnimating() } else { spinner.stopAnimating() }
    }
}

// MARK: - New posts pill (SPEC 6.3, ANIMATIONS 6.1-6.5)

/// "New posts" with an up arrow: 36 tall, label 15 semibold accent, arrow 13 semibold, 16 pt side
/// padding, glass capsule. Shows and hides instantly (`NewsMotion.pillFade` = 0).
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
    var onTap: (() -> Void)?

    static let height: CGFloat = 36
    static let sidePadding: CGFloat = 16
    static let arrowGap: CGFloat = 6

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(glass)
        arrow.image = UIImage(systemName: "arrow.up",
                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        arrow.tintColor = .fariinAction
        arrow.contentMode = .center
        glass.contentView.addSubview(arrow)
        label.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        label.textColor = .fariinAction
        glass.contentView.addSubview(label)
        setText("New posts")
        isAccessibilityElement = true
        accessibilityTraits = .button
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setText(_ text: String) {
        label.text = text
        accessibilityLabel = text
        setNeedsLayout()
    }

    @objc private func tapped() { onTap?() }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let lw = ceil(label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: Self.height)).width)
        let aw = ceil(arrow.image?.size.width ?? 12)
        return CGSize(width: Self.sidePadding * 2 + aw + Self.arrowGap + lw, height: Self.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        let aw = ceil(arrow.image?.size.width ?? 12)
        arrow.frame = CGRect(x: Self.sidePadding, y: 0, width: aw, height: bounds.height)
        let lx = arrow.frame.maxX + Self.arrowGap
        label.frame = CGRect(x: lx, y: 0, width: max(0, bounds.width - lx - Self.sidePadding), height: bounds.height)
    }
}
