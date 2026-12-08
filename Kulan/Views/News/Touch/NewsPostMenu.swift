import UIKit

/// The long-press menu on a News row (newsfeed SPEC 8.7, ANIMATIONS 10).
///   • For you (`surface == .feed`): the vote row (Interesting | Not Interested), then Share.
///   • Added and search: Share only.
///   • Share is left out for `noForwarding` channels. Share runs 0.25 s after the menu closes.
///   • The preview is a card of the expanded row (`NewsPostPreviewController`); a tap on it opens the
///     post (`commitPreview`).
///
/// HOW A CELL / LIST USES IT (lane L2):
///   • In `contextMenuConfiguration...` return nil when the point is on a link (the link's own menu
///     wins), when the row is leaving or mid-morph; otherwise return `configuration(...)`.
///   • `onVote(true)` -> `NewsForYouStore.vote(post, like: true)`; `onVote(false)` -> the Not Interested
///     flow (`notInterested(post)`, then the panel). The light impact is already played here.
///   • Pass the post's vote: `let v = NewsForYouStore.shared.voteState(post)`, then
///     `liked: v == .liked, disliked: v == .disliked`, so the row shows it (a second Interesting on
///     a liked post takes the like back, and the checked row says so).
///   • `onShare` -> `NewsOpenRouter.share(post, surface: surface, from: cell)`.
///   • In `willPerformPreviewActionForMenuWith`, call `commitPreview(animator, post:, surface:, push:)`.
@MainActor enum NewsPostMenu {
    /// Share waits for the menu to close (ANIMATIONS 10.10).
    static let shareDelay: TimeInterval = 0.25

    static func configuration(for post: NewsPost, surface: NewsSurface, mode: NewsDisplayMode,
                              restrictions: NewsRestrictions, liked: Bool = false, disliked: Bool = false,
                              previewProvider: @escaping () -> UIViewController?,
                              onVote: @escaping (Bool) -> Void, onShare: @escaping () -> Void,
                              onShowInChat: (() -> Void)? = nil) -> UIContextMenuConfiguration? {
        var children: [UIMenuElement] = []
        if surface == .feed {
            children.append(NewsVoteMenuRow.menu(liked: liked, disliked: disliked, onVote: onVote))
        }
        // "Show in Chat" (owner 2026-12-08, the reference app's feed has it): the post in its channel.
        var plain: [UIMenuElement] = []
        if let onShowInChat {
            plain.append(UIAction(title: "Show in Chat", image: UIImage(systemName: "bubble.left")) { _ in
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64(shareDelay * 1_000_000_000))
                    onShowInChat()
                }
            })
        }
        if !restrictions.noForwarding {
            let share = UIAction(title: "Share", image: UIImage(systemName: "arrowshape.turn.up.right")) { _ in
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64(shareDelay * 1_000_000_000))
                    onShare()
                }
            }
            plain.append(share)
        }
        // Their own inline section, so UIKit draws the divider under the vote row.
        if !plain.isEmpty { children.append(UIMenu(title: "", options: .displayInline, children: plain)) }
        let elements = children
        return UIContextMenuConfiguration(identifier: post.id as NSString,
                                          previewProvider: previewProvider,
                                          actionProvider: { _ in UIMenu(title: "", children: elements) })
    }

    /// A tap on the preview opens the post the ordinary way (`open_post`, swipes closed, jump target)
    /// once the menu has dismissed: the push runs in the completion, never inside the menu's own
    /// dismiss animation (a navigation push nested in that animation block rides its timing).
    static func commitPreview(_ animator: UIContextMenuInteractionCommitAnimating, post: NewsPost,
                              surface: NewsSurface, push: @escaping (NewsRoute) -> Void) {
        animator.preferredCommitStyle = .dismiss
        animator.addCompletion {
            NewsOpenRouter.openPost(post, surface: surface, push: push)
        }
    }
}

/// The long-press preview: a card of the expanded row, W - 32 wide, at most `maxHeight` tall, scrolling
/// inside with a 42 pt bottom fade (alpha = remaining / 42), corner 30 (SPEC 8.7, ANIMATIONS 10.7 /
/// 10.8). L2 builds the expanded row view at `previewWidth` and its exact height and hands it here.
@MainActor final class NewsPostPreviewController: UIViewController, UIScrollViewDelegate {
    static let fadeHeight: CGFloat = 42
    static let cornerRadius: CGFloat = 30

    /// The card's width for a screen (or window) width.
    static func previewWidth(screenWidth: CGFloat) -> CGFloat { max(0, screenWidth - 32) }

    /// Room above the menu: the window height minus its safe areas, the menu (two rows for For you,
    /// one otherwise) and 24 pt of breathing room.
    static func maxHeight(windowHeight: CGFloat, safeTop: CGFloat, safeBottom: CGFloat, forYou: Bool) -> CGFloat {
        // Show in Chat and Share (2026-12-08: Show in Chat made it one row taller than counted).
        let menu: CGFloat = forYou ? 72 + 8 + 88 : 88
        return max(120, windowHeight - safeTop - safeBottom - menu - 24)
    }

    private let card: UIView
    private let cardHeight: CGFloat
    private let width: CGFloat
    private let limit: CGFloat
    private let scroll = UIScrollView()
    private let fade = CAGradientLayer()
    private let fadeView = UIView()

    init(content: UIView, contentHeight: CGFloat, width: CGFloat, maxHeight: CGFloat) {
        self.card = content
        self.cardHeight = max(1, contentHeight)
        self.width = width
        self.limit = maxHeight
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = CGSize(width: width, height: min(cardHeight, maxHeight))
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.layer.cornerRadius = Self.cornerRadius
        view.layer.cornerCurve = .continuous
        view.clipsToBounds = true

        scroll.delegate = self
        scroll.showsVerticalScrollIndicator = false
        scroll.alwaysBounceVertical = false
        scroll.contentInsetAdjustmentBehavior = .never
        view.addSubview(scroll)
        card.frame = CGRect(x: 0, y: 0, width: width, height: cardHeight)
        scroll.addSubview(card)
        scroll.contentSize = card.frame.size

        fadeView.isUserInteractionEnabled = false
        paintFade()
        // The preview is shown at the elevated level (dark systemBackground = #1C1C1E there), so the
        // stops follow the level as well as light/dark, and are repainted when it appears and lays out.
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitUserInterfaceLevel.self]) {
            (vc: NewsPostPreviewController, _: UITraitCollection) in
            vc.paintFade()
        }
        fade.startPoint = CGPoint(x: 0.5, y: 0)
        fade.endPoint = CGPoint(x: 0.5, y: 1)
        fadeView.layer.addSublayer(fade)
        view.addSubview(fadeView)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scroll.frame = view.bounds
        let h = Self.fadeHeight
        fadeView.frame = CGRect(x: 0, y: view.bounds.height - h, width: view.bounds.width, height: h)
        fade.frame = fadeView.bounds
        paintFade()
        updateFade()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        paintFade()
    }

    /// The fade's stops in the card's own background as it is drawn now (style AND level).
    private func paintFade() {
        let bg = (view.backgroundColor ?? .systemBackground).resolvedColor(with: view.traitCollection)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.colors = [bg.withAlphaComponent(0).cgColor, bg.cgColor]
        CATransaction.commit()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { updateFade() }

    private func updateFade() {
        let remaining = scroll.contentSize.height - (scroll.contentOffset.y + scroll.bounds.height)
        fadeView.alpha = max(0, min(1, remaining / Self.fadeHeight))
    }
}
