import SwiftUI
import UIKit

/// ⛔ WHAT THE PHONE IS SET TO, asked of the phone and not of the environment — the same answer
/// `MediaGalleryView.pageScheme` gives, shared. A pushed page's `colorScheme` can be a parent's
/// override, and a navigation bar keeps whatever scheme it was last handed, so a page that
/// declares nothing can come up with somebody else's dark bar: owner, 2026-09-28, light mode, the
/// Chat Key, Message Requests and Archive pages from the chat list's filter menu, each with a
/// white title and white chevron on pale glass.
///
/// The app's own setting answers first (Light, Dark); System defers to the window's trait, which
/// no SwiftUI subtree override reaches.
enum PhoneScheme {
    static var current: ColorScheme {
        let raw = UserDefaults.standard.string(forKey: "appearance") ?? AppAppearance.system.rawValue
        if let fixed = AppAppearance(rawValue: raw)?.colorScheme { return fixed }
        return windowStyle() == .dark ? .dark : .light
    }

    /// ⛔ ANY SCENE, NOT ONLY THE ACTIVE ONE (owner 2026-11-21, Activity page: after a Dark/Light
    /// switch the back and ⋯ buttons stayed light glass on the black page and the title went dark
    /// on black). The switch is made in Control Centre (the app is `.foregroundInactive` then) or in
    /// Settings (the app is in the background), so the trait change reached the page while no scene
    /// was `.foregroundActive`; the old read found nothing and answered light, and the bar kept it.
    /// The same fall-through `MediaGalleryView.phoneStyleNow` has used since 2026-10-07.
    static func windowStyle() -> UIUserInterfaceStyle {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
            ?? scenes.first
        if let style = scene?.keyWindow?.traitCollection.userInterfaceStyle, style != .unspecified { return style }
        if let style = scene?.windows.first?.traitCollection.userInterfaceStyle, style != .unspecified { return style }
        return scene?.traitCollection.userInterfaceStyle ?? .light
    }
}

private struct BarFollowsPhone: ViewModifier {
    // Read so a change of the in-app setting redraws the page and re-asks `PhoneScheme`.
    @AppStorage("appearance") private var appearanceRaw = AppAppearance.system.rawValue
    @Environment(\.colorScheme) private var inherited
    /// Bumped each time the app comes back to the front, the moment after any switch made in
    /// Control Centre or Settings: the bar is asked again even if no environment value moved.
    @State private var activeTick = 0

    func body(content: Content) -> some View {
        let _ = appearanceRaw
        let _ = inherited
        let _ = activeTick
        content.toolbarColorScheme(PhoneScheme.current, for: .navigationBar)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                activeTick &+= 1
            }
    }
}

extension View {
    /// This page's navigation bar in the phone's own appearance (see `PhoneScheme`).
    func barFollowsPhone() -> some View { modifier(BarFollowsPhone()) }
}

/// ⛔ THE NAVIGATION BAR'S SEARCH FIELD OWNS ITS GREY (owner, 2026-10-11, reported on Stories,
/// Chats and Calls: "the search bar's grey disappears during the back swipe and comes back when the
/// page finishes").
///
/// The field's fill is a separate background view the system draws BEHIND the text field, and on
/// an interactive pop the system takes that view away for the length of the transition: the icon
/// and the placeholder stay, the grey goes. Declaring the bar's colour scheme (the 2026-09-29 fix,
/// which holds on Chats) did not stop it on Stories, so the fill is no longer the system's to drop.
///
/// `borderStyle = .none` stands the system background down and the field draws its own: the SAME
/// colour (`tertiarySystemFill`, measured off his light-mode screenshot at 238 on white, which is
/// exactly that fill) as a capsule with the system's continuous corner. Done once per field; the
/// corner follows the field's height as the bar folds it.
///
/// ⛔ THE GREY IS A LAYER OF OURS, NOT THE FIELD'S `backgroundColor` (owner, 2026-10-11, Chats:
/// "the search bar completely losing its grey", the field drawn black on black). The first version
/// set `backgroundColor` once per field and never looked again. The search bar rewrites its field's
/// background on its own updates, and once it had, nothing ever put the grey back. A sublayer at
/// the bottom of the field is ours alone: the bar has no reason to touch it, and it is re-sized,
/// re-coloured and re-checked on every bounds change and every light/dark change.
/// Same colour as before: `tertiarySystemFill`, the system search field's own grey, which is also
/// what the reference app's chat list shows, since it keeps the system field.
@MainActor
enum SearchFieldFill {
    private static var key = 0

    private final class Owned {
        let fill = CALayer()
        var watch: NSKeyValueObservation?
        var traits: Any?
        /// The bar is animating its search closed: the system background stays until it settles.
        var closing = false
    }

    static func own(_ field: UISearchTextField) {
        if let owned = objc_getAssociatedObject(field, &key) as? Owned {
            apply(owned, to: field)   // asked again on every appearance: cheap, and heals anything
            return
        }
        let owned = Owned()
        owned.fill.cornerCurve = .continuous
        owned.fill.zPosition = -1
        field.layer.insertSublayer(owned.fill, at: 0)
        // KVO calls back on the thread that changed the bounds, which for a view's layer is main.
        owned.watch = field.layer.observe(\.bounds, options: [.new]) { [weak field, weak owned] _, _ in
            MainActor.assumeIsolated {
                guard let field, let owned else { return }
                apply(owned, to: field)
            }
        }
        if #available(iOS 17.0, *) {
            owned.traits = field.registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
                [weak owned] (f: UISearchTextField, _: UITraitCollection) in
                if let owned { apply(owned, to: f) }
            }
        }
        // Editing begins and ends: the glass and the grey trade places (see `apply`).
        field.addAction(UIAction { [weak field, weak owned] _ in
            guard let field, let owned else { return }
            apply(owned, to: field)
        }, for: [.editingDidBegin])
        // ⛔ NOT MID-CLOSE (owner 2026-12-08, News: "I tap the search bar, then X, the keyboard goes
        // and the X button's pill stays on the search bar"). Standing the system background down
        // while the bar is still animating its X away left that X's glass behind. The grey comes back
        // once the bar has settled.
        field.addAction(UIAction { [weak field, weak owned] _ in
            owned?.closing = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let field, let owned else { return }
                owned.closing = false
                apply(owned, to: field)
            }
        }, for: [.editingDidEnd])
        objc_setAssociatedObject(field, &key, owned, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        apply(owned, to: field)
    }

    private static func apply(_ owned: Owned, to field: UISearchTextField) {
        // ⛔ WHILE SEARCHING, THE SYSTEM'S GLASS (owner, 2026-10-12, Stories, Calls and Chats: "when I
        // tap search the liquid glass is missing, make it like the reference app"). The system
        // background this stands down is, on iOS 26, the field's Liquid Glass. Our grey is only
        // needed at REST, where the back swipe used to drop the system one; a field being typed in
        // is never on a page being swiped away. So the system background comes back for the edit
        // and our grey steps aside, and both go back the moment editing ends.
        let searching = field.isEditing || owned.closing
        if searching {
            if field.borderStyle != .roundedRect { field.borderStyle = .roundedRect }
        } else {
            // The system's own background stays stood down at rest, or its pop-time removal comes back.
            if field.borderStyle != .none { field.borderStyle = .none }
        }
        if field.backgroundColor != nil { field.backgroundColor = nil }
        CATransaction.begin()
        CATransaction.setDisableActions(true)   // no implicit fade when the bar folds the field
        owned.fill.isHidden = searching
        owned.fill.frame = field.layer.bounds
        owned.fill.cornerRadius = field.layer.bounds.height / 2
        owned.fill.backgroundColor = UIColor.tertiarySystemFill
            .resolvedColor(with: field.traitCollection).cgColor
        if owned.fill.superlayer !== field.layer { field.layer.insertSublayer(owned.fill, at: 0) }
        CATransaction.commit()
    }

    /// The search controller SwiftUI's `.searchable` installed, found from any view controller
    /// inside the page.
    static func own(from vc: UIViewController) {
        var page: UIViewController? = vc
        while let p = page {
            if let bar = p.navigationItem.searchController?.searchBar {
                own(bar.searchTextField)
                return
            }
            if p is UINavigationController { break }
            page = p.parent
        }
        if let top = vc.navigationController?.viewControllers.first,
           let bar = top.navigationItem.searchController?.searchBar {
            own(bar.searchTextField)
        }
    }
}

/// Put this in a page that uses `.searchable`; it finds that page's field and hands it to
/// `SearchFieldFill`. Asked again on every appearance, which costs nothing once a field is owned.
private struct SearchFieldFillHook: UIViewControllerRepresentable {
    final class VC: UIViewController {
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            SearchFieldFill.own(from: self)
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            SearchFieldFill.own(from: self)
        }
    }
    func makeUIViewController(context: Context) -> VC {
        let vc = VC()
        vc.view.isUserInteractionEnabled = false
        vc.view.backgroundColor = .clear
        return vc
    }
    func updateUIViewController(_ vc: VC, context: Context) {}
}

extension View {
    /// This page's navigation-bar search field draws its own grey. See `SearchFieldFill`.
    func searchFieldOwnsFill() -> some View {
        background(SearchFieldFillHook().frame(width: 0, height: 0).allowsHitTesting(false))
    }
}
