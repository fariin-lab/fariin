import Foundation
import UIKit

/// News events outbox (newsfeed SPEC 6.7). Stage 3. STEP 0.5 STUB: interface only (lane L1).
@MainActor final class NewsEvents {
    static let shared = NewsEvents()
    private init() {}

    func report(_ e: NewsEvent) {}
}

/// Read metrics for the rows on screen (newsfeed SPEC 6.7). The list (L2) calls `visible` after every
/// scroll and list pass. STEP 0.5 STUB (lane L1).
@MainActor final class NewsReadMetrics {
    static let shared = NewsReadMetrics()
    private init() {}

    func visible(rows: [NewsVisibleRow], viewport: CGRect, surface: NewsSurface, mode: NewsDisplayMode) {}
}
