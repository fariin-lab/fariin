import UIKit
import Observation

/// The app is portrait. The one exception is the call screen while it shows the other person's
/// shared screen full size: then the phone may turn to landscape, and the moment that ends (their
/// share stops, the call ends, the call is minimized) it comes back to portrait.
///
/// Info.plist lists the landscape orientations so the system CAN rotate; this mask is what the app
/// actually allows at any moment (`AppDelegate.application(_:supportedInterfaceOrientationsFor:)`).
@MainActor
enum OrientationLock {
    static var mask: UIInterfaceOrientationMask = .portrait

    /// The controller that asked for landscape (the call screen's cover, top of its window then).
    /// Landscape is given only while it is still the top controller of the window being asked
    /// about; every other window, and the same window once something else is on top or the cover
    /// is gone, stays portrait (1:1 audit #39, owner, 2026-10-08).
    private static weak var landscapeOwner: UIViewController?
    /// No owner could be found when landscape was turned on: fall back to the app-wide mask.
    private static var ownerUnknown = false
    /// Landscape is allowed, but held back to portrait for a moment (`holdPortrait`): an explicit
    /// "back upright" from the owner screen must win over the phone still being held sideways.
    private(set) static var portraitHeld = false

    /// Portrait now, and portrait only until released, WITHOUT giving up the landscape owner (so the
    /// release needs no new owner lookup, which could pick a passing alert). The video viewer uses it
    /// when Full Screen is turned off while the phone is sideways with rotation unlocked: a bare
    /// portrait request rotated straight back, because the mask still allowed landscape.
    static func holdPortrait(_ on: Bool) {
        guard mask != .portrait else { portraitHeld = false; return }   // nothing to hold back
        guard on != portraitHeld else { return }
        portraitHeld = on
        debugLog("[ScreenShare] orientation \(on ? "held portrait" : "portrait hold released")")
        refreshScenes(requesting: on ? .portrait : mask)
    }

    /// Every controller that may be deciding the orientation re-reads the mask, then each scene is
    /// asked for `wanted` (Apple's order: setNeedsUpdate first, then requestGeometryUpdate).
    private static func refreshScenes(requesting wanted: UIInterfaceOrientationMask) {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            // The root and whatever is presented on top of it (the call screen is a full-screen cover).
            for window in windowScene.windows {
                var vc = window.rootViewController
                while let current = vc {
                    current.setNeedsUpdateOfSupportedInterfaceOrientations()
                    vc = current.presentedViewController
                }
            }
            // On: the system follows the way the phone is held, inside the new mask.
            // Off: back to portrait now, even while the phone is still held sideways.
            windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: wanted)) { error in
                debugLog("[ScreenShare] orientation update refused: \(error.localizedDescription)")
            }
        }
    }

    /// Turn the screen now (the video viewer's Full Screen button, owner 2026-11-28): every
    /// controller re-reads the mask, then each scene is asked for `wanted`.
    static func turn(to wanted: UIInterfaceOrientationMask) {
        refreshScenes(requesting: wanted)
    }

    /// What `application(_:supportedInterfaceOrientationsFor:)` returns for `window`.
    static func mask(for window: UIWindow?) -> UIInterfaceOrientationMask {
        // iPad (adaptive layout, 2026-11-16): every orientation, always. The portrait lock below is
        // the iPhone's; an iPad app must turn with the device and live in any window shape.
        if UIDevice.current.userInterfaceIdiom == .pad { return .all }
        guard mask != .portrait, !portraitHeld else { return portraitHeld ? .portrait : base(for: window) }
        if ownerUnknown { return mask }
        // 1:1 audit check, 2026-10-08: the owner may sit anywhere in the presented chain, so an
        // alert or sheet over the call screen keeps landscape.
        guard let window, let owner = landscapeOwner, chain(in: window).contains(where: { $0 === owner }) else {
            return base(for: window)
        }
        return mask
    }

    // MARK: The iPhone turns sideways (owner 2026-11-16, like the reference app)

    /// ⛔ THE iPHONE TURNS LIKE THE REFERENCE APP — owner 2026-11-16, after reading its source: every
    /// iPhone turns (not upside down), and the two columns come only where iOS calls the window
    /// wide (Plus / Pro Max held sideways, iPad), by the size class, never by a device list. Smaller
    /// iPhones just show the same one column sideways.
    /// The chat list, chats, Settings and their sheets turn. Anything full screen on top (stories,
    /// camera, editors, the call screen, the photo viewer) stays upright, as it was built; the call
    /// and video screens still turn on their own terms (`allowLandscape`). Remote switch
    /// `phoneLandscape` (off = upright everywhere again, as before).
    static var phoneTurns: Bool { RemoteFeatures.offOnly("phoneLandscape", default: true) }

    /// The app's own answer with no screen asking for landscape.
    private static func base(for window: UIWindow?) -> UIInterfaceOrientationMask {
        guard phoneTurns, let window, !uprightOnTop(in: window) else { return .portrait }
        return .allButUpsideDown
    }

    /// Something full screen is on top: a cover, or any presentation that is not a sheet, popover or
    /// alert.
    private static func uprightOnTop(in window: UIWindow) -> Bool {
        chain(in: window).dropFirst().contains { vc in
            if vc is UIAlertController { return false }
            // UIKit's own passing layers (a hold menu's preview, the edit menu): never a reason to
            // turn the app upright under a finger.
            if String(describing: type(of: vc)).hasPrefix("_UI") { return false }
            // The system camera is full screen whatever style it was presented with (`.automatic`
            // resolves to full screen for it), and it is built upright.
            if hasCamera(vc) { return true }
            // Menu-like panels drawn over the whole window (the attach sheet, the story tray) are
            // `.overFullScreen` only so they can draw their own sheet; they turn with the app.
            if vc is TurnsWithApp { return false }
            switch vc.modalPresentationStyle {
            case .pageSheet, .formSheet, .popover, .automatic: return false
            default: return true
            }
        }
    }

    /// `vc` is, or holds as a child (a SwiftUI cover wraps it), the system camera picker.
    private static func hasCamera(_ vc: UIViewController, depth: Int = 0) -> Bool {
        if let picker = vc as? UIImagePickerController { return picker.sourceType == .camera }
        guard depth < 3 else { return false }
        return vc.children.contains { hasCamera($0, depth: depth + 1) }
    }

    /// The remote switch can be turned off while the app is open (ConfigClient applies it live):
    /// ask again then, so a sideways list turns upright at once instead of at the next presentation.
    private static func watchSwitch() {
        withObservationTracking {
            _ = LiveFeatures.shared.config["phoneLandscape"]
            _ = LiveFeatures.shared.values["phoneLandscape"]
        } onChange: {
            Task { @MainActor in
                watchSwitch()   // one-shot tracking: re-arm first
                // A screen that asked for landscape (call, video) keeps its own rule.
                guard mask == .portrait, !portraitHeld else { return }
                refreshScenes(requesting: base(for: currentWindow()))
            }
        }
    }

    /// Every presentation and dismissal asks again (installed once at launch): a full-screen cover
    /// opened while the phone is sideways turns the app upright first, and the list turns back with
    /// the phone once it closes. UIKit does that by itself only for some presentation styles.
    static func installPresentationWatch() {
        guard UIDevice.current.userInterfaceIdiom == .phone, !watchInstalled else { return }
        watchInstalled = true
        watchSwitch()
        swap(#selector(UIViewController.present(_:animated:completion:)),
             #selector(UIViewController.kulan_orientationPresent(_:animated:completion:)))
        swap(#selector(UIViewController.dismiss(animated:completion:)),
             #selector(UIViewController.kulan_orientationDismiss(animated:completion:)))
    }
    private static var watchInstalled = false

    private static func swap(_ a: Selector, _ b: Selector) {
        guard let m1 = class_getInstanceMethod(UIViewController.self, a),
              let m2 = class_getInstanceMethod(UIViewController.self, b) else { return }
        method_exchangeImplementations(m1, m2)
    }

    /// After a presentation change: when the way the app may turn changed, every scene is told, and
    /// one that now must not stay sideways is turned upright.
    static func presentationChanged() {
        guard phoneTurns, UIDevice.current.userInterfaceIdiom == .phone else { return }
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene, let window = ws.keyWindow ?? ws.windows.first else { continue }
            let allowed = mask(for: window)
            for w in ws.windows {
                var vc = w.rootViewController
                while let current = vc {
                    current.setNeedsUpdateOfSupportedInterfaceOrientations()
                    vc = current.presentedViewController
                }
            }
            let now = ws.effectiveGeometry.interfaceOrientation
            let fits: Bool = switch now {
            case .portrait: allowed.contains(.portrait)
            case .landscapeLeft: allowed.contains(.landscapeLeft)
            case .landscapeRight: allowed.contains(.landscapeRight)
            case .portraitUpsideDown: allowed.contains(.portraitUpsideDown)
            default: true
            }
            if !fits {
                ws.requestGeometryUpdate(.iOS(interfaceOrientations: allowed)) { error in
                    debugLog("[Orientation] update refused: \(error.localizedDescription)")
                }
            }
        }
    }

    /// The window's root and everything presented over it, up to the top controller.
    private static func chain(in window: UIWindow) -> [UIViewController] {
        var out: [UIViewController] = []
        var vc = window.rootViewController
        while let current = vc {
            out.append(current)
            guard let next = current.presentedViewController, !next.isBeingDismissed else { break }
            vc = next
        }
        return out
    }

    private static func topController(in window: UIWindow) -> UIViewController? {
        var vc = window.rootViewController
        while let next = vc?.presentedViewController, !next.isBeingDismissed { vc = next }
        return vc
    }

    /// The key window (or the one with something presented), where the call screen is.
    private static func currentWindow() -> UIWindow? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        return windows.first(where: { $0.isKeyWindow })
            ?? windows.first(where: { $0.rootViewController?.presentedViewController != nil })
    }

    /// The top controller of the key window (where the call screen is when it asks).
    private static func currentTopController() -> UIViewController? {
        guard let window = currentWindow() else { return nil }
        return topController(in: window)
    }

    /// Posted when a screen starts or stops owning landscape (the video viewer, a call).
    static let screenOwnerChanged = Notification.Name("fariin.orientationLock.owner")
    /// A screen on top (video viewer, call) owns landscape right now.
    static var screenOwnsLandscape: Bool { mask != .portrait }

    static func allowLandscape(_ on: Bool) {
        let wanted: UIInterfaceOrientationMask = on ? .allButUpsideDown : .portrait
        // 1:1 audit check, 2026-10-08: refresh the owner on every "on", before the early return,
        // so an owner caught as a passing alert is corrected. A live owner still in the chain is
        // kept, so a later call made while an alert is up does not hand landscape to the alert.
        var ownerChanged = false
        if on {
            let window = currentWindow()
            let stillInChain = landscapeOwner.map { owner in
                window.map { chain(in: $0).contains { $0 === owner } } ?? false
            } ?? false
            if !stillInChain {
                let fresh = currentTopController()
                ownerChanged = fresh !== landscapeOwner
                landscapeOwner = fresh
                ownerUnknown = fresh == nil
            }
        }
        // A new owner while already on: the controllers below re-read the mask too.
        guard wanted != mask || ownerChanged else { return }
        if !on {
            landscapeOwner = nil
            ownerUnknown = false
        }
        portraitHeld = false   // a new on/off decision ends any hold
        mask = wanted
        // The app's layout holds still while a screen owns landscape (`MainShell.heldWide`).
        NotificationCenter.default.post(name: screenOwnerChanged, object: nil)
        debugLog("[ScreenShare] orientation \(on ? "landscape allowed" : "portrait only")")
        // Off: back to what the app allows by itself (upright under a cover; the list may stay
        // sideways once the iPhone turns, owner 2026-11-16).
        refreshScenes(requesting: on ? wanted : base(for: currentWindow()))
    }
}

/// A controller presented `.overFullScreen` only to draw its own menu-like panel: it does not turn
/// the app upright the way a real full-screen cover does.
protocol TurnsWithApp: AnyObject {}
extension AttachSheetController: TurnsWithApp {}
extension StoryTrayContainerVC: TurnsWithApp {}

extension UIViewController {
    @objc func kulan_orientationPresent(_ vc: UIViewController, animated: Bool, completion: (() -> Void)?) {
        // Asked once per present: right away when the presentation has started (so a cover turns
        // the app upright before it slides in), else when it finishes (a present UIKit queued
        // behind another transition). Asking at both points sent a second geometry request while
        // the first rotation was still running.
        var asked = false
        // After the swap this calls UIKit's own present.
        kulan_orientationPresent(vc, animated: animated) {
            completion?()
            if !asked { asked = true; OrientationLock.presentationChanged() }
        }
        if !asked, vc.presentingViewController != nil {
            asked = true
            OrientationLock.presentationChanged()
        }
    }

    @objc func kulan_orientationDismiss(animated: Bool, completion: (() -> Void)?) {
        kulan_orientationDismiss(animated: animated) {
            completion?()
            OrientationLock.presentationChanged()
        }
    }
}
