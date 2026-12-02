import SwiftUI
import UIKit

/// What the News list shows: a feed segment, or search results (newsfeed SPEC 8.5, 8.10).
enum NewsListContent: Equatable {
    case feed(NewsSegment)
    case search([NewsPost])
}

/// THE NEWS LIST (newsfeed SPEC 8.5): one UICollectionView with a custom layout. Section 0 = the top
/// content the page hands in (Friends heading + the long-lived stories strip), section 1 = feed items.
/// STEP 0.5 STUB: the exact init the page (L3) calls. Lane L2 replaces the body and the controller
/// type; it must keep this init.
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

    func makeUIViewController(context: Context) -> UIHostingController<AnyView> {
        UIHostingController(rootView: topContent)
    }

    func updateUIViewController(_ vc: UIHostingController<AnyView>, context: Context) {
        vc.rootView = topContent
    }
}
