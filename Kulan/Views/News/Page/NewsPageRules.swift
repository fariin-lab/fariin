import SwiftUI

/// The News page's small decisions, kept pure so `NewsPageTests` can pin them (newsfeed SPEC 8.1, 10).
enum NewsPageRules {
    /// Branch order in `StoriesTabView` (SPEC 8.1 [M56], 2.2 [M64]): the News page comes FIRST, and only
    /// when the gate is on AND the width is compact. Regular width (iPad, wide Split View) keeps today's
    /// Stories page in v1. An unknown size class (nil) is treated as not compact, so the old page shows.
    static func showsNews(isOn: Bool, sizeClass: UserInterfaceSizeClass?) -> Bool {
        isOn && sizeClass == .compact
    }

    /// Stories switched off in Settings: no Friends heading, no strip; the feed starts under the search
    /// field (SPEC 8.1).
    static func showsStrip(storiesOptedOut: Bool) -> Bool { !storiesOptedOut }

    /// The segments the island shows. Stage 3 on (SPEC 16): "For you" | "Added".
    static let stageSegments: [NewsSegment] = [.forYou, .added]

    // MARK: Segment (stage 3, SPEC 6.1 / 6.3)

    /// UserDefaults key of the stored segment (SPEC 6.1): the raw Int of `NewsSegment`.
    static let segmentKey = "news.segment.v1"

    /// The stored segment; nil when nothing (or junk) is stored, which means the very first open.
    static func storedSegment(_ raw: Any?) -> NewsSegment? {
        guard let n = raw as? Int else { return nil }
        return NewsSegment(rawValue: n)
    }

    /// The very first open (SPEC 6.3): Added if it has unread posts, else For you.
    static func firstSegment(addedHasUnread: Bool) -> NewsSegment { addedHasUnread ? .added : .forYou }

    /// Who the story viewer walks when a strip card is tapped: the strip's order AS DRAWN (owner
    /// 2026-10-11, "the viewer walks the page as drawn"). My own card leads into everyone else, as the
    /// old page does. A tapped person the drawn order does not hold (a card mid-removal) goes first, so
    /// the viewer always has the story it was asked to open.
    static func storyOrder<T>(tapped: T, isMine: Bool, displayed: [T], id: (T) -> String) -> [T] {
        if isMine { return [tapped] + displayed.filter { id($0) != id(tapped) } }
        if displayed.contains(where: { id($0) == id(tapped) }) { return displayed }
        return [tapped] + displayed
    }

    /// What a tap on an island segment does in stage 1. The only segment is the selected one, so a tap
    /// is a re-tap: back to the top of Added (ANIMATIONS 1.7). Ignored while a shutter runs.
    enum SegmentTap: Equatable { case ignore, goToTopOfAdded, scrollToTop, switchTo(NewsSegment) }
    static func segmentTap(_ tapped: NewsSegment, selected: NewsSegment, transitioning: Bool) -> SegmentTap {
        if transitioning { return .ignore }
        if tapped != selected { return .switchTo(tapped) }
        return tapped == .added ? .goToTopOfAdded : .scrollToTop
    }

    /// A second tap on the Stories tab with the News page at its root (SPEC 8.1 [m7], ANIMATIONS 1.7 /
    /// 4.1): the same as a tap on the selected segment. Added goes to the top of Added (a jump to the
    /// newest window when newer posts wait), For you scrolls to row 0. Ignored while a shutter runs.
    static func tabReselect(segment: NewsSegment, transitioning: Bool) -> SegmentTap {
        segmentTap(segment, selected: segment, transitioning: transitioning)
    }

    // MARK: Display mode (stage 2, SPEC 8.1 / 8.6, ANIMATIONS 2.1-2.4)

    /// UserDefaults key of the stored mode (SPEC 6.1). Missing or unknown = Compact.
    static let modeKey = "news.displayMode.v1"
    static func storedMode(_ raw: String?) -> NewsDisplayMode {
        raw.flatMap(NewsDisplayMode.init(rawValue:)) ?? .compact
    }

    static func toggled(_ m: NewsDisplayMode) -> NewsDisplayMode { m == .compact ? .expanded : .compact }

    /// Two arrows: pointing out in Compact (tap expands), pointing in in Expanded (tap collapses).
    static func modeSymbol(_ m: NewsDisplayMode) -> String {
        m == .compact ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left"
    }

    /// VoiceOver names the button by what a tap does (SPEC 8.11).
    static func modeButtonLabel(_ m: NewsDisplayMode) -> String { m == .compact ? "Expand" : "Collapse" }

    /// ANIMATIONS 2.3: a TAP on the mode button is ignored while search is up or the shutter runs.
    static func modeTapAllowed(searchActive: Bool, transitioning: Bool) -> Bool {
        !searchActive && !transitioning
    }

    /// ANIMATIONS 2.3: a MENU choice still applies then, but without the morph (and so without the
    /// haptic, 2.4: the haptic belongs to animated changes only).
    static func menuModeAnimates(searchActive: Bool, transitioning: Bool) -> Bool {
        !searchActive && !transitioning
    }

    /// SPEC 8.6: menu actions run this long after the menu has closed.
    static let menuActionDelay: TimeInterval = 0.25

    /// What the News menu holds, in order (SPEC 8.6). "Mark All as Read" is Added only; "Hidden
    /// Channels" is For you only (stage 3); "Filter Topics" right after it, For you only and only while
    /// the topic filter is offered (`NewsTopicFilter.available`, owner 2026-12-03).
    static func menuActions(segment: NewsSegment, topicsAvailable: Bool = false) -> [NewsMenuAction] {
        var out: [NewsMenuAction] = [.reload]
        if segment == .added { out.append(.markAllRead) }
        // Hidden Channels left the menu (owner 2026-12-19): it lives in News Settings.
        if segment == .forYou, topicsAvailable { out.append(.filterTopics) }
        out.append(.settings)
        out.append(.mode(.compact))
        out.append(.mode(.expanded))
        return out
    }
}

/// One entry of the News menu (SPEC 8.6).
enum NewsMenuAction: Hashable {
    case reload
    case markAllRead
    /// Stage 3: pushes the Hidden Channels page.
    case hiddenChannels
    /// Opens the "Filter Topics" sheet (owner 2026-12-03).
    case filterTopics
    /// Pushes News Settings (owner 2026-12-08).
    case settings
    case mode(NewsDisplayMode)
}

/// The News page's own pushes (stage 3), kept apart from the frozen `NewsRoute`: the Hidden Channels
/// page (News menu) and today's channel directory (caught up's "Find channels"). Registered with ONE
/// `navigationDestination(for:)` on the News page's own chain, never on `StoriesTabView`'s.
enum NewsPageRoute: Hashable {
    case hiddenChannels
    case findChannels
    case settings
}
