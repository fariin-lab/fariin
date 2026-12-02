import Foundation
import Observation

/// Post search in news mode (newsfeed SPEC 7.6, 8.10). Stage 3. STEP 0.5 STUB: interface only (lane L1).
@MainActor @Observable final class NewsSearchStore {
    static let shared = NewsSearchStore()

    /// Searches 0.3 s after the last change (L1 fills the delay).
    var query: String = "" {
        didSet {}
    }
    var results: [NewsPost] = []
    var isLoading = false
}
