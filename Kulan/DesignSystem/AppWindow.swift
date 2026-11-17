import UIKit
import os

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
/// on the main thread it reads the scene; off it, it answers the last value the main thread read
/// (the screen only before the first main-thread read).
enum AppWindow {
    /// The scene last answered for; dropped by the system when it disconnects. Main thread only.
    nonisolated(unsafe) private static weak var scene: UIWindowScene?

    /// The last bounds read on the main thread, for callers on other threads.
    private static let lastBounds = OSAllocatedUnfairLock<CGRect?>(initialState: nil)

    /// The app's scene: the foreground-active one holding the key window first (on an iPad with two
    /// windows of the app, the one the user is in), then any foreground one, else any. Nil before the
    /// first scene connects (very early launch), when `bounds` falls back to the screen.
    @MainActor static var windowScene: UIWindowScene? {
        if let s = scene, s.activationState == .foregroundActive, s.keyWindow?.isKeyWindow == true { return s }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.filter { $0.activationState == .foregroundActive }
        let pick = active.first { $0.keyWindow?.isKeyWindow == true }
            ?? active.first
            ?? scenes.first { $0.activationState == .foregroundInactive }
            ?? scene
            ?? scenes.first
        scene = pick
        return pick
    }

    /// The key window of the scene above: the window to present from or measure against. Use this
    /// instead of `connectedScenes.compactMap { $0.keyWindow }.first`, which can pick a background
    /// window on an iPad running two windows of the app.
    @MainActor static var keyWindow: UIWindow? {
        if let w = windowScene?.keyWindow { return w }
        return UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
    }

    /// The root view controller of `keyWindow`.
    @MainActor static var rootViewController: UIViewController? { keyWindow?.rootViewController }

    /// The app's drawing area. Same values as `UIScreen.main.bounds` on iPhone.
    static var bounds: CGRect {
        guard Thread.isMainThread else {
            return lastBounds.withLock { $0 } ?? UIScreen.main.bounds
        }
        let b = MainActor.assumeIsolated { windowScene?.coordinateSpace.bounds } ?? UIScreen.main.bounds
        lastBounds.withLock { $0 = b }
        return b
    }

    static var size: CGSize { bounds.size }
}
