import SwiftUI
import UIKit

/// THE SEGMENT ISLAND in the Stories bar (newsfeed SPEC 8.1): a glass capsule 40 tall with equal
/// halves, "For you" | "Added". The selected half is a filled pill inset 3; tap only. Stage 1 passes
/// `[.added]`, so the capsule holds the one half (For you hidden until stage 3).
///
/// The selected pill slides on the 0.4 s bezier (ANIMATIONS 1.5 rides the header transition). Reduce
/// Motion (stage 5 pass, fade only): the pill fades out of one half and into the other over 0.2 s.
struct NewsSegmentIsland: View {
    let segments: [NewsSegment]
    let selected: NewsSegment
    /// The unread dot after "Added" (SPEC 6.3, stage 2).
    let showsUnreadDot: Bool
    let onTap: (NewsSegment) -> Void

    @Namespace private var lens
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Two halves make the spec's 228 minimum width; one half is half of it.
    static let halfWidth: CGFloat = 114
    static let height: CGFloat = 40
    static let pillInset: CGFloat = 3

    init(segments: [NewsSegment], selected: NewsSegment, showsUnreadDot: Bool,
         onTap: @escaping (NewsSegment) -> Void) {
        self.segments = segments
        self.selected = selected
        self.showsUnreadDot = showsUnreadDot
        self.onTap = onTap
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(segments, id: \.self) { s in
                half(s)
            }
        }
        .liquidGlass(Capsule())
        // ANIMATIONS 1.4/1.5: the pill rides the header transition, the 0.4 s bezier (not a spring).
        // Reduce Motion: a 0.2 s crossfade (the pill is not matched, so it does not travel).
        .animation(reduceMotion ? Animation.easeInOut(duration: 0.2) : NewsMotion.curve(0.4), value: selected)
    }

    /// Screen 9: the selected half is solid white in light mode, a soft white lift in dark mode.
    private static let pillFill = Color(UIColor { t in
        t.userInterfaceStyle == .dark ? UIColor.white.withAlphaComponent(0.16) : UIColor.systemBackground
    })

    private func half(_ s: NewsSegment) -> some View {
        let isSelected = s == selected
        let dot = s == .added && showsUnreadDot
        return Button { onTap(s) } label: {
            HStack(spacing: 5) {
                Text(Self.title(s))
                    .font(.subheadline.weight(.semibold))   // 15 semibold at the default size
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if dot {
                    Circle().fill(Color.fariinAction).frame(width: 6, height: 6)
                }
            }
            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            .padding(.horizontal, 10)
            // A fixed half, never `maxWidth: .infinity`: in the bar's principal slot that would
            // stretch the island across the whole bar.
            .frame(width: Self.halfWidth, height: Self.height)
            .background {
                if isSelected {
                    if reduceMotion {
                        Capsule()
                            .fill(Self.pillFill)
                            .padding(Self.pillInset)
                            .transition(.opacity)
                    } else {
                        Capsule()
                            .fill(Self.pillFill)
                            .padding(Self.pillInset)
                            .matchedGeometryEffect(id: "newsIslandLens", in: lens)
                    }
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        // SPEC 8.11 / 21: capped so the bar never overflows at the largest sizes.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .accessibilityLabel(dot ? "\(Self.title(s)), unread" : Self.title(s))
        .accessibilityAddTraits(isSelected ? AccessibilityTraits.isSelected : AccessibilityTraits())
    }

    static func title(_ s: NewsSegment) -> String {
        switch s {
        case .forYou: return "For you"
        case .added: return "Added"
        }
    }
}
