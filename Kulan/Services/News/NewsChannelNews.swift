import Foundation
import Observation

/// Where a channel stands for me after a News change (newsfeed SPEC 5.2, 8.8).
enum NewsChannelStatus: String, Codable, Equatable {
    /// Not followed at all.
    case none
    /// A light follow: in Added, not in Chats.
    case newsOnly
    /// A normal follow (in Chats).
    case chats
}

/// "Added to News" light follows (newsfeed SPEC 5.2, 6.8). Stage 4.
/// STEP 0.5 STUB: interface only (lane L1).
@MainActor @Observable final class NewsChannelNews {
    static let shared = NewsChannelNews()

    /// Channel ids followed for News only, live from ChannelFollows.
    var newsOnly: Set<String> = []

    func setNews(cid: String, on: Bool) async throws -> NewsChannelStatus {
        throw NewsError(reason: .off)
    }
}
