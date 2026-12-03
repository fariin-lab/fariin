import UIKit
import Observation

/// The wire between the News page (L3) and the News list (L2), newsfeed SPEC 13. The list fills the
/// first group when it mounts; the page fills the second group. STEP 0.5 STUB: names and types are the
/// contract; lane L2 owns this file and may add members.
@Observable final class NewsListRouter {
    // Filled by the list (L2).
    @ObservationIgnored var scrollToTop: () -> Void = {}
    @ObservationIgnored var goToTopOfAdded: () -> Void = {}
    @ObservationIgnored var reloadCurrent: () -> Void = {}
    /// (mode, animated)
    @ObservationIgnored var switchMode: (NewsDisplayMode, Bool) -> Void = { _, _ in }
    /// Runs the shutter, saves the outgoing segment's offset and restores the incoming one.
    @ObservationIgnored var switchSegment: (NewsSegment) -> Void = { _ in }
    /// A topic chip tapped (nil = All, 2026-12-03): the list lands a running mode change and the pull
    /// drop, keeps All's place, then For you loads the chip's feed under its skeleton.
    @ObservationIgnored var selectTopic: (NewsTopicKey?) -> Void = { _ in }
    /// The topics turned off changed and the server has the list (Filter Topics, 2026-12-03): the list
    /// lands what is running, as for a topic switch, and For you starts over at the top.
    @ObservationIgnored var refilterForYou: () -> Void = {}
    /// A short plain toast over the list (News's one toast, above the tab bar), for the page's words.
    @ObservationIgnored var showToast: (String) -> Void = { _ in }
    /// True while the segment shutter runs; the page disables the mode button. Only the list sets it.
    private(set) var isTransitioning: Bool = false

    // Filled by the page (L3).
    /// Appends to the page's navigation path.
    @ObservationIgnored var push: (NewsRoute) -> Void = { _ in }
    /// (post, media index, source view)
    @ObservationIgnored var openMedia: (NewsPost, Int, UIView) -> Void = { _, _, _ in }
    @ObservationIgnored var openLink: (URL, NewsPost, NewsSurface) -> Void = { _, _, _ in }
    /// Stage 3: the list chose a segment itself (caught up's "Open Added"); the page stores it BEFORE
    /// the list runs its shutter, so its next update agrees with the list.
    @ObservationIgnored var segmentChanged: (NewsSegment) -> Void = { _ in }
    /// Stage 3: caught up's "Find channels" pushes today's channel directory on the page's path.
    @ObservationIgnored var openFindChannels: () -> Void = {}

    init() {}

    /// The list's switch for `isTransitioning` (the setter stays private to this type). Written only
    /// when the value changes, so the page is not redrawn for nothing.
    func setTransitioning(_ on: Bool) {
        if isTransitioning != on { isTransitioning = on }
    }
}
