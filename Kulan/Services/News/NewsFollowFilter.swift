import Foundation

/// Which followed channels belong in the chat list, and which get a live document (newsfeed SPEC 6.8,
/// M36/M37/M45). Pure and unit-tested (`NewsFollowSplitTests`).
///
/// While News is on for me, a News-only ("Add to News") follow stays out of Chats and gets no live
/// slot; News reads its head itself. While News is off (kill switch, or my uid taken off the list)
/// it shows as today: a muted followed channel, so nothing is ever stranded.
enum NewsFollowFilter {
    /// One follow as the live-slot ranking sees it.
    struct LiveCandidate: Equatable {
        var pinned: Bool
        var news: Bool
    }

    /// A follow with this `news` flag is a chat-list row.
    static func inChats(news: Bool, newsOn: Bool) -> Bool { !(news && newsOn) }

    /// `entries`: cid -> true when that follow is News only. The cids that belong in Chats.
    static func chatListIds(entries: [String: Bool], newsOn: Bool) -> Set<String> {
        Set(entries.compactMap { inChats(news: $0.value, newsOn: newsOn) ? $0.key : nil })
    }

    /// The follows that get a live document, at most `max`: pinned first, then normal follows by
    /// most recent follow, then (only while News is off) News-only follows by most recent follow.
    /// Ties fall back to the cid so the choice never flickers between two snapshots.
    static func liveIds(_ entries: [String: LiveCandidate], followedAt: [String: Double], newsOn: Bool,
                        max: Int) -> Set<String> {
        let ranked = entries.keys
            .filter { inChats(news: entries[$0]?.news == true, newsOn: newsOn) }
            .sorted { a, b in
                let ea = entries[a], eb = entries[b]
                let pa = ea?.pinned == true, pb = eb?.pinned == true
                if pa != pb { return pa }
                let na = ea?.news == true, nb = eb?.news == true
                if na != nb { return !na }
                let fa = followedAt[a] ?? 0, fb = followedAt[b] ?? 0
                if fa != fb { return fa > fb }
                return a < b
            }
        return Set(ranked.prefix(Swift.max(0, max)))
    }
}
