import UIKit

/// The app's drawing area: its window scene's bounds. The package's copy of the app's `AppWindow`
/// (a package cannot see the app's code). Same values as `UIScreen.main.bounds` on iPhone; the real
/// window on an iPad window or iPhone Duo (adaptive layout, phase 0, 2026-11-16).
/// Callable from anywhere, as the old line was; off the main thread it answers what the old line did.
enum StoryWindowSize {
    static var bounds: CGRect {
        guard Thread.isMainThread else { return UIScreen.main.bounds }
        let sceneBounds: CGRect? = MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let scene = scenes.first { $0.activationState == .foregroundActive }
                ?? scenes.first { $0.activationState == .foregroundInactive }
                ?? scenes.first
            return scene?.coordinateSpace.bounds
        }
        return sceneBounds ?? UIScreen.main.bounds
    }

    /// How far a keyboard whose end frame is `end` (screen space) covers the bottom of the app's key
    /// window, less that window's own home-indicator inset (audit 2026-11-26, A57). 0 for a floating,
    /// split or undocked keyboard, which covers nothing at the bottom; never negative. The package's
    /// copy of the app's `AppWindow.keyboardOverlap`: same docked test, same screen-to-window
    /// conversion. On an iPhone it is the keyboard's height less the inset, as before.
    static func keyboardLift(_ end: CGRect) -> CGFloat {
        guard Thread.isMainThread else { return 0 }
        return MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let scene = scenes.first { $0.activationState == .foregroundActive && $0.keyWindow != nil }
                ?? scenes.first { $0.activationState == .foregroundActive }
                ?? scenes.first
            guard end.width > 0, end.height > 0,
                  let window = scene?.keyWindow ?? scene?.windows.first,
                  end.maxY >= window.screen.bounds.maxY - 1 else { return 0 }
            let local = window.convert(end, from: window.screen.coordinateSpace)
            return max(0, window.bounds.maxY - local.minY - window.safeAreaInsets.bottom)
        }
    }
}
