//
// Pinch to zoom a story, the reference app's way: one UIKit pinch on the pager, one transform on
// the whole page.
//

import UIKit

/// ⛔ PINCH TO ZOOM — owner 2026-11-19, build 1228: "when i zoom i see lines… make it exactly like
/// the reference app… video zoom sometimes not working… this zoom has more bugs".
///
/// WHY THIS LEFT SWIFTUI. The zoom used to be a `MagnificationGesture` on the tap overlay driving a
/// `.scaleEffect` on the card alone. Three things came out of that and all three are on his screen:
///  · Every overlay chained after the scale (top scrim, caption scrim, link areas) kept the card's
///    RESTING rectangle and its rounded clip, and the reply bar's black footer is a sibling drawn
///    above the card. So the zoomed picture was cut by edges that did not move: dark bands with
///    rounded corners at the top, a hard edge across the bottom with brighter picture beyond it.
///    Those are the "lines" and the "second copy" — it was one picture split by fixed scrims.
///  · The overlay that carried the gesture was shifted 44pt up on reply-bar stories, sat UNDER the
///    header, caption and sticker overlays, and lived in a cube face that stops taking touches for
///    every settle. A pinch starting in any of those places never reached it — his "video zoom
///    sometimes does not work" (a video is usually what you have just landed on).
///  · It zoomed about the card's centre, not under the fingers, and never followed them.
///
/// The reference implementation does none of that. `StoryContainerScreen` puts ONE pinch recogniser
/// on the whole screen, records the centroid at `.began` as the anchor, tracks how far the centroid
/// has moved as an offset (rebased when a finger lifts so nothing jumps), clamps the scale to
/// `max(1, scale)` with no ceiling, and on release springs back to identity over 0.3s. The item set
/// applies `translate(offset - (anchor - centre) * (scale - 1))` then `scale` as ONE transform on
/// the clipped card AND every control container, so the card and everything drawn on it move as a
/// single body and nothing can be left behind as a line. While pinching it hides the chrome and
/// pauses the item (timer and video).
///
/// Here: this recogniser sits on the pager's own view (always hit-testable, whatever the cube is
/// doing with its faces), and the transform is the focused page's `layer.sublayerTransform`. That is
/// the same rigid-body zoom: card, scrims, caption and header all scale together. It is a render
/// transform, so SwiftUI does no layout and the player is not re-laid out per frame (see the note on
/// `StoryCardMorph` about `.scaleEffect` on the hosted media). And it is a property nothing else in
/// the viewer writes — the cube owns `layer.transform`, the dismiss owns the pager's `transform`, the
/// layout owns `frame` — so none of them can fight it. The page hears about the pinch through
/// `note` and hides its chrome and pauses, as the reference does.
final class StoryPinchZoom: NSObject, UIGestureRecognizerDelegate {
    /// Posted with `true` when a pinch begins and `false` when it ends. The page on screen hides its
    /// chrome and pauses on `true`, and lets go on `false`.
    static let note = Notification.Name("storyPinchZoom")

    /// A finger lifting at the end of a pinch must not count as a tap on the story. The pinch has
    /// usually ended a beat before the last finger leaves, so the tap zones wait a moment longer.
    static var suppressesTaps: Bool {
        StoryPager.pinchActive || CACurrentMediaTime() - lastEnded < 0.35
    }
    private static var lastEnded: CFTimeInterval = 0
    private static let releaseKey = "storyPinchRelease"

    /// The page to zoom: the cube's focused face, or the solo host's page.
    var target: () -> UIView? = { nil }
    /// The pager's own vetoes (keyboard up, viewers sheet, dismiss drag, a turn under way).
    var canBegin: () -> Bool = { true }

    private let pinch = UIPinchGestureRecognizer(target: nil, action: nil)
    private weak var zoomed: UIView?
    private var anchor = CGPoint.zero
    private var initialLocation: CGPoint?
    private var offset = CGPoint.zero
    private var touchCount = 0

    func install(on view: UIView) {
        pinch.addTarget(self, action: #selector(handle(_:)))
        pinch.delegate = self
        view.addGestureRecognizer(pinch)
    }

    @objc private func handle(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            guard let v = target() else { return }
            zoomed = v
            v.layer.removeAnimation(forKey: Self.releaseKey)
            // Anchor and offset are both measured in the PAGE's own space. A sublayer transform
            // does not move the page itself, so this space stays still while the picture zooms.
            let loc = g.location(in: v)
            anchor = loc
            initialLocation = loc
            offset = .zero
            touchCount = g.numberOfTouches
            StoryPager.pinchActive = true   // no page turn while zoomed (see `StoryPager`)
            Self.post(true)
            apply(scale: max(1, g.scale))
        case .changed:
            guard let v = zoomed else { return }
            let loc = g.location(in: v)
            // A finger lifted or landed: the centroid jumps to a new point, so move the reference
            // point with it and the picture stays exactly where it is. The reference app rebases on
            // a lift only; doing it both ways also covers a finger put back down.
            if g.numberOfTouches != touchCount {
                initialLocation = CGPoint(x: loc.x - offset.x, y: loc.y - offset.y)
                touchCount = g.numberOfTouches
            }
            if let i = initialLocation {
                offset = CGPoint(x: loc.x - i.x, y: loc.y - i.y)
            }
            apply(scale: max(1, g.scale))
        case .ended, .cancelled, .failed:
            finish()
        default:
            break
        }
    }

    /// The reference app's formula: zoom about the point the fingers started on, then follow the
    /// fingers. `sublayerTransform` is applied about the layer's centre, like `transform`.
    private func apply(scale s: CGFloat) {
        guard let v = zoomed else { return }
        let cx = v.bounds.midX, cy = v.bounds.midY
        var t = CATransform3DMakeTranslation(offset.x - (anchor.x - cx) * (s - 1),
                                             offset.y - (anchor.y - cy) * (s - 1), 0)
        t = CATransform3DScale(t, s, s, 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        v.layer.sublayerTransform = t
        CATransaction.commit()
    }

    /// Tells the page, ON THE NEXT RUN-LOOP TURN rather than inside the recogniser's callback. The
    /// page flips three @State values and re-renders the whole hosted story on this post, and
    /// `StoryDetailView`'s note on `hostPause` records iOS cancelling a pan that re-rendered the
    /// story from inside its own `.began`. Whether a pinch on the pager's view is hit the same way
    /// is unconfirmed; deferring costs one frame of chrome and keeps the gesture out of it. Both
    /// edges go through the main queue, so they arrive in order (a fast pinch cannot leave the page
    /// thinking it is still zoomed). `pinchActive` stays synchronous: the pans and the tap zones
    /// read it on the very next touch.
    private static func post(_ active: Bool) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: StoryPinchZoom.note, object: active)
        }
    }

    /// No zoom stays after the fingers lift, in the reference app or here: spring back to 1.
    private func finish() {
        StoryPager.pinchActive = false
        Self.lastEnded = CACurrentMediaTime()
        Self.post(false)
        initialLocation = nil
        guard let v = zoomed else { return }
        zoomed = nil
        let layer = v.layer
        let from = layer.presentation()?.sublayerTransform ?? layer.sublayerTransform
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.sublayerTransform = CATransform3DIdentity
        CATransaction.commit()
        guard !CATransform3DIsIdentity(from) else { return }
        // About 0.3s and barely bouncing, which is the reference app's `.spring` curve of 0.3s.
        // Explicit numbers rather than `CASpringAnimation(perceptualDuration:bounce:)`, which is
        // iOS 17 and this package deploys below it.
        let a = CASpringAnimation(keyPath: "sublayerTransform")
        a.fromValue = NSValue(caTransform3D: from)
        a.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        a.mass = 1
        a.stiffness = 440
        a.damping = 38
        a.duration = a.settlingDuration
        layer.add(a, forKey: Self.releaseKey)
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === pinch, let host = g.view else { return true }
        guard canBegin(), target() != nil else { return false }
        // A drag that already won (a page turn, a pull to close, a pull up for viewers) keeps the
        // touch. In the reference app the same thing falls out of UIKit's default exclusivity.
        for other in host.gestureRecognizers ?? [] where other !== g && other is UIPanGestureRecognizer {
            if other.state == .began || other.state == .changed { return false }
        }
        // Not from the reply bar under the card: the reference app refuses a pinch that starts on
        // its input panel.
        if let bottom = StoryCardMorph.shared.storyCardMaxY {
            for i in 0..<g.numberOfTouches where g.location(ofTouch: i, in: host).y > bottom {
                return false
            }
        }
        return true
    }

    /// Beside the page's own SwiftUI gestures (hold-to-pause and the tap zones), never instead of
    /// them: if they could block the pinch, a pinch would depend on where the fingers landed again.
    /// The down and up pans refuse a second finger themselves (`DirectionalPanGestureRecognizer`).
    ///
    /// ⚠️ ONLY THE STORY'S OWN RECOGNISERS — the ones on the view this pinch sits on and below it.
    /// Anything further up (the system zoom-transition dismiss on the presentation chain, a host's
    /// own gestures) gets UIKit's default exclusivity, which is all the reference app's pinch ever
    /// has: once the pinch begins they cannot take the touch, and one that already began keeps it.
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        guard let host = g.view, let otherView = other.view else { return false }
        return otherView.isDescendant(of: host)
    }
}
