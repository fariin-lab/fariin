import SwiftUI
import UIKit
import Observation

/// THE NEWS PAGE'S OWN STATE (newsfeed SPEC 8.1 / 8.6, stage 2): the wire to the list, the segment and
/// the stored display mode. Held once by `StoriesTabView` in `@State`, so the ••• menu (on that file's
/// toolbar), the mode button (on the News page's toolbar) and the tab re-tap drive one mode, one router.
///
/// Not `@MainActor` as a whole, so the `@State` default value needs no actor hop; everything that
/// touches the list or the store is a `@MainActor` method. The page fires no haptic: the list does.
@Observable final class NewsPageModel {
    /// The wire to the News list (L2 fills scroll/reload/mode/segment, the page fills push/media/link).
    let router = NewsListRouter()

    /// The segment shown (stage 3: For you | Added). Stored as "news.segment.v1" through `setSegment`.
    private(set) var segment: NewsSegment = .added

    /// Nothing was stored yet: the page picks the very first segment on its first appearance (SPEC 6.3).
    @ObservationIgnored private(set) var hasStoredSegment = false

    /// The search field's text while the News page is up (stage 3, SPEC 8.10). Set by the page; read by
    /// the list's top content (Friends matches, "Posts" heading, No Results).
    var searchText: String = ""

    /// The page's own pushes, filled by the page (its navigation path): the Hidden Channels page.
    @ObservationIgnored var openHiddenChannels: () -> Void = {}

    /// The "Filter Topics" sheet is up (News menu, owner 2026-12-03). Presented by `NewsStoriesPage`.
    var showsTopicSheet = false

    /// The stored mode ("news.displayMode.v1", Compact by default). Only changed through `setMode`
    /// or `listChangedMode`, so the disk copy and the list never disagree.
    private(set) var mode: NewsDisplayMode

    /// Search is up on the News page (the field is active, even empty, or holds text). Set by
    /// `NewsStoriesPage`, which is the only view under the `.searchable` that can read `isSearching`;
    /// read by the ••• menu and the mode button's menu when a choice runs, so both block the morph
    /// the same way (ANIMATIONS 2.3). Not observed: nothing redraws from it.
    @ObservationIgnored var searchActive = false

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        mode = NewsPageRules.storedMode(defaults.string(forKey: NewsPageRules.modeKey))
        if let s = NewsPageRules.storedSegment(defaults.object(forKey: NewsPageRules.segmentKey)) {
            segment = s
            hasStoredSegment = true
        }
    }

    // MARK: Segment

    /// Store the segment (the island, the list's "Open Added", the first open). The list's shutter is
    /// the caller's: the island calls `router.switchSegment`, the list runs its own.
    func setSegment(_ s: NewsSegment) {
        hasStoredSegment = true
        defaults.set(s.rawValue, forKey: NewsPageRules.segmentKey)
        if segment != s { segment = s }
    }

    // MARK: Tab re-tap

    /// A second tap on the Stories tab with the News page at its root (SPEC 8.1 [m7]): Added goes to
    /// the top of Added (a jump to the newest window when newer posts wait), For you to row 0.
    @MainActor func tabReselected() {
        switch NewsPageRules.tabReselect(segment: segment, transitioning: router.isTransitioning) {
        case .ignore, .switchTo:
            return
        case .goToTopOfAdded:
            router.goToTopOfAdded()
        case .scrollToTop:
            router.scrollToTop()
        }
    }

    // MARK: Mode

    /// A tap on the mode button: Compact <-> Expanded. Ignored while search is up or the segment
    /// shutter runs (ANIMATIONS 2.3).
    @MainActor func modeButtonTapped(searchActive: Bool) {
        guard NewsPageRules.modeTapAllowed(searchActive: searchActive,
                                           transitioning: router.isTransitioning) else { return }
        setMode(NewsPageRules.toggled(mode), animated: true)
    }

    /// Store the mode and hand it to the list. Animated = the list's morph pass (crossfade + anchor in
    /// stage 2). The ONE medium haptic (ANIMATIONS 2.4) is the list's: `switchMode` fires it only when
    /// the morph really runs (rows on screen), so the page fires none of its own. The list's own
    /// `update` then sees the same mode and does nothing more.
    @MainActor func setMode(_ m: NewsDisplayMode, animated: Bool) {
        guard m != mode else { return }
        mode = m
        defaults.set(m.rawValue, forKey: NewsPageRules.modeKey)
        router.switchMode(m, animated)
    }

    /// A pinch on the list switched the mode itself (it already morphed and fired its haptic at the
    /// switch point): only remember it, so the button's arrows and the disk copy follow.
    @MainActor func listChangedMode(_ m: NewsDisplayMode) {
        guard m != mode else { return }
        mode = m
        defaults.set(m.rawValue, forKey: NewsPageRules.modeKey)
    }

    // MARK: Menu

    /// A News menu choice (SPEC 8.6): runs 0.25 s after the menu has closed, so the list does not
    /// jump or morph under the closing menu. Whether search is up is read again when it runs.
    @MainActor func menuChose(_ action: NewsMenuAction, searchActive: @escaping @MainActor () -> Bool) {
        let delay = UInt64(NewsPageRules.menuActionDelay * 1_000_000_000)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            self?.run(action, searchActive: searchActive())
        }
    }

    /// The same actions with no delay (VoiceOver custom actions have no menu to close).
    @MainActor func run(_ action: NewsMenuAction, searchActive: Bool) {
        switch action {
        case .reload:
            // Top at once, skeleton, a fresh window, 5 s give-back: the list's job (SPEC 8.6).
            router.reloadCurrent()
        case .markAllRead:
            NewsAddedStore.shared.markAllRead()
        case .hiddenChannels:
            openHiddenChannels()
        case .filterTopics:
            // Only where the menu offers it: For you, with the filter available, no search text (the
            // results cover the feed and fold the pill, so a pick there would change nothing visible).
            guard segment == .forYou, NewsTopicFilter.available, searchText.isEmpty else { return }
            showsTopicSheet = true
        case .mode(let m):
            setMode(m, animated: NewsPageRules.menuModeAnimates(searchActive: searchActive,
                                                                transitioning: router.isTransitioning))
        }
    }
}

/// THE NEWS MENU'S ENTRIES (SPEC 8.6), shared by the mode button's long press and the ••• menu:
/// "Reload Feed", "Mark All as Read" (Added only), "Hidden Channels" (For you only), "Filter Topics"
/// (For you, topics on), a divider, "Compact", "Expanded" (check on the current one).
struct NewsMenuItems: View {
    let model: NewsPageModel
    /// Read when the chosen action runs (0.25 s after the menu closes), not when the menu was drawn.
    let searchActive: @MainActor () -> Bool

    init(model: NewsPageModel, searchActive: @escaping @MainActor () -> Bool) {
        self.model = model
        self.searchActive = searchActive
    }

    var body: some View {
        let actions = NewsPageRules.menuActions(segment: model.segment,
                                                topicsAvailable: NewsTopicFilter.available
                                                    && model.searchText.isEmpty)
        ForEach(actions.filter { !Self.isMode($0) }, id: \.self) { action in
            item(action)
        }
        Divider()
        // The two modes as the system's inline picker: the check sits in the leading slot and both
        // rows line up, as in any native menu (a "checkmark" Label would draw it as a trailing icon).
        Picker(selection: Binding(get: { model.mode },
                                  set: { m in
                                      MainActor.assumeIsolated {
                                          model.menuChose(.mode(m), searchActive: searchActive)
                                      }
                                  })) {
            ForEach(actions.compactMap(Self.modeOf), id: \.self) { m in
                Text(Self.title(m)).tag(m)
            }
        } label: { EmptyView() }
        .pickerStyle(.inline)
    }

    @ViewBuilder private func item(_ action: NewsMenuAction) -> some View {
        Button {
            model.menuChose(action, searchActive: searchActive)
        } label: {
            switch action {
            case .reload:
                Label("Reload Feed", systemImage: "arrow.clockwise")
            case .markAllRead:
                Label("Mark All as Read", systemImage: "checkmark.circle")
            case .hiddenChannels:
                Label("Hidden Channels", systemImage: "eye.slash")
            case .filterTopics:
                // Our own three narrowing lines. The panel's "New" (`news.topics`) rides as the row's
                // second line: a system menu row draws no custom pill.
                Label { Text("Filter Topics") } icon: { MenuIcon("ic_filter_lines") }
                if Self.topicsBadgeOn { Text("New") }
            case .mode(let m):
                Text(Self.title(m))   // not reached: the modes are drawn by the picker
            }
        }
    }

    private static func isMode(_ a: NewsMenuAction) -> Bool { modeOf(a) != nil }
    private static func modeOf(_ a: NewsMenuAction) -> NewsDisplayMode? {
        if case .mode(let m) = a { return m }
        return nil
    }

    static func title(_ m: NewsDisplayMode) -> String { m == .compact ? "Compact" : "Expanded" }

    /// The panel has its "New" on the `news.topics` spot and the end time has not passed.
    @MainActor private static var topicsBadgeOn: Bool {
        guard let end = NewBadges.until("news.topics") else { return false }
        return Date().timeIntervalSince1970 * 1000 < end
    }
}

/// THE MODE BUTTON (SPEC 8.1, ANIMATIONS 2.1-2.4): the two-arrows symbol in the bar's trailing slot.
/// Tap = Compact <-> Expanded; long press = the News menu. The arrows swap with the symbol replace
/// transition (none under Reduce Motion, ANIMATIONS 2.1). A tap while search is up or the shutter runs
/// does nothing (2.3); the menu still works then, its mode choice applies without the morph.
struct NewsModeButton: View {
    let model: NewsPageModel
    let searchActive: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: NewsPageModel, searchActive: Bool) {
        self.model = model
        self.searchActive = searchActive
    }

    var body: some View {
        let mode = model.mode
        let searching = searchActive
        Menu {
            // Read when the choice runs (0.25 s after the menu closes), the same source as the ••• menu.
            NewsMenuItems(model: model, searchActive: { [model] in model.searchActive })
        } label: {
            Image(systemName: NewsPageRules.modeSymbol(mode))
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .animation(reduceMotion ? nil : .default, value: mode)
                // SPEC 8.1: the tap does nothing while search is up, so the arrows look it. Not
                // `.disabled`: that would also block the long-press menu, which still works then.
                .opacity(searching ? 0.4 : 1)
        } primaryAction: {
            model.modeButtonTapped(searchActive: searching)
        }
        // The Stories tab is tinted `.primary`; the bar's buttons read as the app's action colour.
        .tint(Color.fariinAction)
        .accessibilityLabel(NewsPageRules.modeButtonLabel(mode))
        .accessibilityAction(named: "Reload Feed") {
            MainActor.assumeIsolated { model.run(.reload, searchActive: searching) }
        }
        .accessibilityAction(named: "Mark All as Read") {
            MainActor.assumeIsolated { model.run(.markAllRead, searchActive: searching) }
        }
        // The News menu's third choice, for VoiceOver too (review fix).
        .accessibilityAction(named: "Hidden Channels") {
            MainActor.assumeIsolated { model.run(.hiddenChannels, searchActive: searching) }
        }
        // "Filter Topics": `run` itself does nothing where the menu would not offer it.
        .accessibilityAction(named: "Filter Topics") {
            MainActor.assumeIsolated { model.run(.filterTopics, searchActive: searching) }
        }
    }
}
