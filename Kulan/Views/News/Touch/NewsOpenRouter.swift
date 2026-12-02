import SwiftUI
import UIKit

/// Where a tapped News post opens (newsfeed SPEC 8.7): a channel I follow, run or belong to opens as
/// its chat; any other one opens its guest page. Both jump to the post (`mid`). The page (L3) registers
/// ONE `.navigationDestination(for: NewsRoute.self)` inside its own view type.
enum NewsRoute: Hashable {
    case followed(ChatTarget, mid: String)
    case publicChannel(PublicGroupTarget, mid: String)
}

/// Opening things from a News row (newsfeed SPEC 8.7). STEP 0.5 STUB: exact signatures; lane L4 fills
/// the bodies (stage 1: `route` and `openPost`; the rest later).
@MainActor enum NewsOpenRouter {
    static func route(for post: NewsPost) -> NewsRoute {
        .publicChannel(PublicGroupTarget(cid: post.channel.cid, name: nil), mid: post.pos.mid)
    }

    /// Reports `open_post`, closes swipes, sets the jump target and pushes `route(for:)`.
    static func openPost(_ post: NewsPost, surface: NewsSurface, push: (NewsRoute) -> Void) {
        push(route(for: post))
    }

    static func openMedia(_ post: NewsPost, index: Int, from: UIView) {}
    static func openLink(_ url: URL, post: NewsPost, surface: NewsSurface) {}
    static func openArticle(_ post: NewsPost) {}
    static func share(_ post: NewsPost, from: UIView) {}
}
