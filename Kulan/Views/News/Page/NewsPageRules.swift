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

    /// The segments the island shows. Stage 1 (SPEC 16): "Added" only, For you hidden until stage 3.
    static let stageSegments: [NewsSegment] = [.added]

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
}
