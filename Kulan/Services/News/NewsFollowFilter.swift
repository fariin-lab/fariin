import Foundation

/// Which followed channels belong in the chat list (newsfeed SPEC 6.8). Pure and unit-tested.
/// `entries`: cid -> true when that follow is News only. While News is on, News-only follows stay out
/// of Chats; while it is off they show as today (muted followed channels). Stage 4.
/// STEP 0.5 STUB (lane L1; the parameter types may change, only L1 calls it).
enum NewsFollowFilter {
    static func chatListIds(entries: [String: Bool], newsOn: Bool) -> Set<String> {
        Set(entries.keys)
    }
}
