import SwiftUI
import UIKit

/// THE FOR YOU TOPIC FILTER (owner 2026-12-03, replacing the chip row the same day: "go build that").
/// The News menu carries "Filter Topics" right after Hidden Channels (For you only); it opens
/// `NewsTopicSheet`, a plain list of "All topics" then the server's topics in its order
/// (config/newsCategories.topics). The panel's "New" is the `news.topics` spot, on the menu entry.
///
/// MANY AT ONCE (owner 2026-12-03, later: "i want user to choose many things to see ... by default all
/// selected; if user unselects one that means don't show me that"). Every topic row has its own tick,
/// all ticked by default; a tap turns one off or on, "All topics" turns them all on again, and the
/// last topic on stays on. The topics turned off are the account's (`NewsInterestsStore.excluded`,
/// saved on the server through `newsInterests.exclude` when the sheet closes); the server leaves
/// their posts out of For you and still fills each page. Posts of no topic always show.
/// The one-topic view (`NewsForYouStore.topic`, `NewsTopicPill`) was reached only from this sheet;
/// the sheet no longer opens it, so the pill shows only on a feed that was already on one topic.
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

    /// The server's XT_MAX (functions-groups lib/news/state.js): the most topics a list may turn off.
    static let excludedMax = 24

    /// A row's tick: "All topics" while no topic of the list is off, a topic while it is not off.
    static func isTicked(_ key: NewsTopicKey?, topics: [NewsTopic], excluded: [NewsTopicKey]) -> Bool {
        guard let key else { return topics.allSatisfy { !excluded.contains($0.key) } }
        return !excluded.contains(key)
    }

    /// The list after a tap on `key`'s row (nil = "All topics": every topic on again), or nil when the
    /// tap changes nothing: All while all are on already, the last topic still on, or `excludedMax`
    /// topics off already. Keys of topics the latest list no longer has are dropped first, so they
    /// never use up room under the cap.
    static func toggled(_ key: NewsTopicKey?, topics: [NewsTopic], excluded: [NewsTopicKey]) -> [NewsTopicKey]? {
        guard let key else { return excluded.isEmpty ? nil : [] }
        let current = excluded.filter { k in topics.contains(where: { $0.key == k }) }
        if let i = current.firstIndex(of: key) {
            var out = current
            out.remove(at: i)
            return out
        }
        guard topics.contains(where: { $0.key == key }) else { return nil }
        let on = topics.filter { !current.contains($0.key) }.count
        guard on > 1, !isAtCap(key, topics: topics, excluded: excluded) else { return nil }
        return current + [key]
    }

    /// `key` is on and may not be turned off because `excludedMax` current topics are off already.
    static func isAtCap(_ key: NewsTopicKey, topics: [NewsTopic], excluded: [NewsTopicKey]) -> Bool {
        guard !excluded.contains(key) else { return false }
        let off = Set(excluded).filter { k in topics.contains(where: { $0.key == k }) }.count
        return off >= excludedMax
    }

    /// The row the tap may not turn off (the only topic still on), so the sheet can say so.
    static func isLastOn(_ key: NewsTopicKey, topics: [NewsTopic], excluded: [NewsTopicKey]) -> Bool {
        !excluded.contains(key) && topics.filter { !excluded.contains($0.key) }.count == 1
    }

    /// `newsInterests.exclude` as sent: no repeats, at most `excludedMax`.
    static func wireExcluded(_ keys: [NewsTopicKey]) -> [Any] {
        var seen = Set<NewsTopicKey>()
        return keys.filter { seen.insert($0).inserted }.prefix(excludedMax).map(\.wire)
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
/// left and the title centred, then one inset-grouped list under "SHOW POSTS ABOUT" with a tick on every
/// topic that is on (all by default). A tap turns a topic off or on and stays open; "All topics" turns
/// them all on. The last topic on does not go off (a warning tap, and the footer says why). Each tap
/// is kept at once (`NewsInterestsStore.setExcluded`); the page sends the list when the sheet closes.
@MainActor struct NewsTopicSheet: View {
    let onClose: () -> Void
    /// Read here (not passed in), so every tap redraws the ticks.
    private let store = NewsInterestsStore.shared

    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
    }

    var body: some View {
        let topics = store.topics
        let excluded = store.excluded
        VStack(spacing: 0) {
            header
            List {
                Section {
                    ForEach(NewsTopicFilter.rows(topics)) { row in
                        let ticked = NewsTopicFilter.isTicked(row.key, topics: topics, excluded: excluded)
                        Button { tap(row.key, topics: topics, excluded: excluded) } label: {
                            HStack {
                                Text(row.title)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                if ticked {
                                    Image(systemName: "checkmark")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(Color.fariinAction)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(ticked ? [.isSelected] : [])
                        .accessibilityHint(hint(row.key, topics: topics, excluded: excluded))
                    }
                } header: {
                    Text("Show posts about")
                } footer: {
                    Text("Posts about unticked topics are left out of For you. At least one topic stays on.")
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func tap(_ key: NewsTopicKey?, topics: [NewsTopic], excluded: [NewsTopicKey]) {
        guard let next = NewsTopicFilter.toggled(key, topics: topics, excluded: excluded) else {
            // The last topic on, or the most topics off already: it stays, and the phone says no.
            // "All topics" while all are on: nothing.
            if let key, NewsTopicFilter.isLastOn(key, topics: topics, excluded: excluded)
                || NewsTopicFilter.isAtCap(key, topics: topics, excluded: excluded) {
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }
            return
        }
        UISelectionFeedbackGenerator().selectionChanged()
        store.setExcluded(next)
    }

    private func hint(_ key: NewsTopicKey?, topics: [NewsTopic], excluded: [NewsTopicKey]) -> String {
        guard let key else { return "Shows every topic" }
        if NewsTopicFilter.isLastOn(key, topics: topics, excluded: excluded) { return "At least one topic stays on" }
        if NewsTopicFilter.isAtCap(key, topics: topics, excluded: excluded) {
            return "At most \(NewsTopicFilter.excludedMax) topics can be off"
        }
        return excluded.contains(key) ? "Shows this topic's posts" : "Leaves this topic's posts out"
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
