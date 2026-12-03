import SwiftUI
import UIKit

/// THE SEGMENT SWITCH in the Stories bar (newsfeed SPEC 8.1): "For you" | "Added".
///
/// ⛔ APPLE'S OWN SEGMENTED CONTROL, NOT OURS (owner 2026-12-03: "it is a fake bar and fake liquid
/// glass, use native liquid glass, not custom"). It was a hand-drawn capsule with our glass helper
/// and a sliding pill; it is now the plain `Picker` with `.pickerStyle(.segmented)` in the bar's
/// principal slot, the same three lines as the calls page's All/Missed bar and the story picker's
/// Photos/Collections bar, so iOS 26 draws its own Liquid Glass, selection and motion.
///
/// The Added unread dot (SPEC 6.3) cannot live inside a segment's label (a segmented control draws
/// text only), so it sits on top, just after the word "Added", and never takes a touch.
struct NewsSegmentIsland: View {
    let segments: [NewsSegment]
    let selected: NewsSegment
    /// The unread dot after "Added" (SPEC 6.3, stage 2).
    let showsUnreadDot: Bool
    let onTap: (NewsSegment) -> Void

    /// The control's width: two segments as wide as the old island (SPEC 8.1, 228 minimum).
    static let halfWidth: CGFloat = 114
    /// The dot's centre from the right edge of the "Added" half (just after the word at 13 pt).
    static let dotTrailing: CGFloat = 24

    init(segments: [NewsSegment], selected: NewsSegment, showsUnreadDot: Bool,
         onTap: @escaping (NewsSegment) -> Void) {
        self.segments = segments
        self.selected = selected
        self.showsUnreadDot = showsUnreadDot
        self.onTap = onTap
    }

    private var selection: Binding<NewsSegment> {
        Binding(get: { selected }, set: { onTap($0) })
    }

    private var dotShown: Bool { showsUnreadDot && segments.last == .added }

    var body: some View {
        Picker("Feed", selection: selection) {
            ForEach(segments, id: \.self) { s in
                Text(Self.title(s)).tag(s)
            }
        }
        .pickerStyle(.segmented)
        .frame(width: Self.halfWidth * CGFloat(max(1, segments.count)))
        .overlay(alignment: .trailing) { unreadDot }
        // SPEC 8.11 / 21: capped so the bar never overflows at the largest sizes.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .accessibilityValue(dotShown ? "Added has unread posts" : "")
    }

    @ViewBuilder private var unreadDot: some View {
        if dotShown {
            Circle()
                .fill(Color.fariinAction)
                .frame(width: 6, height: 6)
                .padding(.trailing, Self.dotTrailing - 3)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    static func title(_ s: NewsSegment) -> String {
        switch s {
        case .forYou: return "For you"
        case .added: return "Added"
        }
    }
}
