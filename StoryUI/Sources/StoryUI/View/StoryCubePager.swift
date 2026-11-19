//
//  StoryCubePager.swift
//  StoryUI
//
//  THE PERSON-TO-PERSON CONTAINER, DRIVEN BY A RAW PAN — no UIPageViewController, no scroll view.
//
//  ⚠️ WHY THIS EXISTS AT ALL, since the cube already worked on a `UIPageViewController`.
//
//  It worked by borrowing somebody else's motion. The fold was computed every frame from where UIKit
//  had put its private `_UIQueuingScrollView`'s pages, which made two things true and both of them
//  were reported from a real phone on build 551:
//
//    * **The finger did not move the cube.** The fold ran only while that scroll view reported
//      itself as tracking, and the scroll view is switched OFF whenever the app has any reason to
//      keep it out of the way — a single bucket, the viewers sheet being up. One stale flag and the
//      person-to-person swipe was dead for the rest of the session, which is a bug this app has now
//      had three separate times, always with a different flag holding the switch.
//    * **The landing flashed.** The page positions are MODEL values and the scroll offset is a
//      PRESENTATION value, so for one frame at the end of every turn they described different
//      instants and the geometry read a full page-width wrong. The code carried a jump guard, a skip
//      streak and a seed-on-first-sight rule to paper over it, and he still photographed it.
//
//  Both are consequences of not owning the animation. The reference app owns it: no scroll view
//  exists in their story container, every peer sits at THE SAME FRAME, and the only thing that
//  separates them is the rotation. There is nothing to disagree with, because there is one number —
//  `panFraction` — and this file is the only thing that writes it.
//
//  A TAP IS A PAN. Their `navigate(direction:)` synthesises a zero-length pan and commits it with a
//  velocity of ±200, so a tap and a finger-lift are not two behaviours kept in agreement; they are
//  one path entered twice. That is why theirs feel identical, and it is why `navigate` below does
//  exactly the same thing rather than calling a separate animator.
//
//  THE NUMBERS ARE THEIRS, ALL OF THEM, AND NONE OF THEM ARE JUDGED BY EYE ANY MORE — owner,
//  2026-09-11: "everything [theirs], deep read then use". Commit at |fraction| >= 0.3 or
//  |velocity| >= 100pt/s; settle over 0.4s FLAT, whatever the distance and whatever the throw
//  (velocity gates the direction and is fed into nothing); the easing is their `.spring` curve,
//  which is a sampled spring whose own published single-curve equivalent is the cubic bezier
//  (0.23, 1.0, 0.32, 1.0) — see `unitBezier`; rubber-band only at the ends, coefficient 0.4
//  over a range of 600; at most three peers alive; hit testing restricted to the focused peer; the
//  face tint a black axial gradient 1.0 -> 0.8 -> 0.5 at |fraction| x 1.3.
//
//  WHAT IS OURS AND MUST STAY: `StoryPager.cubeTransform`. It already concatenates the face push into
//  a single matrix, which is why each peer here can be a plain `UIView` with its content inside it
//  and no `CATransformLayer` is needed. There is also no `undoSlide` any more — that term existed
//  only to cancel `UIPageViewController`'s flat slide, and there is no flat slide left to cancel.
//

import UIKit
// Setting `state` from inside a recogniser subclass needs this, not plain UIKit.
import UIKit.UIGestureRecognizerSubclass

protocol StoryCubePagerDataSource: AnyObject {
    func cubePager(_ pager: StoryCubePagerVC, pageBefore vc: UIViewController) -> UIViewController?
    func cubePager(_ pager: StoryCubePagerVC, pageAfter vc: UIViewController) -> UIViewController?
}

protocol StoryCubePagerDelegate: AnyObject {
    /// A turn is starting, by finger or by tap. Raised before anything moves.
    func cubePagerWillBeginTurn(_ pager: StoryCubePagerVC)
    /// THE PICTURE IS THIS PEER'S FROM NOW ON. Raised the instant the commit swaps the focus, which
    /// is the first frame you are looking at the new person — NOT when the cube finishes turning.
    ///
    /// Everything outside the pager that answers "whose story is on screen" has to hear it here.
    /// Hearing it at the settle instead left the app describing the person you had just LEFT for
    /// the length of the turn, and anything that queued behind the incoming page's own layout
    /// stretched that from a fifth of a second into something you can watch: his 2026-08-14
    /// screenshot of a friend's story wearing MY Views-and-trash footer.
    func cubePager(_ pager: StoryCubePagerVC, didFocus vc: UIViewController)
    /// The turn has landed. `committed` is false when the finger was released short and the focused
    /// peer sprang back to where it started — the person asked for nothing and nothing changed.
    func cubePager(_ pager: StoryCubePagerVC, didSettleOn vc: UIViewController, committed: Bool)
    /// A swipe that qualified as a turn (past the distance, or fast enough) but had nobody to turn
    /// to in that direction. The cube springs back on its own; this tells the owner the finger asked
    /// to go past the end of the row. See the note in `commit`.
    func cubePager(_ pager: StoryCubePagerVC, didSwipePastEnd direction: StoryCubePagerVC.Direction)
}

final class StoryCubePagerVC: UIViewController {

    enum Direction { case next, previous }

    weak var dataSource: StoryCubePagerDataSource?
    weak var delegate: StoryCubePagerDelegate?

    /// The peer square to the camera. Everything else is derived from it.
    private(set) var focused: UIViewController?
    /// The two it can turn to, built from the data source and kept only while they are wanted.
    private var before: UIViewController?
    private var after: UIViewController?

    /// -1 ... 1, and the ONLY state the fold is computed from. Negative = the focused peer is
    /// turning away to the left, which is a finger moving left, which is "the next person".
    private var panFraction: CGFloat = 0

    /// Where `panFraction` stood when the current gesture began. Zero for a swipe that starts from
    /// rest, which is every swipe except one that grabbed a cube still settling.
    private var panBase: CGFloat = 0

    /// TRUE while a finger is down or a settle is running. Everything that must not interrupt a turn
    /// asks this — it replaces the old scroll view's `isTracking || isDragging || isDecelerating`,
    /// and unlike that one it cannot be left switched off by somebody else's flag.
    var isActive: Bool { pan.state == .began || pan.state == .changed || settling }

    /// Whether a horizontal drag may start one. False for a single bucket (nothing to turn to) and
    /// while the viewers sheet is up.
    var swipeEnabled: Bool = true {
        didSet { pan.isEnabled = swipeEnabled }
    }

    /// Exposed so the down/up dismiss pans can be given priority over it: a downward close and a
    /// sideways turn must never contest the same touch. See `installDismissPan`.
    private(set) lazy var pan: UIPanGestureRecognizer = {
        let p = HorizontalPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        // ⚠️ IT NEEDS A DELEGATE OR IT LOSES EVERY TOUCH TO THE PAGE, AND THAT IS HIS "THE FINGER
        // DOES NOTHING" REPORT ON THE NEW CONTAINER.
        //
        // What this replaced was `UIScrollView.panGestureRecognizer`, and a scroll view's pan is a
        // system recogniser that UIKit already arbitrates in its favour against gestures inside its
        // own content. A plain `UIPanGestureRecognizer` on a container gets no such treatment: the
        // story page is SwiftUI and carries its own drag recognisers, and by default only ONE of the
        // two may recognise — so the page won the touch and this never began. A tap goes through a
        // different path entirely, which is exactly why tapping worked and swiping did not.
        p.delegate = self
        // The turn is ours, but the page must still see the touch: cancelling touches in the view
        // would swallow the press-to-pause the story relies on.
        p.cancelsTouchesInView = false
        // One finger turns the page; two are a pinch-zoom (owner 2026-11-19), never a turn.
        p.maximumNumberOfTouches = 1
        return p
    }()

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.layer.cornerCurve = .continuous
        view.addGestureRecognizer(pan)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.backgroundColor = .black
    }

    /// The picture pulls away on a dismissal and the black must not come with it — the chat list has
    /// to show through. Carried across verbatim from the controller this replaces.
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopDragRateLink()   // the link retains its target; never outlive the page
        if isBeingDismissed { view.backgroundColor = .clear }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // ⚠️ EVERY PEER AT THE SAME FRAME. There is no page width and no content size here: two peers
        // occupy the identical rectangle and only the rotation tells them apart. Laying them out any
        // other way reintroduces a translation the cube would then have to undo.
        for vc in livePeers { vc.view.frame = view.bounds }
        applyFold()
    }

    private var livePeers: [UIViewController] { [before, focused, after].compactMap { $0 } }

    // MARK: - Pages in and out

    /// Put a peer on screen with no animation. Used for the first page and for a jump that is not to
    /// a neighbour (there is no cube between two people who are not adjacent).
    func setFocused(_ vc: UIViewController) {
        guard vc !== focused else { return }
        for peer in livePeers where peer !== vc { detach(peer) }
        before = nil; after = nil
        focused = vc
        attach(vc)
        panFraction = 0
        applyFold()
        loadNeighbours()
    }

    /// A TAP, AND THE SETTLE IT SHARES WITH THE FINGER. Their `navigate(direction:)`: begin a pan of
    /// zero length, update it to zero, and commit it with a velocity of ±200. One path, entered
    /// twice, which is the whole reason a tap and a swipe feel the same.
    ///
    /// Refused while a turn is live. A tap landing during one used to compute its destination from
    /// the page being LEFT, which is how repeated taps walked forwards and then jumped back to a
    /// person already passed — his 2026-08-12 report.
    @discardableResult
    func navigate(_ direction: Direction) -> Bool {
        guard !isActive else { return false }
        guard peer(in: direction) != nil else { return false }
        beginTurn()
        panFraction = 0
        applyFold()
        commit(velocity: direction == .next ? -200 : 200)
        return true
    }

    /// Is there anybody that way? The tap asks before it moves, so the caller can fall through to
    /// its own end-of-list behaviour rather than being told a turn happened that did not.
    func canNavigate(_ direction: Direction) -> Bool { peer(in: direction) != nil }

    private func peer(in direction: Direction) -> UIViewController? {
        direction == .next ? after : before
    }

    /// Build the two neighbours if they are not already here, and let go of anything that is neither.
    /// At most three peers are alive at once, which is their ceiling too.
    private func loadNeighbours() {
        guard let focused else { return }
        if before == nil, let vc = dataSource?.cubePager(self, pageBefore: focused) {
            before = vc
            attach(vc)
        }
        if after == nil, let vc = dataSource?.cubePager(self, pageAfter: focused) {
            after = vc
            attach(vc)
        }
        applyFold()
    }

    private func attach(_ vc: UIViewController) {
        guard vc.parent !== self else { return }
        addChild(vc)
        // ⚠️ A PAGE COMES BACK VISIBLE, ALWAYS. `applyFold` hides a face that is more than one turn
        // away, `makePage` hands out CACHED controllers, and `applyFold` refuses to run at all until
        // the container has a width — so a page that was hidden while it was two away could be
        // re-attached as the focused one and never told to show itself again. That is a black
        // screen, and a black screen is the one failure that looks like the app has died.
        vc.view.isHidden = false
        vc.view.layer.transform = CATransform3DIdentity
        vc.view.frame = view.bounds
        vc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // ⚠️ NEVER ITS OWN ANIMATION. Every face is written every frame from `panFraction`, and an
        // implicit CALayer action on top of that lags the fold by a frame and fights the settle.
        vc.view.layer.actions = ["transform": NSNull(), "position": NSNull(), "bounds": NSNull()]
        vc.view.layer.isDoubleSided = false   // the back of a face is not a picture, it is a mirror
        view.addSubview(vc.view)
        vc.didMove(toParent: self)
    }

    private func detach(_ vc: UIViewController) {
        guard vc.parent === self else { return }
        vc.willMove(toParent: nil)
        vc.view.removeFromSuperview()
        vc.removeFromParent()
        vc.view.layer.transform = CATransform3DIdentity
        vc.view.isHidden = false   // it is cached and it will be back — see `attach`
        tints[ObjectIdentifier(vc.view)]?.removeFromSuperlayer()
        tints.removeValue(forKey: ObjectIdentifier(vc.view))
    }

    // MARK: - The finger

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        // ⚠️ THE WIDTH GUARD BELONGS TO `.changed` ALONE, AND IT USED TO SHORT-CIRCUIT THE WHOLE
        // METHOD. Only the drag arithmetic needs a width; `commit` does not, and `applyFold` and
        // `settle` guard themselves. Standing in front of every case meant a container that lost its
        // width between a touch-down and a lift never ran `commit` at all — no settle, no landing,
        // no delegate. That was survivable while a turn posted nothing; now that `beginTurn` pauses
        // the story it would be a clip stopped with nothing left to start it again.
        switch g.state {
        case .began:
            // ⚠️ A NEW PAN KILLS THE SETTLE IN FLIGHT, exactly as theirs removes the `panState`
            // animation. Without this the finger and the spring both write `panFraction` and the
            // cube stutters between two answers. It FINISHES the settle's bookkeeping on the way
            // past — see `stopSettle(finishing:)`.
            stopSettle(finishing: true)
            // ⚠️ AND THE CUBE CARRIES ON FROM WHERE THE SPRING HAD GOT TO. A recogniser measures its
            // translation from its own touch-down, so without a base the first `.changed` of a swipe
            // that interrupted a settle wrote a fraction of about zero and the cube jumped from
            // wherever it was back to square. Grabbing a moving cube is exactly when that is most
            // visible.
            panBase = panFraction
            // ⛔ THE FINGER IS FOLLOWED FROM THE FIRST FRAME (owner, 2026-10-11: "when I swipe I feel
            // a slight lag", the tap already right). Theirs (`beginHorizontalPan`) applies the
            // recogniser's translation at `.began`; ours waited for the first `.changed`, so the
            // cube sat still for a frame and then jumped the distance the recogniser had already
            // let the finger travel. Applied here, and sent to the screen at once with `flush`,
            // BEFORE the pause below makes every story page re-render on this same thread.
            let w = view.bounds.width
            if w > 1 {
                panFraction = banded(panBase + g.translation(in: view).x / w)
                applyFold()
                CATransaction.flush()
            }
            beginTurn()
            startDragRateLink()
        case .changed:
            let w = view.bounds.width
            guard w > 1 else { return }
            panFraction = banded(panBase + g.translation(in: view).x / w)
            applyFold()
        case .ended, .cancelled, .failed:
            stopDragRateLink()
            commit(velocity: g.velocity(in: view).x, fromFinger: true)
        default:
            break
        }
    }

    /// ⛔ 120 HZ WHILE THE FINGER IS DOWN — owner, 2026-10-11: "make it 120 fps". The settle asks
    /// for 120 through its own display link, but the drag had nothing asking, and a pan recogniser
    /// alone does not make ProMotion run high — the system may pick a lower rate for it. A display
    /// link with a 120 preferred range is how an app asks; this one does no work per frame, it only
    /// holds the rate for the length of the drag. The settle's link takes over at the lift.
    private var dragRateLink: CADisplayLink?

    private func startDragRateLink() {
        guard dragRateLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(dragRateTick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        dragRateLink = link
    }

    private func stopDragRateLink() {
        dragRateLink?.invalidate()
        dragRateLink = nil
    }

    @objc private func dragRateTick() {}

    /// Rubber-band, but ONLY where there is nobody to turn to. In the middle of a bucket list the
    /// finger is followed one-to-one, which is the half of this he reported missing.
    private func banded(_ raw: CGFloat) -> CGFloat {
        let f = max(-1, min(1, raw))
        if f < 0, after == nil { return -rubber(-f * view.bounds.width) / view.bounds.width }
        if f > 0, before == nil { return rubber(f * view.bounds.width) / view.bounds.width }
        return f
    }

    /// Their banding: `bandingStart 0`, `range 600`, `coefficient 0.4`.
    private func rubber(_ offset: CGFloat) -> CGFloat {
        let range: CGFloat = 600, coefficient: CGFloat = 0.4
        let bandedFraction = min(1, offset / range)
        return (1 - (1 - bandedFraction) * (1 - bandedFraction)) * range * coefficient
    }

    // MARK: - Commit and settle

    /// Their thresholds: past 0.3 of a width, or moving at 100pt/s, and the turn is taken. A tap
    /// arrives here with ±200, so it is always past the second one.
    private func commit(velocity vx: CGFloat, fromFinger: Bool = false) {
        let far = abs(panFraction) >= 0.3
        let fast = abs(vx) >= 100
        // Past the distance, the direction is where the finger DRAGGED; short of it, a commit can
        // only have come from speed, so the direction is where the finger was THROWN. A tap arrives
        // with a fraction of zero and a velocity of ±200, so it always reads as the second.
        let goNext = far ? panFraction < 0 : vx < 0
        guard let target = goNext ? after : before, far || fast else {
            // ⚠️ RUNNING OFF THE END IS NOT "NOTHING HAPPENED". A swipe that clears the threshold on
            // the last person has no `after`, so it landed here and sprang back — the one place in
            // the viewer where a qualifying gesture did nothing at all. His report: two swipes
            // forward work, the third does nothing, because the third was the one past the last
            // person in the row. A tap on that same last story closes the viewer
            // (`StoryDetailView.getNextStory`), and the reference app's pan commit runs through the
            // same `navigate(direction:)` as its tap, which dismisses when there is no next peer.
            // The spring-back still runs; the owner decides what a swipe past the end means.
            let pastEnd = (far || fast) && (goNext ? after == nil : before == nil)
            settle(to: 0) { [weak self] in
                guard let self else { return }
                self.endTurn()
                guard let focused = self.focused else { return }
                self.delegate?.cubePager(self, didSettleOn: focused, committed: false)
            }
            if pastEnd { delegate?.cubePager(self, didSwipePastEnd: goNext ? .next : .previous) }
            return
        }
        // ⚠️ THE ORDER HERE IS LOAD-BEARING AND IT IS THEIRS: move the focus first, shift the
        // fraction by a whole face so the picture does not change, and only then let the settle run
        // that shift back down to zero. Written the other way round — settle, then swap — the two
        // pictures cross over one frame apart, which is precisely the flash he photographed.
        let outgoing = focused
        focused = target
        if goNext {
            before = outgoing
            after = nil
            panFraction += 1
        } else {
            after = outgoing
            before = nil
            panFraction -= 1
        }
        applyFold()
        // ⚠️ ANNOUNCED HERE, ONE LINE AFTER THE SWAP, AND NOT AT THE SETTLE. The focus has moved and
        // the new person's face is what the screen is showing; anybody still being told otherwise
        // for the next 0.165s is being told something untrue. See `didFocus`.
        //
        // It does NOT start the story playing. That is the pause raised in `beginTurn` and lowered
        // in `endTurn`, deliberately still at the end of the turn, so the incoming clip cannot run
        // behind a face that is edge-on.
        // A tap announces first, exactly as it has since its turn was fixed (owner: "100% fixed").
        if !fromFinger { delegate?.cubePager(self, didFocus: target) }
        settle(to: 0) { [weak self] in
            guard let self else { return }
            // The peer that is now two away is released here rather than at the start of the turn:
            // it is on screen for the whole of it.
            self.releaseDistantPeers()
            self.loadNeighbours()
            self.endTurn()
            guard let focused = self.focused else { return }
            self.delegate?.cubePager(self, didSettleOn: focused, committed: true)
        }
        // ⛔ A RELEASE STARTS MOVING BEFORE THE ANNOUNCEMENT IS PAID FOR (owner, 2026-10-11, the
        // swipe's "slight lag"). `didFocus` re-renders the story screen on the main thread, and the
        // settle's animations only leave for the render server when this run-loop turn ends, after
        // that work. So the cube stood still under the lifted finger for as long as the re-render
        // took. Now the animations are flushed to the render server first, where nothing on this
        // thread can hold them, and the announcement follows in the same turn.
        if fromFinger {
            CATransaction.flush()
            delegate?.cubePager(self, didFocus: target)
        }
    }

    private func releaseDistantPeers() {
        guard let focused else { return }
        for peer in children where peer !== focused && peer !== before && peer !== after {
            detach(peer)
        }
    }

    private var settleFrom: CGFloat = 0
    private var settleTo: CGFloat = 0
    private var settleDone: (() -> Void)?
    /// A settle's animations are on the faces. Every settle bumps `settleToken`, so the completion of
    /// one that was interrupted (its animations removed) can tell it is no longer the current one.
    private var settling = false
    private var settleToken = 0
    /// ⛔ A TAP IS A SWIPE, ON THE SAME CURVE (owner, 2026-10-11: "the tap turn is too slow next to
    /// the swipe, make it like [the reference] 100%"). Their tap is a pan begun and committed at zero
    /// length with a velocity of ±200 (`navigate(direction:)`), so it runs the release's own 0.4s on
    /// the release's own spring, whose first tenth of a second covers about 78% of the turn. Ours had
    /// moved taps to an ease-in-out that covered 16% in that time, which is the slowness he felt.
    /// What he had reported before that, "it jumps 70% at once", was the turn's first frames being
    /// lost to the work at the commit, not the curve: see `settle`, which no longer runs per frame
    /// on the main thread.



    /// ⛔ HOW LONG A TURN TAKES DEPENDS ON HOW FAR IT HAS TO GO, and until now it did not.
    ///
    /// One constant covered both gestures, and the two hand it completely different distances. A
    /// SWIPE does most of the rotation with the finger: by the time `commit` rebases the fraction,
    /// what is left to travel is `1 - |what you dragged|`, usually a tenth to four tenths of a face.
    /// A TAP starts at exactly zero, so the same clock is asked to turn a WHOLE face — three to ten
    /// times the angular speed, about ten frames at 60Hz to move 90 degrees on two full-screen
    /// layers that each carry a gradient. That is the owner's "swipe is smooth, tap lags and the
    /// brightness jumps": the darkening is `|t| * 1.3`, so a tap also sweeps a face from clear to
    /// fully dark and back inside those same ten frames, which reads as a flash rather than shading.
    ///
    /// His 0.165 stays exactly as it is, because it was measured on swipe tails and it is right for
    /// them — it is the FLOOR. Anything longer than a bit over four tenths of a face scales up to
    /// their 0.4 for a full one, so a tap now gets the time their turn takes and every swipe that
    /// lands inside the floor feels precisely as it did before.
    /// ⛔ A TAP GETS LONGER THAN A SWIPE TAIL AGAIN — owner, 2026-09-11, reporting the snap a SECOND
    /// time on build 742, which already carries the curve fix (`springDuration` 0.5 → 2.0): "when I
    /// click to go to the next person ... the image suddenly jumps into place at the end. [Theirs]
    /// has a small, slow, smooth settling animation as the image finishes moving into position."
    ///
    /// ⚠️ THE CURVE WAS ONLY HALF OF IT, AND THE ARITHMETIC SAYS WHY. Redistributing the spring gave
    /// the last tenth of the rotation 42% of the turn instead of 15% — a real change, and it is in
    /// the build he is holding. But 42% of 0.165s is 0.07s, which is eight frames at 120Hz to cover
    /// the final nine degrees. There is no curve that makes eight frames read as a settle; the tail
    /// he is describing needs more clock than the whole turn has.
    ///
    /// His words name the case exactly — "when I CLICK to go to the next person" — and a tap is the
    /// long one: it turns a WHOLE face from a standing start, where a swipe-release only finishes
    /// whatever the finger left, usually a tenth to four tenths. One duration covered both, which is
    /// why the swipe he has always called smooth and the tap he keeps reporting felt different.
    ///
    /// So the clock scales with the distance again — the thing this function was built for and then
    /// disabled. `settleDuration` stays exactly as it is and becomes the FLOOR, so every swipe tail
    /// is untouched to the frame; a full face gets `fullFaceDuration`, and its last tenth is now
    /// about 0.12s, fourteen frames, which is a deceleration the eye can follow.
    /// ⛔ ONE DURATION, 0.4s, FOR EVERY TURN — owner, 2026-09-11: "make everything exactly like
    /// [the reference app], also speed and numbers, all [theirs]… also 0.4 if [theirs] — like that,
    /// use like that. Everything [theirs]: deep read then use."
    ///
    /// ⚠️ THIS OVERTURNS TWO NUMBERS THAT WERE HIS, AND THAT IS THE INSTRUCTION. `settleDuration`
    /// 0.165 was his on 2026-08-20 ("use the speed you used before, just make it smooth") and
    /// `fullFaceDuration` 0.28 was mine, derived from it. He has now asked for theirs instead, and
    /// theirs is read from their source rather than judged by eye:
    ///
    ///     ComponentTransition(animation: .curve(duration: 0.4, curve: .spring))
    ///     — StoryContainerScreen.swift, commitHorizontalPan
    ///
    /// ⚠️ AND IT DOES NOT VARY. Ours scaled the time with the distance, so a short correction was
    /// quicker than a full face. Theirs is a flat 0.4 whatever the travel and whatever the throw:
    /// release velocity gates the DIRECTION (see `commit`) and is fed into nothing. So a long turn
    /// and a short one take the same time, which is the thing that makes every turn feel identical —
    /// and that sameness is most of what "exactly like theirs" means here.
    ///
    /// ⚠️ IT IS 2.4× HIS OLD NUMBER and he will see that immediately. 0.165 → 0.4 is the single
    /// biggest change in this file's history and it is deliberate. If it now reads as slow, the
    /// honest answer is that this IS their speed, and the number to move is this one.
    ///
    /// ⚠️ `settleDuration` AND `fullFaceDuration` ARE DELETED, not left sitting unused. Nothing else
    /// in this package read either of them, and a constant that still carries a long argument for a
    /// number no code consults is how the next person reasons from a decision that was reversed.
    private static func span(forDistance distance: CGFloat) -> CFTimeInterval { releaseDuration }

    /// Their release duration, in seconds. `StoryContainerScreen.swift:882`.
    private static let releaseDuration: CFTimeInterval = 0.4

    /// ⛔ THE TURN IS PLAYED BY CORE ANIMATION, NOT DRAWN BY US EVERY FRAME (owner, 2026-10-11, the
    /// tap turn next to theirs). Theirs (`setTransformAsKeyframes`, Transition.swift) works out every
    /// frame's matrix up front, one per display refresh along the spring, and hands the whole track
    /// to the render server as one keyframe animation played linearly. Ours wrote each face from a
    /// main-thread display link, so every frame waited on the main thread, and the commit puts real
    /// work there at exactly the moment the turn starts (`didFocus`, the pause notification and the
    /// SwiftUI updates they cause). Those frames were simply lost, which read as a jump at the start.
    ///
    /// Now: the model is set to where the turn ends, and each face gets its transform track and its
    /// paint order (`zPosition`, nearest the camera on top, frame by frame) as keyframes; the
    /// darkening gets theirs too, a basic opacity animation on their curve for alpha. The animations
    /// start when the transaction reaches the render server, so work done at the commit delays the
    /// start instead of eating its first frames, and nothing the main thread does can drop a frame
    /// of the turn after that. 120Hz is asked for on every animation, the same ask the display link
    /// made.
    private func settle(to target: CGFloat, then done: @escaping () -> Void) {
        stopSettle(finishing: false)
        guard abs(panFraction - target) > 0.0001 else {
            panFraction = target
            applyFold()
            done()
            return
        }
        let w = view.bounds.width
        let from = panFraction
        settleFrom = from
        settleTo = target
        settleDone = done
        settleToken &+= 1
        let token = settleToken
        settling = true
        panFraction = target
        StoryVideoTrace.note("turn settling from \(String(format: "%.2f", from)) to \(Int(target))")

        let duration = Self.releaseDuration
        let fps = max(60, view.window?.screen.maximumFramesPerSecond ?? UIScreen.main.maximumFramesPerSecond)
        let steps = max(2, Int((duration * Double(fps)).rounded()))
        let progress = (0...steps).map { Self.springProgress(CGFloat($0) / CGFloat(steps)) }

        let land: () -> Void = { [weak self] in
            guard let self, self.settleToken == token, self.settling else { return }
            let done = self.settleDone
            self.settling = false
            self.settleDone = nil
            self.applyFold()   // hands hit testing back to the face now square to the camera
            StoryVideoTrace.note("turn settled: animation over, landing work begins")
            done?()
        }
        // ⚠️ AND A BELT. The display link this replaces ran its completion whatever happened to the
        // screen; an animation on layers that leave the window may never report finishing, and the
        // completion carries the turn's bookkeeping (the resume, the neighbours, the delegate). So a
        // timer lands the turn too, a little after it should have ended; whichever comes first wins
        // and the token makes the other a no-op.
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.25, execute: land)
        CATransaction.begin()
        CATransaction.setCompletionBlock(land)
        // The model: where the turn ends. Nothing animates from these writes (`applyFold` disables
        // actions); the animations below carry the picture there.
        applyFold()
        guard w > 1 else {
            CATransaction.commit()
            return
        }
        var faces: [(UIViewController, CGFloat)] = []
        if let focused { faces.append((focused, 0)) }
        if let after { faces.append((after, 1)) }
        if let before { faces.append((before, -1)) }
        for (vc, offset) in faces {
            let ts = progress.map { from + (target - from) * $0 + offset }
            let layer = vc.view.layer
            let turn = CAKeyframeAnimation(keyPath: "transform")
            turn.values = ts.map {
                NSValue(caTransform3D: abs($0) < 0.0001 ? CATransform3DIdentity : StoryPager.cubeTransform($0, width: w))
            }
            let depth = CAKeyframeAnimation(keyPath: "zPosition")
            depth.values = ts.map { -abs($0) }
            for a in [turn, depth] {
                a.duration = duration
                a.calculationMode = .linear
                a.timingFunction = CAMediaTimingFunction(name: .linear)   // the easing is in the values
                a.preferredFrameRateRange = Self.turnFrameRate
            }
            layer.add(turn, forKey: Self.turnKey)
            layer.add(depth, forKey: Self.depthKey)
            if let g = tint(for: vc.view) {
                let shade = CABasicAnimation(keyPath: "opacity")
                shade.fromValue = Float(min(1, abs(from + offset) * 1.3))
                shade.toValue = Float(min(1, abs(target + offset) * 1.3))
                shade.duration = duration
                // Their alpha on a `.spring` transition at a duration other than 0.5 is this bezier
                // (CAAnimationUtils.swift), not the keyframed spring the transform gets.
                shade.timingFunction = CAMediaTimingFunction(controlPoints: 0.38, 0.7, 0.125, 1.0)
                shade.preferredFrameRateRange = Self.turnFrameRate
                g.add(shade, forKey: Self.shadeKey)
            }
        }
        CATransaction.commit()
    }

    private static let turnKey = "cube.turn"
    private static let depthKey = "cube.depth"
    private static let shadeKey = "cube.shade"
    /// The same ask the display link made: the plist key only lifts the ceiling, and an animation
    /// still runs at the rate it asks for. 80 at the least, so the system cannot halve it mid-turn.
    private static let turnFrameRate = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)

    /// Where the turn on screen has got to, read off the running animation's own clock. Used when a
    /// finger grabs a moving cube, so it carries on from what the eye sees.
    private func settleFractionNow() -> CGFloat {
        guard let layer = (focused ?? before ?? after)?.view.layer,
              let a = layer.animation(forKey: Self.turnKey), a.beginTime > 0, a.duration > 0 else {
            return settleFrom   // added but not yet committed: nothing has moved yet
        }
        let now = layer.convertTime(CACurrentMediaTime(), from: nil)
        let u = CGFloat((now - a.beginTime) / a.duration)
        return settleFrom + (settleTo - settleFrom) * Self.springProgress(max(0, min(1, u)))
    }

    private func removeSettleAnimations() {
        for vc in livePeers {
            vc.view.layer.removeAnimation(forKey: Self.turnKey)
            vc.view.layer.removeAnimation(forKey: Self.depthKey)
            tints[ObjectIdentifier(vc.view)]?.removeAnimation(forKey: Self.shadeKey)
        }
    }

    /// STOP THE SPRING. `finishing` decides whether the work it was carrying still runs.
    ///
    /// ⚠️ THIS DROPPED THE COMPLETION, AND THE COMPLETION IS NOT DECORATION. A committed turn has
    /// already moved `focused` and rebased the fraction by the time the settle starts; the closure
    /// is the only thing that then releases the peer now two away, builds the new neighbours, ends
    /// the pause and tells the delegate the turn landed. A second swipe arriving mid-settle called
    /// this from `.began` and threw all four away, so:
    ///
    ///   * `commit` had already set the trailing neighbour to nil and `loadNeighbours` never ran, so
    ///     the next `commit` found no target that way and sprang back instead of turning — the
    ///     "swipe twice quickly and the second one does nothing" shape;
    ///   * `isTurning` and `personTurnActive` stayed raised in the pager above until some later
    ///     settle happened to clear them;
    ///   * and now that a turn pauses the story, the resume would be lost with them.
    ///
    /// Theirs can safely drop its completion because it defers nothing: the content is navigated at
    /// commit and the closure only nils the pan state, which the incoming gesture replaces anyway.
    /// Ours carries real bookkeeping, so an interruption finishes it rather than discarding it.
    ///
    /// `finishing: false` is for the two callers that are not an interruption — the natural end,
    /// which has just invoked it itself, and `settle` clearing the ground for the closure it is
    /// about to install.
    private func stopSettle(finishing: Bool) {
        let done = settleDone
        settleDone = nil
        if settling {
            // The cube stays where the eye last saw it: the model takes the animation's current
            // value, then the animations go. The bumped token makes their completion a no-op.
            panFraction = settleFractionNow()
            settling = false
            settleToken &+= 1
            removeSettleAnimations()
            applyFold()
        }
        if finishing { done?() }
    }

    /// The turn's progress at normalised time `u` — see `unitBezier` for whose curve this is.
    ///
    /// ⚠️ THE EASING IS IN THE VALUES, NOT IN THE TIMING, which is the one thing about their
    /// approach that must not be lost: they bake the curve into a keyframe track and replay that
    /// track LINEARLY. `settle` now does exactly that: one value from this function per display
    /// refresh, played with a linear timing function. Putting a timing function on top of
    /// already-eased values double-applies it.
    static func springProgress(_ u: CGFloat) -> CGFloat {
        unitBezier(max(0, min(1, u)))
    }

    /// ⛔ THEIR CURVE, AND IT IS A BEZIER RATHER THAN OUR SPRING — owner, 2026-09-11: "everything
    /// [theirs], deep read then use". Read from their source rather than reconstructed:
    ///
    ///   • the release is `.curve(duration: 0.4, curve: .spring)`;
    ///   • `.spring` resolves to `listViewAnimationCurveSystem`, which samples
    ///     `makeSpringAnimation("", duration: 0.5)` over normalised t — ListViewAnimation.swift;
    ///   • and the same file states its own single-curve equivalent, used on every OS that cannot
    ///     sample that spring: `bezierPoint(0.23, 1.0, 0.32, 1.0, t)`.
    ///
    /// ⚠️ THE BEZIER IS THE HONEST CHOICE HERE AND NOT A SHORTCUT. The spring it stands in for is
    /// built by an Objective-C function whose mass, stiffness and damping are not in any file that
    /// can be read — so a "spring" version of this would be three numbers I picked that happen to
    /// look right, which is exactly what this file has already been through twice. Their own
    /// fallback is a published, exact answer to "what curve is that spring", and it is theirs.
    ///
    /// ⚠️ WHAT IT REPLACES. A closed-form overdamped spring (mass 3, stiffness 900, damping 500)
    /// sampled over 2.0 spring-seconds. That whole construction was reasoned backwards from his
    /// report that the turn snapped at the end, and it worked — but it was ours, and this is his
    /// instruction to stop reconstructing and copy. The old constants are gone with it.
    ///
    /// Standard unit-bezier solve: Newton from a good first guess, bisection when Newton wanders
    /// out of the interval, which is the same shape WebKit's solver has had for twenty years.
    private static func unitBezier(_ x: CGFloat) -> CGFloat {
        let x1: CGFloat = 0.23, y1: CGFloat = 1.0, x2: CGFloat = 0.32, y2: CGFloat = 1.0
        let cx = 3 * x1, bx = 3 * (x2 - x1) - cx, ax = 1 - cx - bx
        let cy = 3 * y1, by = 3 * (y2 - y1) - cy, ay = 1 - cy - by
        func sampleX(_ t: CGFloat) -> CGFloat { ((ax * t + bx) * t + cx) * t }
        func sampleY(_ t: CGFloat) -> CGFloat { ((ay * t + by) * t + cy) * t }
        func dX(_ t: CGFloat) -> CGFloat { (3 * ax * t + 2 * bx) * t + cx }

        var t = x
        for _ in 0..<8 {
            let e = sampleX(t) - x
            if abs(e) < 1e-6 { return sampleY(t) }
            let d = dX(t)
            if abs(d) < 1e-6 { break }
            t -= e / d
        }
        var lo: CGFloat = 0, hi: CGFloat = 1
        t = x
        while lo < hi {
            let e = sampleX(t)
            if abs(e - x) < 1e-6 { return sampleY(t) }
            if x > e { lo = t } else { hi = t }
            let next = (hi - lo) * 0.5 + lo
            if abs(next - t) < 1e-7 { break }
            t = next
        }
        return sampleY(t)
    }

    // MARK: - The fold

    /// ⚠️ THE TURN PAUSES THE STORY, AND IT PAUSES AT THE START OF THE GESTURE, NOT AT A DISTANCE.
    ///
    /// This file posted NOTHING here, and that was the whole of it: the person being left kept
    /// playing for the entire turn, and the person being arrived at started the instant the model
    /// changed rather than when the motion finished. Two clips ran at once through every swipe.
    ///
    /// Theirs derives one `isProgressPaused` whose first input is "a pan state exists" — a nil
    /// check, not a fraction threshold — so there is no percentage at which a clip stops. It stops
    /// when a finger moves. The same value also holds the INCOMING story paused, because the pan
    /// state is not cleared until the settle completes; a committed turn therefore navigates
    /// immediately and still does not play anything for the length of the animation.
    ///
    /// `beginTurn` and `endTurn` are the two ends of exactly that window. Every path in and out of a
    /// turn already runs through them, and after the settle-completion fix below there is no route
    /// that begins one without ending it.
    private func beginTurn() {
        NotificationCenter.default.post(name: .pauseStory, object: nil)
        delegate?.cubePagerWillBeginTurn(self)
    }

    /// The turn is over, whether it landed on somebody new or sprang back to who we started on.
    ///
    /// ⚠️ THIS IS WHERE THE INCOMING STORY STARTS, and it is deliberately not the moment the model
    /// changed. `commit` swaps the focus at the top of the settle so the picture does not jump, so
    /// the new person is already focused while the cube is still turning; resuming there would start
    /// a clip playing behind a face that is still edge-on.
    private func endTurn() {
        NotificationCenter.default.post(name: .resumeStory, object: nil)
    }

    /// Write every face from the one number. This is the whole renderer.
    ///
    /// `t` is the face's own rotation fraction: 0 square to the camera, ±1 edge-on. The focused peer
    /// is at `panFraction`; the one to its right is a whole face further round, the one to its left a
    /// whole face back. Same sign convention as the transform it feeds, which is the convention the
    /// shipped cube already used: a page's screen-x over the width.
    private func applyFold() {
        let w = view.bounds.width
        guard w > 1 else { return }
        // ⛔ THE ONE THAT ACTUALLY COSTS THE FRAMES. The tint is a CAGradientLayer we add ourselves,
        // and a STANDALONE layer is not a view's backing layer: UIKit disables implicit animations
        // on the latter, and on the former CoreAnimation happily gives every property write its
        // default quarter-second animation. So each frame of a turn was allocating and scheduling a
        // fresh 0.25s animation on the darkening — sixty to a hundred and twenty of them a second,
        // each one animating toward a value that is overwritten eight milliseconds later, all of
        // them still running when the turn is already over.
        //
        // That is both halves of his report at once. The scheduling is the dropped frames, and the
        // darkening arriving late and out of step with the geometry is the "brightness problem": the
        // shading was chasing the rotation instead of being drawn with it.
        //
        // A display-link animation must always disable actions, which is what every other per-frame
        // writer in this codebase already does — see `LiveTransformImage` in the story editor.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        var order: [(vc: UIViewController, t: CGFloat)] = []
        if let focused { order.append((focused, panFraction)) }
        if let after { order.append((after, panFraction + 1)) }
        if let before { order.append((before, panFraction - 1)) }

        for (vc, t) in order {
            let face: UIView = vc.view
            // Hit testing belongs to the peer square to the camera and to nothing else, or a tap
            // meant for the story lands on a face that is edge-on behind it.
            // Not while a settle is playing: the model already says "square" for the whole turn.
            face.isUserInteractionEnabled = (vc === focused) && abs(panFraction) < 0.0001 && !settling
            // Nearest the camera on top. The settle animates this per frame (`settle`), so the paint
            // order changes exactly where the faces cross, on the render server.
            face.layer.zPosition = -abs(t)
            if abs(t) > 1.0 {
                // Further away than one face: flat and invisible rather than left wearing whatever
                // it last had. A stale rotation on a peer nobody can see is a black slab the moment
                // the geometry is briefly right.
                face.layer.transform = CATransform3DIdentity
                face.isHidden = true
                tint(for: face)?.opacity = 0
                continue
            }
            face.isHidden = false
            if let g = tint(for: face) {
                // ⛔ GEOMETRY ONLY WHEN IT CHANGES. A CAGradientLayer re-renders its whole gradient
                // when its frame or its end points are written, and these were written on EVERY
                // frame of every turn while holding the same values — a full-screen gradient redrawn
                // sixty to a hundred and twenty times a second for nothing. The opacity is the only
                // thing that actually moves, and opacity alone is a compositor property: it costs a
                // blend, not a redraw.
                if g.frame != face.bounds { g.frame = face.bounds }
                // The darkening runs the other way depending on which edge the face is turning on.
                let sp: CGPoint, ep: CGPoint
                if t < 0 { sp = CGPoint(x: 0, y: 0); ep = CGPoint(x: 1, y: 0) }
                else     { sp = CGPoint(x: 1, y: 0); ep = CGPoint(x: 0, y: 0) }
                if t != 0 {
                    if g.startPoint != sp { g.startPoint = sp }
                    if g.endPoint != ep { g.endPoint = ep }
                }
                g.opacity = Float(min(1, abs(t) * 1.3))
            }
            face.layer.transform = abs(t) < 0.0001
                ? CATransform3DIdentity                       // a resting face is pixel-perfect
                : StoryPager.cubeTransform(t, width: w)
        }

        // ⚠️ PAINTER'S ORDER, BECAUSE THESE ARE SEPARATE LAYER TREES AND NOT ONE 3D SCENE. Each face
        // composes its own matrix, so nothing sorts them by depth for us: the face nearest square to
        // the camera is the nearest one in the world and has to be drawn last. Re-ordered only when
        // the order actually changes — `bringSubviewToFront` every frame is churn.
        let sorted = order.sorted { abs($0.t) > abs($1.t) }.map { ObjectIdentifier($0.vc) }
        if sorted != lastPaintOrder {
            lastPaintOrder = sorted
            for (vc, _) in order.sorted(by: { abs($0.t) > abs($1.t) }) {
                view.bringSubviewToFront(vc.view)
            }
        }
    }

    private var lastPaintOrder: [ObjectIdentifier] = []

    // MARK: - The tint

    private var tints: [ObjectIdentifier: CAGradientLayer] = [:]

    /// The black axial gradient over each face, `1.0 -> 0.8 -> 0.5`, theirs. A sublayer of the face
    /// rather than a sibling, so it inherits the fold for free and is culled by the same
    /// `isDoubleSided = false` when the face turns away — `isDoubleSided` is per layer and is not
    /// inherited, so this one needs its own.
    private func tint(for face: UIView) -> CAGradientLayer? {
        let key = ObjectIdentifier(face)
        if let existing = tints[key], existing.superlayer === face.layer {
            // It has to stay on top: a UIView's subviews ARE its layer's sublayers, so anything the
            // page adds afterwards lands above this and the darkening silently stops being visible.
            if face.layer.sublayers?.last !== existing { face.layer.addSublayer(existing) }
            return existing
        }
        let g = CAGradientLayer()
        g.type = .axial
        g.colors = [UIColor.black.withAlphaComponent(1.0).cgColor,
                    UIColor.black.withAlphaComponent(0.8).cgColor,
                    UIColor.black.withAlphaComponent(0.5).cgColor]
        g.opacity = 0
        g.isDoubleSided = false
        g.actions = ["opacity": NSNull(), "position": NSNull(), "bounds": NSNull(),
                     "startPoint": NSNull(), "endPoint": NSNull()]
        face.layer.addSublayer(g)
        tints[key] = g
        return g
    }

}

extension StoryCubePagerVC: UIGestureRecognizerDelegate {
    /// RUN BESIDE THE PAGE'S OWN GESTURES RATHER THAN INSTEAD OF THEM.
    ///
    /// The story page is SwiftUI and brings its own recognisers. Without this only one of the two
    /// may recognise a given touch and the page wins, which left the horizontal turn dead while the
    /// tap — a different path — kept working.
    ///
    /// ⚠️ THIS DOES NOT LET THE DOWN AND UP PANS THROUGH BY ACCIDENT. Those are wired with
    /// `require(toFail:)` in `installDismissPan`, which is a stronger relationship than simultaneity
    /// and is evaluated first: this pan cannot begin until they have failed, and the direction gate
    /// in `HorizontalPanGestureRecognizer` fails IT the moment a drag is more vertical than
    /// horizontal. So a downward close and a sideways turn still cannot contest the same touch.
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

/// A pan that only ever claims a HORIZONTAL drag, either way.
///
/// The library's `DirectionalPanGestureRecognizer` takes one direction at a time; a pager needs both
/// and needs them to lose to a vertical drag, because the same touch is offered to the swipe-down
/// close and the swipe-up viewers sheet. The first real movement decides, once.
final class HorizontalPanGestureRecognizer: UIPanGestureRecognizer {
    private var decided = false

    override func reset() {
        super.reset()
        decided = false
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard !decided else { return }
        let v = velocity(in: view)
        // Nothing to judge yet. Deciding on a zero vector would refuse every touch that begins
        // perfectly still, which is most of them.
        guard abs(v.x) > 0.01 || abs(v.y) > 0.01 else { return }
        decided = true
        guard abs(v.y) > abs(v.x) else { return }
        // ⚠️ `.failed` IS ONLY LEGAL BEFORE IT HAS BEGUN. A recogniser that has already begun must be
        // CANCELLED instead; UIKit asserts on the other transition.
        state = (state == .possible) ? .failed : .cancelled
    }
}
