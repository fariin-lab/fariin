import UIKit

// ===== The row, drawn =====
//
// Every subview here is laid out from the RowPlan by frame arithmetic — no Auto Layout, no
// intrinsic content sizes, nothing that could resolve to a different answer than the pass that
// measured this row. That is the whole point of the migration: a row is a static picture that
// scrolling only translates.
//
// Subviews are created LAZILY and hidden when unused. A plain text row must not pay for a quote
// box, an avatar and three reaction capsules it does not have — that allocation-per-cell cost is
// what made the hosted rows expensive to recycle.

/// A view whose backing layer IS a shape layer, so it takes part in subview ordering. A bare
/// `CAShapeLayer` added to a view's layer is appended once and then sits UNDER every subview added
/// afterwards — which is how the jump-to flash ended up painted behind the text it was meant to
/// cover. As a view it can be brought to the front like anything else.
final class BubbleShapeView: UIView {
    override class var layerClass: AnyClass { CAShapeLayer.self }
    var shape: CAShapeLayer { layer as! CAShapeLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        shape.fillColor = UIColor.clear.cgColor
        backgroundColor = .clear
    }
    required init?(coder: NSCoder) { fatalError() }
}

// ── The reply quote ──

final class BubbleQuoteView: UIView {
    private let accent = UIView()
    private let name = UILabel()
    private let snippet = UILabel()
    private var thumb: RowImageView?
    private let backing = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backing.layer.cornerRadius = 8
        backing.layer.cornerCurve = .continuous
        addSubview(backing)
        accent.layer.cornerRadius = 1.5
        addSubview(accent)
        snippet.lineBreakMode = .byTruncatingTail
        snippet.numberOfLines = 2   // the plan sizes the box for up to two lines — see `quoteSize`
        addSubview(name)
        addSubview(snippet)
        isUserInteractionEnabled = false   // the cell hit-tests the quote and routes the jump
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ q: QuoteChrome, plan: QuoteInnerPlan, textColor: UIColor, cid: String) {
        // Tinted with the (contrasting) text colour so it is visible on every bubble fill — a white
        // tint vanished on a white "mine" bubble in dark mode.
        backing.backgroundColor = textColor.withAlphaComponent(0.12)
        accent.backgroundColor = textColor.withAlphaComponent(0.7)
        name.attributedText = plan.nameAttr
        snippet.attributedText = plan.snippetAttr

        switch q.thumb {
        case .none:
            thumb?.reset()
            thumb?.isHidden = true
        case .story(let url):
            thumbView().configure(url: url, enc: nil, cid: cid, cornerRadius: 5)
            thumb?.isHidden = false
        case .media(let url, let enc, _):
            thumbView().configure(url: url, enc: enc, cid: cid, cornerRadius: 5)
            thumb?.isHidden = false
        case .gif(let url):
            thumbView().configure(url: url, enc: nil, cid: cid, cornerRadius: 5)
            thumb?.isHidden = false
        }
    }

    private func thumbView() -> RowImageView {
        if let thumb { return thumb }
        // `RowImageView(frame:)`, not `RowImageView()`: UIImageView adds its own designated
        // initialisers (`init(image:)`), so a subclass that overrides only `init(frame:)` does not
        // inherit the no-argument one.
        let v = RowImageView(frame: .zero)
        addSubview(v)
        thumb = v
        return v
    }

    func apply(_ plan: QuoteInnerPlan) {
        backing.frame = bounds
        accent.frame = plan.accent
        if let t = plan.thumb { thumb?.frame = t }
        // ⛔ THE TEXT COLUMN TAKES THE WIDTH THE BOX IS ACTUALLY DRAWN AT. The plan's rects were
        // measured against the quote's own natural width, and the caller then FILLS the box to the
        // bubble's content width — so a quote of a short message inside a long reply drew its name
        // and snippet at about 150pt inside a 280pt box, truncating with a hundred points of empty
        // grey to the right of the ellipsis. That is the "reply empty space" report.
        //
        // `bounds` is the filled width, so this is the stretch the plan's own comment always claimed
        // the caller was doing. Never narrower than planned, so a genuinely narrow box is unchanged.
        let filled = max(plan.name.width, bounds.width - plan.name.minX - plan.trailingInset)
        name.frame = CGRect(x: plan.name.minX, y: plan.name.minY, width: filled, height: plan.name.height)
        snippet.frame = CGRect(x: plan.snippet.minX, y: plan.snippet.minY,
                               width: filled, height: plan.snippet.height)
    }
}

// ── Where my reaction was picked ──

/// The hand-off between the place I pick a reaction (the menu's emoji bar, a double tap) and the row
/// that later draws its pill, which is rebuilt a moment afterwards by a different path. The picker
/// notes the screen point; the row takes it once, if it is fresh and for the same emoji, and flies
/// the emoji from there (owner 2026-10-29). A double tap does not know the emoji yet: nil = any.
@MainActor enum ReactionFlight {
    static let duration: CFTimeInterval = 0.36
    private static var pending: (emoji: String?, point: CGPoint, at: CFTimeInterval)?
    /// When I last sent a reaction from this device. ⛔ The landing animation plays only within a
    /// moment of one: a pill can also turn "mine" because my saved picks LOADED late (a channel's
    /// picks arrive by listener), and that must not ripple across every post on screen.
    private static var localAt: CFTimeInterval = -10

    static func markLocal() { localAt = CACurrentMediaTime() }
    static var recentLocal: Bool { CACurrentMediaTime() - localAt < 1.5 }

    static func note(_ emoji: String?, screenPoint: CGPoint) {
        pending = (emoji, screenPoint, CACurrentMediaTime())
    }

    static func take(_ emoji: String) -> CGPoint? {
        guard let p = pending else { return nil }
        pending = nil
        guard CACurrentMediaTime() - p.at < 1.5 else { return nil }
        if let want = p.emoji, plain(want) != plain(emoji) { return nil }
        return p.point
    }

    private static func plain(_ e: String) -> String { e.replacingOccurrences(of: "\u{FE0F}", with: "") }
}

// ── A reaction capsule ──

/// ⛔ A PILL HOLDS THE EMOJI AND WHO SENT IT — owner, 2026-09-16, with the reference app's bubble.
/// Up to three faces, overlapped; past three the layout hands over a count instead and `faces` is
/// empty. See `ReactionChip`.
final class ReactionChipView: UIView {
    private let label = UILabel()
    private let ring = CAShapeLayer()
    /// Built on the first chip that actually needs them, and kept for reuse. A view per chip that is
    /// never shown is a view per chip wasted.
    private var faceViews: [RowAvatarView] = []
    private var faceCount = 0
    private var isFreeform = false
    /// Built only for a pill that holds a custom reaction.
    private var customView: CustomReactionView?
    /// What the row last said about being on screen, for a custom view made after it said so.
    var onScreenHint = true { didSet { customView?.onScreen = onScreenHint } }

    /// The custom emoji plays through once, the moment my reaction lands on it.
    func playCustomOnce(after delay: CFTimeInterval) {
        guard let customView, !customView.isHidden else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak customView] in customView?.playOnce() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.textAlignment = .center
        addSubview(label)
        ring.fillColor = UIColor.clear.cgColor
        ring.lineWidth = 1
        layer.addSublayer(ring)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// ⛔ THE PILL TAKES THE COLOUR OF THE BUBBLE IT SITS ON — the reference app's own rule, read out
    /// of their source for his 2026-09-23 report. They pick the whole palette by side first
    /// (`case .incoming` / `case .outgoing`, each pulling `reactionInactiveBackground` and
    /// `reactionActiveBackground` from that side's bubble colours) and only then ask whether I
    /// reacted.
    ///
    /// ⚠️ OURS ASKED ONLY THE SECOND QUESTION, which is the whole bug. `onMyBubble` did not exist:
    /// an un-reacted pill was `receivedFill` wherever it sat. On a received bubble that is the
    /// bubble's own fill, so the pill was invisible; on one of MY bubbles, which is the chat colour
    /// he has set, a pale grey pill sat on top of it looking like it had been pasted there. His
    /// screenshot is the second case.
    ///
    /// ⚠️ WHITE AT ALPHA ON MY OWN BUBBLE, NOT A NAMED COLOUR, because the sent bubble is whatever
    /// chat colour he picked and a fixed grey cannot sit on all of them. The text on that bubble is
    /// already white for the same reason.
    ///
    /// ⚠️ AND THE RING IS GONE. The reference marks "I reacted" with a STRONGER FILL and draws no
    /// stroke at all; ours drew a `.label` outline, which on a wallpapered chat (forced dark, so
    /// `.label` is white) is the bright hoop around the pill in his screenshot. Selected is now the
    /// heavier of the two fills on each side, which is their rule and one less thing on screen.
    func configure(_ attr: NSAttributedString, mine: Bool, onMyBubble: Bool, faces: [ReactionFace],
                   freeform: Bool = false, glass: Bool = false) {
        endRoll()
        label.attributedText = attr
        // A custom reaction: the text leaves its room, and this view draws it there.
        if attr.length > 0, let key = attr.attribute(CustomReaction.attribute, at: 0, effectiveRange: nil) as? String {
            if customView == nil {
                let v = CustomReactionView()
                v.onScreen = onScreenHint
                addSubview(v)
                customView = v
            }
            customView?.isHidden = false
            // ⛔ A FEW PASSES, THEN A STILL (perf audit 2026-11-11 M6/L7): every pill looped
            // forever at full rate while its cell was merely in the window. Now it plays three
            // times each time it comes on screen, as the reference's reaction buttons rest.
            customView?.show(key, motion: .limited(loops: 3))
        } else if let customView, !customView.isHidden {
            customView.isHidden = true
            customView.clear()
        }
        isFreeform = freeform
        PlainGlass.set(glass ? (mine ? .selected : .neutral) : nil, on: self)
        if glass {
            backgroundColor = .clear
        } else if freeform {
            // Under a picture, on the wallpaper: the time capsule's own dark glass, so it reads on
            // any background; heavier when it is mine, as on a bubble.
            backgroundColor = UIColor.black.withAlphaComponent(mine ? 0.5 : 0.35)
        } else if onMyBubble {
            backgroundColor = UIColor.white.withAlphaComponent(mine ? 0.45 : 0.22)
        } else {
            // Mine is the solid accent (owner 2026-10-29: "show a different badge colour so the
            // user feels they reacted"); 0.18 against 0.08 was too close to see.
            backgroundColor = mine ? BubblePalette.accent : BubblePalette.accent.withAlphaComponent(0.08)
        }
        ring.strokeColor = UIColor.clear.cgColor
        faceCount = faces.count
        while faceViews.count < faces.count {
            // Each new face goes UNDER the ones before it: the first reactor's face is on top, as in
            // the reference pill.
            let a = RowAvatarView()
            if let last = faceViews.last { insertSubview(a, belowSubview: last) } else { addSubview(a) }
            faceViews.append(a)
        }
        for (i, v) in faceViews.enumerated() {
            if i < faces.count {
                v.isHidden = false
                v.configure(name: faces[i].name, photoUrl: faces[i].photoUrl)
            } else {
                v.isHidden = true
            }
        }
        setNeedsLayout()
    }

    /// Where the emoji sits in the pill (its first character; the label is centred), for the flight
    /// of a reaction I just made (`MessageRowView.flyIn`).
    var emojiPoint: CGPoint {
        guard let t = label.attributedText, t.length > 0 else { return CGPoint(x: bounds.midX, y: bounds.midY) }
        let first = t.attributedSubstring(from: (t.string as NSString).rangeOfComposedCharacterSequence(at: 0))
        let full = t.size().width, w = first.size().width
        let x0 = label.frame.minX + max(0, (label.frame.width - full) / 2)
        return CGPoint(x: x0 + w / 2, y: label.frame.midY)
    }
    // ⛔ THE COUNT ROLLS, THE COLOUR FADES (owner 2026-10-30: "react badge animation like the
    // reference app"). A pill that stays but changes: its number slides out and the new one slides
    // in (up when it grows, down when it shrinks) while the emoji holds still, and its fill eases
    // to the new colour (mine / not mine) instead of snapping. Our own code on UIKit views.

    /// The text drawn before this pass, read by the row ahead of `configure`.
    var shownText: NSAttributedString? { rollTarget ?? label.attributedText }
    private var rollBox: UIView?
    /// Mid-roll the label's number is hidden; this is the text it really shows.
    private var rollTarget: NSAttributedString?

    private func endRoll() {
        rollBox?.removeFromSuperview()
        rollBox = nil
        rollTarget = nil
    }

    func animateChange(fromText old: NSAttributedString?, fromColor: UIColor?) {
        if let fromColor, let now = backgroundColor, fromColor != now {
            let a = CABasicAnimation(keyPath: "backgroundColor")
            a.fromValue = fromColor.cgColor
            a.duration = 0.25
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(a, forKey: "reaction.backgroundColor")
        }
        guard let old, let new = label.attributedText, old.string != new.string,
              let ro = Self.countRange(old), let rn = Self.countRange(new),
              (old.string as NSString).substring(to: ro.location) == (new.string as NSString).substring(to: rn.location)
        else { return }
        layoutIfNeeded()
        let up = Self.countValue(new.string, rn) >= Self.countValue(old.string, ro)
        let newRect = countRect(new, rn), oldRect = countRect(old, ro)

        let box = UIView(frame: bounds)
        box.clipsToBounds = true
        box.isUserInteractionEnabled = false
        let was = UILabel(frame: oldRect)
        was.attributedText = old.attributedSubstring(from: ro)
        let comes = UILabel(frame: newRect)
        comes.attributedText = new.attributedSubstring(from: rn)
        box.addSubview(was)
        box.addSubview(comes)
        addSubview(box)
        rollBox = box

        // The label keeps the emoji; its own number stays hidden while the copies roll.
        let held = NSMutableAttributedString(attributedString: new)
        held.addAttribute(.foregroundColor, value: UIColor.clear, range: rn)
        label.attributedText = held
        rollTarget = new

        let dy = bounds.height * 0.6 * (up ? 1 : -1)
        comes.transform = CGAffineTransform(translationX: 0, y: dy)
        comes.alpha = 0
        UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseOut, .beginFromCurrentState], animations: {
            was.transform = CGAffineTransform(translationX: 0, y: -dy)
            was.alpha = 0
            comes.transform = .identity
            comes.alpha = 1
        }, completion: { [weak self, weak box] _ in
            guard let self, let box, self.rollBox === box else { return }
            self.endRoll()
            self.label.attributedText = new
        })
    }

    /// The number at the end of a pill's text ("12", "1.2K"), nil when the pill shows faces instead.
    private static func countRange(_ t: NSAttributedString) -> NSRange? {
        let s = t.string as NSString
        var start = s.length
        while start > 0, let u = Unicode.Scalar(s.character(at: start - 1)),
              CharacterSet.decimalDigits.contains(u) || ".,KMkm".unicodeScalars.contains(u) {
            start -= 1
        }
        guard start < s.length, start > 0 else { return nil }
        return NSRange(location: start, length: s.length - start)
    }

    private static func countValue(_ s: String, _ r: NSRange) -> Double {
        let n = (s as NSString).substring(with: r).uppercased().replacingOccurrences(of: ",", with: ".")
        let k: Double = n.hasSuffix("K") ? 1_000 : n.hasSuffix("M") ? 1_000_000 : 1
        return (Double(n.trimmingCharacters(in: CharacterSet(charactersIn: "KM"))) ?? 0) * k
    }

    /// Where a text's number sits in the pill, the label being centred.
    private func countRect(_ t: NSAttributedString, _ r: NSRange) -> CGRect {
        let full = t.size().width
        let lead = t.attributedSubstring(from: NSRange(location: 0, length: r.location)).size().width
        let x0 = label.frame.minX + max(0, (label.frame.width - full) / 2)
        return CGRect(x: x0 + lead, y: label.frame.minY,
                      width: t.attributedSubstring(from: r).size().width + 1, height: label.frame.height)
    }

    /// The emoji's point size in the pill, so the flight lands at the pill's own size.
    var emojiFontSize: CGFloat {
        guard let t = label.attributedText, t.length > 0,
              let f = t.attribute(.font, at: 0, effectiveRange: nil) as? UIFont else { return 15 }
        return f.pointSize
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The emoji keeps the left of the pill and the face sits at its trailing end, which is the
        // order in his screenshot. With no face the label owns the whole pill, as it always did.
        if faceCount > 0 {
            // The small pill on a picture's edge uses the small set (see `MessageRowLayout.decorations`).
            let d = isFreeform ? BubbleMetrics.reactionFaceSmall : BubbleMetrics.reactionFace
            let trail = isFreeform ? BubbleMetrics.reactionFaceTrailSmall : BubbleMetrics.reactionFaceTrail
            let gap = isFreeform ? BubbleMetrics.reactionFaceGapSmall : BubbleMetrics.reactionFaceGap
            let lead = isFreeform ? BubbleMetrics.reactionFaceLeadSmall : BubbleMetrics.reactionFaceLead
            let overlap = isFreeform ? BubbleMetrics.reactionFaceOverlapSmall : BubbleMetrics.reactionFaceOverlap
            let stackX = bounds.width - trail - BubbleMetrics.reactionFaceStack(faceCount, small: isFreeform)
            for i in 0..<faceCount {
                faceViews[i].frame = CGRect(x: stackX + CGFloat(i) * (d - overlap),
                                            y: (bounds.height - d) / 2, width: d, height: d)
            }
            label.frame = CGRect(x: lead, y: 0,
                                 width: max(0, stackX - gap - lead),
                                 height: bounds.height)
        } else {
            label.frame = bounds
        }
        layer.cornerRadius = bounds.height / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.path = UIBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                 cornerRadius: bounds.height / 2 - 0.5).cgPath
        ring.frame = bounds
        CATransaction.commit()
        if let customView, !customView.isHidden {
            let side = CustomReaction.pillSide(emojiFontSize)
            let p = emojiPoint
            customView.frame = CGRect(x: p.x - side / 2, y: p.y - side / 2, width: side, height: side)
        }
    }
}

// ── The disappearing-message countdown ──
//
// A ring that empties as the message's time runs out, drawn beside the timestamp. Theirs uses a
// shrinking hourglass for the same job; a ring is the shape this app already speaks in (the upload
// indicator is one) and it reads at 9pt, which an hourglass's waist does not.
//
// ⚠️ IT SHOWS A PROPORTION, NOT A DURATION. A five-minute timer half spent and a one-day timer half
// spent look the same, which is what makes it legible at a glance — the exact remaining time is a
// detail for the message's info, not for a 9pt glyph on every row.
//
// ⚠️ NO TIMER OF ITS OWN, deliberately. A per-row display link in a chat full of expiring messages
// is dozens of live timers; the fraction is recomputed on the repaints the row already gets, and a
// second's lag on a countdown nobody is watching to the second is invisible.
final class ExpiryRingView: UIView {
    private let track = CAShapeLayer()
    private let fill = CAShapeLayer()

    /// 1 = the whole life left, 0 = due now.
    var fraction: CGFloat = 1 { didSet { setNeedsLayout() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        for l in [track, fill] {
            l.fillColor = UIColor.clear.cgColor
            l.lineWidth = 1.5
            l.lineCap = .round
            layer.addSublayer(l)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)   // the ring must not animate its own relayout
        let r = min(bounds.width, bounds.height) / 2 - 0.75
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        let full = UIBezierPath(arcCenter: c, radius: r, startAngle: -.pi / 2,
                                endAngle: 1.5 * .pi, clockwise: true).cgPath
        track.frame = bounds
        track.path = full
        track.strokeColor = tintColor.withAlphaComponent(0.3).cgColor
        fill.frame = bounds
        fill.path = full
        fill.strokeColor = tintColor.cgColor
        fill.strokeEnd = max(0, min(1, fraction))
        CATransaction.commit()
    }
}

// ── The selection circle ──
//
// A port of their `SelectionIndicatorView(style: .list)`, which is what the message list uses.
//
// Unselected is an EMPTY 2pt ring — no disc behind it, no shadow. Selected swaps the ring for a
// filled circle in the CHAT'S OWN COLOUR with a white tick on it. Ours used to draw a black disc at
// 30% under a white ring with a drop shadow, and fill it with one hard-coded blue on every chat.
//
// ⚠️ The two states are two views, hidden against each other, not one view repainted. That is
// theirs, and it is what makes `animated: false` genuinely instant: there is no colour to
// interpolate, only a swap.

final class SelectionCheckboxView: UIView {
    /// Their `SelectionIndicatorView.preferredSize` and `ringStrokeWidth`.
    static let preferredSize: CGFloat = 24
    private static let ringStrokeWidth: CGFloat = 2
    private static let innerRingInset: CGFloat = 1

    private let ring = CAShapeLayer()
    private let selectedDisc = UIView()
    private let tick = UIImageView(image: UIImage(systemName: "checkmark",
                                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .bold)))

    private var isSelectedState = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        ring.fillColor = UIColor.clear.cgColor
        ring.lineWidth = Self.ringStrokeWidth
        layer.addSublayer(ring)
        selectedDisc.isUserInteractionEnabled = false
        addSubview(selectedDisc)
        tick.tintColor = .white
        // ⛔ NEVER SCALED. `.scaleAspectFit` in a frame the size of the disc STRETCHES the glyph up
        // to fill it, which is why the tick looked oversized inside its circle. Theirs is explicit
        // about this — "Checkmark is self-sized and only needs to be centered properly" — and its
        // asset is simply centred in the filled circle at its own size. `.center` is the mode that
        // means that: draw the image as it is, in the middle.
        tick.contentMode = .center
        selectedDisc.addSubview(tick)
        selectedDisc.isHidden = true
        applyAppearance()
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Appearance

    /// The filled state's colour — the chat's own, handed down on the row model. Their
    /// `updateStyle(conversationStyle:)` does exactly this with `chatColorValue`.
    private var fillColor: UIColor = .systemBlue
    /// The empty ring's colour. Theirs is `tertiaryLabel`, dropping to a flat grey at 50% in LIGHT
    /// theme over a wallpaper, where a system tertiary is too faint to find.
    private var ringColor: UIColor = .tertiaryLabel

    func updateStyle(tint: UInt, onWallpaper: Bool) {
        // Same narrowing every other hex in this file uses — the models carry `UInt`, the palette
        // takes `UInt32`.
        fillColor = BubblePalette.hex(UInt32(truncatingIfNeeded: tint))
        let isLight = traitCollection.userInterfaceStyle != .dark
        ringColor = (isLight && onWallpaper) ? UIColor(white: 0x80 / 255, alpha: 0.5) : .tertiaryLabel
        applyAppearance()
    }

    /// Their `setIsSelected(_:animated:)`. The tap path passes `animated: false`, so the tick lands
    /// on the same frame as the finger — no spring, no delay, nothing to wait for.
    func setSelected(_ on: Bool, animated: Bool = false) {
        guard on != isSelectedState else { return }
        isSelectedState = on
        guard animated else { applyAppearance(); return }
        UIView.transition(with: self, duration: 0.15, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.applyAppearance()
        }
    }

    /// Re-assert the current state without animating — for a reconfigure that is not a state change.
    func refreshSelected(_ on: Bool) {
        isSelectedState = on
        applyAppearance()
    }

    private func applyAppearance() {
        selectedDisc.backgroundColor = fillColor
        selectedDisc.isHidden = !isSelectedState
        ring.strokeColor = ringColor.cgColor
        ring.isHidden = isSelectedState        // theirs: the ring is hidden by the fill, not drawn under it
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        // A CAShapeLayer's colour is a resolved CGColor and does not follow the trait environment on
        // its own, unlike a UIView's backgroundColor. Re-resolve it when the theme flips.
        if previous?.userInterfaceStyle != traitCollection.userInterfaceStyle { applyAppearance() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Their layout: the inner ring is inset 1pt from the view's bounds, and the filled circle has
        // the SAME diameter as that ring rather than filling the whole box.
        let diameter = bounds.height - Self.innerRingInset * 2
        selectedDisc.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        selectedDisc.center = CGPoint(x: bounds.midX, y: bounds.midY)
        selectedDisc.layer.cornerRadius = diameter / 2
        // Its own size, centred — not the disc's bounds. See the note on `contentMode` above.
        tick.bounds = CGRect(origin: .zero, size: tick.image?.size ?? .zero)
        tick.center = CGPoint(x: selectedDisc.bounds.midX, y: selectedDisc.bounds.midY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.frame = bounds
        ring.path = UIBezierPath(ovalIn: bounds.insetBy(dx: Self.innerRingInset + Self.ringStrokeWidth / 2,
                                                        dy: Self.innerRingInset + Self.ringStrokeWidth / 2)).cgPath
        CATransaction.commit()
    }
}

// ── A centred capsule notice ──

final class RowNoticePillView: UIView {
    private let fill = BubbleFillView()
    private let label = UILabel()
    private let rim = BubbleShapeView()
    /// `.storyCard` only (story mentions, owner 2026-10-16): the story picture as the app's story card;
    /// the ring layer is kept but unused (he asked for no ring).
    private let thumb = RowImageView(frame: .zero)
    private let ring = CAGradientLayer()
    private let ringMask = CAShapeLayer()
    private var flightKey = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(fill)
        thumb.clipsToBounds = true
        thumb.isHidden = true
        addSubview(thumb)
        ring.colors = [UIColor(red: 0x34/255, green: 0xC7/255, blue: 0x6F/255, alpha: 1).cgColor,
                       UIColor(red: 0x3D/255, green: 0xA1/255, blue: 0xFD/255, alpha: 1).cgColor]
        ring.startPoint = CGPoint(x: 0, y: 1)
        ring.endPoint = CGPoint(x: 1, y: 0)
        ringMask.fillColor = nil
        ringMask.strokeColor = UIColor.black.cgColor
        ringMask.lineWidth = 2.5
        ring.mask = ringMask
        ring.isHidden = true
        layer.addSublayer(ring)
        label.numberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.textAlignment = .center
        addSubview(label)
        addSubview(rim)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ plan: NoticePlan, dark: Bool) {
        label.attributedText = plan.attr
        label.textAlignment = plan.style == .unsupported ? .left : .center
        label.frame = plan.text
        configureStory(plan)

        let size = plan.capsule.size
        rim.frame = CGRect(origin: .zero, size: size)
        switch plan.style {
        case .pill:
            // The SAME surface an incoming bubble wears — the reference app's date header is not
            // styled to resemble a bubble, it IS one, minus the text colour. So this goes through
            // the identical `Theme.receivedSurface` decision every incoming bubble makes.
            // A multi-line notice wears one background per line (owner 2026-10-17); the fill, the
            // wallpaper slice and the rim all take the path, so every surface variant follows it.
            let path = plan.lineRows.count > 1
                ? Self.stackedLinesPath(plan.lineRows, radius: plan.lineRadius)
                : BubbleShape.capsulePath(size)
            let bubbleFill: BubbleFill
            switch Theme.receivedSurface(dark, onWallpaper: plan.onWallpaper, blur: plan.wallpaperBlur) {
            case .flat:
                // `.flat` is two colours — see the note in MessageRowModelBuilder.receivedFill.
                bubbleFill = (plan.onWallpaper && UIAccessibility.isReduceTransparencyEnabled)
                    ? .background : .received
            case .slice(let state): bubbleFill = .wallpaperSlice(state)
            case .material: bubbleFill = .material
            }
            fill.apply(plan.bare ? .clear : bubbleFill, path: path, bounds: CGRect(origin: .zero, size: size))
            fill.alpha = 1
            rim.shape.path = path.cgPath
            rim.shape.lineWidth = plan.onWallpaper ? BubbleMetrics.rimWidth : 0.5
            rim.shape.lineDashPattern = nil     // cleared: this view is reused for both styles
            rim.shape.strokeColor = plan.bare ? UIColor.clear.cgColor : plan.onWallpaper
                ? BubblePalette.rim(dark).cgColor
                : UIColor.white.withAlphaComponent(0.06).cgColor
        case .storyCard:
            // The pill's own surface (the incoming bubble's), as a rounded card.
            let path = UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 26)
            let bubbleFill: BubbleFill
            switch Theme.receivedSurface(dark, onWallpaper: plan.onWallpaper, blur: plan.wallpaperBlur) {
            case .flat:
                bubbleFill = (plan.onWallpaper && UIAccessibility.isReduceTransparencyEnabled)
                    ? .background : .received
            case .slice(let state): bubbleFill = .wallpaperSlice(state)
            case .material: bubbleFill = .material
            }
            fill.apply(bubbleFill, path: path, bounds: CGRect(origin: .zero, size: size))
            fill.alpha = 1
            rim.shape.path = path.cgPath
            rim.shape.lineWidth = plan.onWallpaper ? BubbleMetrics.rimWidth : 0.5
            rim.shape.lineDashPattern = nil
            rim.shape.strokeColor = plan.onWallpaper
                ? BubblePalette.rim(dark).cgColor
                : UIColor.white.withAlphaComponent(0.06).cgColor
        case .unsupported:
            let path = UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 14)
            fill.apply(.received, path: path, bounds: CGRect(origin: .zero, size: size))
            fill.alpha = 0.7
            rim.shape.path = path.cgPath
            rim.shape.lineWidth = 1
            rim.shape.strokeColor = UIColor.secondaryLabel.withAlphaComponent(0.25).cgColor
            rim.shape.lineDashPattern = [4, 3]
        }
    }
}

extension RowNoticePillView {
    /// The story mention card's picture, ring and flight source. Hidden on every other notice.
    fileprivate func configureStory(_ plan: NoticePlan) {
        guard plan.style == .storyCard, let img = plan.image else {
            thumb.isHidden = true; thumb.reset(); ring.isHidden = true
            setFlightKey("")
            return
        }
        // The Stories list card's shape: continuous corner 14 at 66 wide, scaled (owner 2026-10-16:
        // no circle, no ring). `ring` stays hidden.
        ring.isHidden = true
        thumb.isHidden = false
        thumb.frame = img
        thumb.configure(url: plan.storyThumbUrl, enc: nil, cid: "", cornerRadius: Self.cardCorner(img))
        thumb.layer.cornerCurve = .continuous
        setFlightKey(plan.flightKey)
    }

    /// The picture is where the story flies out of and back into (`ThreadView.openStory`), as the
    /// story reply card's thumbnail is. Circular: the radius is half the side.
    fileprivate func setFlightKey(_ key: String) {
        if key != flightKey, !flightKey.isEmpty { MediaOpenRects.releaseView(flightKey, ifItIs: thumb) }
        flightKey = key
        guard !key.isEmpty else { return }
        MediaOpenRects.captureView(key, thumb)
        if thumb.window != nil {
            MediaOpenRects.capture(key, thumb.convert(thumb.bounds, to: nil), cornerRadius: Self.cardCorner(thumb.bounds))
        }
    }

    /// `StoryListRow.corner` (14) at its 66pt width, kept in proportion.
    fileprivate static func cardCorner(_ r: CGRect) -> CGFloat { (14 * r.width / 66).rounded() }

    /// The outline of centred line rows stacked touching (owner 2026-10-17, the reference app's
    /// service message): the outer corners round outward, and where a wider line meets a narrower
    /// one the step rounds INTO the corner, so the two read as one poured shape. Walked clockwise
    /// as a polygon; `addArc(tangent1End:tangent2End:radius:)` rounds each vertex, and the turn
    /// direction alone makes a corner convex or concave.
    fileprivate static func stackedLinesPath(_ rows: [CGRect], radius r: CGFloat) -> UIBezierPath {
        guard let first = rows.first, let last = rows.last else { return UIBezierPath() }
        var pts: [(CGPoint, CGFloat)] = []
        // Down the right side.
        pts.append((CGPoint(x: first.maxX, y: first.minY), r))
        for i in 0..<(rows.count - 1) where rows[i].maxX != rows[i + 1].maxX {
            // A step can only round as far as half its own width, or the two arcs overlap.
            let s = min(r, abs(rows[i].maxX - rows[i + 1].maxX) / 2)
            pts.append((CGPoint(x: rows[i].maxX, y: rows[i].maxY), s))
            pts.append((CGPoint(x: rows[i + 1].maxX, y: rows[i].maxY), s))
        }
        pts.append((CGPoint(x: last.maxX, y: last.maxY), r))
        // Back up the left side.
        pts.append((CGPoint(x: last.minX, y: last.maxY), r))
        for i in stride(from: rows.count - 2, through: 0, by: -1) where rows[i].minX != rows[i + 1].minX {
            let s = min(r, abs(rows[i].minX - rows[i + 1].minX) / 2)
            pts.append((CGPoint(x: rows[i + 1].minX, y: rows[i].maxY), s))
            pts.append((CGPoint(x: rows[i].minX, y: rows[i].maxY), s))
        }
        pts.append((CGPoint(x: first.minX, y: first.minY), r))

        let path = CGMutablePath()
        path.move(to: CGPoint(x: first.midX, y: first.minY))
        for (i, p) in pts.enumerated() {
            let next = i + 1 < pts.count ? pts[i + 1].0 : CGPoint(x: first.midX, y: first.minY)
            path.addArc(tangent1End: p.0, tangent2End: next, radius: p.1)
        }
        path.closeSubpath()
        return UIBezierPath(cgPath: path)
    }
}

// ── The call-history bubble ──

final class CallBubbleView: UIView {
    private let fill = BubbleFillView()
    private let rim = BubbleShapeView()
    private let disc = UIView()
    private let icon = UIImageView()
    private let status = UILabel()
    private let detail = UILabel()
    private let caller = UILabel()
    private let time = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(fill)
        rim.shape.lineWidth = BubbleMetrics.rimWidth
        addSubview(rim)
        disc.isUserInteractionEnabled = false
        addSubview(disc)
        icon.contentMode = .center
        addSubview(icon)
        status.lineBreakMode = .byTruncatingTail
        detail.lineBreakMode = .byTruncatingTail
        addSubview(status)
        addSubview(detail)
        caller.lineBreakMode = .byTruncatingTail
        time.textColor = BubblePalette.receivedMeta
        addSubview(caller)
        addSubview(time)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ plan: CallPlan, row: CallRow, dark: Bool) {
        caller.isHidden = plan.headerName == nil
        time.isHidden = plan.headerTime == nil
        if let name = plan.headerName, let stamp = plan.headerTime {
            caller.text = row.callerName
            caller.font = BubbleMetrics.senderNameFont
            caller.textColor = BubblePalette.senderColor(row.callerKey)
            caller.frame = name.offsetBy(dx: -plan.bubble.minX, dy: -plan.bubble.minY)
            time.text = row.headerTime
            time.font = BubbleMetrics.metaFont
            time.frame = stamp.offsetBy(dx: -plan.bubble.minX, dy: -plan.bubble.minY)
        }
        let size = plan.bubble.size
        // ⛔ APPLE'S CONTINUOUS CORNER — owner, 2026-09-16: "message bubble corners, call bubble
        // corners, voice message bubble corners ... use apple rounded corners looks smooth". See
        // `BubbleShape.path` for the extent cap that makes this mode safe to use at last.
        let path = BubbleShape.path(size, .uniform(16), continuous: true)
        fill.apply(plan.fill, path: path, bounds: CGRect(origin: .zero, size: size))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rim.frame = CGRect(origin: .zero, size: size)
        rim.shape.path = path.cgPath
        rim.shape.strokeColor = plan.rim
            ? (plan.plain ? PlainMetrics.cardStroke.resolvedColor(with: traitCollection)
                          : BubblePalette.rim(dark, over: plan.fill)).cgColor : UIColor.clear.cgColor
        CATransaction.commit()
        bringSubviewToFront(rim)

        disc.frame = plan.disc
        disc.layer.cornerRadius = plan.disc.height / 2
        disc.backgroundColor = plan.plain ? .clear : plan.discColor
        PlainGlass.set(plan.plain ? .neutral : nil, on: disc)
        icon.frame = plan.disc
        icon.image = UIImage(systemName: plan.symbol,
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        icon.tintColor = plan.iconColor
        status.attributedText = plan.statusAttr
        status.frame = plan.status
        detail.attributedText = plan.detailAttr
        detail.frame = plan.detail
    }
}

// ── The whole row ──

final class MessageRowView: UIView {
    /// The bubble's own box. The list controller lifts THIS for the long-press menu, hit-tests it
    /// for the double tap, and translates it for the reply swipe — so its frame has to be the
    /// bubble's real frame, not the row's.
    let bubbleBox = UIView()
    /// A styled bubble's decorations (owner 2026-11-06), reused across rows.
    private var decorViews: [UIImageView] = []
    /// A picture style's stretchable picture (owner 2026-11-07), under everything in the box, and
    /// which picture it is waiting for or showing (a reused row must not take a late decode).
    private let pictureView = UIImageView()
    private var pictureKey: String?

    private let fill = BubbleFillView()
    private let rim = BubbleShapeView()
    private let highlight = BubbleShapeView()
    private var bubbleDark = false   // the bubble's last palette, for the jump flash's tint
    /// The sticker or big emoji a jump flash is pulsing right now (`pulseBareJump`), so a recycled
    /// row can stop it.
    private weak var jumpPulsed: UIView?
    private static let jumpPulseKey = "jumpPulse"
    private let bodyLabel = UILabel()
    /// Custom emoji in the words, moving over the label (owner 2026-11-28, `CustomEmojiGlyphs`).
    private let emojiGlyphs = CustomEmojiGlyphs()
    private let metaLabel = UILabel()
    /// Invisible Ink's dust over the words (owner 2026-11-29); made on the first ink row.
    private var inkView: InkCoverView?

    private var mediaView: MediaBubbleView?

    /// While the picture is lifted into the viewer, the bubble shows nothing where it was: the
    /// fill and the rim get a hole the picture's size (owner 2026-10-29, "hide that empty
    /// background"). The caption under it keeps its bubble.
    private func setMediaLifted(_ lifted: Bool) {
        guard lifted, let mv = mediaView, !mv.isHidden else {
            fill.layer.mask = nil; rim.layer.mask = nil
            return
        }
        func holed(_ v: UIView) -> CALayer {
            let m = CAShapeLayer()
            let p = UIBezierPath(rect: v.bounds)
            p.append(UIBezierPath(rect: mv.convert(mv.bounds, to: v)))
            m.path = p.cgPath
            m.fillRule = .evenOdd
            return m
        }
        fill.layer.mask = holed(fill)
        rim.layer.mask = holed(rim)
    }
    /// The animated sticker this row shows, for the long-press lift (owner 2026-10-21).
    var stickerView: RowStickerView? { (mediaView?.isHidden ?? true) ? nil : mediaView?.stickerView }
    /// What this row draws over the bubble from outside it (sender name, mark, role chip, forwarded
    /// line), for the long-press lift: a snapshot of the bubble alone leaves a gap where the name
    /// was (owner 2026-10-23).
    var liftOverlays: [UIView] {
        [senderLabel, verifiedView, roleChipView, forwardedLabel, forwardedIcon, forwardFromView]
            .compactMap { $0 }.filter { !$0.isHidden && $0.alpha > 0.01 }
    }
    /// Diagnostics only (ROWGEO#, owner 2026-10-23 overlap report): every drawn part that sits
    /// more than a point off the rect its plan gave it, as "part=dx,dy" in points, plus the view's
    /// height against the plan's and a role chip shown that the plan does not have. Nil when the
    /// row is drawn exactly as planned. Measured through `convert`, so a stranded transform counts.
    func planDrift() -> String? {
        guard let p = plan else { return nil }
        var parts: [String] = []
        func check(_ name: String, _ v: UIView?, _ want: CGRect?) {
            guard let v, !v.isHidden, let want else { return }
            let have = v.convert(v.bounds, to: self)
            let dx = have.minX - want.minX, dy = have.minY - want.minY
            if abs(dx) > 1 || abs(dy) > 1 { parts.append("\(name)=\(Int(dx)),\(Int(dy))") }
        }
        if abs(bounds.height - p.height) > 0.5 { parts.append("viewH=\(Int(bounds.height))/\(Int(p.height))") }
        check("div", dividerLabel, p.divider?.label)
        if case .bubble(let b) = p.body {
            check("box", bubbleBox, b.bubble)
            check("name", senderLabel, b.senderName)
            check("role", roleChipView, b.roleChip)
            if avatarLift < 0.5 { check("face", avatarView, b.avatar) }   // a pinned photo is lifted on purpose
            if let c = roleChipView, !c.isHidden, b.roleChip == nil { parts.append("role=unplanned") }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// What a reply swipe moves with the bubble: the overlays above plus the sender's photo
    /// (owner 2026-10-23: the bubble slid over a photo that stayed put). A story reply's caption,
    /// bar and card ride too (owner 2026-10-27: only the text bubble moved, the card stayed put).
    var swipeRiders: [UIView] {
        liftOverlays + [avatarView, storyReplyView, plainReplyView].compactMap { $0 }.filter { !$0.isHidden }
    }
    private var albumView: AlbumBubbleView?
    private var fileView: FileBubbleView?
    private var musicView: MusicBubbleView?
    private var locationView: LocationBubbleView?
    private var contactView: ContactBubbleView?
    private var articleView: ArticleCardView?
    /// A quoted sentence's white box in a chat (owner 2026-12-01, SPEC 11.7).
    private var articleBoxView: ArticleQuoteBoxView?
    /// The Forwarded tag's arrow is F1's bigger one (a forwarded article, 2026-12-01).
    private var forwardedIconIsArticle = false
    private var pollView: PollBubbleView?
    private var linkView: LinkPreviewBubbleView?
    private var storyReplyView: StoryReplyCardView?
    private var voiceView: VoiceBubbleView?
    private var pillView: PillBubbleView?
    private var sendingSpinner: UIImageView?
    private var quoteView: BubbleQuoteView?
    /// The reply line over a plain message (2026-12-25).
    private var plainReplyView: PlainReplyLineView?
    private var avatarView: RowAvatarView?
    private var senderLabel: UILabel?
    private var verifiedView: UIImageView?
    private var roleChipView: UIView?          // owner 2026-10-18 Role chip after the sender's name
    private var forwardedLabel: UILabel?
    private var forwardedIcon: UIImageView?
    /// The two-line "Forwarded from <group or channel>" block (owner 2026-11-10).
    private var forwardFromView: ForwardFromView?
    private var tombstoneIcon: UIImageView?
    private var failBadge: UIButton?
    /// A channel post's share button (`applyShareButton`) and where it is.
    private var shareButton: UIView?
    private var shareRect: CGRect?
    /// A channel post's "N Quotes" bar (`applyQuoteBar`), inside the bubble.
    private var quoteBarView: QuoteBarView?
    /// The failed badge's menu items, asked for when it is tapped. Set by the cell.
    var failMenuItems: (() -> [UIMenuElement])?
    private var reactionViews: [ReactionChipView] = []
    /// Where the date header and the unread divider live, so the selection slide leaves them still.
    /// A sibling of this view, set by the cell.
    weak var fixedHost: UIView?
    private var headerPill: RowNoticePillView?
    private var dividerLeft: UIImageView?
    private var dividerRight: UIImageView?
    private var dividerLabel: UILabel?
    private var noticeView: RowNoticePillView?
    private var noticeButtonViews: [RowNoticePillView] = []
    private var callView: CallBubbleView?
    private var checkbox: SelectionCheckboxView?
    /// The disappearing-message icon, drawn over the footer. See `setExpiryTimer`.
    private var expiryRing: UIImageView?

    private(set) var plan: RowPlan?
    private(set) var model: MessageRowModel?
    private var cid: String = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        // ⚠️ The bubble box does NOT clip. Reaction capsules are its subviews so they ride the reply
        // swipe with it, and they deliberately hang off its bottom corner.
        bubbleBox.clipsToBounds = false
        pictureView.isUserInteractionEnabled = false
        pictureView.isHidden = true
        bubbleBox.addSubview(pictureView)
        bubbleBox.addSubview(fill)
        bodyLabel.numberOfLines = 0
        // ⚠️ A UILabel defaults to `.byTruncatingTail`, and that is not just a truncation setting —
        // it changes how the text WRAPS. Measuring with `boundingRect` (word wrapping) and drawing
        // with the default would put the two passes back into disagreement, which is exactly what
        // this whole directory exists to prevent.
        bodyLabel.lineBreakMode = .byWordWrapping
        // ⛔ NO LINE-BREAK STRATEGY — found 2026-09-26 checking the timestamp fix. A UILabel's
        // default `.standard` includes `.pushOut`: it moves a word down so a paragraph never ends
        // on one lone word. `boundingRect` and the layout manager that measure this text do not,
        // so the drawn last line could be WIDER than the measured one and the time, placed in the
        // room the measurement promised, landed on the words. Same wrapping in both passes.
        bodyLabel.lineBreakStrategy = []
        bubbleBox.addSubview(bodyLabel)
        // ⛔ NEVER TRUNCATE THE FOOTER — owner, 2026-08-26: his bubbles read "2:44 PM…" with the
        // ticks replaced by an ellipsis. A UILabel defaults to `.byTruncatingTail`, and the meta's
        // frame is its own measured width, so a fraction of a point of disagreement between
        // `boundingRect` and the label's own typesetting is enough to eat the tick. The footer is
        // one short line that is always given exactly the room it asked for; clipping is the honest
        // failure mode here, and in practice it never has to.
        metaLabel.lineBreakMode = .byClipping
        bubbleBox.addSubview(metaLabel)
        // The rim and the jump-to flash are `.overlay`s in the design: above the content, added
        // last so subview order puts them there.
        rim.shape.lineWidth = BubbleMetrics.rimWidth
        bubbleBox.addSubview(rim)
        bubbleBox.addSubview(highlight)
        addSubview(bubbleBox)

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: MessageRowView, _) in
            // `apply` resolves dynamic colours to static CGColors and attributed runs, so without
            // this every visible row stayed in the old palette after a light↔dark flip until it
            // recycled — a chat drawn in two palettes at once.
            if let m = self.model, let p = self.plan { self.apply(m, plan: p, cid: self.cid) }
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Apply

    func apply(_ m: MessageRowModel, plan p: RowPlan, cid: String) {
        fill.layer.mask = nil; rim.layer.mask = nil   // a reused row is never left holed
        shareButton?.isHidden = true; shareRect = nil  // the bubble path puts it back (`applyShareButton`)
        quoteBarView?.isHidden = true                   // and `applyQuoteBar` this one (a reused row)
        // A reaction arriving on, or leaving, the message this view is ALREADY showing. Never on a
        // recycled cell (a different id): that would be motion out of nowhere mid-scroll.
        let oldKeys = Self.reactionKeys(model), newKeys = Self.reactionKeys(m)
        var before: ReactionBefore?
        // Owner audit 2026-10-06 chat #38: a growth belongs to the pass that made it. When the list
        // skipped its read (a moving list, or the main apply path), the old number waited here and
        // a later, unrelated height change on this cell handed it out, sliding the whole screen.
        pendingGrowth = 0
        // owner 2026-10-25: any change to the pills, not only a new or gone emoji. A count or a face
        // arriving can resize a pill and the bubble with it, and that used to snap to the new size.
        if model?.id == m.id, let oldKeys, let newKeys, Self.reactionChips(model) != Self.reactionChips(m),
           !UIAccessibility.isReduceMotionEnabled, case .bubble(let ob)? = plan?.body {
            before = captureBefore(ob, oldKeys: oldKeys, newKeys: newKeys)
        }
        // ⛔ AN EDIT MOVES LIKE A REACTION (owner 2026-11-15: a caption added or removed, or words
        // changed, popped in and the bubble jumped to its new size). The same message with other
        // words or caption takes the reaction path: the bubble eases to its new size on the 0.4 s
        // list curve, the rows it pushed slide with it, and the words cross-fade (the reference app
        // fades its text in and out over 0.2 to 0.25 s). Only on the row already showing this id,
        // never a recycled cell, so a first load or a row scrolling in never animates.
        if model?.id == m.id, !UIAccessibility.isReduceMotionEnabled,
           case .bubble(let orow)? = model?.content, case .bubble(let nrow) = m.content,
           case .bubble(let ob)? = plan?.body,
           !Self.pictureBecameTombstone(orow.body, nrow.body),
           let ow = Self.editableWords(orow.body), let nw = Self.editableWords(nrow.body), ow != nw {
            if before == nil {
                let keys = Self.reactionKeys(m) ?? []
                before = captureBefore(ob, oldKeys: keys, newKeys: keys)
            }
            before?.words = captureWords()
        }
        // ⛔ A LINK CARD ATTACHING LATER MOVES LIKE AN EDIT (owner 2026-11-21, animation pass). The
        // other side's text lands first and its card in a second write; the words do not change, so
        // the edit path above stays quiet and the bubble jumped taller with the card already in it.
        // The same message gaining its card takes the reaction path (the bubble eases to its new
        // size, the rows it pushed slide with it) and the card fades in (`defer` below).
        var cardArriving = false
        if model?.id == m.id, !UIAccessibility.isReduceMotionEnabled,
           case .bubble(let orow)? = model?.content, case .bubble(let nrow) = m.content,
           case .text(let ot) = orow.body, case .text(let nt) = nrow.body,
           ot.linkPreview == nil, nt.linkPreview != nil,
           case .bubble(let ob)? = plan?.body {
            cardArriving = true
            if before == nil {
                let keys = Self.reactionKeys(m) ?? []
                before = captureBefore(ob, oldKeys: keys, newKeys: keys)
            }
        }
        // A message deleted for everyone turns into the tombstone through the edit path (its words
        // change); the slashed circle is new there and fades in with the new words.
        let tombIconWasShown = !(tombstoneIcon?.isHidden ?? true)
        // ⛔ A FAILED SEND STEPS ASIDE, IT DOES NOT JUMP (owner 2026-11-21, animation pass). The red
        // (!) takes a lane off the column, so my bubble moves left by one badge; a resend that lands
        // gives the lane back. The same message flipping its badge takes the reaction path (the
        // bubble glides on the 0.4 s list curve) and the badge grows in, or fades out from a copy.
        var failBadgeArriving = false
        var failBadgeLeaving: (snap: UIView, frame: CGRect)?
        if model?.id == m.id, !UIAccessibility.isReduceMotionEnabled,
           case .bubble(let orow)? = model?.content, case .bubble(let nrow) = m.content,
           orow.showsFailedBadge != nrow.showsFailedBadge,
           case .bubble(let ob)? = plan?.body {
            if before == nil {
                let keys = Self.reactionKeys(m) ?? []
                before = captureBefore(ob, oldKeys: keys, newKeys: keys)
            }
            failBadgeArriving = nrow.showsFailedBadge
            if !nrow.showsFailedBadge, let fb = failBadge, !fb.isHidden,
               let snap = fb.snapshotView(afterScreenUpdates: false) {
                failBadgeLeaving = (snap, fb.frame)
            }
        }
        // ⛔ A DATE CHIP OR THE UNREAD DIVIDER COMING OR GOING ON A ROW ALREADY SHOWN (owner
        // 2026-11-21, animation pass): the only message of a day deleted gives the next row its
        // chip, and a divider placed once the server answered lands on a row already on screen. The
        // row changes height by the chip, so it takes the reaction path (the bubble eases, the rows
        // it pushed slide) and the chip fades in, or fades out from a copy where it was drawn.
        var dateChipArriving = false, dividerArriving = false
        var chromeLeaving: [(snap: UIView, host: UIView, frame: CGRect)] = []
        if model?.id == m.id, !UIAccessibility.isReduceMotionEnabled, let op = plan,
           case .bubble(let ob) = op.body, case .bubble = p.body,
           (op.dateHeader == nil) != (p.dateHeader == nil) || (op.divider == nil) != (p.divider == nil) {
            if before == nil {
                let keys = Self.reactionKeys(m) ?? []
                before = captureBefore(ob, oldKeys: keys, newKeys: keys)
            }
            func leave(_ v: UIView?) {
                guard let v, !v.isHidden, let host = v.superview,
                      let snap = v.snapshotView(afterScreenUpdates: false) else { return }
                chromeLeaving.append((snap, host, v.frame))
            }
            if op.dateHeader != nil, p.dateHeader == nil { leave(headerPill) }
            if op.divider != nil, p.divider == nil { ([dividerLeft, dividerRight, dividerLabel] as [UIView?]).forEach { leave($0) } }
            dateChipArriving = op.dateHeader == nil && p.dateHeader != nil
            dividerArriving = op.divider == nil && p.divider != nil
        }
        let oldRowHeight = plan?.height ?? p.height
        // ⛔ A PLAYLIST OPENING OR FOLDING MOVES LIKE A REACTION (owner 2026-11-21: the chevron made
        // the bubble snap to its new height and the posts above jump). The same message with its
        // track list opened or closed takes the same path: the bubble eases to its new size on the
        // list's 0.4 s curve, the rows it pushed slide with it (`takeReactionGrowth`), and the music
        // view fades its track rows in or out (`MusicBubbleView.configure`). Never a recycled cell.
        if before == nil, model?.id == m.id, !UIAccessibility.isReduceMotionEnabled,
           case .bubble(let orow)? = model?.content, case .bubble(let nrow) = m.content,
           case .file(let of) = orow.body, case .file(let nf) = nrow.body,
           let om = of.music, let nm = nf.music, om.expanded != nm.expanded,
           case .bubble(let ob)? = plan?.body {
            let keys = Self.reactionKeys(m) ?? []
            before = captureBefore(ob, oldKeys: keys, newKeys: keys)
        }
        // ⛔ THE CORNER EASES WHEN THE RUN CHANGES (owner 2026-10-26: "the corner comes like a pop").
        // A new message below mine turns this bubble's big bottom corner into the run's small one;
        // the same message at the same size with only its corners changed morphs over a quarter
        // second instead of snapping. A reaction growth has its own animation and wins.
        var cornerFrom: (fill: UIBezierPath, rim: CGPath?)?
        if before == nil, model?.id == m.id, !UIAccessibility.isReduceMotionEnabled,
           case .bubble(let ob)? = plan?.body, case .bubble(let nb) = p.body,
           !ob.isCapsule, !nb.isCapsule, ob.bubble.size == nb.bubble.size, ob.radii != nb.radii {
            cornerFrom = (fill.shownPath, rim.shape.path)
        }
        model = m
        plan = p
        self.cid = cid
        let dark = traitCollection.userInterfaceStyle == .dark
        defer {
            if let before, case .bubble(let nb) = p.body { animateReactionChange(from: before, to: nb) }
            if before != nil {
                func fadeIn(_ v: UIView?) {
                    guard let v, !v.isHidden else { return }
                    let a = CABasicAnimation(keyPath: "opacity")
                    a.fromValue = 0
                    a.duration = 0.25
                    a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    v.layer.add(a, forKey: "reaction.arrive.opacity")
                }
                if cardArriving { fadeIn(linkView) }
                if before?.words != nil, !tombIconWasShown { fadeIn(tombstoneIcon) }
            }
            if failBadgeArriving, let fb = failBadge, !fb.isHidden {
                let grow = CABasicAnimation(keyPath: "transform.scale")
                grow.fromValue = 0.5
                grow.duration = 0.25
                grow.timingFunction = CAMediaTimingFunction(name: .easeOut)
                fb.layer.add(grow, forKey: "reaction.fail.scale")
                let a = CABasicAnimation(keyPath: "opacity")
                a.fromValue = 0
                a.duration = 0.2
                a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                fb.layer.add(a, forKey: "reaction.fail.opacity")
            }
            if let leaving = failBadgeLeaving {
                let snap = leaving.snap
                snap.frame = leaving.frame
                addSubview(snap)
                leavingSnaps.append(snap)
                UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseInOut]) {
                    snap.transform = CGAffineTransform(scaleX: 0.5, y: 0.5)
                    snap.alpha = 0
                } completion: { [weak self] _ in
                    snap.removeFromSuperview()
                    self?.leavingSnaps.removeAll { $0 === snap }
                }
            }
            // The date chip / unread divider (see above). They live on `fixedHost`, outside this
            // view's layers, so `prepareForReuse` drops their fade by its key.
            if before != nil {
                var arriving: [UIView?] = []
                if dateChipArriving { arriving.append(headerPill) }
                if dividerArriving { arriving.append(contentsOf: [dividerLeft, dividerRight, dividerLabel]) }
                for case let v? in arriving where !v.isHidden {
                    let a = CABasicAnimation(keyPath: "opacity")
                    a.fromValue = 0
                    a.duration = 0.25
                    a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    v.layer.add(a, forKey: Self.chromeFadeKey)
                }
                // A row that kept its bottom still moved its top by the change in height.
                let dy = growsFromBottom ? p.height - oldRowHeight : 0
                for leaving in chromeLeaving {
                    let snap = leaving.snap
                    snap.frame = leaving.frame.offsetBy(dx: 0, dy: dy)
                    snap.isUserInteractionEnabled = false
                    leaving.host.addSubview(snap)
                    leavingSnaps.append(snap)
                    UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseInOut]) {
                        snap.alpha = 0
                    } completion: { [weak self] _ in
                        snap.removeFromSuperview()
                        self?.leavingSnaps.removeAll { $0 === snap }
                    }
                }
            }
            if let cornerFrom, case .bubble(let nb) = p.body { animateCorners(from: cornerFrom, size: nb.bubble.size) }
            // Owner audit 2026-10-06 chat #39: the direction is for this pass only. Left set, it was
            // read by a later pass the list had not decided it for. Back to the fixed-top default.
            growsFromBottom = false
        }

        applyHeader(p, dark: dark)
        applyDivider(p)
        applyCheckbox(m, p)
        seatSelectionShift(p.selectionShift)

        switch p.body {
        case .bubble(let b):
            bubbleBox.isHidden = false
            noticeView?.isHidden = true
            callView?.isHidden = true
            applyNoticeButtons(nil, dark: dark)
            applyBubble(b, model: m, dark: dark, cid: cid)
        case .notice(let n):
            bubbleBox.isHidden = true
            callView?.isHidden = true
            hideBubbleChrome()
            let v = noticeView ?? {
                let v = RowNoticePillView(); addSubview(v); noticeView = v; return v
            }()
            v.isHidden = false
            v.configure(n, dark: dark)
            v.frame = n.capsule
            applyNoticeButtons(n, dark: dark)
        case .call(let c):
            bubbleBox.isHidden = true
            noticeView?.isHidden = true
            applyNoticeButtons(nil, dark: dark)
            hideBubbleChrome()
            let v = callView ?? {
                let v = CallBubbleView(); addSubview(v); callView = v; return v
            }()
            v.isHidden = false
            v.frame = c.bubble
            if case .call(let row) = m.content { v.configure(c, row: row, dark: dark) }
            // The caller's face in a group (2026-10-20), after hideBubbleChrome hid it.
            if let rect = c.avatar, case .call(let row) = m.content, let name = row.callerName {
                let a = avatarView ?? {
                    let a = RowAvatarView(); addSubview(a); avatarView = a; return a
                }()
                a.isHidden = false
                a.frame = rect
                a.configure(name: name, photoUrl: row.callerPhoto)
            }
        }
    }

    /// ⛔ HIDE THE CHROME THAT LIVES ON THE ROW, NOT IN THE BUBBLE.
    ///
    /// Hiding `bubbleBox` takes everything INSIDE it with it — the picture, the quote, the poll —
    /// but the sender name, the avatar, the Forwarded tag, the retry line, the verified mark and
    /// the story-reply card are the bubble's siblings, because they sit outside its box by design.
    /// A notice or a call row never touches them, so a cell recycled from a group bubble onto a
    /// system notice kept somebody's name and face floating over it.
    /// ⛔ INVISIBLE INK (owner 2026-11-29): a text bubble sent with it wears dust over its words,
    /// which hides them through the label's mask until rubbed (`InkCoverView`).
    private func applyInk(_ b: BubblePlan, model m: MessageRowModel) {
        guard case .bubble(let row) = m.content, row.ink, b.text.width > 1, b.text.height > 1 else {
            clearInk()
            return
        }
        let v = inkView ?? {
            let v = InkCoverView()
            inkView = v
            return v
        }()
        if v.superview !== bubbleBox { bubbleBox.addSubview(v) }
        bubbleBox.insertSubview(v, aboveSubview: bodyLabel)
        let area = b.text.insetBy(dx: -6, dy: -4).intersection(CGRect(origin: .zero, size: b.bubble.size))
        v.isHidden = false
        v.show(id: m.id, frame: area, color: b.textColor, onScreen: mediaOnScreen)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        v.textMask.frame = area.offsetBy(dx: -b.text.minX, dy: -b.text.minY)
        CATransaction.commit()
        if bodyLabel.layer.mask !== v.textMask { bodyLabel.layer.mask = v.textMask }
    }

    private func clearInk() {
        guard let v = inkView else { return }
        if bodyLabel.layer.mask === v.textMask { bodyLabel.layer.mask = nil }
        if !v.isHidden { v.hide() }
    }

    private func hideBubbleChrome() {
        clearInk()
        emojiGlyphs.reset()   // the bubble is hidden: its moving custom emoji stop (owner 2026-11-28)
        avatarView?.isHidden = true
        senderLabel?.isHidden = true
        verifiedView?.isHidden = true
        roleChipView?.isHidden = true
        forwardedLabel?.isHidden = true
        forwardedIcon?.isHidden = true
        forwardFromView?.isHidden = true
        failBadge?.isHidden = true
        storyReplyView?.isHidden = true
        plainReplyView?.isHidden = true
    }

    private func applyHeader(_ p: RowPlan, dark: Bool) {
        guard let h = p.dateHeader else { headerPill?.isHidden = true; return }
        let v = headerPill ?? {
            let v = RowNoticePillView(); (fixedHost ?? self).addSubview(v); headerPill = v; return v
        }()
        v.isHidden = false
        v.configure(h, dark: dark)
        v.frame = h.capsule
    }

    private func applyDivider(_ p: RowPlan) {
        guard let d = p.divider else {
            dividerLeft?.isHidden = true; dividerRight?.isHidden = true; dividerLabel?.isHidden = true
            return
        }
        if dividerLeft == nil {
            let l = UIImageView(), r = UIImageView(), lab = UILabel()
            l.tintColor = .secondaryLabel
            r.tintColor = .secondaryLabel
            lab.textAlignment = .center
            let host = fixedHost ?? self
            host.addSubview(l); host.addSubview(r); host.addSubview(lab)
            dividerLeft = l; dividerRight = r; dividerLabel = lab
        }
        let line = d.chevrons ? UIColor.clear : BubblePalette.accent.withAlphaComponent(0.3)
        dividerLeft?.isHidden = false; dividerRight?.isHidden = false; dividerLabel?.isHidden = false
        dividerLeft?.backgroundColor = line
        dividerRight?.backgroundColor = line
        dividerLeft?.frame = d.leftLine
        dividerRight?.frame = d.rightLine
        dividerLabel?.attributedText = d.attr
        dividerLabel?.frame = d.label
        dividerLeft?.image = d.chevrons ? UnreadTrail.left : nil
        dividerRight?.image = d.chevrons ? UnreadTrail.right : nil
    }

    private func applyCheckbox(_ m: MessageRowModel, _ p: RowPlan) {
        guard let rect = p.checkbox else {
            // ⛔ THE CIRCLE IS TAKEN OUT OF THE CELL, NOT FADED. This is the fix for the stranded
            // checkbox, and it is theirs: their message component only puts the selection view into
            // the stack while `isShowingSelectionUI || wasShowingSelectionUI`, so the pass after the
            // slide-out simply builds a cell that has no such view in it.
            //
            // What this replaced set `alpha = 0`, left the view in the hierarchy, and said in a
            // comment that `prepareForReuse` was what actually put it away. That made the whole exit
            // depend on one reconfigure reaching one cell at one moment — and any cell that missed
            // it (a land held back by the gate, a row the signature diff skipped, an exit that
            // arrived in the same turn as a delete) kept a fully drawn circle until it was recycled.
            // There is nothing left to strand now.
            //
            // A circle still sliding out is left to finish: the pass after the slide runs on its own
            // 0.2 s timer and could land first, which took the circle off a frame or two early.
            // The slide's completion takes it out.
            if checkbox?.layer.animation(forKey: "remove") != nil { return }
            checkbox?.layer.removeAllAnimations()
            checkbox?.removeFromSuperview()
            checkbox = nil
            return
        }
        let isNew = checkbox == nil
        let v = checkbox ?? {
            let v = SelectionCheckboxView(); addSubview(v); checkbox = v; return v
        }()
        v.isHidden = false
        // Bounds and center, for the same reason the bubble box uses them: a translation may be
        // riding on this view from the slide, and a view's `frame` is undefined under a transform.
        let seat = {
            v.bounds = CGRect(origin: .zero, size: rect.size)
            v.center = CGPoint(x: rect.midX, y: rect.midY)
        }
        // ⚠️ A CIRCLE BEING BORN INSIDE THE ENTRY ANIMATION MUST NOT INTERPOLATE ITS WAY THERE. This
        // method is called from inside the cell's `UIView.animate` block, and a view created in that
        // block starts life at the origin — so writing its centre there would fly it in diagonally
        // from the row's top-left corner. It is seated at its final place with no animation, and the
        // slide is added afterwards as a layer animation, which is theirs.
        if isNew { UIView.performWithoutAnimation(seat) } else { seat() }
        v.updateStyle(tint: m.selectionTint, onWallpaper: m.onWallpaper)
        // On the way out the selection is already empty; the circle leaves as it was, tick and all.
        if m.selecting { v.refreshSelected(m.selected) }
        v.alpha = 1
    }

    func pinPlainCheck(visibleTop: CGFloat) {
        guard let p = plan, let rect = p.checkbox, let box = checkbox,
              model?.plain == true, model?.selecting == true else { return }
        let size: CGFloat
        switch p.body {
        case .bubble: size = runSender == nil ? BubbleMetrics.avatarSize : PlainMetrics.avatarSize
        case .call(let call): size = call.avatar?.height ?? BubbleMetrics.avatarSize
        case .notice: return
        }
        let top = MessageRowLayout.pinnedCheckTop(rect.minY, visibleTop: visibleTop, height: p.height,
                                                  avatarSize: size)
        if abs(box.frame.minY - top) > 0.25 {
            UIView.performWithoutAnimation { box.center.y = top + rect.height / 2 }
        }
    }

    /// How far the row's picture sits to the right at this moment, mid-slide included. Read before
    /// `apply` so a slide starts from what is on screen, and an X during the way in turns round
    /// without a jump.
    var shownSelectionShift: CGFloat {
        let live = layer.presentation()?.value(forKeyPath: "sublayerTransform.translation.x") as? CGFloat
        return live ?? layer.sublayerTransform.m41
    }

    /// Puts the row at its slide with no motion. Every subview rides this one transform, so the
    /// bubble, its text, the sender's photo and the circle cannot drift apart.
    private func seatSelectionShift(_ shift: CGFloat) {
        guard layer.sublayerTransform.m41 != shift else { return }
        layer.removeAnimation(forKey: "selection.shift")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.sublayerTransform = CATransform3DMakeTranslation(shift, 0, 0)
        CATransaction.commit()
    }

    /// The slide, on top of a row already seated at its end: the reference's numbers, 0.2 s ease-out
    /// on the sublayer transform. Nothing is laid out while it runs.
    func animateSelectionShift(from: CGFloat, to: CGFloat) {
        guard from != to else { return }
        let a = CABasicAnimation(keyPath: "sublayerTransform.translation.x")
        a.fromValue = from
        a.toValue = to
        a.duration = MessageRowLayout.selectionAnimationDuration
        a.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(a, forKey: "selection.shift")
    }

    /// The circle's way in and out, on top of a layout that is already final. It fades over the same
    /// 0.2 s. A leading row's circle needs no move of its own: it rides the row's slide. A trailing
    /// row does not move, so its circle slides the same distance by itself.
    ///
    /// Leaving fills forwards, so the circle stays gone when the animation ends instead of snapping
    /// back for one frame, and the slide's completion takes the view out.
    func animateSelectionSlide(entering: Bool) {
        guard let box = checkbox else { return }
        let duration = MessageRowLayout.selectionAnimationDuration
        let curve = CAMediaTimingFunction(name: .easeOut)
        let shown = box.layer.animation(forKey: "remove") != nil
            ? CGFloat(box.layer.presentation()?.opacity ?? 0) : (entering ? 0 : 1)
        box.layer.removeAnimation(forKey: "remove")
        box.layer.removeAnimation(forKey: "remove.slide")
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.duration = duration
        fade.timingFunction = curve
        fade.fromValue = shown
        fade.toValue = entering ? 1 : 0
        // A trailing row is the one whose circle sits at its real place, not one slide to the left.
        var slide: CABasicAnimation?
        if box.center.x > 0 {
            let s = CABasicAnimation(keyPath: "transform.translation.x")
            s.duration = duration
            s.timingFunction = curve
            let travel = MessageRowLayout.selectionShift + (model?.plain == true ? 6 : 0)
            s.fromValue = entering ? -travel : 0
            s.toValue = entering ? 0 : -travel
            slide = s
        }
        if entering {
            box.layer.add(fade, forKey: "insert")
            if let slide { box.layer.add(slide, forKey: "insert.slide") }
        } else {
            fade.fillMode = .forwards
            fade.isRemovedOnCompletion = false
            slide?.fillMode = .forwards
            slide?.isRemovedOnCompletion = false
            // ⛔ THE CIRCLE TAKES ITSELF AWAY WHEN IT HAS GONE — owner, 2026-09-27, a screenshot of
            // six empty circles left after X. Core Animation drops a forwards fill whenever the layer
            // leaves its window (a pre-rendered cell, the app going to the background), so the fill
            // alone cannot hide it. The animation's own completion removes it, unless the row has
            // gone back into selection.
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self, weak box] in
                guard let self, let box, self.checkbox === box, self.model?.selecting != true else { return }
                box.layer.removeAllAnimations()
                box.removeFromSuperview()
                self.checkbox = nil
            }
            box.layer.add(fade, forKey: "remove")
            if let slide { box.layer.add(slide, forKey: "remove.slide") }
            CATransaction.commit()
        }
    }

    private func animateCorners(from old: (fill: UIBezierPath, rim: CGPath?), size: CGSize) {
        let dur: CFTimeInterval = 0.25
        let curve = CAMediaTimingFunction(name: .easeInEaseOut)
        fill.animateGeometry(fromPath: old.fill, fromSize: size, duration: dur, timing: curve)
        guard let rp = old.rim else { return }
        for l in [rim.shape, highlight.shape] {
            let a = CABasicAnimation(keyPath: "path")
            a.fromValue = rp
            a.duration = dur
            a.timingFunction = curve
            l.add(a, forKey: "corners.path")
        }
    }

    private static let decorShadowCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 120
        return c
    }()

    /// The decoration's art with its soft shadow drawn in, once per glyph, size and colour. The
    /// margin is the same on every side, so the art stays centred where the old view put it.
    private static func shadowedDecor(_ d: PlacedDecor) -> UIImage? {
        let key = "\(d.glyph)|\(Int(d.size))|\(d.color)" as NSString
        if let hit = decorShadowCache.object(forKey: key) { return hit }
        guard let art = BubbleDecorArt.image(d.glyph, size: d.size, color: d.color) else { return nil }
        let pad: CGFloat = 3
        let fmt = UIGraphicsImageRendererFormat.preferred()
        fmt.scale = art.scale
        let out = UIGraphicsImageRenderer(size: CGSize(width: art.size.width + pad * 2, height: art.size.height + pad * 2),
                                          format: fmt).image { ctx in
            // What the layer drew: black at 0.18, radius 1.5 (a blur of about twice that), 1pt down.
            ctx.cgContext.setShadow(offset: CGSize(width: 0, height: 1), blur: 3,
                                    color: UIColor.black.withAlphaComponent(0.18).cgColor)
            art.draw(at: CGPoint(x: pad, y: pad))
        }
        decorShadowCache.setObject(out, forKey: key)
        return out
    }

    /// A styled bubble's decorations at its corners, hanging slightly outside (the box does not
    /// clip). Hidden extras are kept for the next row.
    private func applyDecor(_ list: [PlacedDecor], size: CGSize) {
        while decorViews.count < list.count {
            let v = UIImageView()
            v.isUserInteractionEnabled = false
            v.contentMode = .scaleAspectFit
            // The soft shadow is in the picture itself (`shadowedDecor`), not a layer shadow: a
            // layer shadow with no path is worked out from the art's alpha in an offscreen pass
            // on every frame the row moves (perf audit 2026-11-11 L9).
            bubbleBox.addSubview(v)
            decorViews.append(v)
        }
        for (i, v) in decorViews.enumerated() {
            guard i < list.count, let img = Self.shadowedDecor(list[i]) else {
                v.isHidden = true; v.image = nil; continue
            }
            let d = list[i]
            let p: CGPoint
            switch d.corner {
            case .topLeading: p = CGPoint(x: 4 - d.out, y: 2 - d.out)
            case .topTrailing: p = CGPoint(x: size.width - 4 + d.out, y: 2 - d.out)
            case .bottomLeading: p = CGPoint(x: 4 - d.out, y: size.height - 2 + d.out)
            case .bottomTrailing: p = CGPoint(x: size.width - 4 + d.out, y: size.height - 2 + d.out)
            }
            v.isHidden = false
            v.image = img
            // Never animated: a repaint inside an animation block would swing the art in.
            UIView.performWithoutAnimation {
                v.transform = .identity
                v.bounds = CGRect(origin: .zero, size: img.size)
                v.center = p
                v.transform = CGAffineTransform(rotationAngle: d.rotation)
            }
            bubbleBox.bringSubviewToFront(v)
        }
    }

    /// A picture style's picture (owner 2026-11-07, `PictureArt`). Until it is decoded the bubble
    /// shows its plain fill in the style's colour; once it is in, the picture replaces the fill and
    /// the hairline (both follow the cluster shape, not the picture's own outline).
    private func showPicture(_ img: UIImage?) {
        pictureView.image = img
        pictureView.isHidden = img == nil
        fill.isHidden = img != nil
        if img != nil { rim.shape.strokeColor = UIColor.clear.cgColor }
    }

    private func applyPicture(_ b: BubblePlan) {
        guard let pp = b.picture, let style = PictureStyles.find(pp.id) else {
            pictureKey = nil
            pictureView.image = nil
            pictureView.isHidden = true
            fill.isHidden = false
            return
        }
        UIView.performWithoutAnimation { pictureView.frame = pp.frame }
        bubbleBox.sendSubviewToBack(pictureView)
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 3
        let key = PictureArt.key(style, rim: pp.rim, scale: scale)
        if let hit = PictureArt.cached(style, rim: pp.rim, scale: scale) {
            pictureKey = key
            showPicture(hit)
            return
        }
        if pictureKey != key { showPicture(nil) }
        pictureKey = key
        PictureArt.load(style, rim: pp.rim, scale: scale) { [weak self] img in
            guard let self, self.pictureKey == key else { return }
            self.showPicture(img)
        }
    }

    private func applyBubble(_ b: BubblePlan, model m: MessageRowModel, dark: Bool, cid: String) {
        // ⚠️ BOUNDS AND CENTER, NOT FRAME. The reply swipe puts a translation transform on this
        // view, and a view's `frame` is undefined while a transform is applied — writing it there
        // distorts the box. A repaint (a read tick arriving) can land mid-swipe, so this write has
        // to be safe against one; bounds and center stay meaningful and the translation keeps
        // riding on top of them.
        bubbleBox.bounds = CGRect(origin: .zero, size: b.bubble.size)
        bubbleBox.center = CGPoint(x: b.bubble.midX, y: b.bubble.midY)
        let local = CGRect(origin: .zero, size: b.bubble.size)
        // Continuous corners on every bubble — his 2026-09-16 ask. A capsule has no corners to
        // curve, so it is untouched.
        let path = b.isCapsule ? BubbleShape.capsulePath(b.bubble.size)
                               : BubbleShape.path(b.bubble.size, b.radii, continuous: true)
        fill.apply(b.fill, path: path, bounds: local)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rim.frame = local
        rim.shape.path = path.cgPath
        // The hairline rim is incoming-on-a-wallpaper only; an outgoing bubble never wears one.
        rim.shape.strokeColor = b.rim
            ? (b.plainColumn != nil ? PlainMetrics.cardStroke.resolvedColor(with: traitCollection)
                                    : BubblePalette.rim(dark, over: b.fill)).cgColor : UIColor.clear.cgColor
        // The jump-to flash uses the bubble's OWN shape and cluster corners, so it covers exactly
        // the bubble with no generic-rounded-rect overhang.
        highlight.frame = local
        highlight.shape.path = path.cgPath
        // The jump flash is a one-shot animation on this view now (`performJumpHighlight`), not a
        // model state, so the resting fill is always clear (owner, 2026-10-08).
        highlight.shape.fillColor = UIColor.clear.cgColor
        bubbleDark = dark
        CATransaction.commit()
        bubbleBox.bringSubviewToFront(rim)
        bubbleBox.bringSubviewToFront(highlight)
        if case .bubble(let row) = m.content { applyDecor(row.decor, size: b.bubble.size) } else { applyDecor([], size: .zero) }
        applyPicture(b)

        // Frame first: the moving custom emoji are placed in the label's own size (owner 2026-11-28).
        bodyLabel.frame = b.text
        bodyLabel.attributedText = emojiGlyphs.apply(b.bodyAttr, to: bodyLabel)
        // A plain message's time sits on the page, in the page's own ink: an article card turns its
        // box light or dark for itself (`applyArticle`), and that must not reach the time (2026-12-25).
        let onPage: Bool = { if case .bubble(let r) = m.content { return r.plain } else { return false } }()
        let metaInk = onPage ? b.metaColor.resolvedColor(with: traitCollection) : b.metaColor
        metaLabel.attributedText = BubbleText.meta(metaChrome(m), isMe: isMe(m), color: metaInk,
                                                   solidTicks: b.mediaPlan?.metaCapsule != nil
                                                       || b.albumPlan?.metaCapsule != nil,
                                                   plainHeader: b.plainColumn != nil && b.senderName != nil)
        // Theirs SPINS while a message is in flight (`isAnimated: true` on the sending indicator,
        // a full turn a second, repeating). A still clock reads as a stuck message.
        setSendingSpin(metaChrome(m).tick == .sending, over: b)
        setExpiryTimer(metaChrome(m).expiresAt, bornAt: metaChrome(m).bornAt, over: b)
        metaLabel.lineBreakMode = b.plainColumn != nil && b.senderName != nil ? .byTruncatingHead : .byClipping
        metaLabel.frame = b.meta
        metaLabel.isHidden = b.meta == .zero
        applyInk(b, model: m)

        applyMedia(b, model: m, cid: cid)
        applyAlbum(b, model: m, cid: cid)
        applyFile(b, model: m, cid: cid)
        applyLocation(b, model: m, dark: dark)
        applyContact(b, model: m)
        applyArticle(b, model: m, cid: cid)
        applyPoll(b, model: m, cid: cid)
        applyLinkPreview(b, model: m, cid: cid)
        applyStoryReply(b, model: m, cid: cid)
        applyVoice(b, model: m, cid: cid)
        applyPill(b)
        liftArticle(b)
        applyTombstone(b)
        applyQuote(b, model: m, cid: cid)
        applyPlainReply(b, model: m, cid: cid)
        applySender(b, model: m)
        applyForwarded(b, model: m)
        applyReactions(b)
        applyFailBadge(b)
        applyShareButton(b, model: m)
        applyQuoteBar(b)
    }

    private func applyQuoteBar(_ b: BubblePlan) {
        guard let rect = b.quoteBar, let attr = b.quoteBarAttr else { quoteBarView?.isHidden = true; return }
        let v = quoteBarView ?? {
            let v = QuoteBarView()
            bubbleBox.addSubview(v); quoteBarView = v; return v
        }()
        v.isHidden = false
        v.frame = rect
        v.set(attr, faces: b.quoteBarFaces, icon: b.quoteBarIcon, people: b.quoteBarPeople, plain: b.plainColumn != nil)
        bubbleBox.bringSubviewToFront(v)
    }

    /// The quotes bar, row coordinates in; its rect is in bubble coordinates.
    func hitsQuoteBar(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body, let r = b.quoteBar,
              quoteBarView?.isHidden == false else { return false }
        return r.offsetBy(dx: b.bubble.minX, dy: b.bubble.minY).contains(point)
    }

    /// ⛔ A SHARE BUTTON BESIDE EVERY CHANNEL POST (owner 2026-10-29, with the reference app's feed):
    /// a small round button off the bubble's bottom-right corner, in the gap a channel post leaves on
    /// its right (`MessageRowLayout`, `wide`). A tap opens Forward (`rowCellDidTapShare`). The cell's
    /// own tap routing hits it (`hitsShare`), so the view takes no touches itself.
    private func applyShareButton(_ b: BubblePlan, model m: MessageRowModel) {
        // Not on a post still sending (Forward would open on something not out yet), and not while
        // selecting, where the button sat under the selection tap (owner 2026-10-29 review fix).
        // `canSwipeToReply` is the builder's "sent" flag (sendState nil, not deleted).
        guard case .bubble(let row) = m.content, row.wide, row.shareable, !row.showsFailedBadge, row.canSwipeToReply,
              !m.selecting, !m.wasSelecting, b.bubble.width > 0 else {
            shareButton?.isHidden = true; shareRect = nil; return
        }
        let v = shareButton ?? {
            let v = UIView()
            v.isUserInteractionEnabled = false
            v.layer.cornerRadius = 16
            v.layer.cornerCurve = .circular
            v.backgroundColor = UIColor { $0.userInterfaceStyle == .dark
                ? UIColor(white: 1, alpha: 0.12) : UIColor(white: 0, alpha: 0.08) }
            let icon = UIImageView(image: UIImage(systemName: "arrowshape.turn.up.right.fill",
                                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)))
            icon.tintColor = .label
            icon.contentMode = .center
            icon.frame = CGRect(x: 0, y: 0, width: 32, height: 32)
            v.addSubview(icon)
            addSubview(v); shareButton = v; return v
        }()
        let plain = b.plainColumn != nil
        PlainGlass.set(plain ? .neutral : nil, on: v)
        v.backgroundColor = plain ? .clear : UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(white: 1, alpha: 0.12) : UIColor(white: 0, alpha: 0.08) }
        let edge = b.plainColumn?.maxX ?? b.bubble.maxX
        let bottom = b.plainColumn?.maxY ?? b.bubble.maxY
        let side: CGFloat = plain ? 30 : 32
        let r = CGRect(x: edge + 8, y: bottom - side, width: side, height: side)
        v.layer.cornerRadius = side / 2
        v.subviews.compactMap { $0 as? UIImageView }.first?.frame = CGRect(origin: .zero, size: r.size)
        // ⛔ IN PLACE WHEN IT FIRST SHOWS (owner 2026-10-29: on a post just sent the button sat
        // inside the bubble, by the time). It appears when the send lands, inside the row's own
        // layout animation, so a new or hidden button flew in from its old frame (0,0 for a new
        // one). Only a button already showing moves with the bubble.
        if v.isHidden || v.frame == .zero {
            UIView.performWithoutAnimation { v.frame = r; v.alpha = 0 }
            v.isHidden = false
            UIView.animate(withDuration: 0.18) { v.alpha = 1 }
        } else {
            v.frame = r
        }
        shareRect = r
    }

    /// The share button's frame (row coordinates), nil when the row has none.
    func hitsShare(_ point: CGPoint) -> Bool {
        guard let r = shareRect, shareButton?.isHidden == false else { return false }
        return r.insetBy(dx: -6, dy: -6).contains(point)
    }

    private func applyMedia(_ b: BubblePlan, model m: MessageRowModel, cid: String) {
        guard let plan = b.mediaPlan,
              case .bubble(let row) = m.content,
              case .media(let media) = row.body else {
            mediaView?.isHidden = true
            mediaView?.prepareForReuse()
            return
        }
        let v = mediaView ?? {
            // BELOW the fill's siblings but above the fill itself: the picture is the bubble's
            // surface here, and the rim and the flash still have to sit over it.
            let v = MediaBubbleView(); bubbleBox.insertSubview(v, aboveSubview: fill); mediaView = v
            v.onLifted = { [weak self] lifted in self?.setMediaLifted(lifted) }
            return v
        }()
        v.isHidden = false
        v.frame = CGRect(origin: .zero, size: b.bubble.size)
        // ⛔ THE PICTURE IS CLIPPED BY THE BUBBLE'S OWN PATH, not by a corner radius. These bubbles
        // have four different radii (a cluster squares off the side that continues), so a rounded
        // rect mask would round the two corners the shape deliberately keeps sharp.
        v.layer.mask = bubbleMask(b, reusing: v.layer.mask)
        v.configure(media, plan: plan, cid: cid, glass: m.plain)

        registerFlightRects(b, model: m)
    }

    /// ⛔ PUBLISH EVERY FLIGHT RECT THIS ROW OWNS, IN WINDOW COORDINATES.
    ///
    /// Opening a photo flies the MEDIA out of its bubble and lands it back on the same rectangle.
    /// With nothing registered `MediaOpen` falls through to a plain presentation — the photo comes
    /// up from the BOTTOM of the screen instead of out of the message, which is exactly what he
    /// reported.
    ///
    /// ⚠️ THE KEY COMES FROM THE MODEL, NOT FROM THE ROW'S id. The row's id is `clientId ?? id`,
    /// which differs from the message id for every message this device sent — so deriving the key
    /// here registered the rect under one name while the tap looked it up under another. His own
    /// photos were the ones that opened wrong.
    ///
    /// ⚠️ AND IT IS CALLED AGAIN AT TAP TIME. A rect published when the cell was configured is
    /// stale the moment the list scrolls, and the registry's own note calls flying from a stale
    /// rect "the wrong area class of bug this registry exists to prevent".
    func registerFlightRects(_ b: BubblePlan, model m: MessageRowModel) {
        guard case .bubble(let row) = m.content else { return }
        switch row.body {
        case .media(let media):
            guard let v = mediaView, let plan = b.mediaPlan else { return }
            let rect = v.convert(plan.media, to: nil)
            guard rect.width > 1, rect.height > 1 else { return }
            // The radius handed over is the one this bubble ACTUALLY draws. The open used to leave
            // it at a 14pt default while the close read the real value, so media whose bubble had a
            // different radius started the flight at one shape and finished at another.
            MediaOpenRects.capture(media.flightKey, rect, cornerRadius: b.radii.topLeading)
        case .album(let album):
            guard let v = albumView, let plan = b.albumPlan else { return }
            for (i, tile) in plan.tiles.enumerated() where i < album.tiles.count {
                let inGrid = tile.rect.offsetBy(dx: plan.grid.minX, dy: plan.grid.minY)
                let rect = v.convert(inGrid, to: nil)
                guard rect.width > 1, rect.height > 1 else { continue }
                // A tile's corner is the GRID's, not the bubble's: only the outer tiles touch the
                // bubble's rounded edge and the inner ones are square.
                MediaOpenRects.capture(album.tiles[i].flightKey, rect, cornerRadius: 0)
            }
        default:
            break
        }
        if let sr = row.storyReply, sr.opens,
           let plan = b.storyReplyPlan, let thumb = plan.thumb {
            // In the scope `StoryDoor` reads — see `StoryReplyCardView.flightKey`. The card also
            // registers its live view; this keeps the rectangle current on a tap after a scroll.
            let rect = convert(thumb, to: nil)
            if rect.width > 1 {
                MediaOpenRects.capture(MediaOpenRects.key(.storyRow, sr.anchorKey), rect, cornerRadius: 14)
            }
        }
    }

    private func applyAlbum(_ b: BubblePlan, model m: MessageRowModel, cid: String) {
        guard let plan = b.albumPlan,
              case .bubble(let row) = m.content, case .album(let a) = row.body else {
            albumView?.isHidden = true
            albumView?.prepareForReuse()
            return
        }
        let v = albumView ?? {
            let v = AlbumBubbleView(); bubbleBox.insertSubview(v, aboveSubview: fill); albumView = v; return v
        }()
        v.isHidden = false
        v.frame = CGRect(origin: .zero, size: b.bubble.size)
        v.layer.mask = bubbleMask(b, reusing: v.layer.mask)
        v.configure(a, plan: plan, cid: cid, glass: m.plain)
    }

    private func applyFile(_ b: BubblePlan, model m: MessageRowModel, cid: String) {
        guard let plan = b.filePlan,
              case .bubble(let row) = m.content, case .file(let f) = row.body else {
            fileView?.isHidden = true
            fileView?.prepareForReuse()
            musicView?.isHidden = true
            musicView?.prepareForReuse()
            return
        }
        // A song or a playlist draws the music row instead (owner 2026-11-21).
        if let mp = plan.music, f.music != nil {
            fileView?.isHidden = true
            fileView?.prepareForReuse()
            let mv = musicView ?? {
                let v = MusicBubbleView(); bubbleBox.insertSubview(v, aboveSubview: fill); musicView = v; return v
            }()
            mv.isHidden = false
            mv.frame = CGRect(origin: .zero, size: b.bubble.size)
            mv.configure(f, plan: mp, tint: b.textColor, cid: cid, glass: m.plain)
            return
        }
        musicView?.isHidden = true
        musicView?.prepareForReuse()
        let v = fileView ?? {
            let v = FileBubbleView(); bubbleBox.insertSubview(v, aboveSubview: fill); fileView = v; return v
        }()
        v.isHidden = false
        v.frame = CGRect(origin: .zero, size: b.bubble.size)
        v.configure(f, plan: plan, tint: b.textColor, cid: cid, plain: row.plain)
    }

    private func applyLocation(_ b: BubblePlan, model m: MessageRowModel, dark: Bool) {
        guard let plan = b.locationPlan,
              case .bubble(let row) = m.content, case .location(let l) = row.body else {
            locationView?.isHidden = true
            locationView?.prepareForReuse()
            return
        }
        let v = locationView ?? {
            let v = LocationBubbleView(); bubbleBox.insertSubview(v, aboveSubview: fill); locationView = v; return v
        }()
        v.isHidden = false
        v.frame = CGRect(origin: .zero, size: b.bubble.size)
        v.layer.mask = row.boxless ? nil : bubbleMask(b, reusing: v.layer.mask)
        v.configure(l, plan: plan, tint: b.textColor, dark: dark, glass: m.plain, flat: row.boxless)
    }

    private func applyContact(_ b: BubblePlan, model m: MessageRowModel) {
        guard let plan = b.contactPlan,
              case .bubble(let row) = m.content, case .contact(let c) = row.body else {
            contactView?.isHidden = true
            return
        }
        let v = contactView ?? {
            let v = ContactBubbleView(); bubbleBox.insertSubview(v, aboveSubview: fill); contactView = v; return v
        }()
        v.isHidden = false
        v.frame = CGRect(origin: .zero, size: b.bubble.size)
        v.configure(c, plan: plan, tint: b.textColor, flat: row.boxless)
    }

    /// A channel article's card (2026-12-01): flush to the bubble's edges, so it wears its corners,
    /// and it fills the WHOLE bubble with the hero colour (final card 11.5).
    private func applyArticle(_ b: BubblePlan, model m: MessageRowModel, cid: String) {
        applyArticleBox(b, model: m, cid: cid)
        guard let plan = b.articlePlan,
              case .bubble(let row) = m.content, let a = row.body.shownArticle else {
            articleView?.isHidden = true
            articleView?.prepareForReuse()
            if articleView != nil { bubbleBox.overrideUserInterfaceStyle = .unspecified }
            return
        }
        // ⛔ AN ARTICLE INSIDE A CHAT BUBBLE (owner 2026-12-01, SPEC 11.7): a pasted link's card or a
        // channel quote's card sits at its own frame with its own corners; the bubble keeps its
        // fill and its look.
        if let frame = b.articleFrame {
            bubbleBox.overrideUserInterfaceStyle = .unspecified
            let v = articleView ?? {
                let v = ArticleCardView(); bubbleBox.insertSubview(v, aboveSubview: fill); articleView = v; return v
            }()
            v.isHidden = false
            bubbleBox.insertSubview(v, aboveSubview: fill)   // `liftArticle` puts it over a quote card
            v.frame = frame
            v.layer.mask = nil
            v.layer.cornerRadius = 14
            v.layer.cornerCurve = .continuous
            v.configure(a, plan: plan, cid: cid, glass: m.plain)
            return
        }
        articleView?.layer.cornerRadius = 0
        // The reaction pills and the Replies bar sit on the hero colour too: they draw in the
        // system's label colours, so they take the look that reads on it (light words on a dark
        // hero, dark words on a light one), whatever the app's own appearance.
        // In Plain the footer is on the page outside the hero.
        bubbleBox.overrideUserInterfaceStyle = row.plain ? .unspecified
            : (ArticleCardLook.inkIsDark(on: plan.heroColor) ? .light : .dark)
        let v = articleView ?? {
            let v = ArticleCardView(); bubbleBox.insertSubview(v, aboveSubview: fill); articleView = v; return v
        }()
        v.isHidden = false
        // Back just over the fill, where it was made: an earlier row may have lifted it (`liftArticle`).
        bubbleBox.insertSubview(v, aboveSubview: fill)
        v.frame = CGRect(origin: .zero, size: b.bubble.size)
        v.layer.mask = bubbleMask(b, reusing: v.layer.mask)
        v.configure(a, plan: plan, cid: cid, glass: m.plain)
    }

    /// A quoted sentence's white box (owner 2026-12-01, SPEC 11.7), at its frame in the bubble.
    private func applyArticleBox(_ b: BubblePlan, model m: MessageRowModel, cid: String) {
        guard let plan = b.articleBox, let frame = b.articleFrame,
              case .bubble(let row) = m.content, let a = row.body.shownArticle else {
            articleBoxView?.isHidden = true
            articleBoxView?.prepareForReuse()
            return
        }
        let v = articleBoxView ?? {
            let v = ArticleQuoteBoxView(); bubbleBox.insertSubview(v, aboveSubview: fill); articleBoxView = v; return v
        }()
        v.isHidden = false
        v.frame = frame
        v.configure(a, plan: plan, cid: cid)
    }

    /// An article drawn inside a quote card sits over that card's own view, which is laid out
    /// after it (2026-12-01). ⛔ Only just over it, never to the front: a reused cell kept the
    /// card above the time, the reactions, the rim and the jump flash of the next row it drew.
    private func liftArticle(_ b: BubblePlan) {
        guard b.articleFrame != nil, let link = linkView, !link.isHidden, link.superview === bubbleBox else { return }
        if let v = articleView, !v.isHidden { bubbleBox.insertSubview(v, aboveSubview: link) }
        if let v = articleBoxView, !v.isHidden { bubbleBox.insertSubview(v, aboveSubview: link) }
    }

    private func applyPoll(_ b: BubblePlan, model m: MessageRowModel, cid: String) {
        guard let plan = b.pollPlan,
              case .bubble(let row) = m.content, case .poll(let p) = row.body else {
            pollView?.isHidden = true
            pollView?.prepareForReuse()
            return
        }
        let v = pollView ?? {
            let v = PollBubbleView(); bubbleBox.insertSubview(v, aboveSubview: fill); pollView = v; return v
        }()
        v.isHidden = false
        v.frame = CGRect(origin: .zero, size: b.bubble.size)
        v.configure(p, plan: plan, tint: b.textColor, cid: cid)
    }

    /// Which poll option is under this point, for the tap that casts a vote.
    func pollOptionIndex(at point: CGPoint) -> Int? {
        guard let p = plan, case .bubble(let b) = p.body, b.pollPlan != nil else { return nil }
        let local = CGPoint(x: point.x - b.bubble.minX, y: point.y - b.bubble.minY)
        return pollView?.optionIndex(at: local)
    }

    func castPollVote(option i: Int) { pollView?.castVote(option: i) }

    /// The poll's footer, which opens the results page (2026-10-19).
    func hitsPollResults(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body, b.pollPlan != nil, let v = pollView else { return false }
        return v.hitsResults(CGPoint(x: point.x - b.bubble.minX, y: point.y - b.bubble.minY))
    }

    /// Set by the cell, so the disc's tap can reach ThreadView — `VoiceNotePlayer.toggle` needs a
    /// whole `Message` and only ThreadView has one.
    var onVoicePlayToggle: (() -> Void)? {
        didSet { voiceView?.onPlayToggle = { [weak self] in self?.onVoicePlayToggle?() } }
    }

    private func applyPill(_ b: BubblePlan) {
        guard let plan = b.pillPlan else {
            pillView?.isHidden = true
            pillView?.prepareForReuse()
            return
        }
        let v = pillView ?? {
            let x = PillBubbleView(); bubbleBox.insertSubview(x, aboveSubview: fill); pillView = x; return x
        }()
        v.isHidden = false
        v.frame = CGRect(origin: .zero, size: b.bubble.size)
        v.configure(plan, tint: b.textColor)
    }

    /// The pill — a view-once photo or voice note opens on tap.
    func hitsPill(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body, b.pillPlan != nil else { return false }
        return b.bubble.contains(point)
    }

    private func applyVoice(_ b: BubblePlan, model m: MessageRowModel, cid: String) {
        guard let plan = b.voicePlan,
              case .bubble(let row) = m.content, case .voice(let v) = row.body else {
            voiceView?.isHidden = true
            voiceView?.prepareForReuse()
            return
        }
        let v2 = voiceView ?? {
            let x = VoiceBubbleView(); bubbleBox.insertSubview(x, aboveSubview: fill); voiceView = x; return x
        }()
        v2.isHidden = false
        v2.frame = CGRect(origin: .zero, size: b.bubble.size)
        v2.onPlayToggle = { [weak self] in self?.onVoicePlayToggle?() }
        // The row already resolved what paints behind this bubble; the disc only needs to know
        // whether that is a blurred wallpaper surface — EITHER recipe — so it can be a blur too.
        // ⚠️ `isWallpaperBlur`, never `== .material`: that exact comparison is what made the disc
        // fall back to a flat colour the day the slice was restored. See the note on the helper.
        v2.configure(v, plan: plan, tint: b.textColor,
                     onMaterial: row.fill.isWallpaperBlur, cid: cid, glass: m.plain)
    }

    private func applyLinkPreview(_ b: BubblePlan, model m: MessageRowModel, cid: String) {
        // A text bubble's card, or the quote card under a photo, video or album (owner 2026-11-07).
        let card: BubbleBody.LinkPreview? = {
            guard case .bubble(let row) = m.content else { return nil }
            switch row.body {
            case .text(let t): return t.linkPreview
            case .media(let x): return x.quoteCard
            case .album(let a): return a.quoteCard
            default: return nil
            }
        }()
        guard let plan = b.linkPlan, let card else {
            linkView?.isHidden = true
            linkView?.prepareForReuse()
            return
        }
        let v = linkView ?? {
            let v = LinkPreviewBubbleView(); bubbleBox.insertSubview(v, aboveSubview: fill); linkView = v; return v
        }()
        v.isHidden = false
        // Over the picture's view when there is one, whichever of the two was made first.
        if let over: UIView = b.mediaPlan != nil ? mediaView : (b.albumPlan != nil ? albumView : nil) {
            bubbleBox.insertSubview(v, aboveSubview: over)
        }
        v.frame = CGRect(origin: .zero, size: b.bubble.size)
        v.configure(card, plan: plan, tint: b.textColor, cid: cid, rowId: m.id, glass: m.plain)
    }

    private func applyStoryReply(_ b: BubblePlan, model m: MessageRowModel, cid: String) {
        guard let plan = b.storyReplyPlan,
              case .bubble(let row) = m.content, let sr = row.storyReply else {
            storyReplyView?.isHidden = true
            storyReplyView?.prepareForReuse()
            return
        }
        let v = storyReplyView ?? {
            // UNDER the bubble, not over it (owner 2026-10-13: the react-bar emoji went under the
            // story picture). The card and the bubble only overlap for a story reaction, whose
            // emoji sits on the card's corner and has to be drawn on top of it.
            let v = StoryReplyCardView(); insertSubview(v, belowSubview: bubbleBox); storyReplyView = v; return v
        }()
        v.isHidden = false
        v.frame = bounds
        v.configure(sr, plan: plan, cid: cid)

    }

    /// Re-publish this row's flight rects from their CURRENT positions. Called on the tap that is
    /// about to open something, because a rect published at configure time is stale after a scroll.
    func refreshFlightRects() {
        guard let m = model, let p = plan, case .bubble(let b) = p.body else { return }
        registerFlightRects(b, model: m)
    }

    /// The story-reply card — tapping it opens the story.
    func hitsStoryReply(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body, let sr = b.storyReplyPlan else { return false }
        guard let thumb = sr.thumb else { return false }
        return thumb.contains(point)
    }

    /// The OG card — tapping it opens the link (or the person, on a profile card's button).
    /// The link card's press tint (`LinkPreviewBubbleView.setPressed`), for the cell's touches.
    func setLinkCardPressed(_ on: Bool, tapped: Bool = false) { linkView?.setPressed(on, tapped: tapped) }
    /// The card on show is a quoted / linked channel post (its tap gets a light haptic, owner 2026-11-29).
    var linkCardIsQuote: Bool { linkView.map { !$0.isHidden && $0.isQuoteCard } ?? false }
    /// The "Forwarded from" block's press tint, for the cell's touches (owner 2026-11-10).
    func setForwardSourcePressed(_ on: Bool) { forwardFromView?.setPressed(on) }
    func flashForwardSource() { forwardFromView?.flashPressed() }

    func hitsLinkCard(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body, let l = b.linkPlan else { return false }
        return l.card.offsetBy(dx: b.bubble.minX, dy: b.bubble.minY).contains(point)
    }

    /// The quote card's music row (owner 2026-11-21, design "QA"): the song it plays, when the quote
    /// carries a playable file. nil for every other card.
    private var quotedMusicTrack: (track: MusicTrackRef, cid: String)? {
        guard let m = model, case .bubble(let row) = m.content else { return nil }
        let card: BubbleBody.LinkPreview? = {
            switch row.body {
            case .text(let t): return t.linkPreview
            case .media(let x): return x.quoteCard
            case .album(let a): return a.quoteCard
            default: return nil
            }
        }()
        guard let qm = card?.quotedMusic, let t = qm.track, !qm.cid.isEmpty else { return nil }
        return (t, qm.cid)
    }

    /// Is this point on a quoted song's cover, its play glyph (a little larger than the 52pt cover,
    /// for the finger)? Only when there is something to play; else the card's tap opens the post.
    func hitsQuoteMusicPlay(_ point: CGPoint) -> Bool {
        guard quotedMusicTrack != nil, let p = plan, case .bubble(let b) = p.body,
              let l = b.linkPlan, let mp = l.music else { return false }
        return mp.cover.insetBy(dx: -6, dy: -6)
            .offsetBy(dx: b.bubble.minX + l.card.minX, dy: b.bubble.minY + l.card.minY).contains(point)
    }

    /// Plays or pauses the quoted song (a playlist's first track) here, through the one player the
    /// chat's songs use, its file fetched through the document path like the post's own.
    func toggleQuotedMusic() {
        guard let q = quotedMusicTrack else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        VoiceNotePlayer.shared.toggleMusic(q.track, next: [], cid: q.cid, isMe: false)
    }

    /// A call card's "Join Call" button. Its rect is already in bubble coordinates.
    func hitsCallJoin(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body,
              let l = b.linkPlan, let join = l.join else { return false }
        return join.offsetBy(dx: b.bubble.minX, dy: b.bubble.minY).contains(point)
    }

    func hitsLinkButton(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body,
              let l = b.linkPlan, let button = l.button else { return false }
        return button.offsetBy(dx: b.bubble.minX + l.card.minX, dy: b.bubble.minY + l.card.minY)
            .contains(point)
    }

    /// The bubble's own outline as a mask. These bubbles carry four different radii (a cluster
    /// squares off the side that continues), so a corner RADIUS would round the two corners the
    /// shape deliberately keeps sharp.
    /// `reusing`: the view's current mask, given a new path in place rather than a new layer per
    /// configure (a scroll configures a row each time it comes on screen). No implicit animation.
    private func bubbleMask(_ b: BubblePlan, reusing old: CALayer? = nil) -> CAShapeLayer {
        let mask = (old as? CAShapeLayer) ?? CAShapeLayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // ⚠️ THE SAME SHAPE AS THE FILL ABOVE, and it has to stay that way: this masks the rim, so
        // a mismatch draws a stroke that does not follow the bubble it belongs to.
        let path: CGPath
        if b.fill == .clear, let pic = b.mediaPlan?.media ?? b.albumPlan?.grid,
           let words = b.mediaPlan?.caption ?? b.albumPlan?.caption {
            // A plain picture with a caption (2026-12-25): there is no bubble round the two, so the
            // picture keeps its own four corners and the words under it are not cut at all.
            let p = BubbleShape.path(pic.size, b.radii, continuous: true)
            p.apply(CGAffineTransform(translationX: pic.minX, y: pic.minY))
            p.append(UIBezierPath(rect: words))
            path = p.cgPath
        } else {
            path = (b.isCapsule ? BubbleShape.capsulePath(b.bubble.size)
                                : BubbleShape.path(b.bubble.size, b.radii, continuous: true)).cgPath
        }
        // Same shape: leave it, and any reaction growth easing it, alone. A new shape (a reused row)
        // drops a growth left from the last message, as the fresh layer used to.
        if mask.path != path {
            mask.removeAllAnimations()
            mask.path = path
        }
        return mask
    }

    private func applyTombstone(_ b: BubblePlan) {
        guard let rect = b.tombstoneIcon else { tombstoneIcon?.isHidden = true; return }
        let v = tombstoneIcon ?? {
            let v = UIImageView(image: UIImage(systemName: "nosign",
                                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 12)))
            v.contentMode = .center
            bubbleBox.addSubview(v); tombstoneIcon = v; return v
        }()
        v.isHidden = false
        v.frame = rect
        v.tintColor = b.textColor.withAlphaComponent(0.65)
    }

    private func applyQuote(_ b: BubblePlan, model m: MessageRowModel, cid: String) {
        guard let rect = b.quote, let inner = b.quoteInner,
              case .bubble(let row) = m.content, let q = row.quote else {
            quoteView?.isHidden = true
            return
        }
        let v = quoteView ?? {
            let v = BubbleQuoteView(); bubbleBox.insertSubview(v, aboveSubview: fill); quoteView = v; return v
        }()
        v.isHidden = false
        v.frame = rect
        v.configure(q, plan: inner, textColor: b.textColor, cid: cid)
        v.apply(inner)
    }

    private func applyPlainReply(_ b: BubblePlan, model m: MessageRowModel, cid: String) {
        guard let p = b.plainReply, case .bubble(let row) = m.content, let q = row.quote else {
            plainReplyView?.isHidden = true
            return
        }
        let v = plainReplyView ?? {
            let v = PlainReplyLineView(); addSubview(v); plainReplyView = v; return v
        }()
        v.isHidden = false
        // Bounds and center, like the box: a repaint can land mid-swipe (`swipeRiders`).
        v.bounds = CGRect(origin: .zero, size: p.frame.size)
        v.center = CGPoint(x: p.frame.midX, y: p.frame.midY)
        v.configure(q, plan: p, cid: cid)
    }

    /// How far the sender's photo is away from its planned place (see
    /// `MessageListController.pinRunAvatars`); 0 = where the plan put it.
    private(set) var avatarLift: CGFloat = 0
    /// The group sender of this bubble, for the run's photo; nil = not someone else's group bubble.
    private var runSender: SenderChrome?
    private var runPhotoKey: String?

    /// This row's part of a run of one person's messages: who, whether it opens / closes the run,
    /// and the span the run's photo may use here (bubble top to the planned photo's bottom).
    var runSlot: (uid: String, first: Bool, last: Bool, top: CGFloat, bottom: CGFloat)? {
        guard let s = runSender, let p = plan, case .bubble(let b) = p.body else { return nil }
        // Plain (2026-12-25): the photo starts beside the name and may go down to the row's end.
        if runsFromTop { return (s.uid, s.startsRun, s.endsRun, b.avatar?.minY ?? b.bubble.minY, p.height) }
        return (s.uid, s.startsRun, s.showsAvatar, b.bubble.minY, b.avatar?.maxY ?? b.bubble.maxY)
    }

    /// A plain message's photo heads its run and waits at the top of the screen while the run scrolls
    /// under it; a bubble's closes the run and waits at the bottom.
    var runsFromTop: Bool {
        if case .bubble(let row)? = model?.content { return row.plain }
        return false
    }

    /// The run's photo with its top at `minY` (this view's coordinates), or nil = this row does
    /// not carry it. Placed by bounds and center, so a reply-swipe transform on it is left alone.
    func placeRunAvatar(minY: CGFloat?) {
        guard let s = runSender, let p = plan, case .bubble(let b) = p.body else { return }
        guard let y = minY else { avatarView?.isHidden = true; avatarLift = 0; return }
        let size = runsFromTop ? PlainMetrics.avatarSize : BubbleMetrics.avatarSize
        let x = b.avatar?.minX ?? (runsFromTop ? PlainMetrics.avatarX : b.bubble.minX - BubbleMetrics.avatarGap - size)
        let v = avatarView ?? {
            let v = RowAvatarView(); addSubview(v); avatarView = v; return v
        }()
        let key = s.uid + "|" + (s.avatarUrl ?? "")
        if runPhotoKey != key { runPhotoKey = key; v.configure(name: s.name, photoUrl: s.avatarUrl) }
        v.isHidden = false
        v.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        let mid = CGPoint(x: x + size / 2, y: y + size / 2)
        if abs(v.center.y - mid.y) > 0.25 || abs(v.center.x - mid.x) > 0.25 { v.center = mid }
        avatarLift = b.avatar.map { $0.minY - y } ?? 1
    }

    private func applySender(_ b: BubblePlan, model m: MessageRowModel) {
        // A name-only sender (a channel's quote post) has no photo (owner 2026-11-07).
        if case .bubble(let row) = m.content, row.sender?.nameOnly != true { runSender = row.sender } else { runSender = nil }
        runPhotoKey = nil
        if let rect = b.avatar, case .bubble(let row) = m.content, let s = row.sender {
            let v = avatarView ?? {
                let v = RowAvatarView(); addSubview(v); avatarView = v; return v
            }()
            v.isHidden = false
            v.frame = rect
            avatarLift = 0   // back at the planned place; the list re-pins it (pinRunAvatars)
            v.configure(name: s.name, photoUrl: s.avatarUrl)
            runPhotoKey = s.uid + "|" + (s.avatarUrl ?? "")
        } else {
            avatarView?.isHidden = true
        }

        if let rect = b.senderName, let attr = b.senderNameAttr {
            let v = senderLabel ?? {
                let v = UILabel(); addSubview(v); senderLabel = v; return v
            }()
            v.isHidden = false
            v.attributedText = attr
            v.frame = rect
        } else {
            senderLabel?.isHidden = true
        }

        if let rect = b.verifiedMark {
            let v = verifiedView ?? {
                // PALETTE, not a tint: the mark is a WHITE check on a blue seal. A monochrome
                // `checkmark.seal.fill` in the same blue is a different glyph — the check goes
                // blue-on-blue and disappears.
                let v = UIImageView()
                v.contentMode = .scaleAspectFit
                addSubview(v); verifiedView = v; return v
            }()
            // The shared weight (`VerifiedMark`, owner 2026-10-13), 11pt beside a name, and the
            // sender's own colour: gold for a company's verification, blue for everyone else.
            var uid = ""
            if case .bubble(let row) = m.content, let s = row.sender { uid = s.uid }
            let cfg = UIImage.SymbolConfiguration(pointSize: BubbleMetrics.verifiedSide, weight: VerifiedMark.weight)
                .applying(UIImage.SymbolConfiguration(paletteColors: [.white, VerifiedMark.color(for: uid)]))
            v.image = UIImage(systemName: "checkmark.seal.fill", withConfiguration: cfg)
            v.isHidden = false
            v.frame = rect
        } else {
            verifiedView?.isHidden = true
        }

        // owner 2026-10-18 ROLE: the chip after the name. The capsule is this view's own layer
        // (the label inset inside it), so it truncates with a tail like the name does.
        if let rect = b.roleChip, let attr = b.roleAttr {
            let chip = roleChipView ?? {
                let c = UIView()
                c.isUserInteractionEnabled = false
                let l = UILabel()
                l.tag = 1
                c.addSubview(l)
                addSubview(c); roleChipView = c; return c
            }()
            chip.isHidden = false
            chip.frame = rect
            chip.backgroundColor = b.roleTint
            chip.layer.cornerRadius = rect.height / 2
            chip.layer.cornerCurve = .circular
            if let l = chip.viewWithTag(1) as? UILabel {
                l.attributedText = attr
                l.lineBreakMode = .byTruncatingTail
                l.frame = rect.size.width > BubbleMetrics.roleHPad * 2
                    ? CGRect(x: BubbleMetrics.roleHPad, y: 0,
                             width: rect.width - BubbleMetrics.roleHPad * 2, height: rect.height)
                    : .zero
            }
        } else {
            roleChipView?.isHidden = true
        }
    }

    private func applyForwarded(_ b: BubblePlan, model m: MessageRowModel) {
        // From a group or channel: the two-line block at the bubble's head (owner 2026-11-10).
        if let fp = b.forwardFromPlan, let rect = b.forwarded, case .bubble(let row) = m.content {
            forwardedLabel?.isHidden = true; forwardedIcon?.isHidden = true
            let v = forwardFromView ?? {
                let v = ForwardFromView(); addSubview(v); forwardFromView = v; return v
            }()
            v.isHidden = false
            v.frame = rect
            v.configure(fp, title: row.forwardFrom ?? "",
                        // The source's CURRENT photo first (owner 2026-11-29: two forwards of one
                        // channel showed two photos); the one frozen at forward time is the fallback.
                        photoUrl: ForwardFromView.heldPhoto(cid: row.forwardCid) ?? row.forwardPhoto,
                        isChannel: row.forwardIsChannel)
            return
        }
        forwardFromView?.isHidden = true
        guard let rect = b.forwarded, let iconRect = b.forwardedIcon else {
            forwardedLabel?.isHidden = true; forwardedIcon?.isHidden = true; return
        }
        let label = forwardedLabel ?? {
            let v = UILabel(); addSubview(v); forwardedLabel = v; return v
        }()
        let icon = forwardedIcon ?? {
            let v = UIImageView(image: UIImage(systemName: "arrowshape.turn.up.right.fill",
                                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 9)))
            v.contentMode = .center
            addSubview(v); forwardedIcon = v; return v
        }()
        label.isHidden = false; icon.isHidden = false
        // "Forwarded from <group or channel>" (owner 2026-11-10), cut short at the line's end.
        var line = "Forwarded"
        if case .bubble(let row) = m.content { line = row.forwardedLine }
        // A forwarded ARTICLE (owner 2026-12-01, F1): the line above its card is in the accent and
        // semibold, so it reads as part of the card.
        var tint = UIColor.secondaryLabel
        var font = BubbleMetrics.forwardedFont
        var article = false
        if case .bubble(let row) = m.content, MessageRowLayout.forwardsArticle(row) {
            article = true
            tint = ArticleColor.fariinAccent
            font = MessageRowLayout.forwardedLineFont(row)
            icon.image = UIImage(systemName: "arrowshape.turn.up.right.fill",
                                 withConfiguration: MessageRowLayout.forwardedIconConfig(row))
        }
        if !article, forwardedIconIsArticle {
            // A reused row that last drew a forwarded article gets the small arrow back.
            icon.image = UIImage(systemName: "arrowshape.turn.up.right.fill",
                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: 9))
        }
        forwardedIconIsArticle = article
        label.lineBreakMode = .byTruncatingTail
        label.attributedText = NSAttributedString(string: line, attributes: [
            .font: font, .foregroundColor: tint])
        label.frame = rect
        icon.tintColor = tint
        icon.frame = iconRect
    }

    private func applyReactions(_ b: BubblePlan) {
        // Each chip view keeps the emoji it showed, so a reaction added before an existing one does
        // not hand that existing chip's view to the newcomer (which would animate the wrong pill).
        if let keys = Self.reactionKeys(model), keys.count == b.reactions.count {
            var byKey: [String: ReactionChipView] = [:]
            for (k, v) in zip(chipKeys, reactionViews) where !k.isEmpty { byKey[k] = v }
            var spare = zip(chipKeys, reactionViews).filter { !keys.contains($0.0) }.map { $0.1 }
            var ordered: [ReactionChipView] = []
            for k in keys {
                if let v = byKey[k] { ordered.append(v); continue }
                if let v = spare.popLast() { ordered.append(v); continue }
                let v = ReactionChipView(); v.onScreenHint = mediaOnScreen; bubbleBox.addSubview(v); ordered.append(v)
            }
            reactionViews = ordered + spare
            chipKeys = keys + Array(repeating: "", count: spare.count)
        }
        while reactionViews.count < b.reactions.count {
            let v = ReactionChipView()
            v.onScreenHint = mediaOnScreen
            bubbleBox.addSubview(v)
            reactionViews.append(v)
            chipKeys.append("")
        }
        if Self.reactionKeys(model)?.count != b.reactions.count {
            chipKeys = Array(repeating: "", count: reactionViews.count)   // identity unknown this time
        }
        for (i, v) in reactionViews.enumerated() {
            guard i < b.reactions.count else { v.isHidden = true; continue }
            v.isHidden = false
            // Row coordinates → the bubble box's coordinates, because the chips are its subviews so
            // that they ride the reply swipe with it.
            v.frame = b.reactions[i].offsetBy(dx: -b.bubble.minX, dy: -b.bubble.minY)
            v.configure(b.reactionAttrs[i], mine: b.reactionMine[i],
                        onMyBubble: b.reactionsOnMyBubble,
                        faces: i < b.reactionFaces.count ? b.reactionFaces[i] : [],
                        freeform: b.reactionsFreeform, glass: b.glassReactions)
            // Half of a picture's pill lies ON the picture, and the picture view can be created after
            // the pill in a recycled cell, which would draw it over the pill's top half.
            bubbleBox.bringSubviewToFront(v)
        }
    }

    // MARK: - A reaction arriving or leaving
    //
    // ⛔ THE REFERENCE APP'S MOTION AND NUMBERS — owner, 2026-09-27: "copy the animation when I
    // react: the badge effect and the bubble animation, its maths and logic". Read from its source
    // (behaviour and numbers only; nothing of its code is here):
    //   · every change runs 0.4s on its list curve, a cubic bezier (0.38, 0.70, 0.125, 1.00): quick
    //     start, long soft landing, no overshoot;
    //   · a NEW pill scales 0.01 → 1 on that curve while fading 0 → 1 in 0.2s ease-in-out;
    //   · pills already there slide to their new places on the same 0.4s;
    //   · a REMOVED pill scales to 0.01 and fades out in 0.2s ease-in-out, then goes;
    //   · the bubble grows or shrinks on the 0.4s curve. Their list is upside down, so a message at
    //     the bottom keeps its bottom edge and grows UP, pushing the conversation above it up.
    // The list lands its final layout in one pass as always (see `refreshVisible`); everything here
    // is a layer animation FROM where things were, so no frame the list relies on is ever mid-flight.

    static let reactionDuration: CFTimeInterval = 0.4
    static let reactionCurve = CAMediaTimingFunction(controlPoints: 0.38, 0.7, 0.125, 1.0)
    /// Handed in by the list through the cell before each configure: true when a row that grows
    /// keeps its bottom edge still (a reader at the newest message), false when it grows down from a
    /// fixed top. Per row, not static: two chat screens alive during a push or pop each own theirs.
    /// Used by ONE apply and then put back to false (chat #39), so it must be handed in every time.
    var growsFromBottom = false

    /// The emoji shown by each entry of `reactionViews`, "" when unknown.
    private var chipKeys: [String] = []
    /// How much this row's bubble grew in its last reaction animation; the list reads it once to
    /// move the rest of the conversation with it (see `takeReactionGrowth`).
    private var pendingGrowth: CGFloat = 0
    func takeReactionGrowth() -> CGFloat { defer { pendingGrowth = 0 }; return pendingGrowth }
    /// Snapshots of leaving pills still fading out, so a recycle can take them away (chat #78).
    private var leavingSnaps: [UIView] = []

    /// Every reaction animation on this row's layers, at any depth: the bubble's own ("reaction.*"),
    /// the fill's shape and masks ("reactionGrow.*"), the chips, the body, and the date pill, divider
    /// and sender name above the box. Only those keys, so nothing else running here is touched.
    private static func dropReactionAnimations(_ l: CALayer) {
        for k in l.animationKeys() ?? [] where k.hasPrefix("reaction") { l.removeAnimation(forKey: k) }
        l.sublayers?.forEach(dropReactionAnimations)
    }

    /// The fade a date chip or the unread divider arrives with on a row already shown (`apply`).
    private static let chromeFadeKey = "chrome.arrive.opacity"

    private struct ReactionBefore {
        var bubble: CGRect
        var rowHeight: CGFloat
        var fillPath: UIBezierPath
        var rimPath: CGPath?
        var frames: [ObjectIdentifier: CGRect]      // bubble-box children, by view
        var chipFrames: [String: CGRect]            // surviving pills, by emoji
        var leaving: [(UIView, CGRect)]             // snapshots of pills about to go
        var arriving: Set<String>
        var mineBefore: Set<String>                 // the pills that were already mine
        var chipLooks: [String: (text: NSAttributedString?, color: UIColor?)] = [:]   // surviving pills, as drawn
        var words: WordsBefore? = nil               // set when the words changed (an edit)
        var shareShown = false                      // a channel post's share button was on screen
    }

    /// The words and footer as drawn before an edit, with pictures of them to fade out.
    private struct WordsBefore {
        var bodyText: NSAttributedString?
        var bodyFrame: CGRect
        var bodySnap: UIView?
        var metaText: NSAttributedString?
        var metaFrame: CGRect
        var metaSnap: UIView?
    }

    /// What an edit can change on this body: the words, or the caption of a picture or album
    /// ("" = none), with their bold. nil = a body an edit never reaches.
    private static func editableWords(_ b: BubbleBody) -> String? {
        switch b {
        case .text(let t): return t.text + "|\(t.bold)"
        case .jumbomoji(let e): return e
        case .tombstone(let w): return w
        case .media(let mb): return (mb.caption?.text ?? "") + "|\(mb.caption?.bold ?? [])"
        case .album(let ab): return (ab.caption?.text ?? "") + "|\(ab.caption?.bold ?? [])"
        default: return nil
        }
    }

    /// A photo or album deleted for everyone: it lands as the tombstone at once. Easing it would
    /// leave a big empty bubble shrinking down to the one-line notice.
    private static func pictureBecameTombstone(_ old: BubbleBody, _ new: BubbleBody) -> Bool {
        guard case .tombstone = new else { return false }
        switch old {
        case .media, .album: return true
        default: return false
        }
    }

    private func captureWords() -> WordsBefore {
        func shot(_ v: UIView, _ f: CGRect) -> UIView? {
            guard !v.isHidden, f.width > 0.5, f.height > 0.5 else { return nil }
            return v.snapshotView(afterScreenUpdates: false)
        }
        let bf = Self.drawnFrame(bodyLabel), mf = Self.drawnFrame(metaLabel)
        return WordsBefore(bodyText: bodyLabel.attributedText, bodyFrame: bf, bodySnap: shot(bodyLabel, bf),
                           metaText: metaLabel.attributedText, metaFrame: mf, metaSnap: shot(metaLabel, mf))
    }

    private static func reactionKeys(_ m: MessageRowModel?) -> [String]? {
        guard let m, case .bubble(let row) = m.content else { return nil }
        return row.reactions.map(\.emoji)
    }

    private static func reactionChips(_ m: MessageRowModel?) -> [ReactionChip]? {
        guard let m, case .bubble(let row) = m.content else { return nil }
        return row.reactions
    }

    /// ⛔ WHERE A VIEW IS DRAWN, NOT WHERE IT WILL END. Owner, 2026-10-25: a group reaction grew,
    /// shrank and grew again. A second pass can land while the first growth is still running (the
    /// listener's echo, a face resolving, a second tap), and capturing the MODEL frame there meant
    /// the new animation started from the previous animation's end: everything jumped there, then
    /// eased back. The reference app starts every transition from the current presented value.
    /// Bounds and position, never `frame`, so a pill's arrival scale or a swipe's translation is
    /// not read as a size.
    private static func drawnFrame(_ v: UIView) -> CGRect {
        guard let keys = v.layer.animationKeys(), keys.contains(where: { $0.hasPrefix("reaction") }),
              let p = v.layer.presentation() else { return v.frame }
        let s = p.bounds.size, c = p.position
        return CGRect(x: c.x - s.width * v.layer.anchorPoint.x, y: c.y - s.height * v.layer.anchorPoint.y,
                      width: s.width, height: s.height)
    }

    private func captureBefore(_ ob: BubblePlan, oldKeys: [String], newKeys: [String]) -> ReactionBefore {
        var frames: [ObjectIdentifier: CGRect] = [:]
        let chipSet = Set(reactionViews.map(ObjectIdentifier.init))
        for v in bubbleBox.subviews where !v.isHidden && !chipSet.contains(ObjectIdentifier(v)) {
            frames[ObjectIdentifier(v)] = Self.drawnFrame(v)
        }
        var chipFrames: [String: CGRect] = [:]
        var leaving: [(UIView, CGRect)] = []
        var looks: [String: (text: NSAttributedString?, color: UIColor?)] = [:]
        for (k, v) in zip(chipKeys, reactionViews) where !k.isEmpty && !v.isHidden {
            if newKeys.contains(k) {
                chipFrames[k] = Self.drawnFrame(v)
                looks[k] = (v.shownText, v.backgroundColor)
            } else if let snap = v.snapshotView(afterScreenUpdates: false) {
                leaving.append((snap, v.frame))
            }
        }
        // The bubble and its outline as drawn: mid-growth, the in-flight shape (see `drawnFrame`).
        let midFlight = bubbleBox.layer.animation(forKey: "reaction.bounds.size") != nil
        let shownBubble = midFlight ? Self.drawnFrame(bubbleBox) : ob.bubble
        let rimPath: CGPath? = rim.shape.animation(forKey: "reaction.path") != nil
            ? (rim.shape.presentation()?.path ?? rim.shape.path) : rim.shape.path
        return ReactionBefore(bubble: shownBubble, rowHeight: plan?.height ?? 0,
                              fillPath: fill.shownPath, rimPath: rimPath,
                              frames: frames, chipFrames: chipFrames, leaving: leaving,
                              arriving: Set(newKeys).subtracting(oldKeys),
                              mineBefore: Set((Self.reactionChips(model) ?? []).filter(\.mine).map(\.emoji)),
                              chipLooks: looks,
                              shareShown: shareButton.map { !$0.isHidden && $0.frame != .zero } ?? false)
    }

    private func animateReactionChange(from old: ReactionBefore, to nb: BubblePlan) {
        let dur = Self.reactionDuration, curve = Self.reactionCurve
        func add(_ layer: CALayer, _ key: String, _ from: Any, duration: CFTimeInterval = dur,
                 timing: CAMediaTimingFunction = curve) {
            let a = CABasicAnimation(keyPath: key)
            a.fromValue = from
            a.duration = duration
            a.timingFunction = timing
            layer.add(a, forKey: "reaction.\(key)")
        }
        func move(_ v: UIView, from f: CGRect) {
            guard f != v.frame else { return }
            add(v.layer, "bounds.size", NSValue(cgSize: f.size))
            add(v.layer, "position", NSValue(cgPoint: CGPoint(x: f.midX, y: f.midY)))
        }
        // ⛔ THE ROW'S GROWTH, NOT THE BUBBLE'S — owner, 2026-09-27, a photo reacted to: "the other
        // messages flash for a second". The list moves its neighbours by how much the whole ROW changed.
        // On a text message that equals the bubble's change; on a photo or GIF the pill hangs below
        // the picture, the row grows by the overhang and the bubble box by nothing at all, so this
        // used to report zero and the neighbours the list had already moved got no animation back —
        // they snapped. The row's height is the number the list actually moved everything by.
        let grow = (plan?.height ?? old.rowHeight) - old.rowHeight
        // Where the old bubble sat in THIS pass's coordinates. The list moved the row by the row's
        // growth when it kept the bottom still, so everything in it is that much lower here.
        let oldRect = growsFromBottom ? old.bubble.offsetBy(dx: 0, dy: grow) : old.bubble
        if oldRect != nb.bubble {
            add(bubbleBox.layer, "bounds.size", NSValue(cgSize: oldRect.size))
            add(bubbleBox.layer, "position", NSValue(cgPoint: CGPoint(x: oldRect.midX, y: oldRect.midY)))
            let oldLocal = CGRect(origin: .zero, size: old.bubble.size)
            move(fill, from: oldLocal)
            fill.animateGeometry(fromPath: old.fillPath, fromSize: old.bubble.size, duration: dur, timing: curve)
            if let rp = old.rimPath {
                move(rim, from: oldLocal); add(rim.shape, "path", rp)
                move(highlight, from: oldLocal); add(highlight.shape, "path", rp)
            }
            // ⛔ THE PICTURE'S CUT-OUT RIDES THE SAME CURVE (owner 2026-10-29, a frame of his
            // recording: un-reacting on a photo with a caption showed the white card already small
            // inside a still-large dark outline). The media view is clipped by the bubble's path
            // (`bubbleMask`), set at the FINAL size; its frame eased but the mask did not, so the
            // card snapped while the rim eased. The mask's path now eases from the old shape.
            // (Not a plain picture's: that mask is the picture's own shape and does not grow, 2026-12-25.)
            if nb.fill != .clear, let mv = mediaView, !mv.isHidden, let m = mv.layer.mask as? CAShapeLayer {
                let from = nb.isCapsule ? BubbleShape.capsulePath(old.bubble.size)
                                        : BubbleShape.path(old.bubble.size, nb.radii, continuous: true)
                add(m, "path", from.cgPath)
            }
        }
        // ⛔ AND THE ROW'S OWN CHROME ABOVE THE BUBBLE — owner, 2026-09-27, a frame of his recording:
        // the date pill over this row sat ON the bubble mid-animation. When the bubble grows from its
        // bottom, the list has moved this whole row by `grow`, so the date pill, divider and sender
        // name above the box jumped at once while the box was still easing from its old top. They
        // ride the same curve from where they were.
        //
        // ⛔ AND THE NAME INSIDE THE BUBBLE'S TOP. Owner, 2026-10-25, a frozen frame of a group
        // reaction: the sender's name already above and outside the bubble, an empty gap where it had
        // been. The name, mark, role tag and forwarded line live on the ROW, not in `bubbleBox`
        // (`liftOverlays`), and they sit inside the bubble's top, so the old "above the box" test
        // never picked them: they took their final place at once while the box eased. They move with
        // the bubble's TOP edge, the sender's photo with its BOTTOM edge, all on the box's own curve,
        // the way the reference app moves its name node inside the bubble's one transition.
        let topDY = oldRect.minY - nb.bubble.minY, bottomDY = oldRect.maxY - nb.bubble.maxY
        let riders = liftOverlays
        for v in subviews where v !== bubbleBox && !v.isHidden {
            let dy: CGFloat
            if riders.contains(where: { $0 === v }) || v.frame.maxY <= nb.bubble.minY + 1 {
                dy = topDY
            } else if v === avatarView {
                // Beside the first line in a plain chat, on the bubble's bottom edge otherwise.
                if case .bubble(let row)? = model?.content, row.plain { dy = topDY } else { dy = bottomDY }
            } else {
                continue
            }
            if abs(dy) > 0.5 { add(v.layer, "transform.translation.y", dy) }
        }
        // ⛔ THE SHARE BUTTON RIDES THE BUBBLE'S BOTTOM CORNER (owner 2026-11-21, a playlist opening:
        // the button beside the post sat at the final bottom while the bubble was still small). It
        // is a row subview off the bubble's bottom-right, so it moves with that corner on the box's
        // curve. Only one that was already showing; a new one fades in where it lands.
        if old.shareShown, let sb = shareButton, !sb.isHidden {
            let rightDX = oldRect.maxX - nb.bubble.maxX
            if abs(bottomDY) > 0.5 { add(sb.layer, "transform.translation.y", bottomDY) }
            if abs(rightDX) > 0.5 { add(sb.layer, "transform.translation.x", rightDX) }
        }
        // Everything else in the bubble (text, time, ticks, media) glides from where it was.
        // An edit's words and changed footer are not resized (a label's bounds easing stretches
        // its text); they cross-fade below instead.
        let words = old.words
        let metaChanged = words.map { $0.metaText != metaLabel.attributedText } ?? false
        for v in bubbleBox.subviews where !v.isHidden {
            if words != nil, v === bodyLabel { continue }
            if metaChanged, v === metaLabel { continue }
            if let f = old.frames[ObjectIdentifier(v)], v !== fill, v !== rim, v !== highlight { move(v, from: f) }
        }
        if let words {
            crossfadeWords(words, metaChanged: metaChanged, dh: nb.bubble.height - old.bubble.height,
                           boxDX: oldRect.minX - nb.bubble.minX, boxDY: oldRect.minY - nb.bubble.minY)
        }
        // How far the bubble box starts from where it ends (its top-left, in row coordinates). A new
        // pill is a subview of the box, so it would ride that slide and start `grow` too low: owner,
        // 2026-09-27, a new heart drawn over the message below. It is held at its final place instead.
        let boxDX = oldRect.minX - nb.bubble.minX, boxDY = oldRect.minY - nb.bubble.minY
        for (k, v) in zip(chipKeys, reactionViews) where !v.isHidden && !k.isEmpty {
            if old.arriving.contains(k) {
                add(v.layer, "transform.scale", 0.01)
                add(v.layer, "opacity", 0, duration: 0.2, timing: CAMediaTimingFunction(name: .easeInEaseOut))
                if abs(boxDY) > 0.5 { add(v.layer, "transform.translation.y", -boxDY) }
                if abs(boxDX) > 0.5 { add(v.layer, "transform.translation.x", -boxDX) }
            } else if let f = old.chipFrames[k] {
                move(v, from: f)
                if let look = old.chipLooks[k] { v.animateChange(fromText: look.text, fromColor: look.color) }
            }
        }
        for (snap, f) in old.leaving {
            snap.frame = f
            bubbleBox.addSubview(snap)
            leavingSnaps.append(snap)
            UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseInOut]) {
                snap.transform = CGAffineTransform(scaleX: 0.01, y: 0.01)
                snap.alpha = 0
            } completion: { [weak self] _ in
                snap.removeFromSuperview()
                self?.leavingSnaps.removeAll { $0 === snap }
            }
        }
        playMyReactionFlair(old)
        pendingGrowth = grow
    }

    /// An edit's words: the old ones fade out where they were drawn, the new ones fade in. Words
    /// that were there before start from the old top-left corner (they read from there), the footer
    /// from the old bottom-right one; a caption that is new is held at its final place on screen
    /// while the bubble grows round it, and a caption that went rides the bubble's bottom edge out.
    private func crossfadeWords(_ w: WordsBefore, metaChanged: Bool, dh: CGFloat, boxDX: CGFloat, boxDY: CGFloat) {
        let dur = Self.reactionDuration, curve = Self.reactionCurve
        let fade = CAMediaTimingFunction(name: .easeInEaseOut)
        let fadeTime: CFTimeInterval = 0.2
        func add(_ layer: CALayer, _ key: String, _ from: Any, duration: CFTimeInterval = dur,
                 timing: CAMediaTimingFunction = curve) {
            let a = CABasicAnimation(keyPath: key)
            a.fromValue = from
            a.duration = duration
            a.timingFunction = timing
            layer.add(a, forKey: "reaction.\(key)")
        }
        func fadeOut(_ snap: UIView, at f: CGRect, slideY: CGFloat) {
            snap.frame = f
            bubbleBox.insertSubview(snap, belowSubview: rim)   // under the rim and the jump flash
            leavingSnaps.append(snap)
            if abs(slideY) > 0.5 {
                let a = CABasicAnimation(keyPath: "position.y")
                a.fromValue = f.midY
                a.toValue = f.midY + slideY
                a.duration = dur
                a.timingFunction = curve
                a.fillMode = .forwards
                a.isRemovedOnCompletion = false
                snap.layer.add(a, forKey: "reaction.leave.position")
            }
            UIView.animate(withDuration: fadeTime, delay: 0, options: [.curveEaseInOut]) {
                snap.alpha = 0
            } completion: { [weak self] _ in
                snap.removeFromSuperview()
                self?.leavingSnaps.removeAll { $0 === snap }
            }
        }
        let had = w.bodyFrame.width > 0.5 && w.bodyFrame.height > 0.5
        let nf = bodyLabel.frame
        let has = !bodyLabel.isHidden && nf.width > 0.5 && nf.height > 0.5
        if let snap = w.bodySnap { fadeOut(snap, at: w.bodyFrame, slideY: has ? 0 : dh) }
        if has {
            add(bodyLabel.layer, "opacity", Float(0), duration: fadeTime, timing: fade)
            if had {
                let from = CGPoint(x: w.bodyFrame.minX + nf.width / 2, y: w.bodyFrame.minY + nf.height / 2)
                if abs(from.x - nf.midX) > 0.5 || abs(from.y - nf.midY) > 0.5 {
                    add(bodyLabel.layer, "position", NSValue(cgPoint: from))
                }
            } else {
                if abs(boxDY) > 0.5 { add(bodyLabel.layer, "transform.translation.y", -boxDY) }
                if abs(boxDX) > 0.5 { add(bodyLabel.layer, "transform.translation.x", -boxDX) }
            }
        }
        guard metaChanged, !metaLabel.isHidden else { return }
        let mf = metaLabel.frame
        if let snap = w.metaSnap {
            fadeOut(snap, at: w.metaFrame, slideY: 0)
            let from = CGPoint(x: w.metaFrame.maxX - mf.width / 2, y: w.metaFrame.maxY - mf.height / 2)
            if abs(from.x - mf.midX) > 0.5 || abs(from.y - mf.midY) > 0.5 {
                add(metaLabel.layer, "position", NSValue(cgPoint: from))
            }
        }
        add(metaLabel.layer, "opacity", Float(0), duration: fadeTime, timing: fade)
    }

    // MARK: - My own reaction landing (owner 2026-10-29: "our own animation, not copied")
    //
    // Ours, on top of the pill motion above, and ONLY for a pick I just made (a pill that was not
    // mine and now is): other people's reactions arriving stay quiet. "Drop and ripple":
    //   - the emoji flies from where I picked it (the bar's emoji, or my double-tap point) along a
    //     short arc into its pill (`ReactionFlight`); with no recorded origin there is no flight;
    //   - the pill lands with a small overshoot (1, 1.22, 0.94, 1), after the flight if any;
    //   - a big copy of the emoji swells above the pill and sinks back in, with small copies
    //     spraying out (`ripple`, 2026-10-30). Core Animation on system emoji; no artwork borrowed.
    // Reduce Motion skips all of it (no `before` is captured then).

    /// Ripple, dots and flying emoji still on screen, so a recycle can take them away.
    private var fxLayers: [CALayer] = []
    private var fxViews: [UIView] = []

    private func playMyReactionFlair(_ old: ReactionBefore) {
        guard window != nil, ReactionFlight.recentLocal, let chips = Self.reactionChips(model) else { return }
        for chip in chips where chip.mine && !chip.isAdd && !old.mineBefore.contains(chip.emoji) {
            guard let j = chipKeys.firstIndex(of: chip.emoji), j < reactionViews.count else { continue }
            let v = reactionViews[j]
            guard !v.isHidden else { continue }
            // ⛔ THE FLIGHT AND THE BURST ARE AIMED A BEAT LATER (owner 2026-10-29, his recording next
            // to the reference app's: the heart flew past the message to the composer and the chip
            // appeared somewhere else). At this moment the row has its new size but the list has not
            // yet moved it into place, so the pill's spot on screen is not where it will settle.
            // The pill is held hidden for the flight now; where to fly is asked once layout is done.
            // ⛔ A CUSTOM EMOJI DOES NOT FLY (owner 2026-11-06: "react badge is appearing late"). Its
            // flying copy has to unpack and decode its animation first, so it travelled blank and the
            // pill, held back for the flight, showed up late. The pill pops at once with its burst.
            let taken = ReactionFlight.take(chip.emoji)   // taken either way, so it cannot go stale
            let from = CustomReaction.isCustom(chip.emoji) ? nil : taken
            let settle: CFTimeInterval = 0.06
            // The pill is solid as the emoji lands, not after it (owner 2026-11-01: the bubble had
            // grown, an empty gap sat there, and the pill came late). Its fade takes 0.22 s.
            let delay = from == nil ? 0 : max(0, ReactionFlight.duration + settle - 0.22)
            popPill(v, arriving: old.arriving.contains(chip.emoji), delay: delay)
            let emoji = chip.emoji
            DispatchQueue.main.asyncAfter(deadline: .now() + settle) { [weak self, weak v] in
                guard let self, let v, self.window != nil, !v.isHidden else { return }
                self.layoutIfNeeded()
                if let from { _ = self.flyIn(emoji, from: from, to: v) }
                self.ripple(around: v, emoji: emoji, delay: from == nil ? 0 : ReactionFlight.duration)
            }
            break   // one pick per person per message
        }
    }

    private func popPill(_ v: UIView, arriving: Bool, delay: CFTimeInterval) {
        let begin = CACurrentMediaTime() + delay
        let pop = CAKeyframeAnimation(keyPath: "transform.scale")
        // ⛔ NOT FROM A DOT (owner 2026-10-29: "you see the small one, round and black, while it
        // grows; not cool"). A new pill starts at 0.5, not 0.01, and is see-through until it is
        // nearly full size (the fade below), so its solid fill never shows as a swelling blob.
        pop.values = [arriving ? 0.5 : 1.0, 1.18, 0.95, 1.0]
        pop.keyTimes = [0, 0.45, 0.75, 1]
        pop.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeInEaseOut),
                               CAMediaTimingFunction(name: .easeInEaseOut)]
        pop.duration = 0.45
        pop.beginTime = begin
        pop.fillMode = .backwards
        // Same key as the arrival scale above, so it REPLACES it rather than fighting it.
        v.layer.add(pop, forKey: "reaction.transform.scale")
        if arriving {
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0, 0, 1]
            fade.keyTimes = [0, 0.2, 0.5]
            fade.duration = 0.45
            fade.beginTime = begin
            fade.fillMode = .backwards
            v.layer.add(fade, forKey: "reaction.opacity")
        }
    }

    // ⛔ THE BIG EMOJI AND ITS SHOWER (owner 2026-10-30: "copy the reference app's reaction
    // animation"). Its motion, rebuilt with the system emoji; none of its artwork. The picked emoji
    // swells to a large copy just above its pill, holds a beat, then sinks back into the pill,
    // while small copies of it spray out around the pill and fade. It plays in the window so it
    // can spill past the bubble, the row and the bars.
    private func ripple(around v: UIView, emoji: String, delay: CFTimeInterval) {
        guard let win = window, let chip = v as? ReactionChipView else { return }
        let center = chip.convert(chip.emojiPoint, to: win)
        let begin = CACurrentMediaTime() + delay
        chip.playCustomOnce(after: delay)
        // ⛔ NO BIG COPY (owner 2026-10-31: "every time a big emoji appears, fix"). The swelling copy
        // above the pill is gone; the pill's own pop and the small spray are the whole effect.

        // Seven small copies, all the way round, a little more upward than down.
        for i in 0..<7 {
            let a = (CGFloat(i) / 7 * 360 + CGFloat.random(in: -18...18)) * .pi / 180
            let dist = CGFloat.random(in: 44...72)
            let end = CGPoint(x: center.x + cos(a) * dist, y: center.y - 30 + sin(a) * dist * 0.8)
            let bit = fxLabel(emoji, size: CGFloat.random(in: 16...22), at: center, in: win)
            let move = CABasicAnimation(keyPath: "position")
            move.fromValue = NSValue(cgPoint: CGPoint(x: center.x, y: center.y - 30))
            move.toValue = NSValue(cgPoint: end)
            move.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.3, 1)
            let size = CAKeyframeAnimation(keyPath: "transform.scale")
            size.values = [0.3, 1.1, 0.5]
            size.keyTimes = [0, 0.3, 1]
            let turn = CABasicAnimation(keyPath: "transform.rotation.z")
            turn.fromValue = 0
            turn.toValue = CGFloat.random(in: -0.6...0.6)
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0, 1, 1, 0]
            fade.keyTimes = [0, 0.12, 0.6, 1]
            let pg = CAAnimationGroup()
            pg.animations = [move, size, turn, fade]
            pg.duration = 0.8
            pg.beginTime = begin + 0.1
            pg.fillMode = .backwards
            playFX(bit, pg, life: delay + 0.1 + pg.duration)
        }
    }

    /// One emoji of the effect, invisible until its animation shows it, never in the way of a touch.
    private func fxLabel(_ emoji: String, size: CGFloat, at p: CGPoint, in win: UIWindow) -> UIView {
        let l = Self.emojiCopy(emoji, size: size)
        l.center = p
        l.isUserInteractionEnabled = false
        l.layer.opacity = 0
        win.addSubview(l)
        fxViews.append(l)
        return l
    }

    /// A loose copy of an emoji for the effects: a custom one plays as it moves.
    private static func emojiCopy(_ emoji: String, size: CGFloat) -> UIView {
        if CustomReaction.isCustom(emoji) {
            let side = size * 1.2
            let v = CustomReactionView(frame: CGRect(x: 0, y: 0, width: side, height: side))
            v.show(emoji, motion: .loop(step: 2))
            return v
        }
        let l = UILabel()
        l.text = emoji
        l.font = .systemFont(ofSize: size)
        l.sizeToFit()
        return l
    }

    private func playFX(_ v: UIView, _ a: CAAnimation, life: CFTimeInterval) {
        v.layer.add(a, forKey: "reactionFX")
        DispatchQueue.main.asyncAfter(deadline: .now() + life + 0.05) { [weak self, weak v] in
            guard let v else { return }
            v.removeFromSuperview()
            self?.fxViews.removeAll { $0 === v }
        }
    }

    /// The emoji travelling from where it was picked to its pill, in the window. False when there is
    /// nowhere sensible to fly from (no window, or a start point off this screen).
    private func flyIn(_ emoji: String, from screenPoint: CGPoint, to v: UIView) -> Bool {
        guard let win = window, let chip = v as? ReactionChipView else { return false }
        let start = win.convert(screenPoint, from: win.screen.coordinateSpace)
        guard win.bounds.insetBy(dx: -20, dy: -20).contains(start) else { return false }
        let end = chip.convert(chip.emojiPoint, to: win)
        let label = Self.emojiCopy(emoji, size: 30)
        label.center = end
        label.isUserInteractionEnabled = false
        let endScale = max(0.3, min(1, chip.emojiFontSize / 30))
        label.transform = CGAffineTransform(scaleX: endScale, y: endScale)
        label.alpha = 0   // shown only by the flight; it never sits on the pill by itself
        win.addSubview(label)
        fxViews.append(label)

        let dur = ReactionFlight.duration
        let path = UIBezierPath()
        path.move(to: start)
        let lift = min(70, max(30, abs(end.y - start.y) * 0.35))
        path.addQuadCurve(to: end, controlPoint: CGPoint(x: (start.x + end.x) / 2, y: min(start.y, end.y) - lift))
        let travel = CAKeyframeAnimation(keyPath: "position")
        travel.path = path.cgPath
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1.15
        scale.toValue = endScale
        let show = CABasicAnimation(keyPath: "opacity")
        show.fromValue = 1
        show.toValue = 1
        let g = CAAnimationGroup()
        g.animations = [travel, scale, show]
        g.duration = dur
        g.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.2, 1)
        label.layer.add(g, forKey: "reactionFX")
        DispatchQueue.main.asyncAfter(deadline: .now() + dur) { [weak self, weak label] in
            guard let label else { return }
            label.removeFromSuperview()
            self?.fxViews.removeAll { $0 === label }
        }
        return true
    }

    private func applyFailBadge(_ b: BubblePlan) {
        guard let rect = b.failBadge else { failBadge?.isHidden = true; return }
        let icon = failBadge ?? {
            // Their `error-circle`: an outlined ring with an exclamation, drawn at the badge's full
            // 24pt box. `contentMode = .center` keeps the glyph at its own size, as theirs does.
            // ⛔ A SYSTEM MENU BUTTON — owner, 2026-10-06: the "Message not sent" box just popped in,
            // with none of iOS 26's opening motion. An arrowless popover has no source to grow from;
            // a button's own menu grows out of the button, which is the system animation he means.
            // The items are asked for at tap time (`failMenuItems`), so a reused cell never shows a
            // stale row's actions.
            let v = UIButton(type: .system)
            v.setImage(UIImage(systemName: "exclamationmark.circle",
                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 21, weight: .regular)),
                       for: .normal)
            v.tintColor = BubblePalette.failRed
            v.showsMenuAsPrimaryAction = true
            v.menu = UIMenu(title: "Message not sent", children: [
                UIDeferredMenuElement.uncached { [weak self] done in done(self?.failMenuItems?() ?? []) }
            ])
            addSubview(v); failBadge = v; return v
        }()
        icon.isHidden = false
        // The 40pt finger target `hitsFailBadge` has always promised; the glyph stays centred at 24.
        icon.frame = rect.insetBy(dx: -8, dy: -8)
    }

    // MARK: - Helpers

    private func isMe(_ m: MessageRowModel) -> Bool {
        if case .bubble(let b) = m.content { return b.isMe }
        return false
    }

    private func metaChrome(_ m: MessageRowModel) -> MetaChrome {
        if case .bubble(let b) = m.content { return b.meta }
        return MetaChrome(timeText: "", edited: false, tick: .none, bornAt: nil)
    }

    /// The spinning sending indicator, drawn over the footer's tick slot.
    ///
    /// ⚠️ A SEPARATE VIEW, not the label's attachment: an attachment cannot rotate, and rotating
    /// the whole footer would spin the timestamp with it.
    /// ⛔ THE DISAPPEARING-MESSAGE TIMER, beside the timestamp — owner's decision, 2026-08-28.
    ///
    /// Disappearing messages have been live server-side and the row said nothing at all about it: a
    /// message with two minutes left looked exactly like one that stays forever. Theirs puts a
    /// shrinking hourglass in the footer for this, and it is not a decoration — the whole feature is
    /// the fact that this message is going away.
    ///
    /// ⚠️ DRAWN OVER THE FOOTER, ADDING NO WIDTH AND NO HEIGHT. It sits in the room
    /// `BubbleText.footerWidth` counts for it, exactly as the sending clock does, so the bubble does not resize
    /// while the timer runs. A footer that re-measured every second would re-bloom every expiring row
    /// on screen, once a second, which is the failure mode this file's own notes keep warning about.
    ///
    /// ⚠️ AND IT IS REDRAWN, NOT ANIMATED. A CADisplayLink or a per-second timer per row would mean
    /// dozens of live timers in a busy chat. The fraction is recomputed whenever the row is
    /// configured or repainted — which already happens on every land, tick and scroll — and the
    /// remaining time is coarse enough that a second's lag is invisible.
    private func setExpiryTimer(_ expiresAt: Date?, bornAt: Date?, over b: BubblePlan) {
        // ⛔ RETIRED 2026-09-29: the icon is drawn inside the footer text now, between the time and
        // the tick (`BubbleText.meta`). This view stays hidden so a reused cell never shows both.
        expiryRing?.isHidden = true
    }

    private func setSendingSpin(_ on: Bool, over b: BubblePlan) {
        guard on else {
            sendingSpinner?.layer.removeAllAnimations()
            sendingSpinner?.isHidden = true
            return
        }
        let v = sendingSpinner ?? {
            let x = UIImageView(image: UIImage(systemName: "clock",
                                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 9, weight: .semibold)))
            x.contentMode = .center
            bubbleBox.addSubview(x)
            sendingSpinner = x
            return x
        }()
        v.isHidden = false
        v.tintColor = b.metaColor
        // Over the tick, at the footer's trailing edge.
        // ⛔ CENTRED ON THE DIGITS, NOT ON THE LINE BOX — owner, 2026-09-29: "the pending clock sits
        // higher than the time". `meta.midY` is the middle of the whole line box, whose height is
        // not the digits' (the line carries more room above the cap height than below the
        // baseline), so the clock rode high. The tick attachment it stands in for is centred on the
        // cap height (`BubbleText.meta`); this uses the same point: baseline − capHeight / 2, with
        // the baseline found from the line's bottom and the font's descender.
        let side: CGFloat = 10
        let f = BubbleMetrics.metaFont
        let baseline = b.meta.maxY + f.descender          // descender is negative
        let centreY = baseline - f.capHeight / 2
        v.frame = CGRect(x: b.meta.maxX - side, y: centreY - side / 2, width: side, height: side)
        bubbleBox.bringSubviewToFront(v)
        guard v.layer.animation(forKey: "spin") == nil else { return }
        // Their numbers, verbatim: one full turn, one second, cumulative, forever.
        let a = CABasicAnimation(keyPath: "transform.rotation.z")
        a.toValue = CGFloat.pi * 2
        a.duration = 1
        a.isCumulative = true
        a.repeatCount = .greatestFiniteMagnitude
        v.layer.add(a, forKey: "spin")
    }

    /// Hit-test a tapped link inside the body, in this view's coordinates.
    func link(at point: CGPoint) -> URL? { linkRun(at: point)?.url }

    /// The tapped link run, with whether its address is hidden behind other words.
    func linkRun(at point: CGPoint) -> BubbleText.LinkRun? {
        guard let p = plan, case .bubble(let b) = p.body else { return nil }
        let inBubble = CGPoint(x: point.x - b.bubble.minX, y: point.y - b.bubble.minY)
        if !b.links.isEmpty, b.text.contains(inBubble) {
            return Self.linkRun(at: inBubble, rect: b.text, attr: b.bodyAttr, links: b.links)
        }
        // A photo, video or album caption (2026-11-20): its links and #tags are drawn tappable,
        // so they answer a tap like the text bubble's. The rects are in bubble coordinates.
        if let m = b.mediaPlan, !m.captionLinks.isEmpty, let rect = m.captionText, let attr = m.captionAttr,
           rect.contains(inBubble) {
            return Self.linkRun(at: inBubble, rect: rect, attr: attr, links: m.captionLinks)
        }
        if let a = b.albumPlan, !a.captionLinks.isEmpty, let rect = a.captionText, let attr = a.captionAttr,
           rect.contains(inBubble) {
            return Self.linkRun(at: inBubble, rect: rect, attr: attr, links: a.captionLinks)
        }
        return nil
    }

    /// The run under `inBubble` in text laid out at `rect` (bubble coordinates).
    private static func linkRun(at inBubble: CGPoint, rect: CGRect, attr: NSAttributedString,
                                links: [BubbleText.LinkRun]) -> BubbleText.LinkRun? {
        let local = CGPoint(x: inBubble.x - rect.minX, y: inBubble.y - rect.minY)

        let storage = NSTextStorage(attributedString: attr)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: rect.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        container.maximumNumberOfLines = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)

        let index = manager.characterIndex(for: local, in: container,
                                           fractionOfDistanceBetweenInsertionPoints: nil)
        // `characterIndex` clamps to the nearest glyph, so a tap past the end of a line would
        // "hit" the last link on it. Reject anything outside the glyph's own rect. It also returns
        // `length` for a tap past the very end, where a 1-character range would be out of bounds.
        guard index < storage.length else { return nil }
        let glyphRange = manager.glyphRange(forCharacterRange: NSRange(location: index, length: 1),
                                            actualCharacterRange: nil)
        let box = manager.boundingRect(forGlyphRange: glyphRange, in: container)
        guard box.contains(local) else { return nil }
        return links.first { NSLocationInRange(index, $0.range) }
    }

    /// Is this point on the reply quote? A tap there jumps to the original rather than opening.
    func hitsQuote(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body, let q = b.quote else { return false }
        return q.offsetBy(dx: b.bubble.minX, dy: b.bubble.minY).contains(point)
    }

    /// A tap on media that is not on the phone yet belongs to its download (start / cancel / retry),
    /// not to the viewer. False when the file is here and the tap should open it as before.
    /// `point`: the tap in this view's coordinates, when known (a video's corner pill is the
    /// download's; the rest of the video opens the player).
    /// VoiceOver's "Download" / "Cancel download" for a video not on the phone (its middle opens
    /// the player, so the activation alone could no longer reach the download).
    var videoDownloadActionName: String? {
        guard let mediaView, !mediaView.isHidden else { return nil }
        return mediaView.videoDownloadActionName
    }
    func toggleVideoDownload() -> Bool { mediaView?.toggleVideoDownload() ?? false }

    func handleMediaDownloadTap(at point: CGPoint? = nil) -> Bool {
        guard let mediaView else { return false }
        return mediaView.handleDownloadTap(at: point.map { mediaView.convert($0, from: self) })
    }

    /// 2026-10-17 chat stickers: see `MessageRowCell.setOnScreen`.
    func setMediaOnScreen(_ on: Bool) {
        mediaOnScreen = on
        mediaView?.setOnScreen(on)
        emojiGlyphs.setOnScreen(on)   // custom emoji in the words move only on screen (owner 2026-11-28)
        inkView?.setOnScreen(on)      // Invisible Ink's dust moves only on screen (owner 2026-11-29)
        for v in reactionViews { v.onScreenHint = on }
    }
    /// The last on-screen word from the cell, handed to reaction pills made after it.
    private var mediaOnScreen = true
    var stickerBytes: Data? { mediaView?.isHidden == false ? mediaView?.stickerBytes : nil }
    /// The same for one album tile.
    func handleAlbumDownloadTap(tile i: Int, at point: CGPoint? = nil) -> Bool {
        guard let albumView else { return false }
        return albumView.handleDownloadTap(tile: i, at: point.map { albumView.convert($0, from: self) })
    }

    /// Is this point on the picture? A tap there opens the viewer; a tap on the CAPTION does not,
    /// which is why this asks about the media rect and not about the whole bubble.
    func hitsMedia(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body, let media = b.mediaPlan else { return false }
        return media.media.offsetBy(dx: b.bubble.minX, dy: b.bubble.minY).contains(point)
    }

    /// The channel chip on a hidden-text quote's media or album (owner 2026-11-21): a tap there opens
    /// the quoted post; the rest of the media opens the viewer (`hitsMedia`, `albumTileIndex`).
    func hitsQuoteChip(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body else { return false }
        let host: UIView?
        let chip: CGRect?
        if b.mediaPlan != nil {
            host = mediaView; chip = mediaView?.quoteChipFrame
        } else if b.albumPlan != nil {
            host = albumView; chip = albumView?.quoteChipFrame
        } else {
            return false
        }
        guard let host, !host.isHidden, let chip else { return false }
        // A little slack round the 28pt capsule, as a finger lands.
        return host.convert(chip.insetBy(dx: -6, dy: -6), to: self).contains(point)
    }

    /// The caption block of a photo, video or album bubble (never the picture). A double tap there
    /// reacts like on any text message; on the picture it stays off so a single tap opens at once
    /// (owner, 2026-09-29: "image with caption, double tap on the caption does not react").
    func hitsMediaCaption(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body else { return false }
        let caption = b.mediaPlan?.caption ?? b.albumPlan?.caption
        guard let c = caption else { return false }
        return c.offsetBy(dx: b.bubble.minX, dy: b.bubble.minY).contains(point)
    }

    /// A channel article's card: the whole bubble opens the reader, except the parts below it that
    /// have their own taps (reactions, the Replies bar, the share arrow), which the cell asks first.
    func hitsArticle(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body,
              b.articlePlan != nil || b.articleBox != nil || b.articleFrame != nil else { return false }
        // In a chat bubble (2026-12-01, 11.7) only the card or the quote box opens the reader.
        if let f = b.articleFrame { return f.offsetBy(dx: b.bubble.minX, dy: b.bubble.minY).contains(point) }
        return b.bubble.contains(point)
    }

    /// The card itself (cover, title, summary, button), without the reactions and the Replies bar
    /// under it: where the press tint answers a finger.
    func hitsArticleCard(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body else { return false }
        if let f = b.articleFrame, b.articleBox != nil {
            return f.offsetBy(dx: b.bubble.minX, dy: b.bubble.minY).contains(point)
        }
        guard let a = b.articlePlan else { return false }
        if let f = b.articleFrame {
            return f.offsetBy(dx: b.bubble.minX, dy: b.bubble.minY).contains(point)
        }
        let card = CGRect(x: b.bubble.minX, y: b.bubble.minY, width: b.bubble.width, height: a.button.maxY + 4)
        return card.contains(point)
    }

    /// ⛔ AN ARTICLE INSIDE A CHANNEL QUOTE CARD (owner 2026-12-02): only its "Open article" button
    /// opens the reader. The rest of the card (cover, title, summary) is the quote card's own tap,
    /// which opens the source post in its channel. True on that rest; false on the button, on an
    /// article that is not inside a quote card, and off the card.
    func hitsQuotedArticleBody(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body, let f = b.articleFrame,
              b.articleBox == nil, let l = b.linkPlan, linkCardIsQuote else { return false }
        let frame = f.offsetBy(dx: b.bubble.minX, dy: b.bubble.minY)
        guard frame.contains(point) else { return false }
        let button: CGRect? = b.articlePlan?.button ?? l.articleCompact?.button
        guard let button else { return true }
        // A little slack round the button, as a finger lands.
        let hit = button.offsetBy(dx: frame.minX, dy: frame.minY).insetBy(dx: -4, dy: -6)
        return !hit.contains(point)
    }

    func setArticlePressed(_ on: Bool) { articleView?.setPressed(on) }

    /// The view the reader grows out of and shrinks back into (the card's cover or colour panel).
    var articleSourceView: UIView? {
        guard let v = articleView, !v.isHidden else { return nil }
        return v.heroSourceView
    }

    /// The map or its label — the whole card opens Maps.
    func hitsLocation(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body, b.locationPlan != nil else { return false }
        return b.bubble.contains(point)
    }

    /// The answer buttons under a notice (Reject / Accept on a Restricted chat request). Each is
    /// drawn by the same pill view as the notice itself, so it wears the notice's surface on every
    /// wallpaper. Recycled cells hide the ones they no longer need.
    private func applyNoticeButtons(_ n: NoticePlan?, dark: Bool) {
        let buttons = n?.buttons ?? []
        while noticeButtonViews.count < buttons.count {
            let v = RowNoticePillView(); addSubview(v); noticeButtonViews.append(v)
        }
        for (i, v) in noticeButtonViews.enumerated() {
            guard i < buttons.count, let n else { v.isHidden = true; continue }
            let b = buttons[i]
            v.isHidden = false
            v.configure(NoticePlan(capsule: CGRect(origin: .zero, size: b.rect.size), text: b.text,
                                   attr: b.attr, style: .pill,
                                   onWallpaper: n.onWallpaper, wallpaperBlur: n.wallpaperBlur),
                        dark: dark)
            v.frame = b.rect
        }
    }

    /// Which notice button a point is on, by its action id, or nil.
    func noticeAction(at point: CGPoint) -> String? {
        guard let p = plan, case .notice(let n) = p.body else { return nil }
        // A little slop around each pill: they are short targets.
        if let hit = n.buttons.first(where: { $0.rect.insetBy(dx: -2, dy: -6).contains(point) })?.id { return hit }
        // A story mention card opens its story from anywhere on the card, as its button does.
        if n.style == .storyCard, n.capsule.contains(point) { return n.buttons.first?.id }
        return nil
    }

    /// The contact card's "message" button, specifically. Tapping the card ELSEWHERE opens the
    /// person's profile, so the two targets have to be told apart.
    func hitsContactButton(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body,
              let c = b.contactPlan, let button = c.button else { return false }
        return button.offsetBy(dx: b.bubble.minX, dy: b.bubble.minY).contains(point)
    }

    func hitsContactCard(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body, b.contactPlan != nil else { return false }
        return b.bubble.contains(point)
    }

    /// Is this point on a single photo's/video's upload indicator? The X in its centre cancels the
    /// send, so this is asked BEFORE `hitsMedia` — the indicator is drawn on top of the picture.
    func hitsUploadRing(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body,
              let ring = b.mediaPlan?.uploadRing else { return false }
        return ring.offsetBy(dx: b.bubble.minX, dy: b.bubble.minY).contains(point)
    }

    /// Which album tile's upload indicator is under this point. Per TILE, because each X cancels
    /// only its own item and the album ships without it.
    func uploadRingTileIndex(at point: CGPoint) -> Int? {
        guard let p = plan, case .bubble(let b) = p.body, let a = b.albumPlan else { return nil }
        let local = CGPoint(x: point.x - b.bubble.minX, y: point.y - b.bubble.minY)
        return a.tiles.firstIndex {
            $0.ring?.offsetBy(dx: a.grid.minX, dy: a.grid.minY).contains(local) == true
        }
    }

    /// Which album tile is under this point, if any.
    func albumTileIndex(at point: CGPoint) -> Int? {
        guard let p = plan, case .bubble(let b) = p.body, let a = b.albumPlan else { return nil }
        let local = CGPoint(x: point.x - b.bubble.minX, y: point.y - b.bubble.minY)
        return albumView?.tileIndex(at: local, plan: a)
    }

    /// The file row — tapping it opens the document.
    func hitsFile(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body, b.filePlan != nil else { return false }
        return b.bubble.contains(point)
    }

    /// The file row is a song or a playlist: its own controls take the taps, and a tap anywhere else
    /// on it opens nothing (owner 2026-11-21: the song plays in the chat, it does not open as a file).
    var fileIsMusic: Bool {
        guard let p = plan, case .bubble(let b) = p.body else { return false }
        return b.filePlan?.music != nil
    }

    /// The call bubble itself — NOT the row. His report, 2026-08-27: tapping the empty wallpaper
    /// beside a call bubble offered to call again; the cell's `.call` case fired for a tap
    /// anywhere in the row because nothing asked WHERE. The wallpaper is nobody's button.
    func hitsCallBubble(_ point: CGPoint) -> Bool {
        guard let p = plan, case .call(let c) = p.body else { return false }
        return c.bubble.contains(point)
    }

    /// The emoji of the pill under the finger (owner 2026-10-29: a channel pill reacts on tap). nil
    /// for the "+N" overflow pill, which has no emoji of its own.
    func reactionEmoji(at point: CGPoint) -> String? {
        guard let p = plan, case .bubble(let b) = p.body,
              let i = b.reactions.firstIndex(where: { $0.contains(point) }),
              let keys = Self.reactionKeys(model), i < keys.count else { return nil }
        return keys[i]
    }

    func hitsReactions(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body else { return false }
        return b.reactions.contains { $0.contains(point) }
    }

    func hitsFailBadge(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body, let r = b.failBadge else { return false }
        // The badge is 24pt; the target is 40, which is the smallest a finger should be asked for.
        return r.insetBy(dx: -8, dy: -8).contains(point)
    }

    func hitsCheckbox(_ point: CGPoint) -> Bool {
        guard let p = plan, p.checkbox != nil, let box = checkbox else { return false }
        return box.frame.offsetBy(dx: p.selectionShift, dy: 0).insetBy(dx: -12, dy: -12).contains(point)
    }

    func hitsAvatar(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble = p.body, let v = avatarView, !v.isHidden else { return false }
        // Where the photo is drawn now: the run's photo can sit beside any bubble of the run.
        return v.frame.contains(point)
    }

    func hitsSenderName(_ point: CGPoint) -> Bool {
        guard let p = plan, case .bubble(let b) = p.body, let n = b.senderName else { return false }
        return n.contains(point)
    }

    /// The "Forwarded from <source>" line, glyph and words, a little taller than drawn so a finger
    /// finds it. Only a line that names a group or channel answers; a plain "Forwarded" does not.
    func hitsForwardSource(_ point: CGPoint) -> Bool {
        guard let m = model, case .bubble(let row) = m.content, row.forwardFrom != nil,
              let p = plan, case .bubble(let b) = p.body, let text = b.forwarded else { return false }
        // The two-line block is already a full finger tall; it reaches only as far as its pressed
        // tint does, so it never takes a tap meant for the words or the picture under it.
        if b.forwardFromPlan != nil { return text.insetBy(dx: -4, dy: -2).contains(point) }
        let line = b.forwardedIcon.map { $0.union(text) } ?? text
        return line.insetBy(dx: -4, dy: -6).contains(point)
    }

    /// Anywhere on a bubble forwarded from a group or channel (owner 2026-12-01: "when I tap the
    /// card, not the photo, open the channel, not only the arrow"). The cell asks this LAST, so the
    /// picture, links, reactions, quotes and buttons inside keep their own taps.
    func hitsForwardedBubble(_ point: CGPoint) -> Bool {
        guard let m = model, case .bubble(let row) = m.content, row.forwardFrom != nil,
              let p = plan, case .bubble(let b) = p.body, b.forwarded != nil else { return false }
        return b.bubble.contains(point)
    }

    /// Animate the two decorations that changed, FROM the state the row was in before `apply` ran.
    ///
    /// ⚠️ The from-values have to be passed in. `apply` has already written the new state by the
    /// time this is called, so an animation that read the current value would run from the
    /// destination to the destination — visually nothing, which is how a "tick that pops" and a
    /// "flash that never fades" both look like the animation was never written.
    func animateDecorations(fromSelected: Bool, fromHighlighted: Bool) {
        guard let m = model else { return }
        // ⚠️ THE TICK DOES NOT ANIMATE. Theirs writes `setIsSelected(_, animated: false)` straight
        // onto the view from the tap handler: the fill appears on the same frame as the finger.
        // Ours used a 0.35s spring with a scale-up on the glyph, which is a third of a second of
        // catch-up on every tap of a twenty-message selection.
        if let box = checkbox, m.selecting, m.selected != fromSelected {
            box.refreshSelected(m.selected)
        }
        // The jump flash no longer rides `highlighted`: see `performJumpHighlight`.
        _ = fromHighlighted
    }

    /// ⛔ THE JUMP FLASH IS THE REFERENCE MESSENGER'S, EXACTLY — owner, 2026-10-08: "when I tap a
    /// pinned message the highlight works wrong, make it exactly how it works there". Read from its
    /// source (`performMessageBubbleHighlightAnimation` + `CVDimmableView.performDimmingAnimation`):
    /// a dimmer layer the shape of the bubble, white 25% on dark and black 25% on light, fades in
    /// over 0.4s, starts fading out 0.8s after the start, over 0.4s, then removes itself. It is
    /// fired by the LIST the moment its scroll animation ends (or at once when the row was already
    /// fully on screen), never by a timer and never by re-rendering the row.
    func performJumpHighlight() {
        guard let p = plan, case .bubble(let b) = p.body else { return }
        // ⛔ NO BOX ROUND A STICKER (owner 2026-12-03 screenshot: a grey square flashed round a
        // sticker after a reply jump). A sticker and a big emoji have no bubble: their box is clear,
        // square and wider than the art (it holds the time under it too), so a dimmer in that
        // box's shape is a grey rectangle. The reference app tints the art itself instead. Here the
        // art dims in its own outline (cut-out, pack art, the 22% video sticker corners, the
        // emoji's glyphs), on the same 0.4 / 0.8 / 0.4 timing as the bubble flash below.
        // (A plain message never gets here: its row flashes a band, `MessageRowCell.flashBand`.)
        if b.fill == .clear {
            if b.mediaPlan != nil {
                if let art = mediaView?.stickerView { pulseBareJump(art) }
            } else {
                pulseBareJump(bodyLabel)
            }
            return
        }
        guard let path = highlight.shape.path else { return }
        let dimmer = CAShapeLayer()
        dimmer.path = path
        dimmer.frame = highlight.bounds
        dimmer.fillColor = (bubbleDark ? UIColor.white : UIColor.black).withAlphaComponent(0.25).cgColor
        dimmer.opacity = 0
        highlight.layer.addSublayer(dimmer)

        let fadeIn = CABasicAnimation(keyPath: "opacity")
        fadeIn.fromValue = 0
        fadeIn.toValue = 1
        fadeIn.duration = 0.4
        fadeIn.fillMode = .forwards
        fadeIn.isRemovedOnCompletion = false
        dimmer.add(fadeIn, forKey: "fadeIn")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak dimmer] in
            guard let dimmer else { return }
            CATransaction.begin()
            CATransaction.setCompletionBlock { dimmer.removeFromSuperlayer() }
            let fadeOut = CABasicAnimation(keyPath: "opacity")
            fadeOut.fromValue = 1
            fadeOut.toValue = 0
            fadeOut.duration = 0.4
            fadeOut.fillMode = .forwards
            fadeOut.isRemovedOnCompletion = false
            dimmer.add(fadeOut, forKey: "fadeOut")
            CATransaction.commit()
        }
    }

    /// The jump flash for a row with no bubble: the art itself dims to 45% and comes back, so the
    /// flash follows the art's own outline in light and dark alike. A presentation-only animation:
    /// the view's own alpha is never written, so a row hidden for a lift or a zoom stays as it was.
    private func pulseBareJump(_ v: UIView) {
        let base = v.layer.opacity
        let pulse = CAKeyframeAnimation(keyPath: "opacity")
        pulse.values = [base, base * 0.45, base * 0.45, base]
        pulse.keyTimes = [NSNumber(value: 0.0), NSNumber(value: 0.4 / 1.2),
                          NSNumber(value: 0.8 / 1.2), NSNumber(value: 1.0)]
        pulse.timingFunctions = [CAMediaTimingFunction(name: .easeOut),
                                 CAMediaTimingFunction(name: .linear),
                                 CAMediaTimingFunction(name: .easeIn)]
        pulse.duration = 1.2
        v.layer.add(pulse, forKey: Self.jumpPulseKey)
        jumpPulsed = v
    }

    /// Write the tick straight onto the live view, ahead of the model round trip.
    ///
    /// Theirs does exactly this in `handleTap`: `selectionView.isSelected = true` on the view first,
    /// then the selection state is updated. The list is never reloaded for a tick. Ours put the id
    /// into a SwiftUI `Set`, which rebuilt every row model, re-hashed every row signature and
    /// reconfigured every visible cell before the circle you tapped could fill in.
    func setSelectedImmediately(_ on: Bool) {
        checkbox?.setSelected(on, animated: false)
    }

    /// The box a long press lifts and a swipe translates. A notice and a call row are not bubbles,
    /// and lifting a hidden `bubbleBox` still holding the frame of whatever row this cell drew last
    /// is how a menu ends up anchored to nothing.
    var liftTarget: UIView {
        switch plan?.body {
        case .notice: return noticeView ?? bubbleBox
        case .call: return callView ?? bubbleBox
        default: return bubbleBox
        }
    }

    /// Where a plain row's band starts: a little over the name (or the reply line above it), or just
    /// over the message when the row has no name. Nil = no band here (a notice, a chat with bubbles).
    var bandTop: CGFloat? {
        guard let m = model, m.plain, let p = plan else { return nil }
        switch p.body {
        case .notice: return nil
        case .call(let c): return max(p.contentTop, (c.headerName?.minY ?? c.bubble.minY) - 4)
        case .bubble(let b):
            if let top = b.plainReply?.frame.minY ?? b.senderName?.minY {
                return max(p.contentTop, top - PlainMetrics.bandOverName)
            }
            let boxless: Bool = { if case .bubble(let row) = m.content { return row.boxless } else { return false } }()
            // The words' own box starts 10 over them, invisibly.
            let y = boxless && b.text.height > 0 ? b.bubble.minY + b.text.minY - PlainMetrics.bandOverName : b.bubble.minY - 1
            return max(p.contentTop, y)
        }
    }

    /// What a long press lifts of a plain message, in row coordinates: the name line and the message,
    /// with a little air round them, clear of the photo. Nil = the bubble itself, as ever.
    var liftsOutline: Bool {
        guard let m = model, m.plain else { return false }
        switch m.content {
        case .call(let call): return !call.mine
        case .bubble(let row): return row.plain && !row.boxless && row.rim
        case .notice: return false
        }
    }

    var plainLiftRect: CGRect? {
        guard let m = model, m.plain, let p = plan else { return nil }
        let edge = 1 + 2 * BubbleMetrics.hairline
        if case .call(let c) = p.body, liftsOutline {
            return c.bubble.insetBy(dx: -edge, dy: -edge)
        }
        guard case .bubble(let row) = m.content, row.plain, case .bubble(let b) = p.body else { return nil }
        if liftsOutline { return b.bubble.insetBy(dx: -edge, dy: -edge) }

        func line(_ rect: CGRect) -> CGRect {
            rect.insetBy(dx: -11, dy: -6).offsetBy(dx: 0, dy: -BubbleMetrics.hairline)
        }
        var r: CGRect
        if case .text = row.body, !b.text.isEmpty, b.linkPlan == nil, b.articlePlan == nil,
           b.articleBox == nil, b.picture == nil, b.storyReplyPlan == nil {
            r = line(b.text.offsetBy(dx: b.bubble.minX, dy: b.bubble.minY))
        } else {
            r = b.bubble.insetBy(dx: -11, dy: -11)
        }
        for part in [b.senderName, b.verifiedMark, b.roleChip, b.forwardedIcon, b.forwarded].compactMap({ $0 }) {
            r = r.union(line(part))
        }
        if !b.meta.isEmpty {
            let time = b.meta.offsetBy(dx: b.bubble.minX, dy: b.bubble.minY)
            // A wrapped signature needs its own line. An inline time only extends the width.
            if let name = b.senderName, time.minY >= name.maxY {
                r = r.union(line(time))
            } else {
                r = r.union(CGRect(x: time.minX - 11, y: r.minY, width: time.width + 22, height: r.height))
            }
        }
        for chip in b.reactions { r = r.union(chip) }
        if let bar = b.quoteBar { r = r.union(bar.offsetBy(dx: b.bubble.minX, dy: b.bubble.minY)) }
        return r
    }

    /// The preview padding can extend over the edge of a parked avatar or a side control.
    func plainSnapshot(in rect: CGRect, updates: Bool) -> UIView? {
        let excluded: [UIView?] = [avatarView, shareButton, plainReplyView]
        let hidden = excluded.compactMap { $0 }.filter { !$0.isHidden && $0.convert($0.bounds, to: self).intersects(rect) }
        hidden.forEach { $0.isHidden = true }
        defer { hidden.forEach { $0.isHidden = false } }
        return resizableSnapshotView(from: rect, afterScreenUpdates: updates || !hidden.isEmpty, withCapInsets: .zero)
    }

    func prepareForReuse() {
        // A recycled row's custom emoji stop and give back their slots (owner 2026-11-28).
        emojiGlyphs.reset()
        // Anything the cell can be recycled MID-ANIMATION out of has to be put back by hand. A
        // stranded transform slides the wrong row left; a stranded flash animation keeps pulsing on
        // a message nobody jumped to; a checkbox left mid-fade arrives at the next row half there.
        bubbleBox.transform = .identity
        bubbleBox.layer.removeAllAnimations()
        highlight.shape.removeAllAnimations()
        highlight.layer.sublayers?.forEach { $0.removeFromSuperlayer() }   // a jump flash still on it
        jumpPulsed?.layer.removeAnimation(forKey: Self.jumpPulseKey)       // a sticker's flash still on it
        jumpPulsed = nil
        // Owner audit 2026-10-06 chat #79: a notice or call row is the box a swipe translates
        // (`liftTarget`), so its transform is put back here as well, not only the bubble box's.
        noticeView?.transform = .identity
        callView?.transform = .identity
        // 2026-10-23: the name, mark, role tag and forwarded line now ride a reply swipe with the
        // bubble, so they are put back too (a recycled row must not start shifted).
        [senderLabel, verifiedView, roleChipView, forwardedLabel, forwardedIcon, forwardFromView, avatarView, plainReplyView].forEach { $0?.transform = .identity }
        forwardFromView?.setPressed(false)
        articleView?.setPressed(false)
        // Owner audit 2026-10-06 chat #78: the reset above covers the box, not its children. A
        // reaction's animations on the fill, chips, body and the chrome above the box kept running
        // for up to 0.4s on the next row drawn here, morphing it from the old row's geometry.
        Self.dropReactionAnimations(layer)
        ([headerPill, dividerLeft, dividerRight, dividerLabel] as [UIView?]).forEach { $0?.layer.removeAnimation(forKey: Self.chromeFadeKey) }
        // Emptied before the removals: a removal can run the fade's completion, which edits the list.
        let snaps = leavingSnaps
        leavingSnaps.removeAll()
        snaps.forEach { $0.removeFromSuperview() }
        // My-reaction ripple, dots and flying emoji belong to the row that made them.
        let fx = fxLayers, fv = fxViews
        fxLayers.removeAll()
        fxViews.removeAll()
        fx.forEach { $0.removeFromSuperlayer() }
        fv.forEach { $0.removeFromSuperview() }
        pendingGrowth = 0   // chat #38: never handed to the next row this cell draws
        // The countdown belongs to one message's timer; a recycled cell must not inherit it.
        expiryRing?.isHidden = true
        // The circle is a view that only exists while the selection lane does, so recycling takes it
        // out rather than parking it. A cell coming back for a row that is not in selection mode
        // cannot then be handed a hidden-but-present box to get confused about.
        if let box = checkbox {
            box.layer.removeAllAnimations()
            box.removeFromSuperview()
            checkbox = nil
        }
        // The slide goes with it: the next row is seated at its own by `apply`.
        seatSelectionShift(0)
        layer.removeAnimation(forKey: "selection.shift")
        quoteView?.isHidden = true
        hideBubbleChrome()
        mediaView?.prepareForReuse()
        albumView?.prepareForReuse()
        fileView?.prepareForReuse()
        musicView?.prepareForReuse()
        locationView?.prepareForReuse()
        pollView?.prepareForReuse()
        linkView?.prepareForReuse()
        storyReplyView?.prepareForReuse()
        voiceView?.prepareForReuse()
        pillView?.prepareForReuse()
        sendingSpinner?.layer.removeAllAnimations()
        sendingSpinner?.isHidden = true
        model = nil
        plan = nil
    }
}

private extension BubbleText {
    /// The meta string for a bubble that is already planned — keeps the two call sites in
    /// `MessageRowView` from restating the colour and the isMe test.
    static func meta(b: BubblePlan, m: MessageRowModel) -> NSAttributedString {
        guard case .bubble(let row) = m.content else { return NSAttributedString() }
        return meta(row.meta, isMe: row.isMe, color: b.metaColor,
                    solidTicks: b.mediaPlan?.metaCapsule != nil || b.albumPlan?.metaCapsule != nil,
                    plainHeader: b.plainColumn != nil && b.senderName != nil)
    }
}

/// "Forwarded from <group or channel>" at the head of a bubble (owner 2026-11-10, matching the
/// Android block he approved): "Forwarded from" small on line 1, then the source's photo, its name
/// in the accent colour and a chevron, so it reads as a link. Drawn on the row like the sender's
/// name; the cell's tap recogniser answers for it (`hitsForwardSource`), so it takes no touches.
final class ForwardFromView: UIView {
    private let press = UIView()
    private let pressTop = UIView()
    private let pressBottom = UIView()
    private let line1 = UILabel()
    private let photo = RowAvatarView()
    private let title = UILabel()
    private let chevron = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        // The pressed tint, 8pt corners, a little past the block so the words do not touch its edge.
        // Two pieces that hug the two lines (owner 2026-12-01, the reference app's tap look).
        for v in [pressTop, pressBottom] {
            v.layer.cornerRadius = 6
            v.layer.cornerCurve = .continuous
            press.addSubview(v)
        }
        press.alpha = 0
        addSubview(press)
        chevron.isHidden = true   // no arrow (owner 2026-12-01); fwdChevron reserves no room
        line1.text = "Forwarded from"
        line1.lineBreakMode = .byTruncatingTail
        title.lineBreakMode = .byTruncatingTail
        chevron.contentMode = .center
        chevron.image = UIImage(systemName: "chevron.right",
                                withConfiguration: UIImage.SymbolConfiguration(pointSize: 14))?
            .withRenderingMode(.alwaysTemplate)
        [line1, photo, title, chevron].forEach { addSubview($0) }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Called with the frame already set. A recycled cell hands the photo view a new url (or nil)
    /// every time, and `RowAvatarView` drops a load that finishes for the url it showed before.
    func configure(_ p: ForwardFromPlan, title t: String, photoUrl: String?, isChannel: Bool) {
        line1.font = BubbleMetrics.fwdFromFont
        line1.textColor = p.line1Color
        line1.frame = p.line1
        title.font = BubbleMetrics.fwdTitleFont
        title.textColor = p.ink
        title.text = t
        title.frame = p.title
        chevron.tintColor = p.ink.withAlphaComponent(0.7)
        chevron.frame = p.chevron
        // A channel's photo is the app's squircle, a group's a circle; with no photo, the kind's
        // own glyph, as on the invite and quote cards.
        photo.squircle = isChannel
        photo.placeholderSymbol = isChannel ? "megaphone.fill" : "person.2.fill"
        photo.frame = p.photo
        photo.configure(name: t, photoUrl: photoUrl)
        // The tint hugs each line's own words, a little past them so they do not touch its edge.
        press.frame = bounds
        let tint = p.ink.withAlphaComponent(0.16)
        let line1W = ceil(("Forwarded from" as NSString)
            .size(withAttributes: [.font: BubbleMetrics.fwdFromFont]).width)
        pressTop.backgroundColor = tint
        pressBottom.backgroundColor = tint
        pressTop.frame = CGRect(x: p.line1.minX, y: p.line1.minY, width: min(line1W, p.line1.width),
                                height: p.line1.height).insetBy(dx: -4, dy: -1)
        let top2 = min(p.photo.minY, p.title.minY), bottom2 = max(p.photo.maxY, p.title.maxY)
        pressBottom.frame = CGRect(x: p.photo.minX, y: top2, width: p.title.maxX - p.photo.minX,
                                   height: bottom2 - top2).insetBy(dx: -4, dy: -1)
    }

    /// A tap that opened the source: the tint shows for a moment even when the touch was too quick
    /// for the press to show (the list holds a touch back before the row sees it), so the finger
    /// always gets an answer (owner 2026-12-01).
    func flashPressed() {
        press.layer.removeAllAnimations()
        press.alpha = 1
        UIView.animate(withDuration: 0.25, delay: 0.15, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.press.alpha = 0
        }
    }

    /// A photo the app already holds for the source, for a message forwarded before the source had
    /// one: my chats, the channels I follow, then the public previews seen this session. Memory
    /// only, never the network. Read here on the row rather than in the model builder, which runs
    /// inside the chat's SwiftUI body, so the chat does not start redrawing on every chat-list change.
    static func heldPhoto(cid: String?) -> String? {
        guard let cid, !cid.isEmpty else { return nil }
        let held = ConversationsRepository.shared.conversations.first { $0.id == cid }?.avatarUrl
            ?? ChannelFollows.shared.conversations.first { $0.id == cid }?.avatarUrl
            ?? GroupDirectory.cachedPreview(name: nil, cid: cid)?.photoUrl
        if held?.isEmpty ?? true { askPhotoOnce(cid) }
        return (held?.isEmpty ?? true) ? nil : held
    }

    /// A source the phone holds nothing for: ask the server's public preview once per run, so the
    /// next time the row draws it shows the current photo (it is kept on disk with the other
    /// previews). A private source answers no and keeps the photo frozen at forward time.
    private static var askedPhoto = Set<String>()
    private static func askPhotoOnce(_ cid: String) {
        guard askedPhoto.insert(cid).inserted else { return }
        Task { _ = await GroupDirectory.preview(name: nil, cid: cid) }
    }

    func setPressed(_ on: Bool) {
        if on {
            press.layer.removeAllAnimations()
            press.alpha = 1
        } else {
            UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.press.alpha = 0
            }
        }
    }
}
