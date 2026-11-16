import UIKit

/// The space the app has to draw in: the bounds of its window scene, in the current interface
/// orientation.
///
/// ⛔ USE THIS, NOT `UIScreen.main.bounds` (adaptive layout, phase 0, owner 2026-11-16). On an
/// iPhone the two are the same rectangle at every moment, rotation included, so swapping one for the
/// other changes nothing there. They part on an iPad window (Split View, Stage Manager, Slide Over)
/// and on iPhone Duo, where the scene can be the folded or the unfolded display: the screen is the
/// whole panel, the scene is what the app actually owns. Apple's iPhone Duo guidance: "Replace
/// UIScreen.main; instead query the current window's size or use view bounds."
///
/// Prefer a view's own size (GeometryReader, `bounds`) where one is at hand; this is for code that
/// has none (static layout constants, off-screen sizing, presenters).
///
/// Callable from anywhere, as `UIScreen.main.bounds` was (several callers are not main-actor code):
/// on the main thread it reads the scene; off it, it answers exactly what the old line did.
enum AppWindow {
    /// The scene last answered for; dropped by the system when it disconnects. Main thread only.
    nonisolated(unsafe) private static weak var scene: UIWindowScene?

    /// The app's scene: the one in the foreground first, else any. Nil before the first scene
    /// connects (very early launch), when `bounds` falls back to the screen.
    @MainActor static var windowScene: UIWindowScene? {
        if let s = scene, s.activationState == .foregroundActive { return s }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let pick = scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
            ?? scene
            ?? scenes.first
        scene = pick
        return pick
    }

    /// The app's drawing area. Same values as `UIScreen.main.bounds` on iPhone.
    static var bounds: CGRect {
        guard Thread.isMainThread else { return UIScreen.main.bounds }
        return MainActor.assumeIsolated { windowScene?.coordinateSpace.bounds } ?? UIScreen.main.bounds
    }

    static var size: CGSize { bounds.size }
}
