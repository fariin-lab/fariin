import SwiftUI
import UIKit

/// The topic chip row's numbers (owner 2026-12-03). Pure, so the tests can check them without a view.
enum NewsTopicChipMetrics {
    /// Capsule height, the gap between chips and the row's side insets.
    static let height: CGFloat = 32
    static let gap: CGFloat = 8
    static let side: CGFloat = 16
    /// Text inset inside a capsule, each side.
    static let pad: CGFloat = 14
    /// Room above and below the capsules inside the scroll view, so the corner "New" is not clipped.
    static let slack: CGFloat = 6
    static let font = UIFont.systemFont(ofSize: 15, weight: .medium)
    /// The leading chip, always first: the whole feed.
    static let allTitle = "All"

    /// One capsule's width for `title` (text measured in the 15 pt medium font, then the insets).
    static func width(_ title: String) -> CGFloat {
        let w = (title as NSString).size(withAttributes: [.font: font]).width
        return ceil(w) + 2 * pad
    }

    /// The scrolling content's full width: side insets, every chip ("All" first) and the gaps.
    static func contentWidth(_ titles: [String]) -> CGFloat {
        let all = [allTitle] + titles
        return 2 * side + all.reduce(0) { $0 + width($1) } + gap * CGFloat(max(0, all.count - 1))
    }

    /// The row's height in the top content (capsules plus the slack above and below).
    static var rowHeight: CGFloat { height + 2 * slack }
}

/// THE FOR YOU TOPIC CHIPS (owner 2026-12-03: "AI, Crypto, Biotech, Games, Sport, Health, Psychology,
/// Politics, Inspiration ... Videos"). One sideways row of capsules under the search field, above
/// Friends: "All" first (selected unless a chip is on), then the server's chips in its order
/// (config/newsCategories.topics). A tap shows that topic's posts, ranked as For you ranks (the server
/// filters); tapping the chip that is on, or All, goes back to All. Not saved: a launch starts on All.
///
/// iOS-native look: 32 pt capsules, 15 pt medium text; the chip that is on is filled with the label
/// colour and carries the background colour as its text (so it flips with light / dark); the rest sit
/// on the secondary fill. 8 pt gaps, 16 pt side insets, no scroll indicator. The panel's "New" for the
/// row is the `news.topics` spot, on the All chip's corner.
struct NewsTopicChips: View {
    let router: NewsListRouter

    /// The row may be drawn for this account: the panel's rollout (`newsTopics`), the server not having
    /// refused this session, and chips from the server. The segment and search are the caller's.
    @MainActor static var available: Bool {
        FeatureRollout.isOnForMe(.newsTopics)
            && !NewsForYouStore.shared.topicsRefused
            && !NewsInterestsStore.shared.topics.isEmpty
    }

    var body: some View {
        let store = NewsForYouStore.shared
        let topics = NewsInterestsStore.shared.topics
        let on = store.topic
        ScrollView(.horizontal) {
            HStack(spacing: NewsTopicChipMetrics.gap) {
                NewsTopicChip(title: NewsTopicChipMetrics.allTitle, selected: on == nil) {
                    router.selectTopic(nil)
                }
                .newBadgeCorner("news.topics")
                ForEach(topics) { t in
                    NewsTopicChip(title: t.title, selected: on == t.key) {
                        router.selectTopic(on == t.key ? nil : t.key)
                    }
                }
            }
            .padding(.horizontal, NewsTopicChipMetrics.side)
            .padding(.vertical, NewsTopicChipMetrics.slack)
        }
        .scrollIndicators(.hidden)
        .frame(height: NewsTopicChipMetrics.rowHeight)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Topics")
    }
}

/// One capsule of the row.
struct NewsTopicChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(selected ? Color(uiColor: .systemBackground) : Color.primary)
                .padding(.horizontal, NewsTopicChipMetrics.pad)
                .frame(height: NewsTopicChipMetrics.height)
                .background(Capsule().fill(selected ? Color(uiColor: .label) : Color(uiColor: .secondarySystemFill)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}
