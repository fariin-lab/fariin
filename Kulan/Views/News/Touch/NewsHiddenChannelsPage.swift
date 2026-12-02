import SwiftUI

/// "Hidden Channels" (newsfeed SPEC 6.4 step 5, 8.6): the channels hidden from For you, each with
/// Unhide. Pushed from the News menu (For you only) by the page (L3). Unhide sends `unhide_channel`
/// through the store; the channel's posts come back from the next batch on (nothing already removed
/// is put back). Names come from the titles the panel remembered, else a chat I know, else "Channel".
struct NewsHiddenChannelsPage: View {
    @State private var store = NewsForYouStore.shared

    private struct Row: Identifiable, Hashable {
        let id: String
        let title: String
    }

    private var rows: [Row] {
        store.hiddenChannels.map { Row(id: $0, title: Self.title(for: $0)) }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        List {
            if rows.isEmpty {
                ContentUnavailableView("No Hidden Channels", systemImage: "eye.slash",
                                       description: Text("Channels you hide in For you show here."))
                    .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(rows) { row in
                        HStack(spacing: 12) {
                            Text(row.title)
                                .font(.system(size: 17))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 8)
                            Button("Unhide") { store.unhideChannel(row.id) }
                                .buttonStyle(.borderless)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Color.fariinAction)
                                .accessibilityLabel("Unhide \(row.title)")
                        }
                    }
                } footer: {
                    Text("Posts from these channels don't show in For you.")
                }
            }
        }
        .navigationTitle("Hidden Channels")
        .navigationBarTitleDisplayMode(.inline)
    }

    @MainActor private static func title(for cid: String) -> String {
        if let t = NewsHiddenChannelNames.title(for: cid), !t.isEmpty { return t }
        if let c = ConversationsRepository.shared.conversations.first(where: { $0.id == cid }), !c.title.isEmpty {
            return c.title
        }
        if let c = ChannelFollows.shared.conversations.first(where: { $0.id == cid }), !c.title.isEmpty {
            return c.title
        }
        return "Channel"
    }
}
