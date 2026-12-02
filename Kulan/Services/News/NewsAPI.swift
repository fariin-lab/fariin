import Foundation

/// A refused or failed News call, mapped from the server's `details.reason` (newsfeed SPEC 5).
struct NewsError: Error, Equatable {
    enum Reason: String, Equatable {
        case off, `private`, banned, gone, rate, retry, network
    }
    let reason: Reason

    init(reason: Reason) { self.reason = reason }
}

/// Async wrappers for the News callables (newsfeed SPEC 5). Stage 1 calls no server; lane L1 adds the
/// wrappers (newsForYou, newsVote, newsReport, newsInterests, newsSign, setChannelNews) in stage 3/4.
/// STEP 0.5 STUB.
@MainActor enum NewsAPI {
    /// Wakes the callables' instances ahead of the first real call.
    static func warm() {}
}
