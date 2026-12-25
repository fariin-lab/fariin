import UIKit

// The two pieces only a plain chat draws (owner 2026-12-25, `MessageStyle`). Every rect comes from
// `MessageRowLayout`; nothing here measures anything.

/// The reply line over a plain message: the small face, the quoted name and words, a tiny picture,
/// and the curve that ties it to the photo of the person answering.
final class PlainReplyLineView: UIView {
    private let face = RowAvatarView()
    private let label = UILabel()
    private var thumb: RowImageView?
    private let curve = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false   // the cell hit-tests the line and routes the jump
        curve.fillColor = nil
        curve.lineWidth = PlainMetrics.connectorWidth
        curve.lineCap = .round
        layer.addSublayer(curve)
        label.numberOfLines = 2
        // Two lines, then an ellipsis. The words wrap the way they were measured.
        label.lineBreakMode = .byTruncatingTail
        label.lineBreakStrategy = []
        addSubview(label)
        addSubview(face)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ q: QuoteChrome, plan: PlainReplyPlan, cid: String) {
        face.bounds = CGRect(origin: .zero, size: plan.face.size)
        face.center = CGPoint(x: plan.face.midX, y: plan.face.midY)
        face.configure(name: q.authorLine, photoUrl: q.authorPhoto)
        label.attributedText = plan.attr
        // Set after the text: the attributed string's own paragraph style wraps without an ellipsis.
        label.lineBreakMode = .byTruncatingTail
        label.frame = plan.label

        if let rect = plan.thumb {
            let v = thumb ?? {
                let v = RowImageView(frame: .zero); addSubview(v); thumb = v; return v
            }()
            v.isHidden = false
            v.frame = rect
            switch q.thumb {
            case .none: v.isHidden = true
            case .story(let url): v.configure(url: url, enc: nil, cid: cid, cornerRadius: 4)
            case .media(let url, let enc, _): v.configure(url: url, enc: enc, cid: cid, cornerRadius: 4)
            case .gif(let url): v.configure(url: url, enc: nil, cid: cid, cornerRadius: 4)
            }
        } else {
            thumb?.reset()
            thumb?.isHidden = true
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let c = plan.connector {
            let r = max(0, min(PlainMetrics.connectorRadius, c.from.y - c.to.y, c.to.x - c.from.x))
            let p = UIBezierPath()
            p.move(to: c.from)
            p.addLine(to: CGPoint(x: c.from.x, y: c.to.y + r))
            p.addQuadCurve(to: CGPoint(x: c.from.x + r, y: c.to.y), controlPoint: CGPoint(x: c.from.x, y: c.to.y))
            p.addLine(to: c.to)
            curve.path = p.cgPath
            curve.isHidden = c.from.y <= c.to.y
        } else {
            curve.path = nil
        }
        curve.strokeColor = UIColor.systemGray4.resolvedColor(with: traitCollection).cgColor
        CATransaction.commit()
    }
}

/// Four small chevrons pointing down, fading away from the words they sit beside: the unread line's
/// two ends in a plain chat.
final class ChevronTrailView: UIView {
    private static let chevron = CGSize(width: 7, height: 3.5)
    private var marks: [CAShapeLayer] = []
    /// The strongest chevron is the one beside the words: the last on the left side, the first on the right.
    var strongAtStart = false { didSet { fade() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        for i in 0..<4 {
            let x = CGFloat(i) * (Self.chevron.width + 5)
            let p = UIBezierPath()
            p.move(to: CGPoint(x: x, y: 0.75))
            p.addLine(to: CGPoint(x: x + Self.chevron.width / 2, y: 0.75 + Self.chevron.height))
            p.addLine(to: CGPoint(x: x + Self.chevron.width, y: 0.75))
            let l = CAShapeLayer()
            l.path = p.cgPath
            l.fillColor = nil
            l.lineWidth = 1.33
            l.lineCap = .round
            l.lineJoin = .round
            layer.addSublayer(l)
            marks.append(l)
        }
        fade()
        paint()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: ChevronTrailView, _: UITraitCollection) in self.paint() }
    }
    required init?(coder: NSCoder) { fatalError() }

    private func fade() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, l) in marks.enumerated() { l.opacity = 0.6 * Float(strongAtStart ? 4 - i : i + 1) / 4 }
        CATransaction.commit()
    }

    private func paint() {
        let c = UIColor.secondaryLabel.resolvedColor(with: traitCollection).withAlphaComponent(1).cgColor
        marks.forEach { $0.strokeColor = c }
    }
}

/// A backdrop only. The existing row or control owns touches and accessibility.
/// Reconfigure on every bind, including a visible cell switching back to Bubbles.
final class PlainGlass: UIVisualEffectView {
    enum Style: Equatable { case neutral, selected, media }
    private var current: Style?

    static func set(_ style: Style?, on host: UIView) {
        let existing = host.subviews.first { $0 is PlainGlass } as? PlainGlass
        guard let style else { existing?.removeFromSuperview(); return }
        let view = existing ?? PlainGlass(effect: nil)
        if existing == nil {
            view.isUserInteractionEnabled = false
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.cornerConfiguration = .capsule()
            host.insertSubview(view, at: 0)
        }
        view.frame = host.bounds
        guard view.current != style else { return }
        view.current = style
        let glass = UIGlassEffect(style: .regular)
        switch style {
        case .media: glass.tintColor = UIColor.black.withAlphaComponent(0.30)
        case .selected: glass.tintColor = BubblePalette.accent.withAlphaComponent(0.85)
        case .neutral: break
        }
        view.overrideUserInterfaceStyle = style == .media ? .dark : .unspecified
        view.effect = glass
    }
}
