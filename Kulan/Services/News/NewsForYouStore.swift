import Foundation
import Observation

/// FOR YOU: server-ranked posts from public channels (newsfeed SPEC 6.4). Stage 3.
/// STEP 0.5 STUB: interface only. Lane L1 fills the bodies; it may add members but must not rename these.
@MainActor @Observable final class NewsForYouStore {
    static let shared = NewsForYouStore()

    var items: [NewsItem] = []
    var didLoadSnapshot = false
    var isRefreshing = false
    var isLoadingMore = false
    var exhausted = false
    var caughtUp = false
    var firstLoadFailed = false
    var loadMoreFailed = false
    var lastRefreshAt: Date? = nil
    var freshKeys: [String] = []
    var seenFresh: Set<String> = []
    /// Persisted; every batch and the cache are filtered by these.
    var hiddenChannels: Set<String> = []
    var hiddenPostKeys: Set<String> = []
    /// Show more state, by pk.
    var expandedPosts: Set<String> = []

    /// A row on its way out takes no taps, swipes or long presses.
    func isLeaving(_ postId: String) -> Bool { false }
    func appear() {}
    func loadMore() {}
    func refresh(reason: NewsRefreshReason) async -> NewsPullOutcome { .nothing }
    func vote(_ post: NewsPost, like: Bool) {}
    func notInterested(_ post: NewsPost) {}
    func hideChannel(from post: NewsPost) {}
    func unhideChannel(_ cid: String) {}
    func hidePostOnly(_ post: NewsPost) {}
    func undoHidden(_ post: NewsPost) {}
    func fullPost(for post: NewsPost) async -> NewsPost? { nil }
}
