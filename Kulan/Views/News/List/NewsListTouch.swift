import UIKit

/// A news post cell the For you swipe can sit on (newsfeed SPEC 8.7, stage 4): it keeps its own
/// `NewsSwipeController` for its life, moves `contentView` (clear), and animates fades on `motionView`
/// inside it. Both post cells conform; the list wires them the same way.
@MainActor protocol NewsSwipeRow: AnyObject {
    var post: NewsPost? { get }
    var swipe: NewsSwipeController? { get set }
    /// The view the swipe moves (inside `contentView`; never `contentView` itself).
    var swipeContent: UIView { get }
    /// The swipe moved the row: any press highlight goes at once (no grey on a sliding row).
    func endPressHighlight()
    var motionView: UIView { get }
    var separatorView: UIView { get }
}

extension NewsCompactCell: NewsSwipeRow {}
extension NewsExpandedCell: NewsSwipeRow {
    /// Full rows have no press highlight.
    func endPressHighlight() {}
}

/// The For you row slot of `NewsItem.hidden` (SPEC 6.4 hidden panel, stage 3): it holds ONE
/// `NewsHiddenPanelView` for the post it shows. A reused cell for another post builds a new panel (the
/// panel's callbacks are fixed at its init); the same post only updates its phase.
final class NewsHiddenCell: UICollectionViewCell {
    static let reuse = "NewsHiddenCell"

    private(set) var panel: NewsHiddenPanelView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Shows `state`. True when a NEW panel was made (the caller plays its lens-in once).
    @discardableResult
    func show(_ state: NewsHiddenState) -> Bool {
        if let panel, panel.state.post.id == state.post.id, !panel.hasLeft {
            panel.update(state, animated: true)
            return false
        }
        panel?.removeFromSuperview()
        let post = state.post
        let p = NewsHiddenPanelView(state: state,
                                    onHideChannel: { NewsForYouStore.shared.hideChannel(from: post) },
                                    onHidePost: { NewsForYouStore.shared.hidePostOnly(post) },
                                    onUndo: { NewsForYouStore.shared.undoHidden(post) })
        p.frame = contentView.bounds
        p.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(p)
        panel = p
        return true
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        panel?.layer.removeAllAnimations()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        panel?.frame = contentView.bounds
    }
}
