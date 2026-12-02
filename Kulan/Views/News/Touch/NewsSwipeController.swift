import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Swipe actions on For you rows (newsfeed SPEC 8.7, ANIMATIONS 11): left edge dragging right =
/// "Interesting", right edge dragging left = "Not Interested". Button only on each side (owner's
/// step 0 default), never a full-row fill. Added and search rows never get one.
///
/// HOW A CELL USES IT (lane L2):
///   • `content` is a wrapper view the controller moves with `transform`; nothing else may set that
///     view's transform or alpha. The cascade rise, `NewsHiddenMotion.fadeOut` and
///     `NewsHiddenMotion.undoReturn` must target a view INSIDE `content`, never `content` itself (the
///     close spring keeps writing its transform for about 0.5 s after a Not Interested swipe).
///   • `content` must have a CLEAR background (put the row's colour on the cell behind it): the grey
///     plate that tracks the row (ANIMATIONS 11.4 / 11.5) sits right under `content`. The tinted
///     underlay pinned to the row (the revealed gap) shows either way.
///   • `onInteresting` must only ever ADD the like (the swipe shows no vote state, so it never takes
///     one back): `if store.voteState(post) != .liked { store.vote(post, like: true) }`. Taking a like
///     back is the long-press menu's job, where the checked "Interesting" row shows it.
///   • `separator` fades with the swipe surface and is hidden under an open row.
///   • `canBegin(point)` (point in `host`) returns false over an Expanded gallery that can scroll and
///     for a row that is leaving (`NewsForYouStore.isLeaving`).
///   • `prepareForReuse` calls `reset()`; a mode change calls `close(animated:)` in the same pass;
///     opening a post closes `openController` without animation (NewsOpenRouter does).
///   • A row tap first asks `handleTap(at:)`; true = the tap was used (close, or a revealed button).
///   • `offsetChanged` reports the content's x offset each frame (the floating avatar follows it).
///   • `setHighlighted(_:)` can drive the press highlight on the same plate (optional).
///
/// The collection view's vertical pan waits for this swipe to fail (`shouldBeRequiredToFailBy`); the
/// swipe fails at once outside the edge zones and as soon as the movement turns vertical.
@MainActor final class NewsSwipeController: NSObject, UIGestureRecognizerDelegate {
    /// One open row at a time.
    static weak var openController: NewsSwipeController?

    private weak var host: UIView?
    private weak var content: UIView?
    private weak var separator: UIView?
    private let onInteresting: () -> Void
    private let onNotInterested: () -> Void
    /// False over a scrollable gallery or a leaving row.
    private let canBegin: (CGPoint) -> Bool

    private(set) var isOpen: Bool = false
    var isEnabled: Bool = true {
        didSet {
            pan.isEnabled = isEnabled
            if !isEnabled { close(animated: false) }
        }
    }
    /// The floating avatar follows the row's offset.
    var offsetChanged: (CGFloat) -> Void = { _ in }

    // MARK: Views and gestures

    private let pan = NewsSwipeGesture()
    private let tap = NewsSwipeTap()
    private let surface = UIView()
    /// The revealed gap's tint, pinned to the row (approved stage 3 phone: the side's colour at 18 %).
    private let underlay = UIView()
    /// The Not Interested red: the system red, so light mode gets its own value (#ff3b30) and dark
    /// mode the approved phone's #ff453a.
    private static let rightTint = UIColor.systemRed
    /// The grey plate made opaque: the list's ground with the tertiary fill laid over it, resolved
    /// per trait. A see-through plate let the tinted underlay wash over the whole moving row; the
    /// approved design keeps the row opaque and shows the tint only in the revealed gap.
    private static let plate = UIColor { t in
        let base = UIColor.systemBackground.resolvedColor(with: t)
        let over = UIColor.tertiarySystemFill.resolvedColor(with: t)
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        guard base.getRed(&r1, green: &g1, blue: &b1, alpha: &a1),
              over.getRed(&r2, green: &g2, blue: &b2, alpha: &a2) else { return base }
        return UIColor(red: r1 * (1 - a2) + r2 * a2, green: g1 * (1 - a2) + g2 * a2,
                       blue: b1 * (1 - a2) + b2 * a2, alpha: 1)
    }
    private let leftButton = NewsSwipeButton(symbol: "hand.thumbsup.fill", fill: .fariinAction,
                                             glyph: .onFariinAction, label: "Interesting")
    private let rightButton = NewsSwipeButton(symbol: "hand.thumbsdown.fill", fill: NewsSwipeController.rightTint,
                                              glyph: .white, label: "Not Interested")
    private let ticker = NewsSwipeTicker()

    // MARK: Motion state (ANIMATIONS 11.1 - 11.8)

    /// Content x offset in `host` points: positive = moved right (the left button shows).
    private var body = NewsSwipeSpring(response: 0.5, damping: 1.0)
    /// Grey surface progress and opacity.
    private var surfaceSpring = NewsSwipeSpring(response: 0.66, damping: 0.95)
    private var scaleSpring = NewsSwipeSpring(response: 0.5, damping: 0.7)
    private var alphaSpring = NewsSwipeSpring(response: 0.25, damping: 1.0)
    /// 11.5: the plate's opacity, from a held row's highlight to 1 and back (0.66 / 0.95).
    private var opacitySpring = NewsSwipeSpring(response: 0.66, damping: 0.95)
    /// 11.3: the revealed button widens to fill the revealed gap while armed (0.5 / 1.0).
    private var widenSpring = NewsSwipeSpring(response: 0.5, damping: 1.0)

    private var side: NewsSwipeSide?
    private var dragging = false
    private var armed = false
    /// Once armed in a touch, the body tracks on its spring for the rest of that touch (11.2).
    private var springTracking = false
    private var dragBase: CGFloat = 0
    private var highlight: CGFloat = 0

    init(host: UIView, content: UIView, separator: UIView?, onInteresting: @escaping () -> Void,
         onNotInterested: @escaping () -> Void, canBegin: @escaping (CGPoint) -> Bool) {
        self.host = host
        self.content = content
        self.separator = separator
        self.onInteresting = onInteresting
        self.onNotInterested = onNotInterested
        self.canBegin = canBegin
        super.init()

        surface.isUserInteractionEnabled = false
        surface.backgroundColor = NewsSwipeController.plate
        surface.alpha = 0
        surface.layer.cornerCurve = .continuous
        underlay.isUserInteractionEnabled = false
        underlay.alpha = 0
        for b in [leftButton, rightButton] {
            b.alpha = 0
            b.isUserInteractionEnabled = false
        }
        if content.superview === host {
            host.insertSubview(surface, belowSubview: content)
        } else {
            host.insertSubview(surface, at: 0)
        }
        host.insertSubview(underlay, belowSubview: surface)
        host.insertSubview(leftButton, aboveSubview: surface)
        host.insertSubview(rightButton, aboveSubview: surface)

        pan.delegate = self
        pan.canStart = { [weak self] p in self?.mayStart(at: p) ?? false }
        // The recognizers call their own closures (they are their own targets), so a controller that
        // goes away never leaves a recognizer pointing at a freed target.
        pan.onEvent = { [weak self] g in self?.handlePan(g) }
        pan.addTarget(pan, action: #selector(NewsSwipeGesture.fire))
        host.addGestureRecognizer(pan)

        tap.isEnabled = false
        tap.cancelsTouchesInView = true
        tap.onTap = { [weak self] g in self?.handleTapGesture(g) }
        tap.addTarget(tap, action: #selector(NewsSwipeTap.fire))
        host.addGestureRecognizer(tap)

        ticker.onTick = { [weak self] dt in self?.tick(dt) ?? false }
    }

    /// The edge zone a swipe must start in.
    static func edgeZone(width: CGFloat) -> CGFloat { NewsSwipeMath.edgeZone(width: width) }

    // MARK: Attach points

    /// Closes the row: on the body spring, or at once (opening a post, search, reuse).
    func close(animated: Bool) {
        dragging = false
        armed = false
        springTracking = false
        setTargets(body: 0, surface: 0, settle: true)
        if !animated {
            snapAll()
        } else if NewsMotion.reduceMotion {
            snapWithFade()
        }
        setOpen(false)
        run()
    }

    /// Cell reuse: everything back to rest at once, no callbacks fired.
    func reset() {
        pan.isEnabled = false
        pan.isEnabled = isEnabled
        close(animated: false)
        side = nil
        highlight = 0
        apply()
    }

    /// A tap on the row. True when the swipe used it: an open row closes (a tap on its revealed
    /// button performs that button first). False = the row handles the tap as usual.
    @discardableResult
    func handleTap(at point: CGPoint) -> Bool {
        guard isOpen || !body.isSettled || abs(body.value) > 0.5 else { return false }
        if isOpen, let side, buttonFrame(for: side).insetBy(dx: -8, dy: -8).contains(point) {
            perform(side)
        } else {
            close(animated: true)
        }
        return true
    }

    /// The press highlight on the same plate the swipe uses (ANIMATIONS 10.1 / 10.2): on at once,
    /// off over 0.4 s easeInOut (immediately under Reduce Motion).
    func setHighlighted(_ on: Bool) {
        highlight = on ? 1 : 0
        if on || NewsMotion.reduceMotion {
            apply()
        } else {
            let to = max(0, min(1, opacitySpring.value))
            UIView.animate(withDuration: 0.4, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
                self.surface.alpha = to
            }
        }
    }

    // MARK: Gesture

    private func mayStart(at p: CGPoint) -> Bool {
        guard isEnabled, let host, host.bounds.width > 0 else { return false }
        // An open or settling row can be regrabbed anywhere on it.
        if isOpen || abs(body.value) > 0.5 { return canBegin(p) }
        guard NewsSwipeMath.side(startX: p.x, width: host.bounds.width) != nil else { return false }
        return canBegin(p)
    }

    private func handlePan(_ g: NewsSwipeGesture) {
        guard let host else { return }
        let w = host.bounds.width
        guard w > 0 else { return }
        switch g.state {
        case .began:
            if let other = Self.openController, other !== self { other.close(animated: true) }
            Haptics.prepare(.light)
            if abs(body.value) > 0.5 {
                side = body.value > 0 ? .left : .right
            } else {
                side = NewsSwipeMath.side(startX: g.downPoint.x, width: w) ?? .left
            }
            dragging = true
            armed = false
            springTracking = false
            // Regrab mid-settle starts from what is on screen (11.1).
            dragBase = body.value * (side?.sign ?? 1)
            alphaSpring.response = 0.25
            // 11.5: the plate starts from the press highlight already on it, not from 0.
            if highlight > opacitySpring.value { opacitySpring.value = highlight }
            Self.openController = self
            drag(g, width: w)
        case .changed:
            drag(g, width: w)
        case .ended:
            release(g, width: w)
        case .cancelled, .failed:
            dragging = false
            if isOpen { setTargets(body: NewsSwipeMath.openDistance * (side?.sign ?? 1), surface: 1, settle: true) }
            else { close(animated: true) }
            run()
        default:
            break
        }
    }

    private func drag(_ g: NewsSwipeGesture, width w: CGFloat) {
        guard let side else { return }
        let d = dragBase + g.translation.x * side.sign
        let x = g.currentPoint.x
        let nowArmed = d > 0 && NewsSwipeMath.isArmed(distance: d, fingerX: x, velocity: g.velocity.x,
                                                      side: side, width: w)
        if nowArmed != armed {
            armed = nowArmed
            Haptics.impact(.light)
            if armed { springTracking = true }
        }
        let target = NewsSwipeMath.dragTarget(distance: d, armed: armed, width: w) * side.sign
        if springTracking && !NewsMotion.reduceMotion {
            body.target = target
        } else {
            body.snap(to: target)
        }
        setTargets(body: nil, surface: 1, settle: false)
        if NewsMotion.reduceMotion { snapAll() }
        run()
    }

    private func release(_ g: NewsSwipeGesture, width w: CGFloat) {
        guard let side else { close(animated: true); return }
        dragging = false
        let d = dragBase + g.translation.x * side.sign
        let v = g.velocity.x * side.sign
        alphaSpring.response = 0.5
        switch NewsSwipeMath.release(distance: d, velocity: v, armed: armed) {
        case .perform:
            perform(side, velocity: g.velocity.x)
        case .open:
            let target = NewsSwipeMath.openDistance * side.sign
            body.velocity = NewsSwipeMath.transferredVelocity(g.velocity.x, remaining: target - body.value)
            setTargets(body: target, surface: 1, settle: true)
            if NewsMotion.reduceMotion { snapWithFade() }
            setOpen(true)
            run()
        case .close:
            body.velocity = NewsSwipeMath.transferredVelocity(g.velocity.x, remaining: -body.value)
            close(animated: true)
        }
        armed = false
        springTracking = false
    }

    /// Runs a side's action: the row closes on the body spring (11.9) and the action runs at once.
    private func perform(_ s: NewsSwipeSide, velocity: CGFloat = 0) {
        body.velocity = NewsSwipeMath.transferredVelocity(velocity, remaining: -body.value)
        close(animated: true)
        switch s {
        case .left:
            onInteresting()
        case .right:
            // ANIMATIONS 12.1: Not Interested plays a light impact (the panel flow follows in L2).
            Haptics.impact(.light)
            onNotInterested()
        }
    }

    private func handleTapGesture(_ g: UITapGestureRecognizer) {
        guard let host, g.state == .ended else { return }
        handleTap(at: g.location(in: host))
    }

    // MARK: Delegate

    /// The list's vertical pan waits for the swipe to fail (SPEC 8.7). Only scroll views that hold
    /// the row: a gallery inside the row is a descendant and never waits.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan, let host,
              let scroll = otherGestureRecognizer.view as? UIScrollView,
              otherGestureRecognizer === scroll.panGestureRecognizer,
              scroll !== host, host.isDescendant(of: scroll) else { return false }
        return true
    }

    // MARK: Motion

    private func setTargets(body b: CGFloat?, surface s: CGFloat, settle: Bool) {
        if let b { body.target = b }
        surfaceSpring.target = s
        opacitySpring.target = s
        widenSpring.target = armed ? 1 : 0
        let along = abs(body.target)
        let p = NewsSwipeMath.buttonProgress(along)
        scaleSpring.target = max(0.01, p)
        alphaSpring.target = p
        if settle { alphaSpring.response = 0.5 }
    }

    private func snapAll() {
        body.snap(to: body.target)
        surfaceSpring.snap(to: surfaceSpring.target)
        opacitySpring.snap(to: opacitySpring.target)
        widenSpring.snap(to: widenSpring.target)
        scaleSpring.snap(to: scaleSpring.target)
        alphaSpring.snap(to: alphaSpring.target)
        apply()
    }

    /// Reduce Motion, finger up or a tap (SPEC 8.7): the row snaps to where it settles under a 0.15 s
    /// cross-fade, so it does not jump. While dragging it still follows the finger 1:1 with no fade.
    private func snapWithFade() {
        guard let host, host.window != nil else { snapAll(); return }
        UIView.transition(with: host, duration: 0.15,
                          options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState],
                          animations: { self.snapAll() }, completion: nil)
    }

    private func setOpen(_ open: Bool) {
        isOpen = open
        tap.isEnabled = open
        if open {
            Self.openController = self
        } else if Self.openController === self {
            Self.openController = nil
        }
    }

    private var settled: Bool {
        body.isSettled && surfaceSpring.isSettled && opacitySpring.isSettled && widenSpring.isSettled
            && scaleSpring.isSettled && alphaSpring.isSettled
    }

    private func run() {
        if dragging || !settled { ticker.start() } else { apply() }
    }

    /// One display frame. Returns false to stop the ticker.
    private func tick(_ dt: CGFloat) -> Bool {
        if !dragging || springTracking { body.step(dt) }
        // While dragging and unarmed the body is snapped to the finger; buttons follow its distance.
        let along = abs(body.value)
        let p = NewsSwipeMath.buttonProgress(along)
        if dragging {
            scaleSpring.target = max(0.01, p)
            alphaSpring.target = p
        }
        if NewsMotion.reduceMotion {
            surfaceSpring.snap(to: surfaceSpring.target)
            opacitySpring.snap(to: opacitySpring.target)
            widenSpring.snap(to: widenSpring.target)
            scaleSpring.snap(to: scaleSpring.target)
            alphaSpring.snap(to: alphaSpring.target)
            if !dragging { body.snap(to: body.target) }
        } else {
            surfaceSpring.step(dt)
            opacitySpring.step(dt)
            widenSpring.step(dt)
            scaleSpring.step(dt)
            alphaSpring.step(dt)
        }
        apply()
        let keep = dragging || !settled
        if !keep && !isOpen && abs(body.value) < 0.5 { side = nil }
        return keep
    }

    private func apply() {
        guard let host, let content else { return }
        let x = body.value
        content.transform = abs(x) < 0.01 ? .identity : CGAffineTransform(translationX: x, y: 0)
        offsetChanged(x)

        let b = host.bounds
        let progress = max(0, min(1, surfaceSpring.value))
        surface.frame = b.offsetBy(dx: x, dy: 0)
        // Only the revealed gap is tinted; the moving row (on its opaque plate) covers the rest.
        if x > 0.5 {
            underlay.frame = CGRect(x: 0, y: 0, width: x, height: b.height)
        } else if x < -0.5 {
            underlay.frame = CGRect(x: b.width + x, y: 0, width: -x, height: b.height)
        } else {
            underlay.frame = CGRect(x: 0, y: 0, width: 0, height: b.height)
        }
        let tintSide: NewsSwipeSide? = x > 0.5 ? .left : (x < -0.5 ? .right : side)
        if let tintSide {
            let tint: UIColor = tintSide == .left ? .fariinAction : Self.rightTint
            underlay.backgroundColor = tint.withAlphaComponent(0.18)
        }
        underlay.alpha = tintSide == nil ? 0 : progress
        surface.layer.cornerRadius = NewsSwipeMath.surfaceCorner(height: b.height, progress: progress)
        surface.alpha = max(highlight, max(0, min(1, opacitySpring.value)))
        separator?.alpha = 1 - progress

        let showing: NewsSwipeSide? = x > 0.5 ? .left : (x < -0.5 ? .right : side)
        let scale = max(0.01, scaleSpring.value)
        let alpha = max(0, min(1, alphaSpring.value))
        for (s, button) in [(NewsSwipeSide.left, leftButton), (NewsSwipeSide.right, rightButton)] {
            let on = showing == s && abs(x) > 0.5
            button.transform = .identity
            button.frame = buttonFrame(for: s)
            button.transform = CGAffineTransform(scaleX: scale, y: scale)
            button.alpha = on ? alpha : 0
        }
    }

    /// The revealed button's frame in `host`: pinned at the edge inset until the row passes the open
    /// distance, then it keeps the inset from the content's edge. Armed, it widens on its spring to
    /// fill the revealed gap (11.3: a capsule, `NewsSwipeMath.widenedWidth`).
    private func buttonFrame(for s: NewsSwipeSide) -> CGRect {
        guard let host else { return .zero }
        let b = host.bounds
        let x = body.value
        let bw = NewsSwipeMath.widenedWidth(reveal: abs(x), progress: widenSpring.value)
        let inset = NewsSwipeMath.edgeInset
        let minX: CGFloat
        switch s {
        case .left:
            minX = max(inset, x - inset - bw)
        case .right:
            minX = min(b.width - inset - bw, b.width + x + inset)
        }
        return CGRect(x: minX, y: b.minY, width: bw, height: b.height)
    }
}

// MARK: - The swipe's own recognizer

/// A pan that begins only after 25 pt of mostly sideways movement, from an edge zone (SPEC 8.7). It
/// fails at once outside the zones and as soon as the movement turns vertical, so the list scroll
/// waits only for touches that could be a swipe. A second finger is ignored.
@MainActor final class NewsSwipeGesture: UIGestureRecognizer {
    var canStart: (CGPoint) -> Bool = { _ in false }
    /// Called on every state change (the recognizer is its own target).
    var onEvent: (NewsSwipeGesture) -> Void = { _ in }
    /// Where the finger went down (decides the side).
    private(set) var downPoint: CGPoint = .zero
    /// Where the swipe began (after the 25 pt slop): translation is measured from here.
    private(set) var startPoint: CGPoint = .zero
    private(set) var currentPoint: CGPoint = .zero
    var translation: CGPoint { CGPoint(x: currentPoint.x - startPoint.x, y: currentPoint.y - startPoint.y) }
    /// Points per second, from the last 0.1 s of movement.
    private(set) var velocity: CGPoint = .zero
    private weak var trackedTouch: UITouch?
    private var samples: [(p: CGPoint, t: TimeInterval)] = []

    /// The target-action entry; the controller adds the recognizer as its own target.
    @objc func fire() { onEvent(self) }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if trackedTouch != nil {
            for t in touches { ignore(t, for: event) }
            return
        }
        guard let touch = touches.first, let view else { state = .failed; return }
        let p = touch.location(in: view)
        guard canStart(p) else { state = .failed; return }
        trackedTouch = touch
        downPoint = p
        startPoint = p
        currentPoint = p
        samples = [(p, touch.timestamp)]
        velocity = .zero
        for t in touches where t !== touch { ignore(t, for: event) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = trackedTouch, touches.contains(touch), let view else { return }
        currentPoint = touch.location(in: view)
        record(currentPoint, touch.timestamp)
        switch state {
        case .possible:
            let t = translation
            switch NewsSwipeMath.startDecision(dx: t.x, dy: t.y) {
            case .some(true):
                // Begin from the current point so the row does not jump by the 25 pt slop.
                startPoint = currentPoint
                state = .began
            case .some(false):
                state = .failed
            case .none:
                break
            }
        case .began, .changed:
            state = .changed
        default:
            break
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = trackedTouch, touches.contains(touch) else { return }
        if let view { currentPoint = touch.location(in: view); record(currentPoint, touch.timestamp) }
        state = (state == .began || state == .changed) ? .ended : .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = trackedTouch, touches.contains(touch) else { return }
        state = (state == .began || state == .changed) ? .cancelled : .failed
    }

    override func reset() {
        super.reset()
        trackedTouch = nil
        samples = []
        velocity = .zero
    }

    private func record(_ p: CGPoint, _ t: TimeInterval) {
        samples.append((p, t))
        samples.removeAll { t - $0.t > 0.1 }
        if let first = samples.first, t - first.t > 0.001 {
            let dt = CGFloat(t - first.t)
            velocity = CGPoint(x: (p.x - first.p.x) / dt, y: (p.y - first.p.y) / dt)
        }
    }
}

/// The open row's tap (closes it, or performs the revealed button); its own target, like the pan.
@MainActor final class NewsSwipeTap: UITapGestureRecognizer {
    var onTap: (UITapGestureRecognizer) -> Void = { _ in }

    @objc func fire() { onTap(self) }
}

// MARK: - Button and ticker

/// One revealed swipe button (approved stage 3 phone): a 50 pt circle filled with its colour and the
/// glyph (SF Symbol 20 semibold) on it in the ink colour, centred in the row's height.
private final class NewsSwipeButton: UIView {
    private let circle = UIView()
    private let icon = UIImageView()

    init(symbol: String, fill: UIColor, glyph: UIColor, label: String) {
        super.init(frame: .zero)
        circle.backgroundColor = fill
        circle.isUserInteractionEnabled = false
        circle.layer.cornerCurve = .circular
        addSubview(circle)
        let cfg = UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)
        icon.image = UIImage(systemName: symbol, withConfiguration: cfg)
        icon.tintColor = glyph
        icon.contentMode = .center
        circle.addSubview(icon)
        isAccessibilityElement = false
        accessibilityLabel = label
    }

    required init?(coder: NSCoder) { return nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        // A 50 pt circle at rest; widened while armed (11.3) it stretches into a capsule of the same
        // height, the glyph staying in its middle.
        let d = min(NewsSwipeMath.buttonWidth, bounds.width, bounds.height)
        let cw = max(d, bounds.width)
        circle.frame = CGRect(x: (bounds.width - cw) / 2, y: (bounds.height - d) / 2, width: cw, height: d)
        circle.layer.cornerRadius = d / 2
        icon.frame = circle.bounds
    }
}

/// Frame clock for the swipe springs. Stops itself when the controller is gone or settled.
@MainActor private final class NewsSwipeTicker: NSObject {
    /// Returns false to stop.
    var onTick: (CGFloat) -> Bool = { _ in false }
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0

    func start() {
        guard link == nil else { return }
        let l = CADisplayLink(target: self, selector: #selector(step(_:)))
        // ProMotion: tick at up to 120 Hz like the UIKit springs (the app sets
        // CADisableMinimumFrameDurationOnPhone).
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
        last = 0
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func step(_ l: CADisplayLink) {
        let now = l.timestamp
        let dt = last == 0 ? 1.0 / 60.0 : min(1.0 / 20.0, max(0, now - last))
        last = now
        if !onTick(CGFloat(dt)) { stop() }
    }
}
