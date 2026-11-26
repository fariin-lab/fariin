import SwiftUI
import UIKit

// ⛔ THE WHOLE `navigationItem` IS UIKIT-MANAGED, THE WAY THE REFERENCE APP MANAGES ITS — owner,
// 2026-08-25: "anything [it] manages with UIKit, my app should also manage with UIKit. I don't want
// a mixed SwiftUI/UIKit implementation for the header."
//
// Their `ConversationViewController` sets, from UIKit, on its own `navigationItem`:
//   · `titleView`             = the header view                     (`createHeaderViews`)
//   · `rightBarButtonItems`   = [audio, video] as `UIBarButtonItem(image:primaryAction:)`,
//                               each `isEnabled = currentCall == nil` (`updateBarButtonItems`)
//   · `leftBarButtonItem`     = nil normally; "Delete All" (plain) in selection mode
//   · `rightBarButtonItems`   = [system Cancel] in selection mode
//   · `hidesBackButton`       = false normally, true in selection mode
//   · `titleView`             = nil in selection mode (`uiModeDidChange`)
// This bridge does exactly that list, and nothing else.
//
// What was SwiftUI until today, and is gone: the call items as `ToolbarItem`s, the selection bar
// as `ToolbarItem`s with a `.principal` title, `.navigationBarBackButtonHidden`, and the whole
// suspend/resume dance that handed the title area back and forth between the two owners. There is
// one owner now.
//
// ⚠️ WHY A BRIDGE AT ALL. Their header is set from a `UIViewController` that owns its
// `navigationItem`. A SwiftUI screen has no such handle, so a hidden marker view is planted to find
// the owning controller. And because SwiftUI's `NavigationStack` re-manages the same navigationItem
// on its own update cycles, everything set here is observed and re-asserted when SwiftUI clears it,
// ASYNC and COALESCED. The synchronous version of that re-assert once ping-ponged with SwiftUI's
// redisplay, burned 10s of CPU in nav-bar layout and tripped the 0x8BADF00D watchdog (a device
// crash). One deferred re-assert per runloop tick is the rule for every property below.
struct ChatNavigationItem: UIViewRepresentable {
    var model: ChatHeaderModel
    var bar: Bar
    var onTap: () -> Void
    var onTapAvatar: (() -> Void)? = nil
    /// Pull the header down to close the sheet this chat sits in (`ChatHeaderView.onPullDown`).
    var onPullDown: ((Bool) -> Void)? = nil
    /// The right-hand pane of the two-pane layout (`inSplitDetail`): no back button in any mode.
    /// False by default, so every other caller writes exactly what it wrote before.
    var hidesBackAlways: Bool = false

    /// What sits either side of the header. Mirrors their `uiMode` switch.
    enum Bar {
        /// Normal: audio and video on the right, nothing on the left, system back button.
        /// `oneButton` (owner 2026-10-20, groups): a single video button whose menu picks voice or video.
        case conversation(audio: (() -> Void)?, video: (() -> Void)?, callsEnabled: Bool, oneButton: Bool = false)
        /// Their selection mode: "Delete All" on the left, system Cancel on the right, no back button.
        case selection(deleteAll: () -> Void, deleteEnabled: Bool, cancel: () -> Void)
        /// A screen with its own single right item (the official channel's bell).
        case custom([BarButton])

        /// Everything the bar's SHAPE depends on. Closures are looked up at tap time, so a body
        /// re-evaluation that only produced new closure instances rebuilds nothing.
        var signature: String {
            switch self {
            case let .conversation(audio, video, enabled, one):
                return "conv:\(audio != nil):\(video != nil):\(enabled):\(one)"
            case let .selection(_, enabled, _):
                return "sel:\(enabled)"
            case let .custom(buttons):
                return "custom:" + buttons.map { "\($0.id)=\($0.image)" }.joined(separator: ",")
            }
        }
    }

    struct BarButton {
        var id: String
        var image: String            // asset name, rendered as a template at its natural size
        var accessibilityLabel: String
        var action: () -> Void
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let marker = NavItemMarkerView()
        marker.isUserInteractionEnabled = false
        marker.isHidden = true
        // THE MARKER REPORTS ITS OWN ARRIVAL. On a push, both attempts in updateUIView can run before
        // the view is in the hierarchy, and install() returns at its owningViewController guard. A
        // busy screen re-evaluates within a frame and self-heals; a QUIET one (the official chat,
        // whose name and avatar are constants) did not, and showed an empty header until a Firestore
        // echo seconds later. didMoveToWindow is the native signal that the owner is resolvable.
        marker.onAttach = { [weak coordinator = context.coordinator, weak marker] in
            guard let coordinator, let marker else { return }
            coordinator.install(from: marker)
        }
        return marker
    }

    func updateUIView(_ marker: UIView, context: Context) {
        let c = context.coordinator
        c.header.onTap = onTap
        c.header.onTapAvatar = onTapAvatar
        c.header.onPullDown = onPullDown
        if c.lastModel != model {
            c.lastModel = model
            c.header.configure(model)
        }
        c.setBar(bar)
        c.setHidesBackAlways(hidesBackAlways)
        c.install(from: marker)                                  // synchronous — as early as possible
        DispatchQueue.main.async { c.install(from: marker) }     // and once laid out
    }

    static func dismantleUIView(_ marker: UIView, coordinator: Coordinator) {
        coordinator.remove()
    }

    final class Coordinator: NSObject {
        let header = ChatHeaderView()
        var lastModel: ChatHeaderModel?

        private var bar: Bar = .conversation(audio: nil, video: nil, callsEnabled: true)
        private var barSignature = ""
        private var rightItems: [UIBarButtonItem] = []
        private var leftItem: UIBarButtonItem?
        /// Wide pane only: the left item this bridge last put in the bar, so the next write can take
        /// it out again without touching anything the system put there.
        private var placedLeft: UIBarButtonItem?
        private var hidesBack = false
        /// Does the title area belong to the header right now. False in selection mode, where theirs
        /// nils the `titleView` outright — the avatar and name give way to Delete All and Cancel.
        private var showsTitle = true

        private weak var target: UIViewController?
        private var observations: [NSKeyValueObservation] = []
        private var reassertScheduled = false
        private var relayoutScheduled = false
        /// Set by `setBar` when selection mode starts or ends on screen; the next `assertAll` uses
        /// the animated setters and consumes it. Every other write (a KVO re-assert after SwiftUI
        /// cleared an item, the first install) stays instant.
        private var animateModeChange = false

        // MARK: Bar

        func setBar(_ new: Bar) {
            let modeFlips = new.signature.hasPrefix("sel:") != barSignature.hasPrefix("sel:")
            bar = new                                   // closures always current
            let sig = new.signature
            guard sig != barSignature else { return }   // shape unchanged → nothing to rebuild
            // Entering or leaving selection on a chat that is on screen: the next write swaps the
            // bar on the system's own fade (see `assertAll`). The first bar of a chat never animates.
            if modeFlips, !barSignature.isEmpty, target?.viewIfLoaded?.window != nil { animateModeChange = true }
            barSignature = sig
            rebuildItems()
            scheduleAssert()
        }

        /// See `ChatNavigationItem.hidesBackAlways`. Only a change schedules a write.
        private var hidesBackAlways = false
        func setHidesBackAlways(_ on: Bool) {
            guard on != hidesBackAlways else { return }
            hidesBackAlways = on
            scheduleAssert()
        }

        /// Their `updateBarButtonItems`, as data rather than as assignments — the assignments happen
        /// in `assertAll`, which is the one place that writes to the navigationItem.
        private func rebuildItems() {
            switch bar {
            case let .conversation(audio, video, enabled, one):
                var items: [UIBarButtonItem] = []
                if one, audio != nil, video != nil {
                    // One video button; a tap shows the menu (owner 2026-10-20, groups).
                    let menu = UIMenu(children: [
                        UIAction(title: "Voice Call", image: UIImage(systemName: "phone")) { [weak self] _ in self?.tapAudio() },
                        UIAction(title: "Video Call", image: UIImage(systemName: "video")) { [weak self] _ in self?.tapVideo() },
                    ])
                    let item = UIBarButtonItem(image: MenuIcon.barImage("ic_call_video"), menu: menu)
                    item.isEnabled = enabled
                    item.accessibilityLabel = "Call"
                    items.append(item)
                } else if audio != nil {
                    // Correct today only because this SVG happens to be 24pt; through the
                    // renderer it stays correct if the drawing is ever replaced.
                    let item = UIBarButtonItem(image: MenuIcon.barImage("ic_call_voice"),
                                               primaryAction: UIAction { [weak self] _ in self?.tapAudio() })
                    item.isEnabled = enabled
                    item.accessibilityLabel = "Voice call"
                    items.append(item)
                }
                if video != nil, !(one && audio != nil) {
                    let item = UIBarButtonItem(image: MenuIcon.barImage("ic_call_video"),
                                               primaryAction: UIAction { [weak self] _ in self?.tapVideo() })
                    item.isEnabled = enabled
                    item.accessibilityLabel = "Video call"
                    items.append(item)
                }
                rightItems = items
                leftItem = nil
                hidesBack = false
                showsTitle = true
            case let .selection(_, enabled, _):
                // Theirs: `.cancelButton { uiMode = .normal }` on the right, a plain-style "Delete
                // All" on the left, back button hidden, and the TITLE AREA CLEARED — their
                // `uiModeDidChange` runs `navigationItem.titleView = nil` for `.selection`. This file
                // used to claim the opposite in a comment; it was read from an older source.
                rightItems = [UIBarButtonItem(systemItem: .cancel,
                                              primaryAction: UIAction { [weak self] _ in self?.tapCancel() })]
                let delete = UIBarButtonItem(title: "Delete All", style: .plain,
                                             target: nil, action: nil)
                delete.primaryAction = UIAction(title: "Delete All") { [weak self] _ in self?.tapDeleteAll() }
                delete.isEnabled = enabled
                delete.tintColor = .systemRed
                leftItem = delete
                hidesBack = true
                showsTitle = false
            case let .custom(buttons):
                rightItems = buttons.map { b in
                    // ⛔ THROUGH THE RENDERER, NOT `UIImage(named:)`. Nearly every `ic_*` asset
                    // declares a 64pt intrinsic — see `MenuIcon.barImage` — and UIKit draws a bar
                    // item's image at whatever size it is handed. His screenshot: the bell filled
                    // the header as a black blob.
                    let item = UIBarButtonItem(image: MenuIcon.barImage(b.image).withRenderingMode(.alwaysTemplate),
                                               primaryAction: UIAction { [weak self] _ in self?.tapCustom(b.id) })
                    item.accessibilityLabel = b.accessibilityLabel
                    return item
                }
                leftItem = nil
                hidesBack = false
                showsTitle = true
            }
        }

        private func tapAudio()  { if case let .conversation(a, _, _, _) = bar { a?() } }
        private func tapVideo()  { if case let .conversation(_, v, _, _) = bar { v?() } }
        private func tapCancel() { if case let .selection(_, _, c) = bar { c() } }
        private func tapDeleteAll() { if case let .selection(d, _, _) = bar { d() } }
        private func tapCustom(_ id: String) {
            if case let .custom(buttons) = bar { buttons.first { $0.id == id }?.action() }
        }

        // MARK: Install

        func install(from marker: UIView) {
            // ⛔ A REMOVED HEADER NEVER COMES BACK (owner 2026-10-30, recorded on the rented Mac: a
            // channel followed from search showed "3 followers", then "2" again for good). The visitor
            // chat is swapped for the follower chat on the same page; the visitor's header still had
            // an install queued (`updateUIView`'s async one, a deferred assert) and it ran AFTER the
            // follower's header went up, putting the old header and its old count back.
            guard !removed else { return }
            // The OWNING (pushed) controller, not navigationController.topViewController — during a
            // push that is still the previous screen, and the title would land after the transition.
            guard let found = marker.owningViewController else { return }
            // ⛔ THE RIGHT-HAND PANE'S HEADER WAS WRITTEN TO A CONTROLLER NO BAR READS (owner
            // 2026-11-17, Pro Max sideways: an empty blurred bar over the open chat). There the
            // chat carries `.inspector` (the profile side panel), and SwiftUI hosts the content in
            // a child controller under the one the navigation controller shows. The marker's first
            // controller is that child, so its navigationItem took the title and the call buttons
            // and nothing ever drew them. The pane climbs to the controller the visible navigation
            // controller actually holds. Off the pane the found controller is used exactly as before.
            let vc = hidesBackAlways ? Self.barOwner(from: found) : found
            if target !== vc {
                observations.forEach { $0.invalidate() }
                observations = []
                target = vc
            }
            assertAll()
            // No bar appearance is applied here on purpose; see the note above `remove()`.
            guard observations.isEmpty else { return }
            let item = vc.navigationItem
            // Every property this bridge owns is watched. SwiftUI clears them on its own update
            // cycles; the re-assert is deferred and coalesced — see the file comment for the crash
            // that a synchronous one caused.
            observations = [
                item.observe(\.titleView, options: [.new]) { [weak self] _, _ in self?.scheduleAssert() },
                item.observe(\.rightBarButtonItems, options: [.new]) { [weak self] _, _ in self?.scheduleAssert() },
                item.observe(\.leftBarButtonItem, options: [.new]) { [weak self] _, _ in self?.scheduleAssert() },
                item.observe(\.title, options: [.new]) { [weak self] _, _ in self?.scheduleAssert() },
                // The back button is the title area's left edge: when its visibility changes the
                // header has to be re-seated, or it keeps the frame computed while the leading area
                // was empty and sits under the chevron (the selection-exit bug, twice reported).
                item.observe(\.hidesBackButton, options: [.new]) { [weak self] _, _ in
                    self?.scheduleAssert(); self?.scheduleTitleRelayout()
                },
            ]
        }

        /// The controller whose navigationItem a bar actually shows: the child, on the way up from
        /// `vc`, that sits directly in the first navigation controller with its bar showing. A
        /// navigation controller with a hidden bar (a container's own wrapper) is climbed past.
        /// `vc` itself when there is none, so nothing is ever worse than before.
        static func barOwner(from vc: UIViewController) -> UIViewController {
            var child = vc
            while let up = child.parent {
                if let nav = up as? UINavigationController, !nav.isNavigationBarHidden { return child }
                child = up
            }
            return vc
        }

        /// The one place that writes. Each property is set only when it differs, so a re-assert that
        /// finds everything in place touches nothing and triggers no further KVO.
        private func assertAll() {
            guard !removed, let item = target?.navigationItem else { return }
            var changed = false
            // ⛔ SELECTION IN AND OUT CROSSFADES, as the reference's `uiModeDidChange` does with its
            // animated bar-item setters. The avatar, name and call buttons used to vanish in one
            // frame while the rows ran their 0.2s checkbox slide.
            let animated = animateModeChange && target?.viewIfLoaded?.window != nil
            animateModeChange = false
            // The header owns the title area except in selection mode, where theirs hands it back
            // to the bar so Delete All and Cancel sit alone.
            let wantedTitle: UIView? = showsTitle ? header : nil
            if item.titleView !== wantedTitle {
                if animated { crossfadeTitle(from: item.titleView, to: wantedTitle) }
                item.titleView = wantedTitle; changed = true
            }
            if !(item.rightBarButtonItems ?? []).elementsEqual(rightItems, by: ===) {
                item.setRightBarButtonItems(rightItems, animated: animated); changed = true
            }
            if hidesBackAlways {
                // ⛔ THE RIGHT-HAND PANE KEEPS THE SYSTEM'S SIDEBAR BUTTON. Writing `leftBarButtonItem`
                // (nil, outside selection mode) wiped the split view's own show/hide-list button, so
                // there the left side is a list: ours first when we have one, then whatever the
                // system placed, untouched. Narrow keeps the single-item write below.
                let current = item.leftBarButtonItems ?? []
                let others = current.filter { $0 !== placedLeft && $0 !== leftItem }
                let wanted = (leftItem.map { [$0] } ?? []) + others
                if !current.elementsEqual(wanted, by: ===) {
                    item.setLeftBarButtonItems(wanted, animated: animated); changed = true
                }
                placedLeft = leftItem
            } else if item.leftBarButtonItem !== leftItem {
                item.setLeftBarButton(leftItem, animated: animated); changed = true
            }
            let wantHidesBack = hidesBack || hidesBackAlways
            if item.hidesBackButton != wantHidesBack {
                item.setHidesBackButton(wantHidesBack, animated: animated); changed = true
            }
            // The plain `title` is set beside the custom `titleView`, as the reference app does: the
            // bar never draws it while a title view is installed, but the back button on any screen
            // pushed from this chat reads it, so its long-press menu shows the name.
            if let name = lastModel?.name, item.title != name { item.title = name; changed = true }
            // Only a flag, never a synchronous layout: this can be reached from the KVO path.
            if changed { target?.navigationController?.navigationBar.setNeedsLayout() }
        }

        /// The title view's half of the mode swap. A leaving header is removed from the bar at once,
        /// so a live snapshot of it fades out where it stood; an arriving one fades in. 0.2s, the
        /// length of the rows' checkbox slide, and a plain fade (no motion) under Reduce Motion too.
        private func crossfadeTitle(from old: UIView?, to new: UIView?) {
            if let old, old.window != nil, let bar = target?.navigationController?.navigationBar,
               let ghost = old.snapshotView(afterScreenUpdates: false) {
                ghost.frame = old.convert(old.bounds, to: bar)
                ghost.isUserInteractionEnabled = false
                bar.addSubview(ghost)
                UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut, .allowUserInteraction],
                               animations: { ghost.alpha = 0 },
                               completion: { _ in ghost.removeFromSuperview() })
            }
            if let new {
                new.alpha = 0
                UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut, .allowUserInteraction,
                                                                      .beginFromCurrentState]) {
                    new.alpha = 1
                }
            }
        }

        private func scheduleAssert() {
            guard !reassertScheduled else { return }
            reassertScheduled = true
            DispatchQueue.main.async { [weak self] in
                self?.reassertScheduled = false
                self?.assertAll()
            }
        }

        // A REAL nil→header re-assignment: releasing and re-setting the titleView is what provably
        // makes the bar recompute the title frame; a setNeedsLayout alone left the stale frame on
        // device. Both assignments land in one runloop tick, so nothing flickers.
        private func scheduleTitleRelayout() {
            guard !relayoutScheduled else { return }
            relayoutScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.relayoutScheduled = false
                guard let item = self.target?.navigationItem, item.titleView === self.header else { return }
                item.titleView = nil
                item.titleView = self.header
                self.target?.navigationController?.navigationBar.setNeedsLayout()
            }
        }

        // ⛔ NO APPEARANCE OBJECTS ON THIS NAVIGATION ITEM — owner, 2026-09-24, screenshot of the
        // chat header: a full-width grey-to-purple wash over the wallpaper with a hard bottom edge.
        // That wash was the material this bridge used to set on `standardAppearance`,
        // `scrollEdgeAppearance` and `compactAppearance` (`configureWithDefaultBackground()`, since
        // 2026-09-16), doubled by `.toolbarBackground(.visible)` in `ThreadView` (since 2026-09-23).
        // Both are gone, and the method that set them is gone with them.
        //
        // The reference app sets nothing at bar level on iOS 26: no `UINavigationBarAppearance`, no
        // background, no shadow, no tint. The system draws the bare glass bar with its soft
        // scroll-edge effect over the list, and the app installs only the title view and the two
        // call items. A navigation item whose three appearances are nil asks for exactly that, so
        // this bridge never writes them. The bar's per-item state on this screen is: none.
        //
        // ⚠️ THE 2026-09-16 REPORT ("chatlist to header when i click chat blur is coming late") was
        // NOT caused by nil appearances. They were nil before that date too, the report came in,
        // and the material was forced as the fix; so the real cause is written down here before
        // they go nil a second time. A bar picks `scrollEdge` while
        // its tracked scroll view is at the top and `standard` once content sits under it; the
        // system's `scrollEdge` look is clear. This screen's list is a UIKit collection view inside
        // a representable, and UIKit's own discovery (first subview of the page is a scroll view)
        // does not see through SwiftUI's hosting view, so the bar had NO scroll view to watch, sat
        // on the clear state, and re-decided late. Forcing the material hid that symptom and drew
        // the band. `MessageListController.registerAsContentScrollView()` now hands the collection
        // view to the bar for the top edge, on that controller and on the page directly under the
        // navigation controller (the `ChatListTable` shape), so the bar decides on the first frame.
        // If the header ever opens clear and snaps late again, look at that registration, not here.
        //
        // The shadow hairline (the band of build 282) belonged to the default appearance that
        // `configureWithDefaultBackground()` carried. With no appearance object there is no shadow
        // to clear. This app is iOS 26 only, so there is no older branch to keep the material for.

        /// Set by `remove()`: any install or assert still queued from before is dropped.
        private var removed = false

        func remove() {
            removed = true
            observations.forEach { $0.invalidate() }
            observations = []
            guard let item = target?.navigationItem else { return }
            if item.titleView === header { item.titleView = nil }
            if (item.rightBarButtonItems ?? []).elementsEqual(rightItems, by: ===) { item.rightBarButtonItems = nil }
            if hidesBackAlways {
                // Wide pane: take out only what this bridge put there (see `assertAll`).
                if let l = placedLeft, let items = item.leftBarButtonItems, items.contains(where: { $0 === l }) {
                    item.leftBarButtonItems = items.filter { $0 !== l }
                }
            } else if item.leftBarButtonItem === leftItem { item.leftBarButtonItem = nil }
        }
    }
}

/// The marker that knows when it lands: `didMoveToWindow` fires at the exact moment
/// `owningViewController` becomes answerable.
final class NavItemMarkerView: UIView {
    var onAttach: (() -> Void)?
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onAttach?() }
    }
}

extension UIView {
    var owningViewController: UIViewController? {
        var responder: UIResponder? = self
        while let current = responder {
            if let vc = current as? UIViewController { return vc }
            responder = current.next
        }
        return nil
    }
}

/// Set by a sheet that pushes a chat (the profile over a story, owner 2026-10-16): pulling that
/// chat's header down closes the sheet. Unset everywhere else, so no other header can be pulled.
private struct ChatSheetPullDownKey: EnvironmentKey {
    static let defaultValue: ((Bool) -> Void)? = nil
}

extension EnvironmentValues {
    var chatSheetPullDown: ((Bool) -> Void)? {
        get { self[ChatSheetPullDownKey.self] }
        set { self[ChatSheetPullDownKey.self] = newValue }
    }
}

/// True only for a chat shown in the right-hand pane of the two-pane Chats layout (iPad, the
/// unfolded iPhone Duo; `ChatsView.splitDetail`). That chat is the root of its own stack, so there
/// is nothing behind it to go back to, and the tab bar stays where it is. False everywhere else,
/// which is every iPhone.
private struct InSplitDetailKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    var inSplitDetail: Bool {
        get { self[InSplitDetailKey.self] }
        set { self[InSplitDetailKey.self] = newValue }
    }
}

/// The right-hand pane's own "close this chat" (`ChatsView.splitDetail`). A chat at the root of that
/// pane has nothing to pop back to, so `dismiss()` does nothing there; a screen that closes its chat
/// (a declined request, say) asks this first. It answers true when it emptied the pane, which it
/// only does for the chat the pane is showing (by cid). Nil everywhere else, which is every iPhone,
/// so the caller falls back to `dismiss()` exactly as before.
private struct CloseSplitDetailKey: EnvironmentKey {
    static let defaultValue: ((String) -> Bool)? = nil
}

extension EnvironmentValues {
    var closeSplitDetail: ((String) -> Bool)? {
        get { self[CloseSplitDetailKey.self] }
        set { self[CloseSplitDetailKey.self] = newValue }
    }
}

/// Audit round 2, A35 (2026-11-26): true for a chat hosted on a stack that is NOT the Chats tab's
/// (the Calls tab's group chat, the Stories tab, the Fariin news chat on Settings). There an in-chat
/// "open another chat" tap (forwarded-from, a quote's source, a channel post card) pushes that chat
/// on THIS chat's own stack, so Back returns here. Before, every such tap switched to the Chats tab
/// and pushed onto whatever chat was left there. False everywhere else, which keeps today's path
/// (`AppRouter.pendingChatPush`) for the Chats tab, a chat over a story, sheets and notification taps.
private struct ChatPushesInOwnStackKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    var chatPushesInOwnStack: Bool {
        get { self[ChatPushesInOwnStackKey.self] }
        set { self[ChatPushesInOwnStackKey.self] = newValue }
    }
}
