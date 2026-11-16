import UIKit

/// The app's drawing area: its window scene's bounds. The package's copy of the app's `AppWindow`
/// (a package cannot see the app's code). Same values as `UIScreen.main.bounds` on iPhone; the real
/// window on an iPad window or iPhone Duo (adaptive layout, phase 0, 2026-11-16).
@MainActor
enum StoryWindowSize {
    static var bounds: CGRect {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
            ?? scenes.first
        return scene?.coordinateSpace.bounds ?? UIScreen.main.bounds
    }
}
