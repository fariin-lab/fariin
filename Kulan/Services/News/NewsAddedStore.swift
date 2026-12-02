import Foundation
import Observation

/// ADDED: every post from the channels I follow and run, newest first (newsfeed SPEC 6.2).
/// STEP 0.5 STUB: the public interface the list (L2) and the page (L3) code against. Lane L1 fills the
/// bodies; it may add members but must not rename these.
@MainActor @Observable final class NewsAddedStore {
    static let shared = NewsAddedStore()

    var entries: [NewsPost] = []
    var readMark: NewsPosition? = nil
    var windowReadMark: NewsPosition? = nil
    var newestKnown: NewsPosition? = nil
    var hasNewer = false
    var hasOlder = false
    var hasError = false
    /// Drives the unread dot after "Added" in the island (stage 2).
    var hasUnread = false
    var isLoadingInitial = false
    var isLoadingNewer = false
    var isLoadingOlder = false
    var isJumping = false
    var didLoadSnapshot = false
    var windowGeneration = 0
    var anchor: NewsAnchor = .readMark

    /// nil when there is no read mark; else the last index with `pos > windowReadMark` (stage 2).
    var firstUnreadIndex: Int? { nil }

    func appear() {}
    func revalidate() {}
    func loadNewer(force: Bool) {}
    func loadOlder() {}
    func jumpToNewest() {}
    func reload() {}
    func markRead(upTo: NewsPosition) {}
    func markAllRead() {}
    func flushMark() {}
    func pullRefresh() async -> NewsPullOutcome { .nothing }
    func unreadAbove(index: Int) -> Int { 0 }
    /// Expanded rows: the full text / album from the message doc (SPEC 6.5).
    func fullPost(for post: NewsPost) async -> NewsPost? { nil }
}
