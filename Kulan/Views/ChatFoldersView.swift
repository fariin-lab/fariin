import SwiftUI

// FARIIN PLUS: CHAT FOLDERS, the pages (feature `chatFolders`, owner 2026-11-19). The store and
// the rules are in Services/ChatFolders.swift.
//
// Settings > Chats > Chat Folders: one inset card of folders (All Chats first, fixed), a Create a
// Folder row, Edit to drag them into order, swipe to edit or delete. Presets not on the list yet
// sit in a Suggested card below with an Add button each. The layout idea is the reference app's;
// the words are ours.

/// The round icon beside a folder's name, on the page and in the editor.
struct ChatFolderIcon: View {
    let icon: (name: String, system: Bool)
    var size: CGFloat = 30

    var body: some View {
        Circle()
            .fill(Color(uiColor: .tertiarySystemFill))
            .frame(width: size, height: size)
            .overlay {
                Group {
                    if icon.system {
                        Image(systemName: icon.name).font(.system(size: size * 0.45, weight: .medium))
                    } else {
                        Image(icon.name).renderingMode(.template).resizable().scaledToFit()
                            .frame(width: size * 0.55, height: size * 0.55)
                    }
                }
                .foregroundStyle(Color.primary)
            }
            .accessibilityHidden(true)
    }
}

extension ChatFolder.ChatType {
    var title: String {
        switch self {
        case .direct: return "1:1 Chats"
        case .groups: return "Groups"
        case .channels: return "Channels"
        case .unread: return "Unread"
        }
    }

    var icon: (name: String, system: Bool) {
        switch self {
        case .direct: return ("person.fill", true)
        case .groups: return ("ic_gs_group_type", false)
        case .channels: return ("megaphone", true)
        case .unread: return ("ic_menu_unread", false)
        }
    }
}

// MARK: - The Chat Folders page

struct ChatFoldersPage: View {
    private var store = ChatFoldersStore.shared
    @State private var pendingDelete: ChatFolder?
    @State private var editing: ChatFolder?
    @State private var creating = false
    @State private var showPlus = false
    @Environment(\.dismiss) private var dismiss

    private var canAdd: Bool { store.featureOn && max(store.folders.count, 1) < ChatFolder.maxFolders }

    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(Color.fariinAction)
                        .padding(.top, 6)
                    Text("Sort your chats into folders and switch between them at the top of your chat list.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }

            if !store.featureOn {
                Section {
                    Button { showPlus = true } label: {
                        HStack(spacing: 12) {
                            PlusBadgeImage(size: 22)
                            Text("Fariin Plus").foregroundStyle(Color.primary)
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                } footer: {
                    Text("Chat folders come with Fariin Plus. Folders you already made are kept and come back with it.")
                }
            }

            Section {
                if store.featureOn {
                    Button { creating = true } label: {
                        HStack(spacing: 12) {
                            ChatFolderIcon(icon: ("plus", true))
                            Text("Create a Folder").foregroundStyle(canAdd ? Color.fariinAction : Color.secondary)
                        }
                    }
                    .disabled(!canAdd)
                    .moveDisabled(true)
                    .deleteDisabled(true)
                }
                ForEach(rows) { f in
                    row(f)
                        .moveDisabled(f.kind == .all || !store.featureOn)
                        .deleteDisabled(f.kind == .all || !store.featureOn)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if f.kind != .all && store.featureOn {
                                Button(role: .destructive) { pendingDelete = f } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                if f.kind == .custom {
                                    Button { editing = f } label: { Label("Edit", systemImage: "pencil") }
                                        .tint(.gray)
                                }
                            }
                        }
                }
                .onMove { from, to in
                    // Offsets are within `rows`, which is `store.folders` with All Chats at 0.
                    store.move(from: from, to: to)
                }
                .onDelete { idx in
                    let list = rows
                    if let i = idx.first, i < list.count, list[i].kind != .all { pendingDelete = list[i] }
                }
            } header: {
                Text("Folders").textCase(nil)
            } footer: {
                if store.featureOn {
                    Text("Tap Edit to drag folders into the order you want on your chat list.")
                }
            }

            if store.featureOn && !store.missingPresets.isEmpty && canAdd {
                Section {
                    ForEach(store.missingPresets) { p in
                        HStack(spacing: 12) {
                            ChatFolderIcon(icon: p.icon)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(p.name)
                                if let s = p.summary {
                                    Text(s).font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button("Add") { store.upsert(p) }
                                .font(.subheadline.weight(.semibold))
                                .buttonStyle(.borderless)
                                .foregroundStyle(Color.fariinAction)
                        }
                    }
                } header: {
                    Text("Suggested").textCase(nil)
                }
            }
        }
        .navigationTitle("Chat Folders")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if store.featureOn && store.folders.count > 1 {
                ToolbarItem(placement: .topBarTrailing) { EditButton() }
            }
        }
        .navigationDestination(isPresented: $creating) { ChatFolderEditor(original: nil) }
        .navigationDestination(item: $editing) { f in ChatFolderEditor(original: f) }
        .sheet(isPresented: $showPlus) { NavigationStack { PlusView(asSheet: true) } }
        .alert("Delete Folder?", isPresented: Binding(get: { pendingDelete != nil },
                                                      set: { if !$0 { pendingDelete = nil } })) {
            Button("Delete", role: .destructive) {
                if let f = pendingDelete { store.remove(f.id) }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("The chats stay in your chat list. Only the folder \"\(pendingDelete?.name ?? "")\" goes.")
        }
        .alert("Couldn't Save", isPresented: Binding(get: { store.saveError != nil },
                                                    set: { if !$0 { store.saveError = nil } })) {
            Button("OK", role: .cancel) { store.saveError = nil }
        } message: { Text(store.saveError ?? "") }
        .task { store.refresh(maxAge: 30) }
        // Plus went away for this account while the page was open: so does the page.
        .onChange(of: store.settingsShown) { _, shown in if !shown { dismiss() } }
    }

    /// What the card lists: the saved folders, or All Chats alone before any are saved.
    private var rows: [ChatFolder] {
        store.folders.isEmpty ? [.allChats] : store.folders
    }

    @ViewBuilder private func row(_ f: ChatFolder) -> some View {
        let label = HStack(spacing: 12) {
            ChatFolderIcon(icon: f.icon)
            VStack(alignment: .leading, spacing: 1) {
                Text(f.name).foregroundStyle(Color.primary).lineLimit(1)
                if let s = f.summary {
                    Text(s).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
        }
        .contentShape(Rectangle())
        if f.kind == .custom && store.featureOn {
            Button { editing = f } label: { label }
        } else {
            label
        }
    }
}

// MARK: - Create / edit a folder

struct ChatFolderEditor: View {
    let original: ChatFolder?
    @State private var draft: ChatFolder
    @State private var picking: PickTarget?
    @State private var confirmDelete = false
    @Environment(\.dismiss) private var dismiss
    private var store = ChatFoldersStore.shared
    private var repo = ConversationsRepository.shared

    enum PickTarget: String, Identifiable {
        case include, exclude
        var id: String { rawValue }
    }

    init(original: ChatFolder?) {
        self.original = original
        _draft = State(initialValue: original ?? ChatFolder(id: ChatFolder.newId(), name: "", kind: .custom))
    }

    private var me: String { AuthService.shared.uid ?? "" }
    private var trimmedName: String { draft.name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool {
        !trimmedName.isEmpty && (!draft.types.isEmpty || !draft.include.isEmpty) && store.featureOn
    }

    var body: some View {
        List {
            Section {
                TextField("Folder Name", text: $draft.name)
                    .onChange(of: draft.name) { _, v in
                        if v.count > ChatFolder.nameMax { draft.name = String(v.prefix(ChatFolder.nameMax)) }
                    }
            } header: {
                Text("Folder Name").textCase(nil)
            }

            Section {
                Button { picking = .include } label: {
                    HStack(spacing: 12) {
                        ChatFolderIcon(icon: ("plus", true))
                        Text("Add Chats").foregroundStyle(Color.fariinAction)
                    }
                }
                ForEach(draft.types, id: \.self) { t in
                    HStack(spacing: 12) {
                        ChatFolderIcon(icon: t.icon)
                        Text(t.title)
                    }
                    .swipeActions { removeButton { draft.types.removeAll { $0 == t } } }
                }
                ForEach(draft.include, id: \.self) { cid in
                    chatRow(cid)
                        .swipeActions { removeButton { draft.include.removeAll { $0 == cid } } }
                }
            } header: {
                Text("Included Chats").textCase(nil)
            } footer: {
                Text("Choose types of chats, or single chats, that show in this folder.")
            }

            Section {
                Button { picking = .exclude } label: {
                    HStack(spacing: 12) {
                        ChatFolderIcon(icon: ("minus", true))
                        Text("Exclude Chats").foregroundStyle(Color.fariinAction)
                    }
                }
                ForEach(draft.exclude, id: \.self) { cid in
                    chatRow(cid)
                        .swipeActions { removeButton { draft.exclude.removeAll { $0 == cid } } }
                }
            } header: {
                Text("Exceptions").textCase(nil)
            } footer: {
                Text("Chats here never show in this folder.")
            }

            Section {
                Toggle("Only Show Unread Chats", isOn: $draft.unreadOnly).tint(.green)
                Toggle("Include Muted Chats", isOn: $draft.includeMuted).tint(.green)
            } footer: {
                Text("These apply to the chat types above. Chats you added one by one always show.")
            }

            if original != nil {
                Section {
                    Button("Delete Folder", role: .destructive) { confirmDelete = true }
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .navigationTitle(original == nil ? "New Folder" : "Edit Folder")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Save") { save() }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
            }
        }
        .sheet(item: $picking) { target in
            ChatFolderChatPicker(
                title: target == .include ? "Add Chats" : "Exclude Chats",
                showTypes: target == .include,
                types: Set(draft.types),
                chats: target == .include ? draft.include : draft.exclude
            ) { types, chats in
                if target == .include {
                    draft.types = ChatFolder.ChatType.allCases.filter { types.contains($0) }
                    draft.include = chats
                    draft.exclude.removeAll { chats.contains($0) }
                } else {
                    draft.exclude = chats
                    draft.include.removeAll { chats.contains($0) }
                }
            }
        }
        .alert("Delete Folder?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                if let original { store.remove(original.id) }
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The chats stay in your chat list. Only the folder goes.")
        }
    }

    private func removeButton(_ action: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: action) { Label("Remove", systemImage: "minus.circle") }
    }

    @ViewBuilder private func chatRow(_ cid: String) -> some View {
        let c = repo.conversations.first { $0.id == cid }
        HStack(spacing: 12) {
            AvatarView(name: c?.displayName(me) ?? "Chat", photoUrl: c?.displayPhoto(me), size: 30)
                .avatarSquircle(c?.isChannel ?? false)
            Text(c?.displayName(me) ?? "Chat").lineLimit(1)
        }
    }

    private func save() {
        guard canSave else { return }
        var f = draft
        f.name = String(trimmedName.prefix(ChatFolder.nameMax))
        f.kind = .custom
        store.upsert(f)
        dismiss()
    }
}

// MARK: - Picking chat types and chats

struct ChatFolderChatPicker: View {
    let title: String
    let showTypes: Bool
    let onDone: (Set<ChatFolder.ChatType>, [String]) -> Void

    @State private var types: Set<ChatFolder.ChatType>
    @State private var chats: [String]
    @State private var query = ""
    @State private var full = false
    @Environment(\.dismiss) private var dismiss
    private var repo = ConversationsRepository.shared

    init(title: String, showTypes: Bool, types: Set<ChatFolder.ChatType>, chats: [String],
         onDone: @escaping (Set<ChatFolder.ChatType>, [String]) -> Void) {
        self.title = title
        self.showTypes = showTypes
        self.onDone = onDone
        _types = State(initialValue: types)
        _chats = State(initialValue: chats)
    }

    private var me: String { AuthService.shared.uid ?? "" }

    /// Chats to pick from: every chat in the list (archived too), newest first, by name.
    private var candidates: [Conversation] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return repo.conversations
            .filter { !$0.isCleared(me) && (Flags.groupsEnabled || !$0.isGroup) }
            .filter { q.isEmpty || ChatSearch.namePrefixMatch(query: q, name: $0.displayName(me)) }
            .sorted { $0.listSortDate(me) > $1.listSortDate(me) }
    }

    private var typeChoices: [ChatFolder.ChatType] {
        ChatFolder.ChatType.allCases.filter { $0 != .groups || Flags.groupsEnabled }
    }

    var body: some View {
        NavigationStack {
            List {
                if showTypes && query.isEmpty {
                    Section {
                        ForEach(typeChoices, id: \.self) { t in
                            Button {
                                if types.contains(t) { types.remove(t) } else { types.insert(t) }
                            } label: {
                                HStack(spacing: 12) {
                                    ChatFolderIcon(icon: t.icon)
                                    Text(t.title).foregroundStyle(Color.primary)
                                    Spacer()
                                    tick(types.contains(t))
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    } header: {
                        Text("Chat Types").textCase(nil)
                    }
                }
                Section {
                    ForEach(candidates) { c in
                        Button { toggle(c.id) } label: {
                            HStack(spacing: 12) {
                                AvatarView(name: c.displayName(me), photoUrl: c.displayPhoto(me), size: 40)
                                    .avatarSquircle(c.isChannel)
                                Text(c.displayName(me)).foregroundStyle(Color.primary).lineLimit(1)
                                Spacer()
                                tick(chats.contains(c.id))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("Chats").textCase(nil)
                }
            }
            .searchable(text: $query, prompt: "Search")
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { onDone(types, chats); dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .alert("Folder Is Full", isPresented: $full) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("A folder can hold up to \(ChatFolder.chatsMax) chats picked one by one.")
            }
        }
    }

    private func tick(_ on: Bool) -> some View {
        Image(systemName: on ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 22, weight: .light))
            .foregroundStyle(on ? Color.fariinAction : Color.secondary)
    }

    private func toggle(_ cid: String) {
        if let i = chats.firstIndex(of: cid) {
            chats.remove(at: i)
        } else if chats.count >= ChatFolder.chatsMax {
            full = true
        } else {
            chats.append(cid)
        }
    }
}

// MARK: - The chips at the top of the chat list

/// The folders as a row of chips over the chat list, in the person's order, each with how many of
/// its chats are unread (muted ones not counted). Shown only while `ChatFoldersStore.active`.
struct ChatFolderBar: View {
    let folders: [ChatFolder]
    let selected: String
    let counts: [String: Int]
    let onSelect: (String) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(folders) { f in chip(f).id(f.id) }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }
            .onChange(of: selected) { _, id in
                withAnimation(.smooth(duration: 0.25)) { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    private func chip(_ f: ChatFolder) -> some View {
        let on = f.id == selected
        let n = counts[f.id] ?? 0
        return Button { onSelect(f.id) } label: {
            HStack(spacing: 6) {
                Text(f.name)
                    .font(.subheadline.weight(on ? .semibold : .medium))
                    .lineLimit(1)
                if n > 0 {
                    Text(n > 99 ? "99+" : "\(n)")
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(on ? Color.onFariinAction : Color(uiColor: .systemBackground))
                        .padding(.horizontal, 5)
                        .frame(minWidth: 18, minHeight: 18)
                        .background(Capsule().fill(on ? Color.fariinAction : Color.secondary))
                }
            }
            .foregroundStyle(on ? Color(uiColor: .label) : Color(uiColor: .secondaryLabel))
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background {
                if on { Capsule().fill(Color(uiColor: .tertiarySystemFill)) }
            }
            .liquidGlass(Capsule(), interactive: true)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityValue(n > 0 ? "\(n) unread" : "")
    }
}

/// The chips' unread numbers, made once per change of the chat list or the folders (the chat list's
/// body runs on every typing dot). A plain class in `@State`, like `ChatListVisibleMemo`.
final class ChatFolderCountMemo {
    private var key: (Int, [ChatFolder], String)?
    private var value: [String: Int] = [:]

    @MainActor
    func counts(list: [Conversation], version: Int, folders: [ChatFolder], me: String) -> [String: Int] {
        if let k = key, k.0 == version, k.1 == folders, k.2 == me { return value }
        let now = Date().timeIntervalSince1970 * 1000
        let unread = list.filter { c in
            !c.isCleared(me) && !c.isArchived(me) && !c.isBlockedByMe(me) && c.hasUnreadMark(me)
                && !c.isMuted(me, now: now)
                && MessageRequests.stance(c, myUid: me) != .incoming
                && (Flags.groupsEnabled || !c.isGroup)
        }
        var out: [String: Int] = [:]
        for f in folders {
            let n = unread.reduce(0) { $0 + (f.contains($1, me: me, nowMs: now) ? 1 : 0) }
            if n > 0 { out[f.id] = n }
        }
        key = (version, folders, me)
        value = out
        return out
    }
}
