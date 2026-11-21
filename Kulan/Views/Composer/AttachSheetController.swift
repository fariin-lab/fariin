import Observation
import SwiftUI
import UIKit
import MapKit

// ⛔ THE ATTACH SHEET IS OUR OWN CONTAINER, NOT `.sheet` — owner, 2026-09-28, build 789: "+ sometimes
// does not open, sometimes does not close, it lags after many times; copy the reference app exactly".
//
// What `.sheet` + `.navigationTransition(.zoom)` did, and why it could not be patched:
// - The "+" was hidden BEFORE the sheet was asked to present. SwiftUI drops a presentation asked for
//   while the last dismissal is still running, and then nothing ever showed the "+" again: a dead,
//   invisible button until the next successful close.
// - The zoom's own interactive dismissal fought the 62%/full detent snap (the reason it was pulled
//   twice before, July and 2026-08-24).
// - Every tap wrote four to eight `@State`s on ThreadView, each a full re-render of the chat.
// - The "+" was hidden through `alpha`, which the composer also animates for its own states.
//
// This is the shape the reference app uses (`AttachmentController` + `AttachmentContainer`): one
// container that owns its geometry, its drag and its springs, with a phase machine so a tap during
// an animation reverses it instead of queueing a second presentation. Every number below is theirs,
// read off their source, not tuned by eye:
//
//   open   position  customSpring(damping 110, initialVelocity 1.1), 0.40s
//          size+scale customSpring(damping 110, initialVelocity 0),   0.45s
//          corners   easeInOut 0.20s, circle → 38
//          content   alpha 0 → 1, 0.20s;  "+" glyph fades out 0.15s;  dim 0.30s linear
//   close  position  customSpring(damping 110, v), 0.40s
//          size+scale customSpring(damping 124, v), 0.30s;  corners customSpring(124, v), 0.20s
//          content   alpha 1 → 0, 0.12s;  glyph back 0.22s;  glass fades 0.15s after 0.20s
//   drag   dismiss when pulled > 60pt below rest or flicked > 300pt/s down;
//          between rest and full: flick ±300pt/s decides, else the nearer half;
//          snap customSpring(damping 124, v = |velocity / distance|), 0.45s; "stay" easeInOut 0.30s
//
// Their `customSpring` is a CASpringAnimation (mass 5, stiffness 900, damping d) whose whole settling
// time is squeezed into the stated duration by `speed`. `RefSpring` rebuilds that exact curve for
// `UIViewPropertyAnimator` (see there), which is what makes every animation here interruptible.

/// The reference app's `customSpring` as a property animator. Their CASpringAnimation runs for its
/// `settlingDuration` at `speed = settling / duration`, i.e. the spring's clock runs K times fast.
/// x(t) = X(K·t) solves m·x'' + (c·K)·x' + (k·K²)·x = 0 with x'(0) = K·X'(0), so the same curve
/// in wall-clock time is damping c·K, stiffness k·K², initial velocity v·K.
@MainActor enum RefSpring {
    static func animator(damping: CGFloat, velocity: CGFloat, duration: TimeInterval) -> UIViewPropertyAnimator {
        let probe = CASpringAnimation()
        probe.mass = 5
        probe.stiffness = 900
        probe.damping = damping
        probe.initialVelocity = velocity
        let k = max(probe.settlingDuration / duration, 0.01)
        let p = UISpringTimingParameters(mass: 5, stiffness: 900 * k * k, damping: damping * k,
                                         initialVelocity: CGVector(dx: velocity * k, dy: velocity * k))
        return UIViewPropertyAnimator(duration: duration, timingParameters: p)
    }

    /// The SAME curve as `animator(damping:velocity:duration:)`, as progress 0→1 against wall-clock
    /// seconds, for a snap that is stepped by hand (`AttachSheetController.stepper`). The scaled
    /// spring m·x'' + c·x' + k·x = 0 with m = 5, k = 900·K², c = damping·K, x'(0) = velocity·K,
    /// solved in closed form for displacement d = 1 − progress (d(0) = 1, d'(0) = −v0).
    static func curve(damping: CGFloat, velocity: CGFloat, duration: TimeInterval) -> (Double) -> Double {
        let probe = CASpringAnimation()
        probe.mass = 5
        probe.stiffness = 900
        probe.damping = damping
        probe.initialVelocity = velocity
        let K = max(probe.settlingDuration / duration, 0.01)
        let m = 5.0, k = 900 * K * K, c = Double(damping) * K, v0 = Double(velocity) * K
        let w0 = (k / m).squareRoot()
        let z = c / (2 * (k * m).squareRoot())
        if z < 1 {
            let wd = w0 * (1 - z * z).squareRoot()
            let b = (z * w0 - v0) / wd
            return { t in 1 - exp(-z * w0 * t) * (cos(wd * t) + b * sin(wd * t)) }
        } else if z == 1 {
            return { t in 1 - exp(-w0 * t) * (1 + (w0 - v0) * t) }
        } else {
            let r = (z * z - 1).squareRoot()
            let r1 = -w0 * (z - r), r2 = -w0 * (z + r)
            let a = (-v0 - r2) / (r1 - r2)
            return { t in 1 - (a * exp(r1 * t) + (1 - a) * exp(r2 * t)) }
        }
    }
}

/// The bottom inset the hosted panel pads itself by. The host is told to ignore the container safe
/// area (it moves below the screen while dragged, and a changing inset would make the bottom bar
/// jump), so the home-indicator band is handed in as a number instead; 0 while the keyboard is up,
/// which brings its own inset.
@Observable final class AttachSheetMetrics {
    var bottom: CGFloat = 0
    /// How far the sheet's sides have come OUT from where they sit at rest (0 at half, `restInset`
    /// at full). The attach bar adds it to its side margin so it holds still on the SCREEN.
    var side: CGFloat = 0
}

extension EnvironmentValues {
    /// The live metrics object, not the number: see `AttachSheetRoot`.
    @Entry var attachSheetMetrics: AttachSheetMetrics? = nil
}

/// ⛔ ONLY THE BAR HEARS THE SIDE CHANGE — owner 2026-10-17, lag going from half to full. `side`
/// changes on every frame of a drag or snap. Read here, it re-ran this body each frame and pushed
/// a new environment value through the whole panel; now the object rides the environment once and
/// only `AttachSheetSideMargin` reads `side`, so only that modifier updates per frame.
private struct AttachSheetRoot: View {
    let metrics: AttachSheetMetrics
    let content: AnyView
    var body: some View {
        content.safeAreaPadding(.bottom, metrics.bottom)
            .environment(\.attachSheetMetrics, metrics)
    }
}

@MainActor
final class AttachSheetController: UIViewController, UIGestureRecognizerDelegate {
    enum Phase { case closed, opening, open, closing }
    private(set) var phase: Phase = .closed

    /// Called when the sheet closes ITSELF (drag, tap outside), so the owner's flag follows.
    var onUserClose: (() -> Void)?
    /// A tap on the "+" while the sheet is shrinking back into it: the owner re-opens.
    var onReopenTap: (() -> Void)?
    /// Once, when the sheet is fully gone and dismissed.
    var onClosed: (() -> Void)?
    /// The sheet is at its full height, or has just started leaving it (said at the snap, before
    /// the movement, so what depends on it can go before the sheet looks small). Owner 2026-10-14:
    /// the attach bar's close button shows only when the sheet is full.
    var onExpandedChange: ((Bool) -> Void)?

    private let metrics = AttachSheetMetrics()
    private let host: UIHostingController<AttachSheetRoot>
    private let dim = UIView()
    private let shell = UIView()
    private let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private let glyph = UIImageView(image: UIImage(named: "ic_composer_plus")?.withRenderingMode(.alwaysTemplate))
    private let content = UIView()
    private let grabber = UIView()

    private var animators: [UIViewPropertyAnimator] = []
    private var laterGen = 0
    private var sheetTop: CGFloat = 0
    private var isExpanded = false {
        didSet {
            guard isExpanded != oldValue else { return }
            if holdExpandedNote { expandedNotePending = true } else { onExpandedChange?(isExpanded) }
        }
    }
    /// ⛔ "FULL" IS TOLD AFTER THE SNAP, NOT AT ITS FIRST FRAME — owner 2026-10-17, lag going from
    /// half to full. The note re-renders the whole chat screen (its `attachSheetFull`), and it went
    /// out on the very frame the snap started. Going up it now waits for `stopDriving`; it only
    /// gates the bar's X, which also needs the grid scrolled a row, and the snap keeps it at the top.
    private var holdExpandedNote = false
    private var expandedNotePending = false
    private var keyboardUp = false

    // Drag state
    private var scroll: UIScrollView?
    /// Set by the simultaneous-recognition callback just before the pan begins.
    private weak var touchedScroll: UIScrollView?
    private var scrollBounced = true
    private var lastTranslation: CGFloat = 0
    private var sheetMoved = false
    /// This drag reached full height and carried on into the photos (see `pan`).
    private var handedToScroll = false

    init(root: AnyView) {
        host = UIHostingController(rootView: AttachSheetRoot(metrics: metrics, content: root))
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        host.safeAreaRegions = .keyboard
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setRoot(_ root: AnyView) {
        host.rootView = AttachSheetRoot(metrics: metrics, content: root)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        // The reference's attach dim: black at 25%.
        dim.backgroundColor = UIColor.black.withAlphaComponent(0.25)
        dim.alpha = 0
        view.addSubview(dim)

        shell.clipsToBounds = true
        shell.layer.cornerCurve = .continuous
        shell.isHidden = true
        view.addSubview(shell)

        glass.isUserInteractionEnabled = false
        shell.addSubview(glass)
        glyph.tintColor = .label
        glyph.sizeToFit()
        glass.contentView.addSubview(glyph)

        content.backgroundColor = .clear
        shell.addSubview(content)
        addChild(host)
        host.view.backgroundColor = .systemBackground
        content.addSubview(host.view)
        host.didMove(toParent: self)

        // The system sheet's drag indicator, which the panel has relied on since August.
        grabber.backgroundColor = .tertiaryLabel
        grabber.layer.cornerRadius = 2.5
        grabber.isUserInteractionEnabled = false
        content.addSubview(grabber)

        let tap = UITapGestureRecognizer(target: self, action: #selector(backgroundTap(_:)))
        tap.delegate = self
        view.addGestureRecognizer(tap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(pan(_:)))
        pan.delegate = self
        shell.addGestureRecognizer(pan)

        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillShow),
                                               name: UIResponder.keyboardWillShowNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillHide),
                                               name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        dim.frame = view.bounds
        if !keyboardUp { setBottom(bottomPad(forTop: sheetTop)) }
        // A size change (rotation) while resting re-seats the sheet; never under a running animation.
        if phase == .open, animators.allSatisfy({ $0.state != .active }), stepper == nil, scroll == nil {
            setTop(isExpanded ? expandedTop : compactTop)
        }
    }

    // MARK: - Geometry

    /// 62% of the screen, as the detent was (user spec: the camera row plus ~3 photo rows).
    private var compactTop: CGFloat { view.bounds.height - (view.bounds.height * 0.62).rounded() }
    /// Where the system's large detent sat: just under the status bar.
    private var expandedTop: CGFloat { view.safeAreaInsets.top > 0 ? view.safeAreaInsets.top + 10 : 0 }

    /// ⛔ IT FLOATS AT REST — owner, 2026-09-28, with a picture: "the sheet is touching the corners
    /// and the bottom, make it like before, before had space". The system sheet it replaced sat
    /// inset from both sides and the bottom at its 62% detent and went edge to edge only at full
    /// height, as every iOS 26 sheet does. Same here: `restInset` at rest (and while pulled down
    /// from rest), easing to 0 as the top travels up to full.
    private static let restInset: CGFloat = 8
    /// The sheet's top corners; a photo closing onto a top-row tile is clipped by the same curve.
    static let topCornerRadius: CGFloat = 38

    private func inset(forTop y: CGFloat) -> CGFloat {
        let span = compactTop - expandedTop
        guard span > 1 else { return Self.restInset }
        return Self.restInset * min(max((y - expandedTop) / span, 0), 1)
    }

    /// The sheet's frame for a top edge. Above rest it grows (its bottom stays put); below rest it
    /// only moves, so the panel's own layout is not touched while it is pulled away.
    private func frame(forTop y: CGFloat) -> CGRect {
        let b = view.bounds
        let i = inset(forTop: y)
        let bottom = b.height - i
        let height = y >= compactTop ? bottom - compactTop : bottom - y
        return CGRect(x: i, y: y, width: b.width - 2 * i, height: height)
    }

    /// The home-indicator band the panel pads its bar by, less the gap the sheet already floats
    /// above the screen's bottom, so the bar stays where it was.
    /// ⛔ THE SYSTEM SHEET'S CORNERS — owner, 2026-09-29, the attach sheet beside the chat wallpaper
    /// sheet (a system sheet): "that one's corners, spacing and bottom look perfect, this one does
    /// not". Ours was one fixed 38 on all four corners, so at the bottom, where the sheet floats
    /// `restInset` inside the screen's much rounder corners, the gap between the two opened up at
    /// each corner. The system sheet's bottom corners are CONCENTRIC with the display; these are too
    /// (`containerConcentric`, with a floor per `StoryCameraDoor.appleCardRadius`: 55, the modern
    /// display corner, less the inset). The top keeps its 38. Every corner write on the shell goes
    /// through these two, so the grow/shrink to and from the "+" and the resting shape are one
    /// mechanism and never overwrite each other.
    private func restCorners() {
        let top = UICornerRadius.fixed(Self.topCornerRadius)
        let bottom = UICornerRadius.containerConcentric(minimum: 55 - Self.restInset)
        shell.cornerConfiguration = .corners(topLeftRadius: top, topRightRadius: top,
                                             bottomLeftRadius: bottom, bottomRightRadius: bottom)
    }

    private func setCorners(_ r: CGFloat) {
        shell.cornerConfiguration = .uniformCorners(radius: .fixed(r))
    }

    /// ⛔ ONE GAP FROM THE SHEET'S BOTTOM, HALF OR FULL — owner, 2026-09-29: "the attach bar and the
    /// Album button use different padding when the sheet is half and when it is full; use one, like
    /// the reference". This subtracted the sheet's CURRENT inset, which pinned the bar to the SCREEN:
    /// 26pt above the sheet's edge at half (the sheet floats 8pt up) and 34pt at full, easing
    /// between them on every drag. The resting number now holds in both states, so the bar keeps
    /// the same distance from the sheet's own bottom edge and moves with the sheet.
    private func bottomPad(forTop y: CGFloat) -> CGFloat {
        max(0, view.safeAreaInsets.bottom - Self.restInset)
    }

    private func layoutContent(size: CGSize) {
        content.frame = CGRect(origin: .zero, size: size)
        host.view.frame = content.bounds
        grabber.frame = CGRect(x: (size.width - 36) / 2, y: 5, width: 36, height: 5)
    }

    /// Resting geometry (identity transform): frame, content, corners.
    private func setTop(_ y: CGFloat) {
        sheetTop = y
        let f = frame(forTop: y)
        shell.transform = .identity
        shell.bounds = CGRect(origin: .zero, size: f.size)
        shell.center = CGPoint(x: f.midX, y: f.midY)
        glass.frame = shell.bounds
        // While a snap is being followed frame by frame (`driveTick`), the panel is NOT laid out
        // here: this runs inside the animator, and animating the panel to its final size is exactly
        // the one-shot layout that broke the fast swipe.
        guard !driving || stepper != nil else { return }
        if !keyboardUp { setBottom(bottomPad(forTop: y)) }
        setSide(forTop: y)
        layoutContent(size: f.size)
        host.view.layoutIfNeeded()
    }

    // MARK: - Following an animated resize

    /// ⛔ THE PANEL FOLLOWS THE SHEET EVERY FRAME OF A SNAP — owner, 2026-09-29, twice: a FAST swipe
    /// down on the full sheet threw the attach bar upward and left a black (dark) or white (light)
    /// band under it; a slow drag was fine.
    ///
    /// A drag calls `setTop` per touch, so the SwiftUI panel re-lays out every frame. A flick puts
    /// the whole resize inside ONE animator, and the panel was laid out once, at the final size.
    /// The first fix (593cf43f) placed that final-size panel on the shell's bottom edge and slid it
    /// to 0 alongside the shell; the flick's spring OVERSHOOTS, and below rest the shell only moves
    /// (its height is clamped, `frame(forTop:)`) while the panel's offset kept travelling, so the
    /// panel rode up out of the shell: bar too high, empty band under it. Now a display link reads
    /// the shell's in-flight (presentation) size each frame and lays the panel out at it, without
    /// animation: the same per-frame layout the drag already gets, on the animator's clock.
    private var link: CADisplayLink?
    private var driving = false

    /// ⛔ THE SNAP IS STEPPED BY HAND, SHEET AND PANEL IN THE SAME FRAME — owner 2026-10-15, two
    /// pictures mid-snap: going full the attach bar rode up with a gap under it; going small it sank
    /// out of the bottom. The animator moved the shell in Core Animation while `driveTick` read the
    /// shell's presentation and laid the panel out from it, which lands a frame later: the bar sat
    /// where the bottom WAS, a whole frame's travel off (30-60pt in a fast snap). A finger drag never
    /// did this because `setTop` moves both in one pass. The snap now does the same: each tick works
    /// out the spring's value for the frame about to be shown (`targetTimestamp`) and calls `setTop`,
    /// so the shell and the panel are committed together. Same spring (`RefSpring.curve`).
    private var stepper: (start: CFTimeInterval?, from: CGFloat, to: CGFloat,
                          curve: (Double) -> Double, duration: Double)?

    private func startDriving() {
        link?.invalidate()
        driving = true
        let l = CADisplayLink(target: self, selector: #selector(driveTick))
        l.add(to: .main, forMode: .common)
        link = l
    }

    private func stopDriving() {
        stepper = nil
        holdExpandedNote = false
        if expandedNotePending {
            expandedNotePending = false
            onExpandedChange?(isExpanded)
        }
        guard driving || link != nil else { return }
        driving = false
        link?.invalidate()
        link = nil
    }

    @objc private func driveTick() {
        if var st = stepper, let l = link {
            if st.start == nil { st.start = l.timestamp; stepper = st }
            let t = l.targetTimestamp - (st.start ?? l.timestamp)
            let done = t >= st.duration
            let y = done ? st.to : st.from + (st.to - st.from) * CGFloat(st.curve(t))
            UIView.performWithoutAnimation { setTop(y) }
            if done { finishDriving() }
            return
        }
        guard let p = shell.layer.presentation() else { return }
        let size = p.bounds.size
        let top = p.position.y - size.height / 2
        UIView.performWithoutAnimation {
            if !keyboardUp { setBottom(bottomPad(forTop: top)) }
            setSide(forTop: top)
            layoutContent(size: size)
            host.view.layoutIfNeeded()
        }
    }

    /// The end of a followed snap: one exact layout at the resting size.
    private func finishDriving() {
        stopDriving()
        if !keyboardUp { setBottom(bottomPad(forTop: sheetTop)) }
        setSide(forTop: sheetTop)
        layoutContent(size: shell.bounds.size)
        host.view.layoutIfNeeded()
    }

    /// ⛔ THE GLYPH LIVES IN THE GLASS'S OWN SPACE, not the shell's — owner, 2026-09-28, with a
    /// picture: the "+" sat low in its circle as the sheet closed. The glass is framed at the
    /// shell's visible square, whose origin is (0, (h − w) / 2) in shell coordinates; centring the
    /// glyph at that square's `mid` put it that far below the circle's middle.
    private static func middle(of glassFrame: CGRect) -> CGPoint {
        CGPoint(x: glassFrame.width / 2, y: glassFrame.height / 2)
    }

    private func sourceRect() -> CGRect {
        let r = ChatComposerView.AttachSource.windowRect
        guard r != .zero, let w = view.window else { return .zero }
        return view.convert(r, from: w)
    }

    // MARK: - Animation bookkeeping

    private func run(_ a: UIViewPropertyAnimator, after delay: TimeInterval = 0) {
        animators.append(a)
        a.addCompletion { [weak self, weak a] _ in
            guard let self, let a else { return }
            self.animators.removeAll { $0 === a }
        }
        if delay > 0 { a.startAnimation(afterDelay: delay) } else { a.startAnimation() }
    }

    /// A delayed step that `stopAll` cancels (by generation), so a reversed animation never gets a
    /// stale "show the +" from the one it replaced.
    private func later(_ delay: TimeInterval, _ body: @escaping () -> Void) {
        let gen = laterGen
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.laterGen == gen else { return }
                body()
            }
        }
    }

    /// Freezes every running animation where it is on screen (no completions run) — the one door
    /// for reversing or grabbing mid-flight, so two animations never own the same property.
    private func stopAll() {
        for a in animators where a.state == .active { a.stopAnimation(true) }
        animators.removeAll()
        laterGen &+= 1
        // A grab mid-snap: the drag lays the panel out from here (`setTop` per touch).
        stopDriving()
    }

    private func linear(_ d: TimeInterval, _ body: @escaping () -> Void) -> UIViewPropertyAnimator {
        UIViewPropertyAnimator(duration: d, curve: .linear, animations: body)
    }
    private func easeInOut(_ d: TimeInterval, _ body: @escaping () -> Void) -> UIViewPropertyAnimator {
        UIViewPropertyAnimator(duration: d, curve: .easeInOut, animations: body)
    }

    // MARK: - Open

    /// Grows the sheet out of the "+". From `.closing` it reverses from wherever it is.
    func open() {
        guard isViewLoaded, phase == .closed || phase == .closing else { return }
        let reversing = phase == .closing
        stopAll()
        phase = .opening
        isExpanded = false
        shell.isHidden = false
        shell.isUserInteractionEnabled = true
        content.isUserInteractionEnabled = true

        let target = frame(forTop: compactTop)
        sheetTop = compactTop
        // The bar's pad for the floating rest, before the first layout, or it lands 8pt off and
        // jumps when the grow finishes.
        if !keyboardUp { setBottom(bottomPad(forTop: compactTop)) }
        let src = sourceRect()

        guard src != .zero else {
            // No "+" on screen (text-only request, recording): the reference's plain slide-up.
            if !reversing {
                glass.isHidden = true
                content.alpha = 1
                restCorners()
                setTop(compactTop)
                shell.center.y += view.bounds.height
            }
            let a = UIViewPropertyAnimator(duration: 0.4, timingParameters: UICubicTimingParameters(
                controlPoint1: CGPoint(x: 0.23, y: 1), controlPoint2: CGPoint(x: 0.32, y: 1)))
            a.addAnimations { [self] in setTop(compactTop); restCorners(); content.alpha = 1 }
            a.addCompletion { [weak self] p in if p == .end { self?.didOpen() } }
            run(a)
            run(linear(0.3) { [self] in dim.alpha = 1 })
            return
        }

        let scale = src.width / target.width
        ChatComposerView.AttachSource.setLifted(true)

        if !reversing {
            // The start: a circle the width of the sheet, centred on its middle band, scaled down
            // to the button and sitting on it, dressed as the button (glass + glyph).
            layoutContent(size: target.size)
            host.view.layoutIfNeeded()
            let square = CGRect(x: 0, y: (target.height - target.width) / 2, width: target.width, height: target.width)
            shell.transform = .identity
            shell.bounds = square
            glass.frame = square
            glass.isHidden = false
            glass.alpha = 1
            shell.center = CGPoint(x: src.midX, y: src.midY)
            shell.transform = CGAffineTransform(scaleX: scale, y: scale)
            setCorners(target.width / 2)
            glyph.center = Self.middle(of: square)
            glyph.transform = CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)
            glyph.alpha = 1
            content.alpha = 0
        }
        view.layoutIfNeeded()

        let full = CGRect(origin: .zero, size: target.size)
        let position = RefSpring.animator(damping: 110, velocity: 1.1, duration: 0.4)
        position.addAnimations { [self] in shell.center = CGPoint(x: target.midX, y: target.midY) }
        position.addCompletion { [weak self] p in if p == .end { self?.didOpen() } }

        let size = RefSpring.animator(damping: 110, velocity: 0, duration: 0.45)
        size.addAnimations { [self] in
            shell.bounds = full
            shell.transform = .identity
            glass.frame = full
            glyph.center = Self.middle(of: full)
        }

        run(position)
        run(size)
        run(easeInOut(0.2) { [self] in restCorners() })
        run(easeInOut(0.2) { [self] in content.alpha = 1 })
        run(easeInOut(0.15) { [self] in glyph.alpha = 0 })
        run(linear(0.3) { [self] in dim.alpha = 1 })
    }

    private func didOpen() {
        phase = .open
        glass.isHidden = true
        // The real "+" is back under the dim, as in the reference (`sourceGlassView.isHidden = false`).
        ChatComposerView.AttachSource.setLifted(false)
        setTop(isExpanded ? expandedTop : compactTop)
    }

    /// Jumps the grow to its end, for a drag that starts before it finished.
    private func settleOpenNow() {
        stopAll()
        restCorners()
        content.alpha = 1
        glyph.alpha = 0
        dim.alpha = 1
        didOpen()
    }

    /// The panel asked for the full height (caption field focused). Their 0.5s keyboard curve.
    /// The panel follows the resize frame by frame (`startDriving`), as in `snap`.
    func expand() {
        guard phase == .open, !isExpanded, scroll == nil else { return }
        stopAll()
        isExpanded = true
        let a = UIViewPropertyAnimator(duration: 0.5, timingParameters: UICubicTimingParameters(
            controlPoint1: CGPoint(x: 0.23, y: 1), controlPoint2: CGPoint(x: 0.32, y: 1)))
        a.addAnimations { [self] in setTop(expandedTop) }
        a.addCompletion { [weak self] pos in if pos == .end { self?.finishDriving() } }
        startDriving()
        run(a)
    }

    // MARK: - Close

    /// Shrinks the sheet back into the "+". `velocity` is the release speed of a drag (pt/s, down
    /// positive), normalised the reference's way: by the screen height.
    func close(velocity: CGFloat = 0) {
        guard isViewLoaded, phase == .opening || phase == .open else { return }

        // Something is open ON the sheet (an editor after Send): take the whole stack down in one
        // move, the way `.sheet` did, so the sheet never flashes back between the two.
        if presentedViewController != nil {
            stopAll()
            phase = .closing
            presentingViewController?.dismiss(animated: true) { [weak self] in self?.finish(dismissed: true) }
            return
        }

        stopAll()
        phase = .closing
        // The whole shell stops taking touches, not just the panel: it is flying onto the "+", and
        // a tap there has to reach `backgroundTap` to re-open.
        shell.isUserInteractionEnabled = false
        let v = velocity / max(view.bounds.height, 1)
        let src = sourceRect()

        run(easeInOut(0.25) { [self] in dim.alpha = 0 })

        guard src != .zero else {
            let a = easeInOut(0.25) { [self] in shell.center.y = view.bounds.height + shell.bounds.height / 2 }
            a.addCompletion { [weak self] p in if p == .end { self?.finish(dismissed: false) } }
            run(a)
            return
        }

        // The current size, unscaled (an interrupted open is still scaled; its bounds are true).
        let cur = shell.bounds
        let w = cur.width
        let scale = src.width / w
        let square = CGRect(x: 0, y: (cur.height - w) / 2, width: w, height: w)

        glass.isHidden = false
        glass.frame = cur
        glass.alpha = 1
        glyph.center = Self.middle(of: cur)
        glyph.transform = CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)
        ChatComposerView.AttachSource.setLifted(true)

        let position = RefSpring.animator(damping: 110, velocity: v, duration: 0.4)
        position.addAnimations { [self] in shell.center = CGPoint(x: src.midX, y: src.midY) }
        position.addCompletion { [weak self] p in if p == .end { self?.finish(dismissed: false) } }

        let size = RefSpring.animator(damping: 124, velocity: v, duration: 0.3)
        size.addAnimations { [self] in
            shell.bounds = square
            shell.transform = CGAffineTransform(scaleX: scale, y: scale)
            glass.frame = square
            glyph.center = Self.middle(of: square)
        }
        let corners = RefSpring.animator(damping: 124, velocity: v, duration: 0.2)
        corners.addAnimations { [self] in setCorners(w / 2) }

        run(position)
        run(size)
        run(corners)
        run(easeInOut(0.12) { [self] in content.alpha = 0 })
        run(easeInOut(0.22) { [self] in glyph.alpha = 1 })
        // The real "+" takes over as the copy's glass fades: 0.15s from 0.2s in, theirs.
        later(0.2) { ChatComposerView.AttachSource.setLifted(false) }
        run(linear(0.15) { [self] in glass.alpha = 0 }, after: 0.2)
    }

    private func finish(dismissed: Bool) {
        stopAll()
        phase = .closed
        shell.isHidden = true
        ChatComposerView.AttachSource.setLifted(false)
        NotificationCenter.default.removeObserver(self)
        let done: () -> Void = { [weak self] in self?.onClosed?() }
        if dismissed || presentingViewController == nil { done() }
        else { presentingViewController?.dismiss(animated: false, completion: done) }
    }

    /// The chat went away under an open sheet: no animation, just leave nothing behind.
    func tearDown() {
        stopAll()
        ChatComposerView.AttachSource.setLifted(false)
        guard phase != .closed else { return }
        phase = .closed
        NotificationCenter.default.removeObserver(self)
        presentingViewController?.dismiss(animated: false)
    }

    private func userClose(velocity: CGFloat) {
        guard phase == .opening || phase == .open else { return }
        close(velocity: velocity)
        onUserClose?()
    }

    // MARK: - Gestures

    @objc private func backgroundTap(_ g: UITapGestureRecognizer) {
        switch phase {
        case .opening, .open:
            userClose(velocity: 0)
        case .closing:
            // A tap on the "+" while the sheet shrinks into it opens it again from where it is.
            let src = sourceRect().insetBy(dx: -12, dy: -12)
            if src.contains(g.location(in: view)) { onReopenTap?() }
        case .closed:
            break
        }
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if g is UITapGestureRecognizer { return touch.view === view || touch.view === dim }
        return true
    }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let pan = g as? UIPanGestureRecognizer else { return true }
        // `.opening` too: see `settleOpenNow`. Refusing here left the finger to the photo grid for
        // the length of the grow, and the grid rubber-banded past its ends.
        guard phase == .open || phase == .opening else { return false }
        // ⛔ A MAP KEEPS ITS DRAG — owner 2026-10-15: Location opens inside this sheet now, and a
        // vertical drag on the map moved the sheet instead of the map. Below the grabber strip a
        // touch on a map belongs to the map; the strip at the top still moves the sheet.
        if pan.location(in: shell).y > 28, Self.isOverMap(view.hitTest(pan.location(in: view), with: nil)) {
            return false
        }
        let v = pan.velocity(in: view)
        return abs(v.y) > abs(v.x)
    }

    private static func isOverMap(_ hit: UIView?) -> Bool {
        var v = hit
        while let cur = v {
            if cur is MKMapView { return true }
            v = cur.superview
        }
        return false
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        guard g is UIPanGestureRecognizer, let s = other.view as? UIScrollView else { return false }
        // The scroll view whose own pan is running with ours is the one under the finger.
        if Self.isVertical(s), other === s.panGestureRecognizer { touchedScroll = s }
        return true
    }

    /// Is this a scroll view that scrolls up and down (not a sideways strip)?
    private static func isVertical(_ s: UIScrollView) -> Bool {
        !(s.contentSize.width > s.bounds.width + 1 && s.contentSize.height <= s.bounds.height + 1)
    }

    /// The vertical scroll view under the finger, if any (the reference's `findScrollView`). Only
    /// a fallback: `touchedScroll`, handed over by the finger's own pan, is the reliable answer.
    private func scrollView(at p: CGPoint) -> UIScrollView? {
        var v = view.hitTest(p, with: nil)
        while let cur = v, cur !== shell {
            if let s = cur as? UIScrollView, Self.isVertical(s) { return s }
            v = cur.superview
        }
        return nil
    }

    private func atScrollTop(_ s: UIScrollView?) -> Bool {
        guard let s else { return true }
        return s.contentOffset.y <= -s.adjustedContentInset.top + 1
    }

    private func pinScrollTop(_ s: UIScrollView?) {
        guard let s else { return }
        let top = -s.adjustedContentInset.top
        if s.contentOffset.y != top { s.contentOffset.y = top }
    }

    @objc private func pan(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            // ⛔ GRABBED WHILE STILL GROWING — owner, 2026-09-28, two pictures: scrolling in the first
            // moments after opening showed a black band at the top (pulling down) or the bottom
            // (pushing up). The sheet ignored the drag until the grow finished, so the finger
            // moved the grid instead and it stretched past its ends onto the bare sheet. The
            // reference animates in with user interaction allowed; here a grab finishes the grow
            // on the spot and the drag moves the sheet from rest, as it would a moment later.
            if phase == .opening { settleOpenNow() }
            // Grabbed mid-snap: freeze it where it is and carry on from there.
            if !animators.isEmpty || stepper != nil {
                stopAll()
                sheetTop = shell.frame.minY
            }
            // ⛔ THE GRID IS THE ONE THE FINGER IS IN, AND IT DOES NOT BOUNCE WHILE THE SHEET MOVES —
            // owner, 2026-09-28, with a picture: pulling the photos down tore them off the sheet's
            // top and showed a black band. The grid was found by hit-testing SwiftUI content, which
            // can miss; then nothing pinned it and it rubber-banded on its own, and even when found
            // its bounce ran on after the release. The reference turns `bounces` off for the drag
            // and puts it back at the end; the scroll view now comes from its own pan (below).
            scroll = touchedScroll ?? scrollView(at: g.location(in: view))
            touchedScroll = nil
            scrollBounced = scroll?.bounces ?? true
            lastTranslation = 0
            sheetMoved = false
            handedToScroll = false

        case .changed:
            let t = g.translation(in: view).y
            let dy = t - lastTranslation
            lastTranslation = t
            // The sheet moves while it is below full height, or when pulled down with its list at
            // the top; otherwise the list scrolls. Whichever moves, the other holds still.
            if sheetTop > expandedTop + 0.5 || (dy > 0 && atScrollTop(scroll)) {
                sheetMoved = true
                // Off only while the sheet is the thing moving: at full height a plain scroll of
                // the photos keeps its normal bounce.
                if scroll?.bounces == true { scroll?.bounces = false }
                setTop(max(expandedTop, sheetTop + dy))
                pinScrollTop(scroll)
            } else if sheetMoved && !handedToScroll {
                // ⛔ ONE DRAG, SHEET THEN PHOTOS — owner 2026-10-15: dragging up to full height and
                // keeping the finger going scrolled the photos, then on release they jumped back to
                // the top. The release pinned the grid to the top for every drag that had moved the
                // sheet, including this one. As in the reference, the drag now hands over: from here
                // the photos scroll with their normal bounce, and the release leaves them where the
                // finger put them and lets them glide on.
                handedToScroll = true
                scroll?.bounces = scrollBounced
            }

        case .ended, .cancelled, .failed:
            let s = scroll
            scroll = nil
            s?.bounces = scrollBounced
            guard sheetMoved else { return }
            // Handed over at full height and still there: the photos own the end of this drag. The
            // sheet is already at full, so there is nothing to snap and the grid keeps its fling.
            if handedToScroll && sheetTop <= expandedTop + 0.5 {
                isExpanded = true
                setTop(expandedTop)
                return
            }
            // The sheet took this drag: stop the grid's own fling so it cannot glide on (or bounce)
            // while the sheet snaps.
            pinScrollTop(s); s?.setContentOffset(s?.contentOffset ?? .zero, animated: false)
            let vy = g.state == .ended ? g.velocity(in: view).y : 0
            let y = sheetTop

            if y > compactTop {
                if y - compactTop > 60 || vy > 300 { userClose(velocity: vy); return }
                snap(expanded: false, velocity: vy, stay: !isExpanded)
                return
            }
            let mid = (compactTop + expandedTop) / 2
            let toFull: Bool = vy < -300 ? true : (vy > 300 ? false : y < mid)
            pinScrollTop(s)
            snap(expanded: toFull, velocity: vy, stay: toFull == isExpanded)

        default:
            break
        }
    }

    /// To rest or full. A change of state rides their 0.45s spring with the finger's speed; going
    /// back to the state it came from is their plain 0.3s ease.
    private func snap(expanded: Bool, velocity: CGFloat, stay: Bool) {
        stopAll()
        // Going up: hold the "full" note until the snap is over (see `holdExpandedNote`).
        holdExpandedNote = expanded
        isExpanded = expanded
        let target = expanded ? expandedTop : compactTop
        let distance = abs(target - sheetTop)
        let a: UIViewPropertyAnimator
        if stay || distance < 0.5 {
            a = easeInOut(0.3) { [self] in setTop(target) }
        } else {
            // Full <-> half: stepped by hand (see `stepper`), the reference's spring unchanged.
            startDriving()
            stepper = (nil, sheetTop, target,
                       RefSpring.curve(damping: 124, velocity: abs(velocity) / distance, duration: 0.45), 0.45)
            return
        }
        // The panel follows the shell frame by frame (see `driveTick`); one exact layout at the end.
        a.addCompletion { [weak self] pos in if pos == .end { self?.finishDriving() } }
        startDriving()
        run(a)
    }

    // MARK: - Keyboard

    // The home-band pad goes and comes back on the keyboard's own curve (it snapped while the keys slid).
    @objc private func keyboardWillShow(_ n: Notification) {
        keyboardUp = true
        withAnimation(Self.keyboardAnimation(n)) { setBottom(0) }
    }
    @objc private func keyboardWillHide(_ n: Notification) {
        keyboardUp = false
        withAnimation(Self.keyboardAnimation(n)) { setBottom(bottomPad(forTop: sheetTop)) }
    }
    /// The notification's duration and curve as a SwiftUI animation, the same mapping as
    /// `KeyboardWatcher.systemAnimation` (curve 7 = the keyboard's own bezier).
    private static func keyboardAnimation(_ n: Notification) -> Animation {
        let reported = (n.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        let d = reported > .ulpOfOne ? reported : 0.25
        let curve = (n.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt) ?? 7
        return curve == 7 ? .timingCurve(0.23, 1.0, 0.32, 1.0, duration: d) : .easeInOut(duration: d)
    }
    /// Only on a real change (to the half point): an `@Observable` write re-renders the panel even
    /// when equal, and the pad moves with every frame of a drag between rest and full.
    private func setBottom(_ v: CGFloat) {
        let r = (v * 2).rounded() / 2
        if metrics.bottom != r { metrics.bottom = r }
    }

    /// ⛔ THE BAR HOLDS STILL SIDEWAYS, HALF OR FULL — owner 2026-10-15, with the reference app's
    /// sheet at both heights: its attach bar keeps the same gap to the screen's sides while the sheet
    /// comes in 8pt at half and goes edge to edge at full. Ours kept its margin from the SHEET, so it
    /// sat 8pt further in at half than at full. The sheet's lost inset is handed to the bar here, on
    /// the same per-frame path as `setBottom`, so a drag or a snap carries it smoothly.
    private func setSide(forTop y: CGFloat) {
        let r = ((Self.restInset - inset(forTop: y)) * 2).rounded() / 2
        if metrics.side != r { metrics.side = r }
    }
}

// MARK: - SwiftUI door

extension View {
    /// The attach sheet. Same contract as `.sheet(isPresented:onDismiss:)`: the flag opens and
    /// closes it, and flips back to false when the user closes it; `onDismiss` runs once it is gone.
    /// `expandTick` changing asks for the full height.
    func attachSheet<Content: View>(isPresented: Binding<Bool>, expandTick: Int,
                                    onExpanded: @escaping (Bool) -> Void = { _ in },
                                    onDismiss: @escaping () -> Void,
                                    @ViewBuilder content: @escaping () -> Content) -> some View {
        background(AttachSheetAnchor(isPresented: isPresented, expandTick: expandTick,
                                     onExpanded: onExpanded,
                                     onDismiss: onDismiss, content: { AnyView(content()) })
            .frame(width: 0, height: 0)
            .allowsHitTesting(false))
    }
}

private struct AttachSheetAnchor: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let expandTick: Int
    let onExpanded: (Bool) -> Void
    let onDismiss: () -> Void
    let content: () -> AnyView

    func makeUIViewController(context: Context) -> Anchor { Anchor() }

    func updateUIViewController(_ a: Anchor, context: Context) {
        let binding = $isPresented
        a.setPresented = { binding.wrappedValue = $0 }
        a.onDismiss = onDismiss
        a.onExpanded = onExpanded
        a.sync(isPresented: isPresented, expandTick: expandTick, content: content)
    }

    static func dismantleUIViewController(_ a: Anchor, coordinator: ()) { a.sheet?.tearDown() }

    @MainActor final class Anchor: UIViewController {
        private(set) weak var sheet: AttachSheetController?
        var setPresented: ((Bool) -> Void)?
        var onDismiss: (() -> Void)?
        var onExpanded: ((Bool) -> Void)?
        private var lastTick = 0
        private var presenting = false
        /// The owner's flag as last seen. Every async step re-reads it, so a tap that lands between
        /// two steps is never lost and never leaves a sheet up that nobody asked for.
        private var wantsOpen = false
        private var latestContent: (() -> AnyView)?

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }

        func sync(isPresented: Bool, expandTick: Int, content: @escaping () -> AnyView) {
            wantsOpen = isPresented
            latestContent = content
            if let s = sheet {
                if s.phase != .closed { s.setRoot(content()) }
                if isPresented {
                    if s.phase == .closing { s.open() }
                    if expandTick != lastTick { s.expand() }
                } else if s.phase == .opening || s.phase == .open {
                    s.close()
                }
                // `.closed` but not yet gone: `onClosed` checks `wantsOpen` and opens a fresh one.
            } else if isPresented && !presenting {
                present(attempt: 0)
            }
            lastTick = expandTick
        }

        private func present(attempt: Int) {
            guard wantsOpen, let content = latestContent else { presenting = false; return }
            presenting = true
            var top: UIViewController = self
            while let p = top.presentedViewController, !p.isBeingDismissed { top = p }
            // Something is still leaving (a picker, an alert): wait for it rather than have UIKit
            // drop this presentation, which is how the old "+" went dead. Up to a second.
            if top.presentedViewController != nil || top.isBeingDismissed || view.window == nil {
                guard attempt < 20 else { presenting = false; setPresented?(false); return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    MainActor.assumeIsolated { self?.present(attempt: attempt + 1) }
                }
                return
            }
            let s = AttachSheetController(root: content())
            s.onUserClose = { [weak self] in self?.setPresented?(false) }
            s.onReopenTap = { [weak self] in self?.setPresented?(true) }
            s.onExpandedChange = { [weak self] in self?.onExpanded?($0) }
            s.onClosed = { [weak self, weak s] in
                guard let self, self.sheet === s else { return }
                self.sheet = nil
                self.onDismiss?()
                if self.wantsOpen { self.present(attempt: 0) }
            }
            sheet = s
            top.present(s, animated: false) { [weak self, weak s] in
                guard let self, let s else { return }
                self.presenting = false
                s.open()
                if !self.wantsOpen { s.close() }
            }
        }
    }
}

/// Adds the sheet's lost side inset (`AttachSheetMetrics.side`) to a row's side margins, so the row
/// keeps one gap to the screen's sides at half and at full height.
struct AttachSheetSideMargin: ViewModifier {
    @Environment(\.attachSheetMetrics) private var metrics
    func body(content: Content) -> some View { content.padding(.horizontal, metrics?.side ?? 0) }
}
