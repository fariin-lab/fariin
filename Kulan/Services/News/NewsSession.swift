import Foundation

/// Drops everything News keeps for an account: stores, timers, caches under
/// Application Support/News/<uid>/ (newsfeed SPEC 6.6 [m26]). Called from SessionWipe on every
/// sign-out path. The stores also check the signed-in uid on every answer, so work begun for the
/// previous account is never shown to the next one.
@MainActor enum NewsSession {
    /// One account's News: the stores emptied and its files removed.
    static func wipe(uid: String) {
        resetStores()
        NewsAddedCache.forget(uid: uid.isEmpty ? nil : uid)
    }

    /// Every account's News files on this phone (sign-out keeps nothing of News; it reloads cheaply).
    static func wipeAll() {
        resetStores()
        NewsAddedCache.forget(uid: nil)
    }

    private static func resetStores() {
        NewsAddedStore.shared.reset()
        NewsMediaLoader.shared.reset()
    }
}
