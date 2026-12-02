import UIKit

/// The long-press menu on a News row (newsfeed SPEC 8.7). Stage 3. STEP 0.5 STUB: exact signature;
/// lane L4 fills it. nil = no menu.
@MainActor enum NewsPostMenu {
    static func configuration(for post: NewsPost, surface: NewsSurface, mode: NewsDisplayMode,
                              restrictions: NewsRestrictions, previewProvider: @escaping () -> UIViewController?,
                              onVote: @escaping (Bool) -> Void, onShare: @escaping () -> Void) -> UIContextMenuConfiguration? {
        nil
    }
}
