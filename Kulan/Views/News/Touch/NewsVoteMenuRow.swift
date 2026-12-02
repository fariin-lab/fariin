import UIKit

/// The long-press menu's first row on For you posts (newsfeed SPEC 8.7, ANIMATIONS 10.9 / 10.10):
/// "Interesting" and "Not Interested" side by side, icon above title. Built as an inline UIMenu with
/// the medium element size, which UIKit draws as one row of side-by-side buttons (the allowed
/// fallback for the reference's custom 72 pt row, with the system's own press highlight).
///
/// Interesting runs at once. Not Interested waits 0.25 s so the menu is gone before the row fades
/// into the "Post hidden" panel; it plays the light impact (ANIMATIONS 12.1) as it runs.
///
/// The row shows the post's current vote (`NewsForYouStore.voteState(post)`): the chosen side gets the
/// filled glyph and the checked state, so a second "Interesting" on a liked post reads as taking the
/// like back (the store's `vote(post, like: true)` toggles it off).
@MainActor enum NewsVoteMenuRow {
    /// ANIMATIONS 10.10.
    static let notInterestedDelay: TimeInterval = 0.25

    static func menu(liked: Bool = false, disliked: Bool = false, onVote: @escaping (Bool) -> Void) -> UIMenu {
        let like = UIAction(title: "Interesting",
                            image: UIImage(systemName: liked ? "hand.thumbsup.fill" : "hand.thumbsup")) { _ in
            onVote(true)
        }
        like.state = liked ? .on : .off
        let dislike = UIAction(title: "Not Interested",
                               image: UIImage(systemName: disliked ? "hand.thumbsdown.fill" : "hand.thumbsdown")) { _ in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(notInterestedDelay * 1_000_000_000))
                Haptics.impact(.light)
                onVote(false)
            }
        }
        dislike.state = disliked ? .on : .off
        return UIMenu(title: "", options: .displayInline, preferredElementSize: .medium, children: [like, dislike])
    }
}
