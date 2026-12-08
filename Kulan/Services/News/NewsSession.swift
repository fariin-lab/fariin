import Foundation

/// Drops everything News keeps for an account: stores, timers, caches under
/// Application Support/News/<uid>/ (newsfeed SPEC 6.6 [m26]). Called from SessionWipe on every
/// sign-out path. The stores also check the signed-in uid on every answer, so work begun for the
/// previous account is never shown to the next one.
@MainActor enum NewsSession {
    /// One account's News: the stores emptied and its files removed.
    static func wipe(uid: String) {
        resetStores()
        NewsDisk.forget(uid: uid.isEmpty ? nil : uid)
        NewsAddedCache.forget(uid: uid.isEmpty ? nil : uid)
    }

    /// Every account's News files on this phone (sign-out keeps nothing of News; it reloads cheaply).
    static func wipeAll() {
        resetStores()
        NewsDisk.forget(uid: nil)
        NewsAddedCache.forget(uid: nil)
    }

    private static func resetStores() {
        NewsAddedStore.shared.reset()
        NewsMediaLoader.shared.reset()
        // Stage 3 (For you): stores, queues and timers of the account.
        NewsForYouStore.shared.reset()
        NewsSettings.shared.reset()
        NewsInterestsStore.shared.reset()
        NewsSearchStore.shared.reset()
        NewsVoteQueue.shared.reset()
        NewsEvents.shared.reset()
        NewsReadMetrics.shared.reset()
        NewsCoverLinks.reset()
    }
}
