import UIKit

/// The "Post hidden" panel that replaces a For you row after Not Interested (newsfeed SPEC 6.4).
/// Stage 3. STEP 0.5 STUB: exact init; lane L4 draws it.
final class NewsHiddenPanelView: UIView {
    private(set) var state: NewsHiddenState
    private let onHideChannel: () -> Void
    private let onHidePost: () -> Void
    private let onUndo: () -> Void

    init(state: NewsHiddenState, onHideChannel: @escaping () -> Void,
         onHidePost: @escaping () -> Void, onUndo: @escaping () -> Void) {
        self.state = state
        self.onHideChannel = onHideChannel
        self.onHidePost = onHidePost
        self.onUndo = onUndo
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { return nil }
}
