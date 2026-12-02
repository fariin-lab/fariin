import CoreGraphics
import Foundation

/// Which edge a For you swipe started from (newsfeed SPEC 8.7). The raw value is the side's sign:
/// translation and velocity are multiplied by it before every test, so "positive" always means
/// "opening" whichever side the swipe is on.
enum NewsSwipeSide: Int, Equatable {
    /// Left edge, dragging right: "Interesting".
    case left = 1
    /// Right edge, dragging left: "Not Interested".
    case right = -1

    var sign: CGFloat { CGFloat(rawValue) }
}

/// What a released swipe does (ANIMATIONS 11.8).
enum NewsSwipeRelease: Equatable {
    case perform
    case open
    case close
}

/// THE SWIPE NUMBERS (newsfeed SPEC 8.7, ANIMATIONS 11). Pure, so `NewsSwipeTests` can check every
/// distance at W 375 / 390 / 414 without a view. Distances here are along the opening direction
/// (already multiplied by the side's sign).
enum NewsSwipeMath {
    static let buttonWidth: CGFloat = 50
    static let edgeInset: CGFloat = 10
    static let buttonSpacing: CGFloat = 10
    /// 2 x 10 + 50 for the one button a side has.
    static let openDistance: CGFloat = 70
    /// A swipe starts only after this much movement, mostly sideways.
    static let startSlop: CGFloat = 25
    /// |v| above this (pt/s) decides open / close by its sign.
    static let flingVelocity: CGFloat = 50

    /// The zone at either edge a swipe has to start in: `max(22, min(80, W/6))` (65 at 390).
    static func edgeZone(width: CGFloat) -> CGFloat { max(22, min(80, width / 6)) }

    /// The side a touch at `x` belongs to, or nil when it starts in the middle (no swipe).
    static func side(startX x: CGFloat, width: CGFloat) -> NewsSwipeSide? {
        let zone = edgeZone(width: width)
        if x <= zone { return .left }
        if x >= width - zone { return .right }
        return nil
    }

    /// Commit distance: `min(W, max(open + 20, W * 0.525))` (204.75 at 390).
    static func confirmDistance(width: CGFloat) -> CGFloat {
        min(width, max(openDistance + 20, width * 0.525))
    }

    /// Where an armed row rests: `max(confirm, W * 0.75)` (292.5 at 390).
    static func armedDistance(width: CGFloat) -> CGFloat {
        max(confirmDistance(width: width), width * 0.75)
    }

    /// The finger's distance turned into the row's: 1:1 up to confirm, `confirm + (d - confirm)^0.7`
    /// past it, `-(|d|^0.7)` the wrong way.
    static func resisted(_ d: CGFloat, confirm: CGFloat) -> CGFloat {
        if d < 0 { return -pow(-d, 0.7) }
        if d > confirm { return confirm + pow(d - confirm, 0.7) }
        return d
    }

    /// Edge assist fraction: `clamp(|v| / 2500, 0.66 ... 0.8)`, `0.5 ... 0.75` when W >= 414.
    static func edgeAssistFraction(velocity: CGFloat, width: CGFloat) -> CGFloat {
        let lo: CGFloat = width >= 414 ? 0.5 : 0.66
        let hi: CGFloat = width >= 414 ? 0.75 : 0.8
        return min(hi, max(lo, abs(velocity) / 2500))
    }

    /// Edge assist zone at the far edge: 50 pt, 75 at W 375 (and narrower), 90 at W >= 414.
    static func edgeAssistZone(width: CGFloat) -> CGFloat {
        if width >= 414 { return 90 }
        if width <= 375 { return 75 }
        return 50
    }

    /// Armed: past confirm, or (edge assist) past `confirm * f` with the finger inside the far edge's
    /// zone. `fingerX` is the touch in the row's coordinates; `velocity` is the raw x velocity.
    static func isArmed(distance d: CGFloat, fingerX: CGFloat, velocity: CGFloat,
                        side: NewsSwipeSide, width: CGFloat) -> Bool {
        let confirm = confirmDistance(width: width)
        if d > confirm { return true }
        let zone = edgeAssistZone(width: width)
        let nearFarEdge = side == .left ? fingerX >= width - zone : fingerX <= zone
        return nearFarEdge && d > confirm * edgeAssistFraction(velocity: velocity, width: width)
    }

    /// The row's target offset along the opening direction while the finger is down: the resisted
    /// distance, plus the armed advance `(armed - confirm)` while armed.
    static func dragTarget(distance d: CGFloat, armed: Bool, width: CGFloat) -> CGFloat {
        let confirm = confirmDistance(width: width)
        let r = resisted(d, confirm: confirm)
        return armed ? r + (armedDistance(width: width) - confirm) : r
    }

    /// The release rule. `distance` and `velocity` are along the opening direction.
    static func release(distance: CGFloat, velocity: CGFloat, armed: Bool) -> NewsSwipeRelease {
        if armed { return .perform }
        if abs(velocity) > flingVelocity { return velocity > 0 ? .open : .close }
        return distance > openDistance / 2 ? .open : .close
    }

    /// Velocity handed to the settle spring: `clamp(v / remaining, 0 ... 100) * remaining`, where
    /// `remaining` is the signed distance still to travel. Zero when nothing is left or the finger
    /// moved away from the target.
    static func transferredVelocity(_ v: CGFloat, remaining: CGFloat) -> CGFloat {
        guard abs(remaining) > 0.001 else { return 0 }
        return min(100, max(0, v / remaining)) * remaining
    }

    /// Button scale / alpha progress for a reveal distance: 0 at the edge inset, 1 at open.
    static func buttonProgress(_ d: CGFloat) -> CGFloat {
        min(1, max(0, (d - edgeInset) / (openDistance - edgeInset)))
    }

    /// 11.3: the button's width as it widens: 50 at rest, the whole revealed gap less the edge inset
    /// on both sides when `progress` is 1 (never under 50; overshoot past 1 is clamped).
    static func widenedWidth(reveal: CGFloat, progress: CGFloat) -> CGFloat {
        let full = max(buttonWidth, reveal - 2 * edgeInset)
        return buttonWidth + (full - buttonWidth) * min(1, max(0, progress))
    }

    /// The grey surface's corner: `min(26, h / 2) * progress`.
    static func surfaceCorner(height: CGFloat, progress: CGFloat) -> CGFloat {
        min(26, height / 2) * min(1, max(0, progress))
    }

    /// Whether the pan may begin: 25 pt of movement with |dx| > |dy|. Returns nil while undecided,
    /// false when it must fail (vertical first).
    static func startDecision(dx: CGFloat, dy: CGFloat) -> Bool? {
        let moved = (dx * dx + dy * dy).squareRoot()
        // Vertical movement wins early so the list scroll is never held back for long.
        if abs(dy) > 10, abs(dy) >= abs(dx) { return false }
        guard moved >= startSlop else { return nil }
        return abs(dx) > abs(dy)
    }
}

/// An analytic damped spring (response / damping fraction, the way SwiftUI names them: stiffness
/// `(2 pi / response)^2`, damping `2 * zeta * (2 pi / response)`). Advanced in closed form each frame
/// from its current value and velocity, so a regrab mid-settle carries on from what is on screen.
struct NewsSwipeSpring: Equatable {
    var value: CGFloat
    var velocity: CGFloat = 0
    var target: CGFloat
    var response: CGFloat
    var damping: CGFloat

    init(value: CGFloat = 0, target: CGFloat = 0, response: CGFloat, damping: CGFloat) {
        self.value = value
        self.target = target
        self.response = response
        self.damping = damping
    }

    var isSettled: Bool { abs(value - target) < 0.01 && abs(velocity) < 0.05 }

    mutating func snap(to t: CGFloat) {
        target = t
        value = t
        velocity = 0
    }

    mutating func step(_ dt: CGFloat) {
        guard dt > 0, response > 0 else { value = target; velocity = 0; return }
        let w = 2 * CGFloat.pi / response
        let z = damping
        let x0 = value - target
        let v0 = velocity
        let x: CGFloat
        let v: CGFloat
        if z >= 1 {
            // Critically damped (over-damped values are treated as critical).
            let c1 = x0
            let c2 = v0 + w * x0
            let e = exp(-w * dt)
            x = (c1 + c2 * dt) * e
            v = (c2 - w * (c1 + c2 * dt)) * e
        } else {
            let wd = w * (1 - z * z).squareRoot()
            let c1 = x0
            let c2 = (v0 + z * w * x0) / wd
            let e = exp(-z * w * dt)
            let c = cos(wd * dt)
            let s = sin(wd * dt)
            x = e * (c1 * c + c2 * s)
            v = e * ((-z * w) * (c1 * c + c2 * s) + (-c1 * wd * s + c2 * wd * c))
        }
        value = target + x
        velocity = v
        if isSettled { value = target; velocity = 0 }
    }
}
