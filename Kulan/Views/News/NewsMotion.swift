import SwiftUI
import UIKit

/// THE NEWS FEED'S MOTION NUMBERS (newsfeed ANIMATIONS.md section 0, read 2026-12-02). One place, so the
/// list (L2) and the page (L3) move the same way. Two rules decide the curve:
///   • "spring" at exactly 0.5 s = the system spring (critically damped, ends at 0.5 s);
///   • "spring" at any OTHER duration is NOT a spring: bezier (0.38, 0.7, 0.125, 1.0) over that time.
/// Shared file from the step 0.5 stub: lanes read it; L2 may add numbers, nobody renames.
@MainActor enum NewsMotion {
    /// The system's Reduce Motion (the app has no own setting).
    static var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    // MARK: Curves

    /// System spring 0.5 s, SwiftUI (native settle 0.383 s stretched to 0.5 s).
    static let systemSpring: Animation = .spring(response: 0.35, dampingFraction: 1.0)
    /// System spring 0.5 s, UIKit: `UIView.animate(withDuration: systemSpringDuration, delay: 0,
    /// options: systemSpringOptions, ...)`.
    static let systemSpringDuration: TimeInterval = 0.5
    static let systemSpringOptions = UIView.AnimationOptions(rawValue: 7 << 16)

    /// The "spring" at any duration other than 0.5 s.
    static func curve(_ duration: Double) -> Animation {
        .timingCurve(0.38, 0.7, 0.125, 1.0, duration: duration)
    }
    static let curvePoint1 = CGPoint(x: 0.38, y: 0.7)
    static let curvePoint2 = CGPoint(x: 0.125, y: 1.0)
    /// UIKit twin of `curve(_:)`.
    static func curveAnimator(_ duration: TimeInterval, _ animations: @escaping () -> Void) -> UIViewPropertyAnimator {
        UIViewPropertyAnimator(duration: duration, controlPoint1: curvePoint1, controlPoint2: curvePoint2,
                               animations: animations)
    }

    /// Named springs, run for their own settling time (never time-scaled).
    static let appear: Animation = .smooth(duration: 0.45)
    static let spread: Animation = .smooth(duration: 0.5)
    static let rows: Animation = .smooth(duration: 0.4)
    static let lens: Animation = .spring(duration: 0.5, bounce: 0.3)

    // MARK: Skeleton and cascade-in (ANIMATIONS 9)

    static let shimmerBandWidth: CGFloat = 220
    static let shimmerAngleDegrees: CGFloat = 18
    static let shimmerPeriod: TimeInterval = 1.5
    /// The band runs from -310 to W + 310, linear, forever.
    static let shimmerOvershoot: CGFloat = 310
    /// Skeleton out when the first content lands: easeOut.
    static let skeletonFadeOut: TimeInterval = 0.1
    /// Row content rises from +12 pt on `appear`; Reduce Motion: fade only.
    static let cascadeRise: CGFloat = 12
    /// Only rows made within this long of the load cascade.
    static let cascadeWindow: TimeInterval = 0.6
    static func cascadeDelay(position: Int) -> TimeInterval { Double(min(position + 2, 8)) * 0.045 }

    // MARK: Pull to refresh (ANIMATIONS 5)

    static let pullThreshold: CGFloat = 76
    static let pullHold: CGFloat = 60
    static let dropDiameter: CGFloat = 44
    static let dropMinDiameter: CGFloat = 10
    /// The drop grows outQuad over this much pull.
    static let dropGrowDistance: CGFloat = 56
    static let minLoading: TimeInterval = 1.2
    /// Retract and hold release: smoothstep.
    static let retract: TimeInterval = 0.3
    static let insertWait: TimeInterval = 0.38
    static let insertFallback: TimeInterval = 0.9
    /// Haptic at the threshold: `.medium`, this intensity.
    static let pullHapticIntensity: CGFloat = 0.9

    // MARK: Pills and scroll to top (ANIMATIONS 4, 6)

    /// The pills show and hide INSTANTLY (every caller in the reference passes immediate), not the
    /// SPEC's 0.2 s fade. Tapping scrolls with `systemSpring`.
    static let pillFade: TimeInterval = 0
}
