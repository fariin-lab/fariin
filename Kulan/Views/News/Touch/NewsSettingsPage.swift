import SwiftUI

/// NEWS SETTINGS (owner 2026-12-08), pushed from the News menu. The reference app's feed settings,
/// in a plain iOS grouped list: what For you shows (topics, hidden channels) and which of my
/// channels feed Added (archived ones, chat folders).
struct NewsSettingsPage: View {
    let openHidden: () -> Void
    let openTopics: () -> Void

    @State private var settings = NewsSettings.shared
    @State private var folders = ChatFoldersStore.shared
    @State private var forYou = NewsForYouStore.shared

    /// My own folders; "All Chats" would mean every channel, which is what "none picked" already is.
    private var pickable: [ChatFolder] {
        folders.folders.filter { $0.id != ChatFolder.allChats.id }
    }

    var body: some View {
        List {
            Section {
                if NewsTopicFilter.available {
                    Button(action: openTopics) {
                        row("Topics", detail: nil)
                    }
                }
                Button(action: openHidden) {
                    row("Hidden Channels", detail: forYou.hiddenChannels.isEmpty ? nil : "\(forYou.hiddenChannels.count)")
                }
            } header: {
                Text("For You")
            }

            Section {
                Toggle("Show Archived Channels", isOn: Binding(
                    get: { settings.includeArchived },
                    set: { settings.setIncludeArchived($0) }))
            } header: {
                Text("Added")
            } footer: {
                Text("Turn off to keep posts from archived channels out of Added.")
            }

            if !pickable.isEmpty {
                Section {
                    Button { settings.clearFolders() } label: {
                        // A picked folder that was deleted narrows nothing: All Channels again.
                        check("All Channels", on: settings.folderIds.isDisjoint(with: pickable.map(\.id)))
                    }
                    ForEach(pickable) { f in
                        Button { settings.toggleFolder(f.id) } label: {
                            check(f.name, on: settings.folderIds.contains(f.id))
                        }
                    }
                } header: {
                    Text("Channels From Folders")
                } footer: {
                    Text("Added shows posts only from channels in the folders you pick.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("News Settings")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ title: String, detail: String?) -> some View {
        HStack {
            Text(title).foregroundStyle(.primary)
            Spacer()
            if let detail { Text(detail).foregroundStyle(.secondary) }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }

    private func check(_ title: String, on: Bool) -> some View {
        HStack {
            Text(title).foregroundStyle(.primary)
            Spacer()
            if on {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .contentShape(Rectangle())
    }
}
