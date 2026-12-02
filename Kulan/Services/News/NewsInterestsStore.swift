import Foundation
import Observation

/// For you interest chips (newsfeed SPEC 6.4). Stage 3. STEP 0.5 STUB: interface only (lane L1).
@MainActor @Observable final class NewsInterestsStore {
    static let shared = NewsInterestsStore()

    var categories: [NewsCategory] = []
    var selected: [Int] = []
    /// The block is never drawn while false or while `categories` is empty.
    var ready = false

    func load() {}
    func toggle(_ id: Int) {}
}
