import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Swipe actions on For you rows (newsfeed SPEC 8.7, ANIMATIONS 11): left edge dragging right =
/// "Interesting", right edge dragging left = "Not Interested". Added and search rows never get one.
/// Looks like the system list swipe (owner 2026-12-03): the whole row slides as one, clipped to the
/// row; behind it the revealed gap is filled edge to edge, full row height, in the action's colour
/// (green Interesting on the left, system red Not Interested on the right) with the white glyph
/// centred in it. No plate, no circle, no grey under the moving row.
///
/// HOW A CELL USES IT (lane L2):
///   • `content` is a wrapper view INSIDE `contentView` the controller moves with `transform`; nothing
///     else may set that view's transform or alpha. Never `contentView` itself: the cell's own layout
///     writes `contentView.frame`, which cancels a transform there (TF 1303: the text stayed put while
///     the action slid). The cascade rise, `NewsHiddenMotion.fadeOut` and
///     `NewsHiddenMotion.undoReturn` must target a view INSIDE `content`, never `content` itself (the
///     close spring keeps writing its transform for about 0.5 s after a Not Interested swipe).
///   • `content` has a CLEAR background, so the row keeps the list's own ground while it moves. The
///     action fill only ever covers the revealed gap, never under the row.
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
    /// The revealed gap, filled solid in the showing side's colour, pinned to the row's edge.
    private let underlay = UIView()
    /// Interesting: the system green (light and dark values of its own).
    private static let leftTint = UIColor.systemGreen
    /// The Not Interested red: the system red, so light mode gets its own value (#ff3b30) and dark
    /// mode the approved phone's #ff453a.
    private static let rightTint = UIColor.systemRed
    private let leftButton = NewsSwipeGlyph(symbol: "hand.thumbsup.fill", label: "Interesting")
    private let rightButton = NewsSwipeGlyph(symbol: "hand.thumbsdown.fill", label: "Not Interested")
    /// The row is clipped while it moves; what the host had before comes back at rest.
    private var clipping = false
    private var clipWas = false
    private let ticker = NewsSwipeTicker()

    // MARK: Motion state (ANIMATIONS 11.1 - 11.8)

    /// Content x offset in `host` points: positive = moved right (the left button shows).
    private var body = NewsSwipeSpring(response: 0.5, damping: 1.0)
    /// Swipe surface progress (the separator fades with it).
    private var surfaceSpring = NewsSwipeSpring(response: 0.66, damping: 0.95)
    private var scaleSpring = NewsSwipeSpring(response: 0.5, damping: 0.7)
    private var alphaSpring = NewsSwipeSpring(response: 0.25, damping: 1.0)
    /// 11.3: armed, the glyph leaves its stuck place and rides next to the row's edge (0.5 / 1.0).
    private var widenSpring = NewsSwipeSpring(response: 0.5, damping: 1.0)

    private var side: NewsSwipeSide?
    private var dragging = false
    private var armed = false
    /// Once armed in a touch, the body tracks on its spring for the rest of that touch (11.2).
    private var springTracking = false
    private var dragBase: CGFloat = 0

    init(host: UIView, content: UIView, separator: UIView?, onInteresting: @escaping () -> Void,
         onNotInterested: @escaping () -> Void, canBegin: @escaping (CGPoint) -> Bool) {
        self.host = host
        self.content = content
        self.separator = separator
        self.onInteresting = onInteresting
        self.onNotInterested = onNotInterested
        self.canBegin = canBegin
        super.init()

        underlay.isUserInteractionEnabled = false
        underlay.isHidden = true
        for b in [leftButton, rightButton] {
            b.alpha = 0
            b.isUserInteractionEnabled = false
        }
        // Under everything the cell draws (its contentView holds the moving row).
        host.insertSubview(underlay, at: 0)
        host.insertSubview(leftButton, aboveSubview: underlay)
        host.insertSubview(rightButton, aboveSubview: underlay)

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
        apply()
    }

    /// A tap on the row. True when the swipe used it: an open row closes (a tap on its revealed
    /// action performs that action first). False = the row handles the tap as usual.
    @discardableResult
    func handleTap(at point: CGPoint) -> Bool {
        guard isOpen || !body.isSettled || abs(body.value) > 0.5 else { return false }
        if isOpen, let side, revealedFrame().contains(point) {
            perform(side)
        } else {
            close(animated: true)
        }
        return true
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
        body.isSettled && surfaceSpring.isSettled && widenSpring.isSettled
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
            widenSpring.snap(to: widenSpring.target)
            scaleSpring.snap(to: scaleSpring.target)
            alphaSpring.snap(to: alphaSpring.target)
            if !dragging { body.snap(to: body.target) }
        } else {
            surfaceSpring.step(dt)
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

        // The moving row never draws outside its own row (the neighbours stay clean). The clip goes on
        // the view holding `content` (the cell's contentView), not on `host`: the Full row writes the
        // cell's own clip for Show more's height pass and on reuse, and a save/restore here put back
        // a stale value over those writes.
        let clipView = content.superview ?? host
        if abs(x) > 0.5 {
            if !clipping {
                clipWas = clipView.clipsToBounds
                clipView.clipsToBounds = true
                clipping = true
            }
        } else if clipping {
            clipView.clipsToBounds = clipWas
            clipping = false
        }

        let b = host.bounds
        let progress = max(0, min(1, surfaceSpring.value))
        separator?.alpha = 1 - progress

        // The revealed gap only, solid, full row height: the row (clear, on the list's ground) covers
        // the rest, so nothing tints or greys the row itself.
        let showing: NewsSwipeSide? = x > 0.5 ? .left : (x < -0.5 ? .right : nil)
        underlay.frame = revealedFrame()
        underlay.backgroundColor = showing == .right ? Self.rightTint : Self.leftTint
        underlay.isHidden = showing == nil

        let scale = max(0.01, scaleSpring.value)
        let alpha = max(0, min(1, alphaSpring.value))
        let d = NewsSwipeGlyph.side
        for (s, glyph) in [(NewsSwipeSide.left, leftButton), (NewsSwipeSide.right, rightButton)] {
            let on = showing == s
            glyph.transform = .identity
            glyph.bounds = CGRect(x: 0, y: 0, width: d, height: d)
            glyph.center = CGPoint(x: glyphCenterX(for: s, width: b.width), y: b.midY)
            glyph.transform = CGAffineTransform(scaleX: scale, y: scale)
            glyph.alpha = on ? alpha : 0
        }
    }

    /// The revealed gap in `host`: from the row's edge to the moved content's edge.
    private func revealedFrame() -> CGRect {
        guard let host else { return .zero }
        let b = host.bounds
        let x = body.value
        if x > 0.5 { return CGRect(x: 0, y: 0, width: x, height: b.height) }
        if x < -0.5 { return CGRect(x: b.width + x, y: 0, width: -x, height: b.height) }
        return CGRect(x: 0, y: 0, width: 0, height: b.height)
    }

    /// The glyph's centre x in `host`. It rides in the middle of the revealed gap until the gap
    /// reaches the open distance, then stays there at the edge; armed, it moves over on its spring to
    /// ride next to the row's edge (the full-swipe cue).
    private func glyphCenterX(for s: NewsSwipeSide, width w: CGFloat) -> CGFloat {
        let reveal = abs(body.value)
        let half = NewsSwipeMath.openDistance / 2
        let stuck = min(reveal / 2, half)
        let follow = max(stuck, reveal - half)
        let p = max(0, min(1, widenSpring.value))
        let fromEdge = stuck + (follow - stuck) * p
        return s == .left ? fromEdge : w - fromEdge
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

/// The revealed action's white glyph (the app's own thumbs glyphs, as in the News vote menu), SF
/// Symbol 20 semibold, sitting on the solid action fill.
private final class NewsSwipeGlyph: UIImageView {
    /// The glyph's box side in points.
    static let side: CGFloat = 44

    init(symbol: String, label: String) {
        // init(frame:), not init(image:): UIKit's init(image:) calls init(frame:) on the subclass.
        super.init(frame: .zero)
        let cfg = UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)
        image = UIImage(systemName: symbol, withConfiguration: cfg)
        tintColor = .white
        contentMode = .center
        isAccessibilityElement = false
        accessibilityLabel = label
    }

    required init?(coder: NSCoder) { return nil }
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
