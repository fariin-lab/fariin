import SwiftUI
import UIKit

/// THE FOR YOU TOPIC FILTER (owner 2026-12-03, replacing the chip row the same day: "go build that").
/// The News menu carries "Filter Topics" right after Hidden Channels (For you only); it opens
/// `NewsTopicSheet`, a plain list of "All topics" then the server's topics in its order
/// (config/newsCategories.topics). A pick shows that topic's posts, ranked as For you ranks (the
/// server filters). While a topic is on, `NewsTopicPill` sits under the search field to clear it.
/// Not saved: a launch starts on All. The panel's "New" is the `news.topics` spot, on the menu entry.
enum NewsTopicFilter {
    /// The filter may be offered to this account: the panel's rollout (`newsTopics`), the server not
    /// having refused this session, and topics from the server. The segment and search are the caller's.
    @MainActor static var available: Bool {
        FeatureRollout.isOnForMe(.newsTopics)
            && !NewsForYouStore.shared.topicsRefused
            && !NewsInterestsStore.shared.topics.isEmpty
    }

    /// The sheet's first row: the whole feed.
    static let allTitle = "All topics"

    /// One row of the sheet: nil key = All.
    struct Row: Equatable, Identifiable {
        let key: NewsTopicKey?
        let title: String
        var id: String { key?.key ?? "all" }
    }

    /// The sheet's rows, in order: "All topics", then the server's topics as sent.
    static func rows(_ topics: [NewsTopic]) -> [Row] {
        [Row(key: nil, title: allTitle)] + topics.map { Row(key: $0.key, title: $0.title) }
    }

    /// The pill's text: the selected topic's title, nil on All (no pill). A topic the latest list no
    /// longer names still gets a pill, so it can always be cleared.
    static func pillTitle(selected: NewsTopicKey?, topics: [NewsTopic]) -> String? {
        guard let selected else { return nil }
        return topics.first(where: { $0.key == selected })?.title ?? "Topic"
    }
}

/// The pill's numbers (owner's approved mockup, 2026-12-03). Pure, so the tests can check them.
enum NewsTopicPillMetrics {
    static let height: CGFloat = 32
    static let corner: CGFloat = 16
    /// Leading inset, the list's own side margin.
    static let side: CGFloat = 16
    /// Text inset inside the pill, each side.
    static let pad: CGFloat = 12
    /// Room above and below the pill in the top content.
    static let gap: CGFloat = 6
    static let fontSize: CGFloat = 15
    /// The ✕'s point size.
    static let crossSize: CGFloat = 12
    /// The accent tint behind the text.
    static let tintOpacity: CGFloat = 0.15

    /// The pill's row in the top content (pill plus the room above and below).
    static var rowHeight: CGFloat { height + 2 * gap }
}

/// "<Topic> ✕" under the search field while a topic is on (For you only, never while searching). Tap
/// anywhere on it = back to All. Accent text on a 15% accent tint, so it follows light and dark.
struct NewsTopicPill: View {
    let title: String
    let onClear: () -> Void

    var body: some View {
        let m = NewsTopicPillMetrics.self
        HStack(spacing: 0) {
            Button(action: onClear) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.system(size: m.fontSize, weight: .semibold))
                        .lineLimit(1)
                    Image(systemName: "xmark")
                        .font(.system(size: m.crossSize, weight: .bold))
                }
                .foregroundStyle(Color.fariinAction)
                .padding(.horizontal, m.pad)
                .frame(height: m.height)
                .background(RoundedRectangle(cornerRadius: m.corner, style: .continuous)
                    .fill(Color.fariinAction.opacity(m.tintOpacity)))
                .contentShape(RoundedRectangle(cornerRadius: m.corner, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Topic: \(title)")
            .accessibilityHint("Shows all topics")
            Spacer(minLength: m.side)
        }
        .padding(.leading, m.side)
        .padding(.vertical, m.gap)
    }
}

/// THE "FILTER TOPICS" SHEET: medium / large detents with the grabber, the app's round glass X on the
/// left and the title centred, then one inset-grouped list under "SHOW POSTS ABOUT" with the tick on
/// the topic that is on. A tap picks it and closes the sheet.
struct NewsTopicSheet: View {
    let selected: NewsTopicKey?
    let topics: [NewsTopic]
    let onClose: () -> Void
    let onPick: (NewsTopicKey?) -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            List {
                Section {
                    ForEach(NewsTopicFilter.rows(topics)) { row in
                        Button { onPick(row.key) } label: {
                            HStack {
                                Text(row.title)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                if row.key == selected {
                                    Image(systemName: "checkmark")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(Color.fariinAction)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(row.key == selected ? [.isSelected] : [])
                    }
                } header: {
                    Text("Show posts about")
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var header: some View {
        ZStack {
            Text("Filter Topics")
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            HStack {
                CloseXButton(diameter: 44, action: onClose)
                    .accessibilityLabel("Close")
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 4)
    }
}
