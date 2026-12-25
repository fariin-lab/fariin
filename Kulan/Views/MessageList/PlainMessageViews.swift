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

/// A pair of template images shared by native and SwiftUI unread markers.
/// The tint follows the date label, including changes of appearance.
enum UnreadTrail {
    static let left = draw(left: true)
    static let right = draw(left: false)

    private static func draw(left: Bool) -> UIImage {
        let size = PlainMetrics.chevronTrail
        return UIGraphicsImageRenderer(size: size).image { renderer in
            let context = renderer.cgContext
            let mid = size.height / 2
            for i in 0..<4 {
                let x = CGFloat(i) * 12
                context.move(to: CGPoint(x: x, y: mid - 1.75))
                context.addLine(to: CGPoint(x: x + 3.5, y: mid + 1.75))
                context.addLine(to: CGPoint(x: x + 7, y: mid - 1.75))
            }
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.setLineWidth(1.33)
            context.replacePathWithStrokedPath()
            context.clip()
            let colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.6).cgColor] as CFArray
            guard let fade = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors,
                                        locations: [0, 1]) else { return }
            context.drawLinearGradient(fade, start: CGPoint(x: left ? 0 : size.width, y: mid),
                                       end: CGPoint(x: size.width * (left ? 0.75 : 0.25), y: mid),
                                       options: .drawsAfterEndLocation)
        }.withRenderingMode(.alwaysTemplate)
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
