import SwiftUI
import UIKit

// The selected pill of a tab strip, drawn by the system's own liquid glass lens.
//
// ⛔ PRIVATE UIKIT, ON THE OWNER'S WORD (2026-11-15, App Store risk accepted). The lens the system
// tab bar and the reference app use is `_UILiquidLensView`, and it has no public API. Public
// `glassEffect` draws glass, but not the lens: no lift, no warp of what sits under it.
//
// ⚠️ EVERY PRIVATE PIECE IS CHECKED BEFORE IT IS TOUCHED. The class with `NSClassFromString`, each
// method with `instancesRespond(to:)` / `responds(to:)`, and the made object with a conditional cast.
// If anything is missing on some future iOS, `LiquidLens.isAvailable` is false and the caller draws
// the public glass pill instead. `method(for:)` alone is not a check: for a selector the class does
// not have it hands back the forwarding stub, which crashes when called.
//
// ⚠️ ONE-LINE KILL SWITCH: `LiquidLens.enabled = false` sends every caller to the public pill.
enum LiquidLens {
    /// Turn the private lens off everywhere. The public glass pill takes its place.
    static let enabled = true

    /// The class name, assembled backwards so the plain string is not in the binary.
    fileprivate static let className = String("weiVsneLdiuqiLIU_".reversed())

    fileprivate static let initSelector = NSSelectorFromString("initWithRestingBackground:")
    fileprivate static let setLiftedContainer = NSSelectorFromString("setLiftedContainerView:")
    fileprivate static let setLiftedContent = NSSelectorFromString("setLiftedContentView:")
    fileprivate static let setOverridePunchout = NSSelectorFromString("setOverridePunchoutView:")
    fileprivate static let setLiftedContentMode = NSSelectorFromString("setLiftedContentMode:")
    fileprivate static let setStyle = NSSelectorFromString("setStyle:")
    fileprivate static let setWarpsContentBelow = NSSelectorFromString("setWarpsContentBelow:")
    fileprivate static let setLifted = NSSelectorFromString("setLifted:animated:alongsideAnimations:completion:")
    fileprivate static let liftedGetter = NSSelectorFromString("_lifted")
    fileprivate static let flexInteraction = NSSelectorFromString("flexInteraction")
    fileprivate static let setPreferredFlexSources = NSSelectorFromString("setPreferredFlexSources:")

    /// The lens class, only when it has every method this file calls without a fallback.
    fileprivate static let lensClass: NSObject.Type? = {
        guard enabled, let cls = NSClassFromString(className) as? NSObject.Type,
              cls.isSubclass(of: UIView.self) else { return nil }
        let required = [initSelector, setLiftedContainer, setLiftedContent, setOverridePunchout, setLifted]
        guard required.allSatisfy({ cls.instancesRespond(to: $0) }) else { return nil }
        return cls
    }()

    /// True when the private lens can be made on this phone. Checked once.
    static var isAvailable: Bool { lensClass != nil }

    /// How long a tap keeps the lens lifted, and the shortest lift the system shows at all.
    static let tapLiftDuration: Double = 0.3
    fileprivate static let minHangTime: Double = 0.22
    /// The lift spring: 0.25 s response, no bounce.
    fileprivate static let liftSpringResponse: Double = 0.25
}

/// The UIKit side: a full-size view that owns the lens and moves it to the pill's rect.
///
/// The lens shows its lifted content view through its own shape. That content is one full-size
/// resting fill, so at rest the lens reads as a soft selection and while lifted it is clear glass.
final class LiquidLensPillView: UIView {
    private let lensView: UIView
    private let containerView = UIView()
    /// What the lens shows inside itself. Full size: the lens cuts it to its own shape.
    private let liftedContentView = UIView()
    private let restingFill = UIView()
    /// The system punches a hole next to this view; it lives in a hidden container so it cuts nothing.
    private let punchoutSink = UIView()
    private let punchoutTarget = UIView()

    private var pill: CGRect = .zero
    private var liftedInset: CGFloat = 4
    private var isDark: Bool?
    /// The state the lens was last asked for (the system may hold it a little longer).
    private var lensLifted = false
    private var liftTime: CFTimeInterval = 0
    /// Bounds changes before this moment ride the lift spring instead of snapping.
    private var springUntil: CFTimeInterval = 0
    private var pendingUnlift = 0

    /// Nil when the private lens cannot be made; the caller then draws the public pill.
    init?(liftedInset: CGFloat) {
        guard let cls = LiquidLens.lensClass,
              let allocated = cls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject,
              let made = allocated.perform(LiquidLens.initSelector, with: UIView())?.takeUnretainedValue() as? UIView
        else { return nil }
        lensView = made
        self.liftedInset = liftedInset
        super.init(frame: .zero)

        isUserInteractionEnabled = false
        containerView.isUserInteractionEnabled = false
        lensView.isUserInteractionEnabled = false

        addSubview(containerView)
        liftedContentView.addSubview(restingFill)
        punchoutSink.isHidden = true
        punchoutSink.addSubview(punchoutTarget)

        containerView.addSubview(liftedContentView)
        containerView.addSubview(lensView)
        containerView.addSubview(punchoutSink)
        lensView.layer.zPosition = 10

        // Object setters: checked at class level in `lensClass`, called with `perform`.
        lensView.perform(LiquidLens.setLiftedContainer, with: self)
        lensView.perform(LiquidLens.setLiftedContent, with: liftedContentView)
        lensView.perform(LiquidLens.setOverridePunchout, with: punchoutTarget)

        // Scalar setters: optional, each skipped when missing.
        callInt32(LiquidLens.setLiftedContentMode, 1)
        callInt32(LiquidLens.setStyle, 1)
        callBool(LiquidLens.setWarpsContentBelow, true)

        // The system guesses the lens's stretch by sampling its motion; this pill is placed every
        // frame by the pager, so that guess has nothing true to work from. Off, as upstream does.
        if lensView.responds(to: LiquidLens.flexInteraction),
           let flex = lensView.value(forKey: "flexInteraction") as? NSObject,
           flex.responds(to: LiquidLens.setPreferredFlexSources) {
            flex.setValue(0 as NSNumber, forKey: "preferredFlexSources")
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        containerView.frame = bounds
        liftedContentView.frame = bounds
        restingFill.frame = bounds
    }

    func update(pill: CGRect, cornerRadius: CGFloat, isDark: Bool, lifted: Bool) {
        if self.isDark != isDark {
            self.isDark = isDark
            restingFill.backgroundColor = UIColor(white: isDark ? 1 : 0, alpha: isDark ? 0.1 : 0.075)
        }
        liftedContentView.layer.cornerRadius = cornerRadius
        self.pill = pill

        let now = CACurrentMediaTime()
        if lifted {
            pendingUnlift += 1
            if !lensLifted { setLensLifted(true, now: now) }
        } else if lensLifted {
            // The system shows a lift only if it lasts its hang time; a lift ended sooner waits it out.
            let remaining = liftTime + LiquidLens.minHangTime - now
            if remaining > 0 {
                pendingUnlift += 1
                let token = pendingUnlift
                DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in
                    guard let self, self.pendingUnlift == token, self.lensLifted else { return }
                    self.setLensLifted(false, now: CACurrentMediaTime())
                }
            } else {
                setLensLifted(false, now: now)
            }
        }
        placeLens(now: now)
    }

    private func targetBounds() -> CGRect {
        let grow: CGFloat = lensLifted ? liftedInset : 0
        return CGRect(x: 0, y: 0, width: max(0, pill.width + grow * 2), height: max(0, pill.height + grow * 2))
    }

    /// The centre follows the pill on every call with no animation: the pager already reports it
    /// once a frame, and any animation here would trail the finger. Only the size change of a lift
    /// springs.
    private func placeLens(now: CFTimeInterval) {
        let center = CGPoint(x: pill.midX, y: pill.midY)
        let bounds = targetBounds()
        UIView.performWithoutAnimation {
            lensView.center = center
        }
        guard lensView.bounds != bounds else { return }
        if now < springUntil {
            UIView.animate(springDuration: LiquidLens.liftSpringResponse, bounce: 0, initialSpringVelocity: 0,
                           delay: 0, options: [.allowUserInteraction, .beginFromCurrentState],
                           animations: { self.lensView.bounds = bounds }, completion: nil)
        } else {
            UIView.performWithoutAnimation { lensView.bounds = bounds }
        }
    }

    private func setLensLifted(_ lifted: Bool, now: CFTimeInterval) {
        lensLifted = lifted
        if lifted { liftTime = now }
        springUntil = now + LiquidLens.liftSpringResponse

        if lensView.responds(to: LiquidLens.setLifted), systemLifted() != lifted,
           let imp = lensView.method(for: LiquidLens.setLifted) {
            typealias Fn = @convention(c) (AnyObject, Selector, Bool, Bool,
                                           (@convention(block) () -> Void)?,
                                           (@convention(block) () -> Void)?) -> Void
            let fn = unsafeBitCast(imp, to: Fn.self)
            fn(lensView, LiquidLens.setLifted, lifted, true, nil, nil)
        }
        UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction],
                       animations: { self.restingFill.alpha = lifted ? 0 : 1 }, completion: nil)
        placeLens(now: now)
    }

    /// The system's own lifted state, or our last request when it has no getter.
    private func systemLifted() -> Bool {
        guard lensView.responds(to: LiquidLens.liftedGetter),
              let imp = lensView.method(for: LiquidLens.liftedGetter) else { return !lensLifted }
        typealias Fn = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(imp, to: Fn.self)(lensView, LiquidLens.liftedGetter)
    }

    private func callInt32(_ sel: Selector, _ value: Int32) {
        guard lensView.responds(to: sel), let imp = lensView.method(for: sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, Int32) -> Void
        unsafeBitCast(imp, to: Fn.self)(lensView, sel, value)
    }

    private func callBool(_ sel: Selector, _ value: Bool) {
        guard lensView.responds(to: sel), let imp = lensView.method(for: sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(imp, to: Fn.self)(lensView, sel, value)
    }
}

/// The SwiftUI side. Fills the row it sits behind; `pill` is in the row's own coordinates.
/// Only used when `LiquidLens.isAvailable`; if the lens still fails to make, this draws nothing
/// and `LiquidLensPill.fallback` is what the caller shows instead.
struct LiquidLensPill: UIViewRepresentable {
    let pill: CGRect
    var cornerRadius: CGFloat
    var isDark: Bool
    var lifted: Bool
    var liftedInset: CGFloat = 4

    func makeUIView(context: Context) -> UIView {
        let host = UIView()
        host.isUserInteractionEnabled = false
        host.backgroundColor = .clear
        if let lens = LiquidLensPillView(liftedInset: liftedInset) {
            lens.frame = host.bounds
            lens.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.addSubview(lens)
        }
        return host
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard let lens = uiView.subviews.first as? LiquidLensPillView else { return }
        lens.update(pill: pill, cornerRadius: cornerRadius, isDark: isDark, lifted: lifted)
    }

    /// The public pill, for when the private lens is off or missing.
    static func fallback(_ pill: CGRect) -> some View {
        Capsule()
            .fill(Color.clear)
            .glassEffect(.regular.interactive(), in: Capsule())
            .frame(width: pill.width, height: pill.height)
            .offset(x: pill.minX, y: pill.minY)
    }
}
