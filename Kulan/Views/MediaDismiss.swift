import SwiftUI
import UIKit
import os

/// Every step of both close paths, so a device run says where a close stopped. Added 2026-09-24
/// for the orphaned-copy half of "the closed image never returns" (the copy left near the bottom
/// of the screen after a swipe-down), which the code alone could not prove. Read with
/// `log stream --predicate 'category == "ImageClose"'` or in Console filtered on ImageClose.
let imageCloseLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Kulan", category: "ImageClose")

// Interactive media dismiss — an interactive-dismiss + dismiss-animation controller pair:
//   • ONE vertical DirectionalPanGestureRecognizer on the presented viewer's root view.
//   • On begin, the live SwiftUI content is hidden ONCE and a LIGHTWEIGHT COPY of the media moves —
//     an image copy when available (a media transition image view), else a live snapshot of the
//     media's screen region. The copy sits in a shadow container (black 20%, offset (0,32), radius 48).
//   • Finger lock: copy.center = fromFrame.center + RAW translation, 1:1 both axes. The 0.8 scale and
//     shadow are a 0.2s "cock" scrubbed inside the 0.25s interactive timeline → they complete at
//     progress 0.8 and are NOT recomputed as functions of position.
//   • progress = clamp01(hypot(dx, dy) / 88)  (distanceToCompletion = 88pt).
//   • The presented root's alpha (black bg + chrome, media hidden) driven DIRECTLY from progress —
//     the reference app's fromView.alpha scrub. Zero per-frame SwiftUI work.
//   • Release: FINISH on any progress (percentComplete > 0 — no velocity gate) with the 0.25s
//     critically-damped spring toward a no-destination fallback frame (fromFrame shifted
//     down by its height); gesture-cancel springs everything back.
// Shared by the image viewer AND the video player — one code path.
struct MediaDismissHost: UIViewRepresentable {
    var canBegin: () -> Bool                                  // e.g. current page at min zoom
    var media: () -> (frame: CGRect, image: UIImage?)?        // fitted media rect (screen coords) + image if loaded
    var onHideContent: (Bool) -> Void                         // hide/show the live SwiftUI viewer (once per gesture)
    /// Where the media came from (the thumbnail's global rect), if known. Given one, the release
    /// FLIES THE COPY HOME into that rect instead of fading out mid-air — so a drag-down close lands
    /// exactly on the tile it opened from, which is what the system zoom transition failed to do
    /// (it shrank the whole black viewer, so the photo only lined up at the very end).
    var targetRect: () -> CGRect? = { nil }
    /// The message id behind `targetRect`. Needed for two things the rect alone cannot give: the tile's
    /// REAL corner radius, and the ability to hide that tile while the copy is flying onto it.
    var targetId: () -> String? = { nil }
    /// The region the copy may draw in at the BUBBLE end of the flight (the visible message viewport,
    /// window coords) — the reference app's `clippingAreaInsets`. Given one, the landing is clipped through it, so
    /// a copy flying home to a bubble half-scrolled under the header disappears BEHIND the bar instead
    /// of landing on top of it. The open (MediaOpen.fly) takes the same rect as `clip:`.
    var clipRect: () -> CGRect? = { nil }
    /// The top corners of the region `clipRect` names, when it is a rounded sheet's (the attach grid,
    /// under the sheet's 38pt top corners). 0 = a plain rectangle, as the chat viewport is.
    /// ⛔ owner 2026-10-15: closing a photo from the top-left or top-right tile, the copy landed with
    /// a SQUARE corner standing out past the sheet's rounded one, until the real tile took over.
    var clipTopCornerRadius: CGFloat = 0
    /// Bump to run the BUTTON close through the same pipeline as the drag close: the copy flies home
    /// into its tile with the same landing spring (user report: the arrow used a different exit than
    /// the drag). the reference app's model too — their X runs the same dismiss animator the pan drives.
    var closeToken: Int = 0
    /// false = no drag to close, the screen's own drags own the media (the New Sticker page, owner
    /// 2026-10-19: a drag there moves the photo to choose the sticker's area, X closes).
    var allowsDrag = true
    var onDismiss: () -> Void
    /// A drag that sprang back instead of closing, once the viewer is fully back. Separate from
    /// `onHideContent(false)`, which also runs on the way OUT (a close with no copy, the dropped-
    /// dismiss recovery): the video resumes its clip here and only here (2026-09-28).
    var onCancel: () -> Void = {}
    /// true = the copy starts on `media().frame` as given (window coords). The attach editors set it:
    /// their media sits above the tools, or zoomed past the screen edge, not fitted to the screen.
    var copyFromMediaFrame = false
    /// How the drag behaves. `.viewer` is every viewer and the attach editors, unchanged.
    var style: Style = .viewer
    /// The copy's corners where it lifts off (the story card's 40), for `.storyEditor`.
    var copyCornerRadius: CGFloat = 0
    /// A drag that is springing back, at the START of the spring (`onCancel` is its end), so the
    /// screen's controls can come back on the same 0.4s rather than after it.
    var onCancelStart: () -> Void = {}

    /// ⛔ `.storyEditor` IS THE REFERENCE'S STORY EDITOR DRAG, from `MediaEditorScreen.handleDismissPan`
    /// (owner 2026-10-18): one finger; the picture follows the finger UP OR DOWN only, at full size,
    /// no shrink and no shadow, the black fading out over 0.25s as the drag starts (it did NOT stay:
    /// their dim is alpha 0 while dismissing); it closes past a third of the screen or on a
    /// 1000pt/s flick, either way; landing and spring-back both on `MediaOpen.storyEditorCurve`
    /// over 0.4s, the black going in 0.15s.
    enum Style { case viewer, storyEditor }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let v = Marker()
        v.isUserInteractionEnabled = false
        v.isHidden = true
        v.coordinator = context.coordinator
        return v
    }
    func updateUIView(_ v: UIView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.noteCloseToken(closeToken)
    }

    /// Clear up after a viewer that has gone, once a real landing has had time to finish.
    ///
    /// The flying copy deliberately outlives the cover — that is what lets it land on the thumbnail
    /// after the viewer is gone — so it cannot simply be removed on disappear. A second is far
    /// longer than the 0.25s landing spring and far shorter than "until you open another photo",
    /// which is how long an orphan used to sit on the conversation.
    @MainActor
    static func scheduleOrphanSweep() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            guard let win = AppWindow.keyWindow else { return }
            Coordinator.sweepOrphanedFlights(in: win)
        }
    }

    final class Marker: UIView {
        weak var coordinator: Coordinator?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { coordinator?.install(from: self) }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: MediaDismissHost
        private weak var root: UIView?
        private var container: UIView?

        /// Marks a flying copy in the window so an orphan can be recognised later. An arbitrary
        /// constant, deliberately far from anything a real view would carry.
        static let flightTag = 0x4D46   // "MF"

        /// Remove any flying copy left in the window by an earlier flight. Cheap: the window has a
        /// handful of direct subviews and this only walks those.
        ///
        /// ⛔ ONLY AN ORPHAN — owner, 2026-09-28: "when I drag the image down to close it, it closes
        /// by itself before I release my finger". The delayed sweep a viewer schedules as it goes away
        /// (`scheduleOrphanSweep`, one second later) removed EVERY tagged copy in the window, and a
        /// copy is exactly what a live drag is holding under the finger. Close a photo and start
        /// dragging the next within that second, and the sweep pulled the picture out from under the
        /// finger while the root was already scrubbed toward clear: the viewer vanished mid-drag.
        /// A copy whose owner is still dragging or flying it is not an orphan; one whose owner is
        /// gone (released) or idle is, exactly as before.
        static func sweepOrphanedFlights(in window: UIWindow) {
            var swept = 0
            for v in window.subviews where v.tag == flightTag {
                if let owner = owners.object(forKey: v), owner.isStillFlying(v) { continue }
                v.layer.removeAllAnimations()
                v.removeFromSuperview()
                swept += 1
            }
            imageCloseLog.info("sweep ran, removed \(swept) flight view(s)")
        }

        /// Which coordinator each flying copy belongs to. Weak both ways: a copy that leaves the window
        /// drops out, and a copy whose coordinator is gone reads as ownerless, which is an orphan.
        private static let owners = NSMapTable<UIView, Coordinator>(keyOptions: .weakMemory,
                                                                    valueOptions: .weakMemory)

        /// Is this copy still in use by this coordinator: a finger on it, or a landing, drift or
        /// cancel spring still running.
        fileprivate func isStillFlying(_ v: UIView) -> Bool {
            (active || flying) && (container === v || clipWrap === v)
        }

        /// The case a sweep cannot reach: this coordinator goes away mid-flight, so there is no
        /// later flight to sweep and the completion that would have cleaned up is never called.
        deinit {
            let leftovers = [clipWrap, container].compactMap { $0 }
            // A coordinator that goes away mid-flight takes its animator's completion with it, so the
            // hide it made on `.began` has nobody left to undo it. The flag is global and nothing else
            // clears it, so the bubble would stay blank for the rest of the session.
            let strandedHide = hiddenSourceId
            guard !leftovers.isEmpty || strandedHide != nil else { return }
            imageCloseLog.error("coordinator deinit mid-flight: \(leftovers.count) leftover view(s), stranded hide \(String(describing: strandedHide))")
            DispatchQueue.main.async {
                for v in leftovers { v.layer.removeAllAnimations(); v.removeFromSuperview() }
                // Only if it is still ours — a newer flight may have hidden something else by now.
                if let id = strandedHide, MediaSourceVisibility.shared.hiddenId == id {
                    MediaSourceVisibility.shared.reveal()
                }
            }
        }
        private var clipWrap: UIView?      // landing-only clipping view (the chat viewport), see finish()
        private var fromFrame: CGRect = .zero
        private var active = false
        /// ⛔ A FLIGHT IS STILL IN THE AIR — the orphan with the viewer's chevron, 4th report,
        /// 2026-09-24. `active` means "a finger or a close owns the copy" and `finish()` clears it
        /// BEFORE its 0.25s landing even starts, so for the whole landing this coordinator looked
        /// idle. A second close in that window (the delayed zoom-out close, a late token) built a
        /// second copy over the first, swept the first out of the window mid-flight, and ran a second
        /// `dismiss()` against a cover already being torn down. This holds from the moment a landing,
        /// drift or cancel spring starts until its completion runs, and every new begin checks it.
        /// Stamped rather than a Bool so a completion that never arrives cannot lock the viewer open:
        /// after a second it counts as landed.
        private var flightStartedAt: CFTimeInterval?
        private var closeAfterCancel = false
        private var flying: Bool {
            guard let t = flightStartedAt else { return false }
            return CACurrentMediaTime() - t < 1.0
        }
        /// ⛔ THE SOURCE WE HID, SO EVERY WAY OUT CAN GIVE IT BACK — owner, 2026-09-05: drag a photo
        /// down to close it and the message it came from is left showing an empty grey box where the
        /// picture used to be.
        ///
        /// `MediaSourceVisibility` is one global flag for the whole app, and hiding a tile with it is
        /// a promise to clear it again. This flight makes that promise on `.began` and used to keep it
        /// on only two of the four ways it can end: the landing on the thumbnail, and the cancel
        /// spring. A dismissal that found no rectangle to fly to took the fallback below, which
        /// revealed nothing, and a coordinator torn down while its animator was still running never
        /// reached any completion at all. The flag then stayed set for the rest of the session, and
        /// because `MediaBubbleView.configure` re-applies it every time the cell is configured, the
        /// bubble stayed blank through every scroll and every reload after that.
        private var hiddenSourceId: String?

        private static let distanceToCompletion: CGFloat = 88    // visual scrub (scale/alpha) reference
        // Commit thresholds. Were 160pt / 800 — that much travel made closing feel like work (user:
        // "too hard"). the standard messengers commit around a short drag or any real flick, so a normal
        // downward swipe should already mean "close". Changing your mind still works: the decision uses
        // the NET downward offset, so dragging back up above the threshold cancels.
        // the reference app's own rule is `percentComplete > 0` — ANY movement commits and cancel is effectively
        // unreachable (MediaInteractiveDismiss `.ended`). We deliberately do NOT copy that: being able
        // to drag down, change your mind and have it spring back is behaviour the user asked for and
        // liked. Instead the threshold is small enough that a deliberate short drag closes, which is
        // what "it must work like the reference app" actually means in feel.
        // (The 40pt / 320pt-per-second commit thresholds are gone — see `.ended`. the reference app commits on any
        // real movement, and so does this app's own profile photo viewer, the one that already feels right.)

        init(_ p: MediaDismissHost) { parent = p }

        func install(from marker: UIView) {
            guard root == nil, let vc = marker.owningViewController else { return }
            root = vc.view
            // X only: the button close still flies home, there is just no drag to close.
            guard parent.allowsDrag else { return }
            let g = DirectionalPanGestureRecognizer(direction: .vertical, target: self, action: #selector(handle(_:)))
            g.delegate = self
            // Theirs: `maximumNumberOfTouches = 1`. Two fingers on this editor move the photo.
            if parent.style == .storyEditor { g.maximumNumberOfTouches = 1 }
            vc.view.addGestureRecognizer(g)
            // The viewer may be presented with a native .zoom transition (hero open from the bubble).
            // That transition installs its OWN interactive-dismiss pan/pinch on the presentation chain,
            // and that drag moves the WHOLE card — chrome, thumbnails, everything — over a moving
            // presenter (the user rejected exactly this). Disable those so THIS pan is the only dismiss
            // drag: only the media copy moves, the page behind never does. The zoom OPEN animation and
            // the programmatic shrink-into-bubble close are untouched — they're the animator, not the
            // gesture. Run again after the presentation settles: the system can attach its gestures late.
            // The blanket gesture-disabling that used to run here is GONE. It existed only to fight the
            // system `.zoom` transition's own interactive dismiss, and that transition is no longer used
            // for chat media anywhere — the album viewer was the last holdout and it now flies through
            // MediaOpen like everything else. What it actually did was walk the whole presentation
            // chain and switch off EVERY pan and pinch that was not ours, twice, one of them 0.7s late.
            // Disabling gestures wholesale to protect one gesture is how a viewer ends up feeling dead in
            // ways nobody can trace, and there is nothing left for it to protect against.
        }


        // Coexist with the pager + zoom scroll views (coordinated via delegation the same way); we gate
        // on canBegin, and the directional recogniser FAILS on horizontal intent — which it only really
        // does since 2026-07-29. It used to judge direction from the delta since the last touch sample
        // and merely decline to engage on a horizontal one, staying `.possible` and armed for the rest
        // of the swipe. Simultaneous recognition then meant a sideways drag was being contested the
        // whole way across, and one wobbly frame handed it to the dismiss outright.
        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        // The shared copy builder: the drag's .began and the button close construct the IDENTICAL
        // flying copy, so the two exits cannot drift apart.
        //
        // ONE geometry base for both directions: the open fits the media into the WINDOW's bounds; the
        // viewers' closures were fitting into `AppWindow.bounds`. Identical on a full-screen iPhone
        // cover, but recomputing against this root keeps the promise by construction.
        //
        // The copy lives in the WINDOW, above the presented root, so the root itself can be faded as
        // one unit — the viewer's own black background and chrome ARE the thing that fades (the reference app's
        // `fromView.alpha` scrub). The viewer only hides its MEDIA; the copy replaces those pixels.
        @discardableResult
        private func buildCopy(_ m: (frame: CGRect, image: UIImage?)) -> UIView? {
            guard let root, let win = root.window else { return nil }
            // The attach editors draw the media above their tools, or zoomed past the screen, and
            // say exactly where: their copy lifts off that rect, not a whole-screen fit.
            fromFrame = parent.copyFromMediaFrame ? m.frame
                : (m.image.map { mediaFitRect($0.size, in: root.bounds) } ?? m.frame)

            // The lightweight copy: the image itself when loaded (a media transition image view),
            // else a live snapshot of the media's region (videos without a poster).
            let content: UIView
            if let img = m.image {
                let iv = UIImageView(image: img)
                iv.contentMode = .scaleAspectFill
                iv.clipsToBounds = true
                content = iv
            } else {
                content = root.resizableSnapshotView(from: m.frame, afterScreenUpdates: false,
                                                     withCapInsets: .zero) ?? UIView()
            }
            // ⛔ SWEEP ANY COPY A PREVIOUS FLIGHT LEFT BEHIND — his screenshot, 2026-08-28: tap a
            // photo, come back, scroll, and a second copy of it is drawn over the conversation,
            // full size, not moving with the list. "I see like duplicate images."
            //
            // THE COPY LIVES IN THE WINDOW AND NOTHING OWNS IT. Every exit removes it from an
            // animator completion, and a completion is not a guarantee: interrupt the animator, tear
            // the cover down mid-flight, or let this coordinator go while it runs, and the block
            // never comes. The copy then simply stays in the window forever — above the chat,
            // outside any cell, which is exactly what the screenshot shows.
            //
            // Theirs cannot leak this way because the flying copy belongs to a
            // `UIViewControllerAnimatedTransitioning` context, and UIKit tears that container down
            // whether or not the transition completes. Ours is hand-placed, so it needs an owner of
            // its own: the tag below, a sweep before every flight, and a `deinit` that clears up
            // after the one case a sweep cannot reach.
            Self.sweepOrphanedFlights(in: win)
            // Shadow container (plain UIView so it can carry both corners and shadow).
            let c = UIView(frame: fromFrame)
            c.tag = Self.flightTag
            Self.owners.setObject(self, forKey: c)   // so a sweep can tell this live copy from an orphan
            c.layer.shadowColor = UIColor.black.withAlphaComponent(0.2).cgColor   // ows_blackAlpha20
            c.layer.shadowOffset = CGSize(width: 0, height: 32)
            c.layer.shadowRadius = 48
            c.layer.shadowOpacity = 0
            if parent.copyCornerRadius > 0 {
                c.layer.cornerRadius = parent.copyCornerRadius
                c.layer.cornerCurve = .continuous
                c.layer.masksToBounds = true
            }
            content.frame = c.bounds
            content.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            c.addSubview(content)
            win.addSubview(c)
            container = c
            return c
        }

        // The BUTTON close, through the drag's pipeline (user report: the arrow used a different
        // exit). Builds the same copy, hides the same things, runs the same landing spring — one
        // pipeline for every way out. Falls back to a plain dismiss when there is no geometry to fly,
        // so the close is never hostage to a missing rect or image.
        private var lastCloseToken = 0
        func noteCloseToken(_ t: Int) {
            guard t != lastCloseToken else { return }
            let adoptingMidLife = lastCloseToken == 0 && t > 1   // (re)attach to a viewer that closed before
            lastCloseToken = t
            guard t > 0, !adoptingMidLife else { return }
            closeNow()
        }
        /// Hide the tile we are flying towards, and remember that we did. Without the hide the copy
        /// converges onto an already-visible thumbnail, so for a moment the same photo is on screen
        /// twice and there is no cross-fade at the landing.
        private func hideSource() {
            let id = parent.targetId()
            MediaSourceVisibility.shared.hide(id)
            hiddenSourceId = id
            imageCloseLog.info("hide source \(String(describing: id))")
        }

        /// Give the tile back. Idempotent, so every exit can call it without knowing what the other
        /// exits did, and it is the ONLY place this flight clears the flag.
        ///
        /// ⚠️ ONLY IF IT IS STILL OURS, the same rule `MediaOpenRects.releaseView` follows. The
        /// stories share this one flag, so revealing a hide we did not make would drop a story card
        /// back into its row in the middle of somebody else's flight.
        private func restoreSource() {
            guard let id = hiddenSourceId else {
                imageCloseLog.info("restore source: nothing hidden by this flight")
                return
            }
            hiddenSourceId = nil
            let stillOurs = MediaSourceVisibility.shared.hiddenId == id
            imageCloseLog.info("restore source \(id), still ours \(stillOurs)")
            guard stillOurs else { return }
            MediaSourceVisibility.shared.reveal()
        }

        private func closeNow() {
            // A close is already under way (a drag owns the copy, or a landing is in the air). It
            // will dismiss the viewer itself; a second exit here is what built the orphan.
            if active || flying {
                imageCloseLog.info("button close held: active \(self.active), flying \(self.flying)")
                // Kept, not lost: if what is under way turns out to be a cancel spring, the close
                // runs when it lands. A finish drops it, because that exit already dismisses.
                closeAfterCancel = true
                return
            }
            guard parent.canBegin(), let m = parent.media(), buildCopy(m) != nil else {
                imageCloseLog.error("button close fell back to a plain dismiss: active \(self.active), canBegin \(self.parent.canBegin()), media \(self.parent.media() != nil)")
                parent.onDismiss()
                return
            }
            imageCloseLog.info("button close: copy built, flying home")
            active = true
            parent.onHideContent(true)
            hideSource()
            finish(offset: .zero)
        }

        @objc private func handle(_ g: UIPanGestureRecognizer) {
            guard let root else { return }
            switch g.state {
            case .began:
                guard !active, !flying, parent.canBegin(), let m = parent.media(), buildCopy(m) != nil else { return }
                active = true
                // the reference app zeroes the translation on .began (MediaInteractiveDismiss). Without it the
                // first .changed already carries the recogniser's pre-recognition slop, so the copy
                // JUMPS by ~10pt the instant the drag is picked up instead of starting under the finger.
                g.setTranslation(.zero, in: root)
                parent.onHideContent(true)   // exactly ONE SwiftUI update for the whole gesture
                hideSource()
                // ⛔ THE BLACK GOES WHEN THE DRAG STARTS — owner 2026-10-18, build 969: "when I swipe
                // down I see a black background behind it". Theirs sets `isDismissing` and lays out
                // with `.animated(duration: 0.25, curve: .easeInOut)`, where `backgroundDimView`
                // takes alpha 0 while dismissing (MediaEditorScreen `handleDismissPan`, layout), so
                // the library shows behind the picture for the whole drag. The cancel spring brings
                // it back (`cancel`), the release finishes it (`finish`).
                if parent.style == .storyEditor {
                    UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
                        root.alpha = 0
                    }
                }
                imageCloseLog.info("drag began, copy at \(String(describing: self.fromFrame))")

            case .changed:
                guard active, let c = container else { return }
                let o = g.translation(in: root)
                // ⛔ THE ATTACH EDITOR'S DRAG FOR THE STORY EDITOR TOO (owner 2026-10-18, build 972:
                // "when I scroll down it only moves down; make it exactly like the attach sheet's
                // image"). The vertical-only, full-size drag is gone: the picture follows the finger
                // both ways, shrinks to 0.8 with the shadow and the rest fades, as below. The black
                // still leaves at the start (`.began`) and the landing keeps the story curve.
                let progress = min(1, max(0, hypot(o.x, o.y) / Self.distanceToCompletion))
                // 1:1 finger lock (center = fromFrame.offsetBy(offset).center) — both axes, raw.
                c.center = CGPoint(x: fromFrame.midX + o.x, y: fromFrame.midY + o.y)
                // The constant 0.8 scale + shadow: a 0.2s cock inside the 0.25s timeline → both
                // complete at progress 0.8 (scrubbed, not recomputed from position).
                let t = min(1, progress / 0.8)
                // ⛔ THE STORY EDITOR KEEPS ITS STORY SIZE (owner 2026-10-18, build 973: "it becomes a
                // full picture; keep the story size when I drag down, like the reference"). Theirs
                // moves the card under the finger at full size, no shrink, no shadow. It still follows
                // the finger both ways (his build 972 report), only the shrink is gone.
                if parent.style == .storyEditor {
                    c.transform = .identity
                    c.layer.shadowOpacity = 0
                } else {
                    c.transform = CGAffineTransform(scaleX: 1 - 0.2 * t, y: 1 - 0.2 * t)
                    c.layer.shadowOpacity = Float(t)
                }
                // Background AND chrome melt together with the drag: the presented root (black bg +
                // header + toolbar, media already hidden) is faded as one unit over the live chat —
                // the reference app's fromView.alpha scrub. Chrome used to vanish instantly here instead.
                // NOT for `.storyEditor`: theirs fades the black and the controls on a 0.25s CLOCK
                // started in `.began`, not by distance. Setting it here every frame cut that fade
                // short, so a short drag left them half there and the release snapped (build 979).
                if parent.style != .storyEditor { root.alpha = 1 - t }

            case .ended:
                guard active else { return }
                let o = g.translation(in: root)
                let v = g.velocity(in: root)
                // The completion decision (shouldCompleteTransition): finish ONLY if the media was
                // dragged past the dismiss threshold OR flung downward fast; otherwise CANCEL and spring
                // it back to exactly where it came from. This is what lets you drag down, change your
                // mind, drag back up, and fully recover — the net downward offset is what counts, so
                // dragging back above the threshold cancels. The release velocity is handed to the
                // spring either way, so the motion CONTINUES the finger instead of restarting from zero.
                // 2D length, matching the SCRUB. The visual progress above uses hypot on both axes but
                // the commit test used o.y alone, so a diagonal drag could scrub the photo most of the way
                // out and then snap all the way back. The 40pt / 320 thresholds themselves are the user's
                // deliberate choice (the reference app commits on ANY movement) and are unchanged.
                // THE REFERENCE APP'S RULE, ADOPTED. Their `.ended` is `percentComplete > 0` — any real movement
                // commits. Ours demanded 40pt of travel OR a 320pt/s flick, and that gap is the "still
                // doesn't feel like the reference app" the user has reported for days: a short, deliberate drag
                // scrubbed the photo partway out and then snapped all the way back, which reads as the
                // gesture refusing you.
                //
                // The proof it is the threshold and not the maths: this app's OTHER media viewer, the
                // profile photo one the user says works correctly, is plain SwiftUI with none of this
                // machinery — and it commits on `dist > 0`. Same gesture, same app, one rule apart.
                //
                // Cancel stays reachable, which is the one thing the user liked and the reference app does not
                // really offer: drag back UP past where you started and the net offset goes negative, so
                // it springs home. Anything with real downward intent closes.
                // ⛔ NOT "ANY MOVEMENT" ANY MORE — owner, 2026-09-26: "the image viewer sometimes closes
                // too quickly when my finger moves or scrolls fast; it should close only on the
                // intended gesture". `o.y > 0` meant a few points of downward wobble at the end of a
                // quick movement was a close. The reference app's GALLERY commits on a real flick
                // (1000pt/s) or a long drag; its distance is a quarter of the screen, which he has
                // called too heavy before (160pt), so the distance here is 120pt. A drag that is
                // travelling back up fast when released cancels even past the distance.
                // One rule for both since 2026-10-18 (the story editor drags like the attach editor).
                let commit = (o.y > 120 && v.y > -300) || (v.y > 1000 && o.y > 20)
                imageCloseLog.info("drag ended: dy \(Int(o.y)) vy \(Int(v.y)) -> \(commit ? "finish" : "cancel")")
                if commit {
                    finish(offset: o, velocity: v)
                } else {
                    cancel(velocity: v)
                }

            case .cancelled, .failed:
                guard active else { return }
                imageCloseLog.error("drag \(g.state == .cancelled ? "cancelled" : "failed") by the system mid-gesture")
                cancel()

            default: break
            }
        }

        // Normalized spring velocity (UISpringTimingParameters expects velocity as a FRACTION of the
        // remaining travel per second) so the animation takes over at exactly the finger's speed.
        private static func springVelocity(_ v: CGPoint, from: CGPoint, to: CGPoint) -> CGVector {
            let dx = to.x - from.x, dy = to.y - from.y
            return CGVector(dx: abs(dx) > 1 ? v.x / dx : 0, dy: abs(dy) > 1 ? v.y / dy : 0)
        }

        /// The ONE way a flight asks the viewer to go. Every exit drives the root to alpha 0 first,
        /// so if the cover is somehow still in a window a second later (SwiftUI dropped the dismiss),
        /// it would sit there invisible and swallow every touch on the chat. Give it back visible and
        /// usable instead, and say so in the log.
        private func dismissViewer() {
            parent.onDismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, let root = self.root, root.window != nil,
                      root.alpha < 1, !self.active, !self.flying else { return }
                imageCloseLog.error("viewer still on screen 1s after dismiss: restoring its alpha")
                root.alpha = 1
                self.parent.onHideContent(false)
            }
        }

        /// Remove THIS flight's views and forget them only if the coordinator still points at them.
        /// A completion used to read `self.container` / `self.clipWrap`, which a later flight may have
        /// replaced, and so removed the wrong copy while its own stayed in the window.
        private func endFlight(copy c: UIView, wrap: UIView?) {
            (wrap ?? c).removeFromSuperview()
            c.removeFromSuperview()
            if container === c { container = nil }
            if let wrap, clipWrap === wrap { clipWrap = nil }
            flightStartedAt = nil
        }

        // Dismiss (damping 1): the root is already melted past the threshold (the chat shows behind),
        // so the copy fades out from RIGHT WHERE IT WAS RELEASED with a small continued drift + shrink —
        // seeded with the release velocity so it carries the finger's motion. Then dismiss.
        private func finish(offset o: CGPoint, velocity: CGPoint = .zero) {
            closeAfterCancel = false   // this exit dismisses; a held button close must not run a second

            // No copy means there is nothing to animate, but the tile has already stepped aside and
            // the viewer has already been asked to close. Bare `return` left both of those half done:
            // the bubble stayed blank and the cover stayed up.
            guard let c = container else {
                imageCloseLog.error("finish with NO copy: restoring and dismissing plainly")
                active = false
                restoreSource()
                parent.onHideContent(false)
                // The drag may have left the root half faded (chrome and chevron still drawn). Every
                // other exit drives it to 0 before the dismiss; this one never touched it.
                root?.alpha = 0
                dismissViewer()
                return
            }
            active = false
            flightStartedAt = CACurrentMediaTime()

            // FLY HOME when we know where the media came from: the copy scales and travels into the
            // thumbnail's exact rect and only fades at the very end, so it visibly "lands" on the tile.
            // The rect must still be ON SCREEN. `MediaOpenRects` keeps the last reported rect with no
            // liveness check, so after scrolling the source bubble away the copy used to fly to a
            // stale offscreen position. the reference app detects the missing context and falls back to dropping
            // straight down by one media height — do the same.
            let reported = parent.targetRect()
            let rootBounds = c.superview?.bounds ?? .zero
            let onScreen = reported.map { $0.intersects(rootBounds) } ?? false
            if let home = reported, onScreen, home.width > 1, home.height > 1 {
                // THE LANDING IS CLIPPED THROUGH THE CHAT VIEWPORT, exactly the reference app's clipping view
                // (MediaDismissAnimationController: `clippingView.frame = containerView.bounds.inset(by:
                // toContext.clippingAreaInsets)` inside the spring). The wrap starts as the full root —
                // no visual change at reparent time — and shrinks to the viewport while the copy flies,
                // so a copy landing on a bubble half under the header slides BEHIND the bar. Both frames
                // animate in the same block, which is what makes the child's coordinates interpolate
                // through the moving clip the way the reference app's do.
                var clipTarget: CGRect?
                var flightWrap: UIView?     // THIS flight's wrap, captured for its own completion
                if let clip = parent.clipRect(), let rootView = c.superview,
                   clip.width > 1, clip.height > 1, clip != rootView.bounds {
                    let wrap = UIView(frame: rootView.bounds)
                    if parent.clipTopCornerRadius > 0 {
                        // The sheet's own top corners, on the clip, so the landing copy is cut by the
                        // same curve as the tile under it. Constant through the flight: at the start the
                        // wrap is the whole screen, whose corners are rounder than this anyway.
                        wrap.layer.cornerRadius = parent.clipTopCornerRadius
                        wrap.layer.cornerCurve = .continuous
                        wrap.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
                    }
                    wrap.tag = Self.flightTag   // the copy moves inside this, so the sweep must see IT
                    Self.owners.setObject(self, forKey: wrap)   // …and know it is a live landing
                    wrap.clipsToBounds = true
                    rootView.addSubview(wrap)
                    wrap.addSubview(c)         // wrap sits at the root's origin → same on-screen frame
                    clipWrap = wrap
                    flightWrap = wrap
                    clipTarget = clip
                }
                // Destination expressed in the wrap's END-of-animation coordinates when clipped.
                let homeInWrap = clipTarget.map { home.offsetBy(dx: -$0.minX, dy: -$0.minY) } ?? home
                let center = CGPoint(x: homeInWrap.midX, y: homeInWrap.midY)
                // Resolved OUTSIDE the animation closure: reading `parent` inside it needs an explicit
                // self capture, and the value cannot change mid-flight anyway.
                let landingRadius = parent.targetId().map { MediaOpenRects.cornerRadius($0) } ?? 14
                let landsOnCover = parent.targetId()
                    .flatMap { $0.split(separator: "|").last.map(String.init) }
                    .map { ScratchBubbleCover.coveredIds.contains($0) } ?? false
                let storyEditor = parent.style == .storyEditor
                let spring = UISpringTimingParameters(
                    dampingRatio: 1,     // the reference app: springDamping 1, no overshoot on a landing
                    initialVelocity: Self.springVelocity(velocity, from: c.center, to: center))
                // The story editor's `animateOut`: 0.4s on their cubic, with its black (this root)
                // going in its own 0.15s rather than over the landing.
                let animator = storyEditor
                    ? UIViewPropertyAnimator(duration: MediaOpen.storyEditorDuration, timingParameters: MediaOpen.storyEditorCurve)
                    : UIViewPropertyAnimator(duration: 0.25, timingParameters: spring)
                if storyEditor, let root = self.root {
                    UIView.animate(withDuration: MediaOpen.storyEditorBackdropOut) { root.alpha = 0 }
                }
                let wrapTarget = clipTarget
                imageCloseLog.info("fly home started: home \(String(describing: home)), clip \(String(describing: clipTarget)), copy superview is window \(c.superview is UIWindow), wrapped \(self.clipWrap != nil)")
                animator.addAnimations {
                    // FRAME match with transform identity, the way the reference app lands
                    // (MediaDismissAnimationController: `frame = destinationFrame`, `transform =
                    // .identity`). The old version kept a transform SCALE derived from min(w,h) ratios,
                    // which cannot match a tile of a different aspect — the copy arrived the wrong
                    // shape. cornerRadius also did nothing without masksToBounds.
                    if let wrapTarget { flightWrap?.frame = wrapTarget }
                    c.transform = .identity
                    c.frame = CGRect(x: center.x - homeInWrap.width / 2, y: center.y - homeInWrap.height / 2,
                                     width: homeInWrap.width, height: homeInWrap.height)
                    // The tile's OWN radius, not a hardcoded 14 - media whose bubble uses a different
                    // radius visibly changed shape at the moment the copy took over.
                    c.layer.cornerRadius = landingRadius
                    c.layer.shadowOpacity = 0
                    // The rest of the viewer (black + chrome) finishes melting over the land —
                    // the reference app's final spring does exactly this to fromView.
                    // (The story editor's root has its own 0.15s fade, started above.)
                    if !storyEditor { self.root?.alpha = 0 }
                }
                c.layer.masksToBounds = true   // without this the corner radius was invisible
                // NO alpha fade: the reference app lands the copy opaque and swaps it for the real thumbnail.
                // Fading it out at 0.8 was what made the return read as "vanishing near the tile".
                animator.addCompletion { position in
                    imageCloseLog.info("fly home completion, finished \(position == .end)")
                    // Reveal the tile BEFORE the copy goes, so the two overlap for a frame and the swap
                    // is invisible. Revealing after would flash the empty tile.
                    self.restoreSource()
                    self.dismissViewer()
                    // A Scratch Card bubble wears its cover, not this photo: a one-frame swap from
                    // photo to cover read as a jump (owner 2026-11-29). The photo fades off the cover.
                    if landsOnCover {
                        // The fade keeps the copy (and a clipping wrap the size of the chat) up for
                        // 0.25 s: they must not eat the chat's taps and scrolls meanwhile.
                        c.isUserInteractionEnabled = false
                        flightWrap?.isUserInteractionEnabled = false
                        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseOut], animations: {
                            c.alpha = 0
                        }, completion: { _ in self.endFlight(copy: c, wrap: flightWrap) })
                        return
                    }
                    // The copy lives in the WINDOW now, so the cover's teardown no longer removes it.
                    // Drop it a tick later, once the dismissal has the real content underneath.
                    // Its OWN copy and wrap, captured above, never whatever `self` points at by now.
                    DispatchQueue.main.async {
                        imageCloseLog.info("fly home copy removed, had superview \((flightWrap ?? c).superview != nil)")
                        self.endFlight(copy: c, wrap: flightWrap)
                    }
                }
                animator.startAnimation()
                return
            }

            // No known source (e.g. opened from somewhere that doesn't report a rect): the original
            // the reference app behaviour — drift on and fade out from where the finger let go.
            // Leave the SCREEN rather than evaporating on the spot. Drifting 40pt while fading read as
            // the photo dissolving in mid-air; carrying it a full frame-height down is an exit.
            //
            // ⛔ AND IT REALLY DOES FADE NOW — owner, 2026-09-05, "that image is gone never appearing
            // or going real position". The comment above has promised a fade since it was written and
            // the block below never animated alpha at all: the copy drifted down one media height at
            // full opacity and was then snatched out of the window by the completion. On screen that
            // is not an exit, it is the photograph blinking out halfway down the conversation.
            let target = CGPoint(x: fromFrame.midX + o.x,
                                 y: fromFrame.midY + o.y + fromFrame.height)
            imageCloseLog.error("no landing rect, drifting: reported \(String(describing: reported)), onScreen \(onScreen)")
            let spring = UISpringTimingParameters(dampingRatio: 1,
                                                  initialVelocity: Self.springVelocity(velocity, from: c.center, to: target))
            let animator = UIViewPropertyAnimator(duration: 0.25, timingParameters: spring)
            animator.addAnimations {
                c.center = target
                c.transform = CGAffineTransform(scaleX: 0.72, y: 0.72)
                c.alpha = 0
                c.layer.shadowOpacity = 0
                self.root?.alpha = 0
            }
            animator.addCompletion { position in
                imageCloseLog.info("drift completion, finished \(position == .end)")
                // ⛔ THE TILE COMES BACK EVEN THOUGH WE NEVER LANDED ON IT. This is the whole of his
                // "empty grey box where the picture was": the drag hid the bubble's picture on
                // `.began` so the copy would not be drawn twice, this branch closed the viewer
                // without ever undoing that, and the flag is global and permanent. Landing on the
                // tile is what the reveal used to be attached to, and a flight with nowhere to land
                // still owes the conversation its photograph.
                self.restoreSource()
                self.dismissViewer()
                // The copy is in the window, not the cover — remove it ourselves (this flight's own).
                DispatchQueue.main.async {
                    self.endFlight(copy: c, wrap: nil)
                }
            }
            animator.startAnimation()
        }

        // Cancel: a critically-damped spring back home that CONTINUES the release velocity (the reference app's
        // interactive-dismiss recovery), then restore the live content. the reference app animates center +
        // transform only — the old path also animated the FRAME while the transform was mid-flight,
        // and frame math under a non-identity transform is what made the snap-back visibly choppy.
        private func cancel(velocity: CGPoint = .zero) {
            active = false
            // Same debt as `finish`'s missing copy: the tile stepped aside for a flight that is not
            // going to happen, so it has to be put back before this returns.
            guard let c = container else {
                imageCloseLog.error("cancel with NO copy: restoring")
                restoreSource()
                parent.onHideContent(false)
                root?.alpha = 1   // the drag faded it; nothing else will bring it back
                return
            }
            // The spring home is a flight too: a close landing inside it would sweep this copy away
            // and then have its hide undone by this completion's restoreSource().
            flightStartedAt = CACurrentMediaTime()
            imageCloseLog.info("cancel: springing copy back")
            let home = CGPoint(x: fromFrame.midX, y: fromFrame.midY)
            let spring = UISpringTimingParameters(dampingRatio: 1,
                                                  initialVelocity: Self.springVelocity(velocity, from: c.center, to: home))
            // The story editor's spring-back: `requestLayout(.animated(duration: 0.4, curve: .spring))`.
            let animator = parent.style == .storyEditor
                ? UIViewPropertyAnimator(duration: MediaOpen.storyEditorDuration, timingParameters: MediaOpen.storyEditorCurve)
                : UIViewPropertyAnimator(duration: 0.26, timingParameters: spring)
            // A release inside the drag's 0.25s fade-out (`.began`): come back from the alpha on
            // screen, not from the 0 that fade was heading to, or the black and the controls jump.
            if parent.style == .storyEditor, let root, let shown = root.layer.presentation()?.opacity {
                root.layer.removeAnimation(forKey: "opacity")
                root.alpha = CGFloat(shown)
            }
            parent.onCancelStart()
            animator.addAnimations {
                c.center = home
                c.transform = .identity
                c.layer.shadowOpacity = 0
                // Background and chrome fade back in together, the reverse of the drag's scrub.
                self.root?.alpha = 1
            }
            animator.addCompletion { position in
                imageCloseLog.info("cancel completion, finished \(position == .end)")
                self.parent.onHideContent(false)
                if !self.active {
                    // ⚠️ AN INTERRUPTED SPRING STOPS WHERE IT IS, and the root's alpha with it: the
                    // viewer stayed see-through over the chat, chrome drawn, the video gone (owner's
                    // screenshot, 2026-09-28). The viewer is staying, so it is fully back. Not while a
                    // new drag owns the root: its own scrub decides then.
                    self.root?.alpha = 1
                    // Not when a held button close is about to run: that exit is on its way out.
                    if !self.closeAfterCancel { self.parent.onCancel() }
                }
                // Un-hide the source bubble. The drag's .began hid it, and only finish() ever revealed
                // it — a CANCELLED drag left the bubble invisible in the chat, which showed the moment
                // the viewer was later closed with the X instead of another drag.
                self.restoreSource()
                self.endFlight(copy: c, wrap: nil)
                if self.closeAfterCancel {
                    self.closeAfterCancel = false
                    self.closeNow()
                }
            }
            animator.startAnimation()
        }
    }
}

// Aspect-fit rect of media with size `media` centered in `bounds` (the copy's start frame).
func mediaFitRect(_ media: CGSize, in bounds: CGRect) -> CGRect {
    guard media.width > 0, media.height > 0 else { return bounds }
    let s = min(bounds.width / media.width, bounds.height / media.height)
    let size = CGSize(width: media.width * s, height: media.height * s)
    return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                  width: size.width, height: size.height)
}

// MARK: - Open (the mirror of the drag-close above)

/// Flies a media copy from its bubble to its fullscreen position, then reveals the viewer.
///
/// WHY THIS EXISTS. Opening used SwiftUI's `.navigationTransition(.zoom)`, which scales the ENTIRE
/// presented cover — black backdrop, header, thumb strip, toolbar — out of the bubble. the reference app instead
/// moves only the MEDIA, inside a clipping view, and cross-fades the backdrop
/// (MediaZoomAnimationController). That is the whole difference, and it is why our open never matched
/// theirs no matter how the timing was tuned.
///
/// It deliberately lives in this file, next to the close, because the two must agree: same geometry
/// source (`MediaOpenRects` / `mediaFitRect`), same spring, same copy construction. An earlier attempt
/// at this was a SwiftUI per-frame animation, which is why it felt different from the close even when
/// the numbers matched — SwiftUI cannot hold a 1:1 frame animation the way a property animator does.
@MainActor
enum MediaOpen {

    /// the reference app's spring, from the reference implementation:
    /// `springDamping: 1, springResponse: 0.25` is NOT `usingSpringWithDamping` — it expands to
    /// `stiffness = (2π / response)²` and `damping = 4π · damping / response` at mass 1, i.e. a
    /// critically damped spring. Reaching for `usingSpringWithDamping:` here is the usual way to get
    /// this subtly wrong: it is a different parameterisation and produces a visibly different curve.
    /// Neither of the reference app's animation controllers seeds an initial velocity, and that is deliberate.
    static let duration: TimeInterval = 0.25
    static var spring: UISpringTimingParameters {
        let response: CGFloat = 0.25, damping: CGFloat = 1
        return UISpringTimingParameters(mass: 1,
                                        stiffness: pow(2 * .pi / response, 2),
                                        damping: 4 * .pi * damping / response,
                                        initialVelocity: .zero)
    }

    /// The reference app's PHOTO PICKER open (attach grid -> editor), read off its gallery source:
    /// spring stiffness 300, damping 25, mass 0.8, played 1.8x slower (`durationFactor`). Slowing a
    /// spring by f is the same spring with stiffness / f² and damping / f, which is what this is.
    /// Owner 2026-10-14: the house spring above made the attach open look like a "pop"; this one is
    /// slower and lands with a ~1% settle. Its background fades in a fixed 0.15s, not on the spring.
    ///
    /// ⛔ IT STARTS WITH A PUSH — owner 2026-10-14: "it opens in slow motion". Their curve is
    /// `x = A(1 - e^(-βt)·cos(ωt))` (JNWAbsolutePosition, phase 0), β = damping / 2·mass = 15.625,
    /// whose speed at t = 0 is β·A, not zero. Ours started at rest, so it eased in slowly. The same
    /// spring through UIKit needs that start speed, in distances per second, slowed by f like the rest.
    ///
    /// ⛔ EXACT TIMINGS — owner 2026-10-14: "main opening 0.4s, final settle-back 0.5s, background
    /// fade 0.15s", for photos, videos and media from a selection, shape unchanged. One spring cannot
    /// do that: its open and its settle are one motion whose ratio the shape fixes (the spring above
    /// settles in about twice its opening time). So the attach open runs the spring's own shape in two
    /// timed steps (`MediaOpen.fly(phases:)`): 0.4s from the tile to the spring's peak, 1.3% past
    /// the rest along the same path (its overshoot at damping ratio ~0.81), starting with a push and
    /// coming to rest at the peak as the spring does; then 0.5s easing back to the rest. The corner
    /// radius keeps its curve over the 0.4s; the black fades in 0.15s.
    // Owner 2026-10-14 later: 0.7s open, 1.3s settle back (was 0.4 / 0.5, then 0.6 / 1.3); the black stays 0.15s.
    static let attachOpenPhases = OpenPhases(open: 0.7, settle: 1.3, overshoot: 0.013)

    static let attachBackdropFade: TimeInterval = 0.15

    /// ⛔ THE STORY EDITOR'S GALLERY OPEN AND CLOSE, read off the reference's source — owner
    /// 2026-10-18: "reuse its actual implementation and timing". `MediaEditorScreen.animateIn`
    /// (`.gallery`) and `animateOut` move the preview with `duration 0.4, kCAMediaTimingFunctionSpring`,
    /// and for any duration but 0.5 / 0.3832 their `CAAnimationUtils` turns that name into this cubic
    /// (`controlPoints: 0.380, 0.700, 0.125, 1.000`), not a spring. The same curve `StoryPostFlight`
    /// already flies with. Their black fades in over 0.35s and out over 0.15s.
    static let storyEditorDuration: TimeInterval = 0.4
    static var storyEditorCurve: UICubicTimingParameters {
        UICubicTimingParameters(controlPoint1: CGPoint(x: 0.38, y: 0.7), controlPoint2: CGPoint(x: 0.125, y: 1))
    }
    static let storyEditorBackdropIn: TimeInterval = 0.35
    static let storyEditorBackdropOut: TimeInterval = 0.15

    struct OpenPhases {
        let open: TimeInterval
        let settle: TimeInterval
        let overshoot: CGFloat   // fraction of the travel past the rest, at the peak
    }

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first
    }

    /// Fly out of the bubble if the media can be resolved from ANY cache tier; present plainly only if
    /// it genuinely is not cached at all.
    ///
    /// THE MEMORY CACHE IS NOT A PRECONDITION, and treating it as one was a real bug (user report on
    /// build 400: "after putting the app in the background and reopening it, tapping an image animates
    /// from the bottom of the screen instead of from its bubble"). Every call site used to read
    /// `DiskImageCache.memoryImage(url)` — a synchronous MEMORY-ONLY lookup — and fall back to a plain
    /// presentation when it returned nil. But that tier is an `NSCache`, which iOS empties under memory
    /// pressure and when the app is backgrounded, so after returning to the app the first tap on every
    /// photo took the fallback. The image was never gone; it was one tier down, on disk, where the
    /// bubble itself was already reading it from.
    ///
    /// So resolve it properly. A memory hit still flies on the same frame as the tap. A miss costs one
    /// off-main disk read plus decode, which also promotes it back into memory, so only the first tap
    /// after a return pays it — and it pays a frame or two, not a different animation.
    /// - Parameter onStart: when it flies, run as the flight starts (see `fly`); a plain open never
    ///   calls it, so `present` must open the screen by itself whenever `onStart` has not run.
    static func flyOrPresent(imageUrl: String?,
                             rectKey: String,
                             clip: CGRect? = nil,
                             onStart: (() -> Void)? = nil,
                             present: @escaping () -> Void) {
        guard let imageUrl, MediaOpenRects.rect(rectKey) != nil else { present(); return }
        if let img = DiskImageCache.shared.memoryImage(imageUrl) {
            flyFromRegistry(img, rectKey: rectKey, clip: clip, onStart: onStart, present: present)
            return
        }
        // Not in memory. Ask the zero-IO disk index BEFORE going async: media that genuinely is not
        // cached anywhere (still downloading) must open exactly as promptly as it always did, rather
        // than paying for a disk read that was always going to come back empty.
        guard DiskImageCache.shared.isCached(imageUrl) else { present(); return }
        Task { @MainActor in
            guard let img = await DiskImageCache.shared.image(for: imageUrl) else { present(); return }
            // Re-read the rect rather than closing over the old one: a few tens of milliseconds is
            // enough for the list to have moved, and flying from a stale rect is the "wrong area"
            // class of bug this registry exists to prevent.
            flyFromRegistry(img, rectKey: rectKey, clip: clip, onStart: onStart, present: present)
        }
    }

    private static func flyFromRegistry(_ image: UIImage, rectKey: String,
                                        clip: CGRect?, onStart: (() -> Void)? = nil,
                                        present: @escaping () -> Void) {
        guard let rect = MediaOpenRects.rect(rectKey) else { present(); return }
        fly(image: image, from: rect,
            sourceCornerRadius: MediaOpenRects.cornerRadius(rectKey),
            clip: clip, onStart: onStart, present: present)
    }

    /// - Parameters:
    ///   - image: the media to fly. Videos pass their poster — the reference app flies a still frame for video too,
    ///            never a layer and never a snapshot of the screen.
    ///   - source: the bubble's rect in window coordinates (`MediaOpenRects`).
    ///   - sourceCornerRadius: the bubble's radius, interpolated to 0 as it fills the screen.
    ///   - clip: the region the source is allowed to draw in — the message list's frame. A bubble half
    ///           scrolled under the header must not appear to fly OVER the header, which is exactly what
    ///           a transition with no clipping view does.
    ///   - destination: where the screen being opened draws the media at rest, window coordinates. Nil
    ///            = fitted to the whole window, which is where the viewer draws it. The photo editor
    ///            opened from the attach grid draws it ABOVE its tool bar, and landing anywhere else
    ///            would jump at the hand-over.
    ///   - destinationCornerRadius: the media's radius at rest on that screen (the editor rounds tall photos).
    ///   - backdropAlpha: how dark the black under the copy gets. 1 for a viewer; the Scratch Card
    ///            session (2026-11-30) flies over the chat with its own dim, and back into the bubble with 0.
    ///   - landingFade: 0 = the copy goes in one frame after the landing; more = it fades off the
    ///            landed screen over that time (the Scratch Card's flight home).
    ///   - present: reveals the real viewer. Called with the copy still on screen and matching it exactly.
    @discardableResult
    static func fly(image: UIImage,
                    from source: CGRect,
                    sourceCornerRadius: CGFloat = 14,
                    clip: CGRect? = nil,
                    to destination: CGRect? = nil,
                    destinationCornerRadius: CGFloat = 0,
                    timing: UITimingCurveProvider? = nil,
                    timingDuration: TimeInterval? = nil,
                    phases: OpenPhases? = nil,
                    backdropFade: TimeInterval? = nil,
                    backdropAlpha: CGFloat = 1,
                    landingFade: TimeInterval = 0,
                    under: UIView? = nil,
                    onStart: (() -> Void)? = nil,
                    present: @escaping () -> Void) -> FlightHandle {
        guard let window = keyWindow, source != .zero, !source.isEmpty else {
            onStart?()  // a caller that opens its screen at the start must still open it
            present()   // no geometry to fly from — never block opening the viewer
            return FlightHandle()
        }

        let destination = destination ?? mediaFitRect(image.size, in: window.bounds)

        // Backdrop, fading in underneath the media exactly as the close fades it out.
        let backdrop = UIView(frame: window.bounds)
        backdrop.backgroundColor = .black
        backdrop.alpha = 0
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]

        // The clipping view. Starts as the region the bubble lives in and grows to the whole window, so
        // the media is revealed from behind the bars rather than flying over them.
        let clipView = UIView(frame: clip ?? window.bounds)
        clipView.clipsToBounds = true

        let container = UIView(frame: clipView.convert(source, from: window))
        container.clipsToBounds = true
        container.layer.cornerRadius = sourceCornerRadius
        container.layer.cornerCurve = .continuous

        let content = UIImageView(image: image)
        // scaleAspectFill + clipping is what reconciles the two aspect ratios: the bubble renders the
        // photo filled and cropped, the viewer renders it fitted. Animating the frame between the two
        // rects with this content mode makes the crop resolve continuously instead of snapping.
        content.contentMode = .scaleAspectFill
        content.clipsToBounds = true
        content.frame = container.bounds
        content.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(content)

        // `under`: a screen already presented (the story editor, owner 2026-10-18) whose controls
        // must stay ABOVE the picture, as the reference's component view sits over its preview.
        if let under, under.superview === window {
            window.insertSubview(backdrop, belowSubview: under)
            window.insertSubview(clipView, belowSubview: under)
        } else {
            window.addSubview(backdrop)
            window.addSubview(clipView)
        }
        clipView.addSubview(container)
        let handle = FlightHandle(container: container, content: content)
        if OpenTrace.active {
            OpenTrace.note("fly source=\(OpenTrace.r(source)) clipStart=\(OpenTrace.r(clipView.frame)) "
                           + "copyInClip=\(OpenTrace.r(container.frame)) "
                           + "copyInWindow=\(OpenTrace.r(container.convert(container.bounds, to: window))) "
                           + "dest=\(OpenTrace.r(destination)) image=\(OpenTrace.s(image.size)) "
                           + "radius=\(Int(sourceCornerRadius))->\(Int(destinationCornerRadius))")
            OpenTrace.sampler = OpenTrace.FrameSampler(container: container, clip: clipView)
        }

        // Nil = the house spring, as the chat viewer has always opened.
        let flyDuration = phases?.open ?? timingDuration ?? duration
        // Two timed steps (see `attachOpenPhases`): to the peak past the rest, then back to it. The
        // peak is on the same path, in window points (the clip ends as the whole window).
        let start = source
        let peak: CGRect = {
            guard let phases else { return destination }
            let k = 1 + phases.overshoot
            return CGRect(x: start.minX + (destination.minX - start.minX) * k,
                          y: start.minY + (destination.minY - start.minY) * k,
                          width: start.width + (destination.width - start.width) * k,
                          height: start.height + (destination.height - start.height) * k)
        }()
        let animator = phases == nil
            ? UIViewPropertyAnimator(duration: flyDuration, timingParameters: timing ?? spring)
            // A push at the start and at rest on the peak, as the spring reaches its overshoot.
            : UIViewPropertyAnimator(duration: flyDuration, timingParameters:
                UICubicTimingParameters(controlPoint1: CGPoint(x: 0.15, y: 0.6), controlPoint2: CGPoint(x: 0.35, y: 1)))
        animator.addAnimations {
            clipView.frame = window.bounds
            container.frame = peak
            container.layer.cornerRadius = destinationCornerRadius
            if backdropFade == nil { backdrop.alpha = backdropAlpha }
        }
        if let backdropFade {
            // Options 0 (ease-in-out), as the reference's gallery view fades its black in.
            UIView.animate(withDuration: backdropFade, delay: 0, options: []) { backdrop.alpha = backdropAlpha }
        }
        // cornerRadius is a CALayer property and does not ride a UIView animation block on its own.
        let radius = CABasicAnimation(keyPath: "cornerRadius")
        radius.fromValue = sourceCornerRadius
        radius.toValue = destinationCornerRadius
        radius.duration = flyDuration
        // On the reference's cubic the corner rides the same curve as the frame (their `cornerRadius`
        // animation shares the preview's timing); everywhere else, as it always was.
        radius.timingFunction = (timing as? UICubicTimingParameters).map {
            CAMediaTimingFunction(controlPoints: Float($0.controlPoint1.x), Float($0.controlPoint1.y),
                                  Float($0.controlPoint2.x), Float($0.controlPoint2.y))
        } ?? CAMediaTimingFunction(name: .easeOut)
        container.layer.add(radius, forKey: "cornerRadius")

        // ⛔ IT LANDS EXACTLY ONCE, AND ALWAYS (2026-11-15, the viewer that stayed black). A screen
        // opened at `onStart` hides its picture and its touches until `present` runs; a flight whose
        // completion never came (cut short, the app sent away mid-flight) left it black and
        // untouchable under a copy that never went. The completion and the safety timer below both
        // call this; the second call does nothing.
        let once = FlightLanded()
        let land: () -> Void = {
            guard !once.done else { return }
            once.done = true
            // Reveal the viewer while the copy still covers the same pixels, then drop the copy a tick
            // later. Presenting first would put the viewer OVER the copy mid-flight; removing the copy
            // first would show one frame of the chat underneath. Neither order flashes if they overlap.
            withoutPresentationAnimation { present() }
            // A screen already up since `onStart` (under the copy) only has to draw its photo, but
            // give it a few frames: the copy sits UNDER that screen, so overlap never shows twice.
            OpenTrace.note("land copy=\(OpenTrace.r(container.layer.presentation()?.frame)) in clip")
            // ⛔ THE COPY WAITS FOR THE SCREEN — owner 2026-10-15, "sometimes it opens like a pop".
            // Opened again right after a close, the new editor is HELD until the old one has gone
            // (`MediaPresentGate`), and the flight does not wait for that: it landed, the copy was
            // dropped 0.05s later, and the photo vanished until the held editor appeared. The copy
            // now stays until nothing is held any more (checked every 0.05s, 1s at most).
            @MainActor func dropCopy(_ tries: Int) {
                if MediaPresentGate.isHolding, tries < 20 {
                    OpenTrace.note("copy kept: editor still held")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { MainActor.assumeIsolated { dropCopy(tries + 1) } }
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + (onStart == nil ? 0 : 0.05)) {
                    handle.finished = true
                    let drop: () -> Void = {
                        backdrop.removeFromSuperview()
                        clipView.removeFromSuperview()
                        OpenTrace.sampler = nil
                        OpenTrace.end("copy removed")
                    }
                    guard landingFade > 0 else { drop(); return }
                    // A copy that lands on a bubble wearing more than the copy does (the Scratch
                    // Card's pill and time, owner 2026-11-30 "appearing like pop") fades off it, so
                    // those fade in instead of appearing in one frame. Touches go through meanwhile.
                    backdrop.isUserInteractionEnabled = false
                    clipView.isUserInteractionEnabled = false
                    UIView.animate(withDuration: landingFade, delay: 0, options: [.curveEaseOut],
                                   animations: { clipView.alpha = 0; backdrop.alpha = 0 },
                                   completion: { _ in drop() })
                }
            }
            MainActor.assumeIsolated { dropCopy(0) }
        }
        animator.addCompletion { _ in
            guard let phases else { land(); return }
            // The settle back: from the peak to the rest, smooth at both ends.
            let back = UIViewPropertyAnimator(duration: phases.settle, curve: .easeInOut) {
                container.frame = destination
            }
            back.addCompletion { _ in land() }
            back.startAnimation()
        }
        animator.startAnimation()
        // ⛔ THE FLIGHT IS HANDED TO CORE ANIMATION BEFORE THE SCREEN IS BUILT — owner 2026-10-15,
        // "sometimes it opens like a pop, any tile". `onStart` presents the editor, whose first build
        // (tools, caption bar, the photo) can hold the main thread 20-200ms. Started in the same turn,
        // the flight's first frames waited behind that work and then jumped to where they should
        // already have been: the pop, worse the heavier the build. A received photo never popped
        // because its viewer is shown only at the landing. Committed here first, the animation runs
        // on the render server from its very first frame whatever the main thread does next.
        if onStart != nil {
            CATransaction.flush()
            OpenTrace.note("flight committed, presenting editor")
        }
        // The screen being opened may come up NOW, over the flying copy, if it keeps its own photo
        // and background hidden until `present` (the attach editor does: its tools fade in mid-flight).
        onStart?()
        // The safety: well after the slowest flight would have landed (its open and settle, plus
        // 0.6 s; 1.2 s at least), land it if nothing did.
        let longest = flyDuration + (phases?.settle ?? 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(1.2, longest + 0.6)) {
            MainActor.assumeIsolated {
                if !once.done { OpenTrace.note("flight never landed: landing it (safety)") }
                land()
            }
        }
        return handle
    }
}

/// Whether a flight has landed (`MediaOpen.fly`): a box, so its completion and its safety timer
/// share one answer without a captured `var` in a sendable closure.
private final class FlightLanded { var done = false }

/// A flight in the air. `replace` swaps the picture on the flying copy with a 0.07s fade, for an
/// open that started on a rough picture: the reference gallery starts its zoom on the grid's
/// thumbnail and fades its real item view in over it in exactly that time, while the sharper
/// picture is still arriving.
@MainActor final class FlightHandle {
    private weak var container: UIView?
    private weak var content: UIImageView?
    fileprivate var finished = false
    fileprivate init(container: UIView? = nil, content: UIImageView? = nil) {
        self.container = container
        self.content = content
        finished = container == nil
    }
    func replace(image: UIImage) {
        guard !finished, let container, let content, content.image !== image else { return }
        let top = UIImageView(image: image)
        top.contentMode = .scaleAspectFill
        top.clipsToBounds = true
        top.frame = container.bounds
        top.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        top.alpha = 0
        container.addSubview(top)
        UIView.animate(withDuration: 0.07, animations: { top.alpha = 1 }) { _ in
            content.image = image
            top.removeFromSuperview()
        }
    }
}
