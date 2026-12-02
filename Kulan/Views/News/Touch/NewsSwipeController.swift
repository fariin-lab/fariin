import UIKit

/// Swipe actions on For you rows (newsfeed SPEC 8.7): left edge "Interesting", right edge "Not
/// Interested". Stage 4. STEP 0.5 STUB: exact signatures; lane L4 fills the bodies.
@MainActor final class NewsSwipeController {
    /// One open row at a time.
    static weak var openController: NewsSwipeController?

    private weak var host: UIView?
    private weak var content: UIView?
    private weak var separator: UIView?
    private let onInteresting: () -> Void
    private let onNotInterested: () -> Void
    /// False over a scrollable gallery or a leaving row.
    private let canBegin: (CGPoint) -> Bool

    private(set) var isOpen: Bool = false
    var isEnabled: Bool = true
    /// The floating avatar follows the row's offset.
    var offsetChanged: (CGFloat) -> Void = { _ in }

    init(host: UIView, content: UIView, separator: UIView?, onInteresting: @escaping () -> Void,
         onNotInterested: @escaping () -> Void, canBegin: @escaping (CGPoint) -> Bool) {
        self.host = host
        self.content = content
        self.separator = separator
        self.onInteresting = onInteresting
        self.onNotInterested = onNotInterested
        self.canBegin = canBegin
    }

    func close(animated: Bool) {}

    /// The edge zone a swipe must start in.
    static func edgeZone(width: CGFloat) -> CGFloat { max(22, min(80, width / 6)) }
}
