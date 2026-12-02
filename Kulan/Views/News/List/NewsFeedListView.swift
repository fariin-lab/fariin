import SwiftUI
import UIKit

/// What the News list shows: a feed segment, or search results (newsfeed SPEC 8.5, 8.10).
enum NewsListContent: Equatable {
    case feed(NewsSegment)
    case search([NewsPost])
}

/// THE NEWS LIST (newsfeed SPEC 8.5): one UICollectionView with a custom layout. The top content the
/// page hands in (Friends heading + the long-lived stories strip) sits above the feed items, never in a
/// reusable cell. The controller is `NewsFeedListController`; this init is the page's (L3) contract.
struct NewsFeedListView: UIViewControllerRepresentable {
    let content: NewsListContent
    let mode: NewsDisplayMode
    let topContent: AnyView
    /// Bumped by the page when the top content must be rebuilt (only section 0 is reconfigured).
    let topContentID: Int
    let router: NewsListRouter
    /// A pinch reports the new mode back to the page.
    let onModeChange: (NewsDisplayMode) -> Void

    init(content: NewsListContent, mode: NewsDisplayMode, topContent: AnyView, topContentID: Int,
         router: NewsListRouter, onModeChange: @escaping (NewsDisplayMode) -> Void) {
        self.content = content
        self.mode = mode
        self.topContent = topContent
        self.topContentID = topContentID
        self.router = router
        self.onModeChange = onModeChange
    }

    func makeUIViewController(context: Context) -> NewsFeedListController {
        NewsFeedListController(content: content, mode: mode, topContent: topContent, topContentID: topContentID,
                               router: router, onModeChange: onModeChange)
    }

    func updateUIViewController(_ vc: NewsFeedListController, context: Context) {
        vc.update(content: content, mode: mode, topContent: topContent, topContentID: topContentID,
                  router: router, onModeChange: onModeChange)
    }

    static func dismantleUIViewController(_ vc: NewsFeedListController, coordinator: Coordinator) {
        vc.teardown()
    }
}
