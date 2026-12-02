import SwiftUI
import UIKit
import Observation

/// ⛔ THE TAB BAR COMES BACK WITH THE BACK SLIDE (owner 2026-11-12, screen recording: after leaving a
/// chat the chat list slid in with no tab bar, then the bar popped in about 0.4 s later and pushed
/// the "Things you can do" card up). Reported again 2026-12-02 off a Back swipe: still late, and it
/// arrived with the glass "pop" (scale + fade) instead of sliding in with the list.
///
/// WHY IT WAS STILL LATE. Two things held the bar down for the whole pop:
/// 1. The chat list asks for `.hidden` while its path is not empty (`ChatsView`, MainShell). During
///    a Back swipe the path only empties once the swipe has finished, so as the list appeared it
///    hid the bar again, right after this watcher had shown it. SwiftUI then showed it on its own
///    once the path emptied, with its show animation: the late "pop".
/// 2. Showing the bar with `setTabBarHidden` inside the transition animates the floating glass bar
///    in place (it materialises), which is not what a native pop does.
///
/// THE NATIVE WAY, which this now uses: the chat page carries `hidesBottomBarWhenPushed`. UIKit's
/// navigation controller then moves the tab bar WITH the list during the pop, tracking the finger
/// on a swipe and staying hidden if the swipe is cancelled, exactly as system apps do. All this
/// watcher still does is take away SwiftUI's own hidden state as the pop to the root starts (so it
/// cannot hold the bar down), tell the chat list a pop is under way (`TabBarPop`), and put the
/// hidden state back if a swipe is cancelled. The push is unchanged: the page's
/// `.toolbar(.hidden, for: .tabBar)` still hides the bar as the chat comes in.
///
/// `active: false` in the right-hand pane of the wide two-pane layout, where the tab bar stays.
struct TabBarReturnsWithPop: UIViewControllerRepresentable {
    var active: Bool = true

    func makeUIViewController(context: Context) -> Watcher {
        let w = Watcher()
        w.active = active
        return w
    }

    func updateUIViewController(_ vc: Watcher, context: Context) {
        vc.active = active
        vc.markPage()
    }

    final class Watcher: UIViewController {
        var active = true
        /// The page we flagged, so we only ever clear a flag we set ourselves.
        private weak var flagged: UIViewController?

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
            view.backgroundColor = .clear
        }

        /// The page this sits in: the controller directly inside the navigation controller (or, before
        /// the page has been pushed, the outermost controller it has so far).
        private static func page(from start: UIViewController) -> UIViewController {
            var page = start
            while let up = page.parent, !(up is UINavigationController) { page = up }
            return page
        }

        /// Flags the page as early as we can (before the push if SwiftUI builds us before pushing) and
        /// keeps the flag honest: never on a stack's root, never when inactive.
        func markPage(from start: UIViewController? = nil) {
            let page = Self.page(from: start ?? self)
            let nav = page.parent as? UINavigationController
            let isRoot = nav?.viewControllers.first === page
            if active && !isRoot {
                if !page.hidesBottomBarWhenPushed {
                    page.hidesBottomBarWhenPushed = true
                    flagged = page
                }
            } else if let f = flagged, f === page {
                f.hidesBottomBarWhenPushed = false
                flagged = nil
            }
        }

        override func willMove(toParent parent: UIViewController?) {
            super.willMove(toParent: parent)
            if let parent { markPage(from: parent) }
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent != nil { markPage() }
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            markPage()
            // A page is being pushed again: whatever pop came before is long over.
            if Self.page(from: self).isMovingToParent, TabBarPop.shared.toRoot { TabBarPop.shared.toRoot = false }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            guard active else { return }
            let page = Self.page(from: self)
            guard let nav = page.navigationController, page.isMovingFromParent,
                  let tabs = page.tabBarController,
                  let coordinator = page.transitionCoordinator,
                  let root = nav.viewControllers.first,
                  coordinator.viewController(forKey: .to) === root else { return }
            // The list keeps its tabs away while its search is open: leave the bar where it is.
            if root.navigationItem.searchController?.isActive == true { return }

            let wasHidden = tabs.isTabBarHidden
            TabBarPop.shared.toRoot = true
            // No animation of our own: the navigation controller slides the bar in with the list
            // (hidesBottomBarWhenPushed). This only clears SwiftUI's hidden state, which would
            // otherwise keep it down until the pop is over. Done again as the transition starts, in
            // case the list re-applied its old value while appearing.
            let release = { UIView.performWithoutAnimation { tabs.setTabBarHidden(false, animated: false) } }
            if wasHidden { release() }
            coordinator.animate(alongsideTransition: { _ in
                if wasHidden && tabs.isTabBarHidden { release() }
            }, completion: { ctx in
                if ctx.isCancelled {
                    // Swipe cancelled: the chat stays, so does the hidden bar.
                    TabBarPop.shared.toRoot = false
                    if wasHidden {
                        UIView.performWithoutAnimation { tabs.setTabBarHidden(true, animated: false) }
                    }
                } else {
                    // The list's path empties as the pop finishes (SwiftUI's didShow); let that land
                    // first so the list never sees "still pushed" with the flag already down.
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        if TabBarPop.shared.toRoot { TabBarPop.shared.toRoot = false }
                    }
                }
            })
        }
    }
}

/// True from the moment a page starts popping back to its stack's root until that pop has finished.
/// `ChatsView` reads it so its "hidden while something is pushed" rule does not hold the tab bar down
/// during a Back swipe, when the path has not emptied yet (see `TabBarReturnsWithPop`).
@MainActor @Observable
final class TabBarPop {
    static let shared = TabBarPop()
    var toRoot = false
    private init() {}
}
