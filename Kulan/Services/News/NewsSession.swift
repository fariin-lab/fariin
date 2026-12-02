import Foundation

/// Drops everything News keeps for an account: stores, timers, caches under
/// Application Support/News/<uid>/ (newsfeed SPEC 6.6). Called from SessionWipe on every sign-out path.
/// STEP 0.5 STUB (lane L1 fills it and wires the SessionWipe call).
@MainActor enum NewsSession {
    static func wipe(uid: String) {}
}
