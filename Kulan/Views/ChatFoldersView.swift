import SwiftUI

// FARIIN PLUS: CHAT FOLDERS, the pages (feature `chatFolders`, owner 2026-11-19). The store and
// the rules are in Services/ChatFolders.swift.
//
// Settings > Chats > Chat Folders: one inset card of folders (All Chats first, fixed), a Create a
// Folder row, Edit to drag them into order, swipe to edit or delete. Suggested folders no folder
// has the rule of yet sit in a Suggested card below with an Add button each; adding one makes an
// ordinary folder. The layout idea is the reference app's; the words are ours.

/// The folder pages pushed onto the chat list's own stack: from a chip's long-press menu, the
/// empty-folder buttons and the chat menu's "New Folder…".
enum ChatFolderRoute: Hashable {
    case manage
    case edit(ChatFolder)
    case create(prefill: [String])
}

/// The round icon beside a folder's name, on the page and in the editor.
struct ChatFolderIcon: View {
    let icon: (name: String, system: Bool)
    /// 40 (owner 2026-11-20: the 30pt badges read too small next to the reference app's).
    var size: CGFloat = 40

    var body: some View {
        Circle()
            .fill(Color(uiColor: .tertiarySystemFill))
            .frame(width: size, height: size)
            .overlay {
                Group {
                    if icon.system {
                        Image(systemName: icon.name).font(.system(size: size * 0.48, weight: .medium))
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

    private var canAdd: Bool { store.canAddFolder }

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
                    Button { PlusStore.presentLocked(feature: "chatFolders") } label: {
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
                } else {
                    // Locked (owner 2026-11-20): the row a Plus member uses is still here, with a
                    // Plus star beside the words, and a tap opens the locked-feature sheet instead of
                    // the new-folder sheet.
                    Button { PlusStore.presentLocked(feature: "chatFolders") } label: {
                        HStack(spacing: 12) {
                            ChatFolderIcon(icon: ("plus", true))
                            HStack(spacing: 6) {
                                Text("Create a Folder").foregroundStyle(Color.fariinAction)
                                PlusLockedMark()
                            }
                            Spacer()
                        }
                    }
                    .accessibilityLabel("Create a Folder, Fariin Plus")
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
                                // Red (owner 2026-11-20): the app's tint made it white with an invisible icon.
                                .tint(.red)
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

            if store.featureOn && !store.missingSuggestions.isEmpty && canAdd {
                Section {
                    ForEach(store.missingSuggestions) { p in
                        HStack(spacing: 12) {
                            ChatFolderIcon(icon: p.icon)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(p.name)
                                Text(p.summary).font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            // An ordinary folder with this rule; the row goes as soon as it exists,
                            // and a second tap before that adds nothing (`addSuggestion`).
                            // A small grey pill (owner 2026-11-20, as the reference app draws it).
                            Button { store.addSuggestion(p) } label: {
                                Text("Add")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.primary)
                                    .padding(.horizontal, 16).padding(.vertical, 7)
                                    .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
                            }
                            .buttonStyle(.borderless)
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
    /// What the editor opened with, to tell whether anything changed (gap G8).
    private let initial: ChatFolder
    @State private var draft: ChatFolder
    @State private var picking: PickTarget?
    @State private var confirmDelete = false
    @State private var confirmDiscard = false
    @Environment(\.dismiss) private var dismiss
    private var store = ChatFoldersStore.shared
    private var repo = ConversationsRepository.shared

    enum PickTarget: String, Identifiable {
        case include, exclude
        var id: String { rawValue }
    }

    /// `prefill`: chats already picked for a new folder ("New Folder…" from a chat's menu).
    init(original: ChatFolder?, prefill: [String] = []) {
        self.original = original
        let start = original?.normalized()
            ?? ChatFolder(id: ChatFolder.newId(), name: "", kind: .custom, include: Array(prefill.prefix(ChatFolder.chatsMax)))
        self.initial = start
        _draft = State(initialValue: start)
    }

    private var me: String { AuthService.shared.uid ?? "" }
    private var cleanName: String { ChatFolder.cleanName(draft.name) }
    private var canSave: Bool {
        !cleanName.isEmpty && (!draft.types.isEmpty || !draft.include.isEmpty) && store.featureOn
            && (original == nil || dirty)
    }
    /// Something here is not saved yet: leaving asks first.
    private var dirty: Bool { draft != initial }

    var body: some View {
        List {
            Section {
                TextField("Folder Name", text: $draft.name)
                    .onChange(of: draft.name) { _, v in
                        // Characters as the person sees them, the same unit the server counts.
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
                Text("These apply to every chat in this folder, including chats you added one by one.")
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
        // Unsaved changes (gap G8): the system back button (and its edge swipe) gives way to Cancel,
        // which asks before anything is thrown away.
        .navigationBarBackButtonHidden(dirty)
        .interactiveDismissDisabled(dirty)
        .toolbar {
            if dirty {
                CloseXToolbarItem { confirmDiscard = true }
            }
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
        // The system alert: the centred liquid-glass one on iOS 26, stacked buttons, the red one
        // for the step that loses work. An alert, not a confirmationDialog, which iOS 26 turns into
        // an anchored popover without its cancel button (SettingsView's profile editor does the same).
        .alert("Discard your changes?", isPresented: $confirmDiscard) {
            Button("Discard", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("What you changed in this folder is not saved yet.")
        }
    }

    private func removeButton(_ action: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: action) { Label("Remove", systemImage: "minus.circle") }
            .tint(.red)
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
        f.name = cleanName   // cleaned and cut exactly as the server will, so it is never refused for it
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

    /// No "Unread" here (gap G6): unread is the editor's Only Show Unread switch, not a type.
    private var typeChoices: [ChatFolder.ChatType] {
        ChatFolder.ChatType.pickable.filter { $0 != .groups || Flags.groupsEnabled }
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
                CloseXToolbarItem { dismiss() }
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

/// What a chip's long-press menu needs to know about its folder, counted once per change of the
/// chat list (`ChatFolderCountMemo`). Archived chats are not counted, as they never show in a folder.
struct ChatFolderStats: Equatable {
    /// Unread chats shown on the chip (muted ones not counted, like the tab badge).
    var unread = 0
    /// Chats with anything unread, muted ones included: what Mark All as Read would touch.
    var readable = 0
    /// Chats in the folder now, and how many of them are muted.
    var total = 0
    var muted = 0
}

/// What the chips' long-press menu does (gap G1). The chat list owns the chats and the stack, so
/// it hands these in.
struct ChatFolderBarActions {
    let markRead: (ChatFolder) -> Void
    /// nil hours = until turned back on.
    let mute: (ChatFolder, Double?) -> Void
    let unmute: (ChatFolder) -> Void
    let edit: (ChatFolder) -> Void
    let manage: () -> Void
}

/// The folders as tabs under the search field, in the person's order, each with how many of its
/// chats are unread (muted ones not counted). Shown only while `ChatFoldersStore.active`.
/// Long-press a tab: Mark All as Read, Mute All or Unmute All, Edit Folder (Folder Settings on
/// All Chats). Nothing that deletes or renames: that stays on the Chat Folders page.
///
/// ⛔ ONE CAPSULE, PLAIN TABS INSIDE (owner 2026-11-20, "the new folder tabs design is not easy";
/// the reference app's tabs, studied). Every label `.label` and semibold, accent badges on every
/// tab, widths shared when the tabs fit (equal, else proportional), a scroll that centres the
/// selected tab only when they do not.
///
/// ⛔ THE SELECTION IS ONE GLASS LENS THAT SLIDES (owner 2026-11-20, device screenshot: the grey
/// fill swapped at once). The reference app's iOS 26 folder tabs: a single lens behind the row,
/// resting tint white 10% dark / black 7.5% light, the label colour the same in and out of it.
/// On a tap it lifts (grows 3pt, 0.25 s, no bounce) for 0.3 s while it springs to the new tab,
/// stretched sideways on the way (scaleX up to 1.15, a little squash in height). A drag on the
/// bar lifts it and carries it under the finger, a tick per tab crossed, and picks the tab under
/// the finger on release. When the tabs scroll, the drag starts only on the lens, so the rest of
/// the bar still scrolls. Reduce Motion: no lift, no stretch, a short ease.
struct ChatFolderBar: View {
    let folders: [ChatFolder]
    let selected: String
    let stats: [String: ChatFolderStats]
    let actions: ChatFolderBarActions
    let onSelect: (String) -> Void
    /// ⛔ THE CHAT LIST CARD JOINS THE TABS' PANEL (owner 2026-11-20, screenshots: two glass bars
    /// stacked). The reference app's header: one glass panel, the tab row on top and, under a
    /// full-width hairline, the card; radius 20 then (a capsule with the tabs alone); the card grows
    /// in from height 0 and fades in, and leaves the same way. nil = the tabs alone. While the tabs
    /// show, the chat list does not draw its own card (`ChatsView.listTopCard`).
    var card: ChatCard? = nil

    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    /// The tab row's height, for the capsule's radius when there is no card.
    @State private var rowHeight: CGFloat = 0
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Each tab's frame in its row, one map per layout (only the shown one reports).
    @State private var fitFrames: [String: CGRect] = [:]
    @State private var scrollFrames: [String: CGRect] = [:]
    /// The lens's sideways stretch while it travels; 1 at rest.
    @State private var stretch: CGFloat = 1
    /// The lens is lifted: a tap's short hop, or held under a finger.
    @State private var lifted = false
    /// Counts lifts, so a late "set down" from an older tap never drops a newer one.
    @State private var liftToken = 0
    /// While dragging: the finger's x in the row, and the tab under it.
    @State private var scrubX: CGFloat?
    @State private var scrubId: String?

    /// A first guess at the bar's height, used only until the chat list has measured the real one
    /// (`ChatsView.folderBarMeasured`): 4 + 4 + a 6/6-padded subheadline line + 4 + 8.
    static let slotHeight: CGFloat = 54
    /// The tabs' text size stops growing here (our choice).
    static let typeCap: DynamicTypeSize = .accessibility1
    private static let fitSpace = "folderTabsFit"
    private static let scrollSpace = "folderTabsScroll"
    /// How far the lens grows on each side while lifted (the reference: 6 on a 3pt border; ours
    /// has a 4pt border and the capsule clips, so 3).
    private static let liftGrow: CGFloat = 3

    /// The panel's corners: the reference app's 20 with a card under the tabs, else a capsule
    /// (half the row's height; a large radius is clamped to that before the first measure).
    private var panelShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: card == nil ? (rowHeight > 0 ? rowHeight / 2 : 999) : 20,
                         style: .continuous)
    }

    var body: some View {
        VStack(spacing: 0) {
            tabRow
            if let card {
                VStack(spacing: 0) {
                    // Full width, one pixel, the list's separator colour (as the reference app).
                    Rectangle()
                        .fill(Color(uiColor: .separator))
                        .frame(height: 1 / max(displayScale, 1))
                        .accessibilityHidden(true)
                    ChatCardContent(card: card,
                                    onTap: { ChatCards.perform(card) },
                                    onClose: { ChatCardsStore.shared.dismiss(card.id, uid: AuthService.shared.uid ?? "") })
                }
                // The panel grows (its clip shows more of the card as it does) while the card fades.
                .transition(.opacity)
            }
        }
        // The card stays inside the panel while the panel's height moves.
        .clipShape(panelShape)
        .modifier(FolderBarCapsule(shape: panelShape))
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 8)
        // In step with the list's inset (`setFolderBarInset`, 0.32 s ease in-out).
        .animation(.smooth(duration: 0.32), value: card)
        .onChange(of: selected) { _, _ in hop() }
    }

    /// The tabs themselves: one row, fitted or scrolled.
    private var tabRow: some View {
        ViewThatFits(in: .horizontal) {
            FolderTabsFitLayout {
                ForEach(folders) { f in tab(f, fill: true) }
            }
            .background(alignment: .topLeading) { lens(fitFrames) }
            .coordinateSpace(.named(Self.fitSpace))
            .onPreferenceChange(FolderTabFrames.self) { fitFrames = $0 }
            scrolling
        }
        .padding(4)
        .clipShape(Capsule())
        .dynamicTypeSize(...Self.typeCap)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
            if abs(h - rowHeight) > 0.5 { rowHeight = h }
        }
    }

    /// The tabs do not fit: natural widths, scrolled, the selected one kept in the middle.
    private var scrolling: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(folders) { f in tab(f, fill: false).id(f.id) }
                }
                .background(alignment: .topLeading) { lens(scrollFrames) }
                .coordinateSpace(.named(Self.scrollSpace))
                .onPreferenceChange(FolderTabFrames.self) { scrollFrames = $0 }
            }
            // The lifted lens grows past the row's top and bottom; the bar's capsule still clips.
            .scrollClipDisabled()
            .onAppear { proxy.scrollTo(selected, anchor: .center) }
            .onChange(of: selected) { _, id in
                if reduceMotion {
                    proxy.scrollTo(id, anchor: .center)
                } else {
                    withAnimation(.spring(response: 0.3, dampingFraction: 1)) { proxy.scrollTo(id, anchor: .center) }
                }
            }
            // The list of tabs or only their counts changed: back to the middle, no animation.
            .onChange(of: folders.map(\.id)) { _, _ in proxy.scrollTo(selected, anchor: .center) }
            .onChange(of: folders.map { stats[$0.id]?.unread ?? 0 }) { _, _ in
                proxy.scrollTo(selected, anchor: .center)
            }
        }
    }

    // MARK: The lens

    /// The reference app's resting lens tint: white 10% dark, black 7.5% light (stronger with
    /// Increase Contrast, our choice).
    private var lensTint: Color {
        let high = contrast == .increased
        return scheme == .dark ? Color.white.opacity(high ? 0.2 : 0.1)
                               : Color.black.opacity(high ? 0.15 : 0.075)
    }

    /// Where the lens is: on the selected tab, or under the finger while dragging (as wide as the
    /// tab under it, kept inside the row).
    private func lensRect(_ frames: [String: CGRect]) -> CGRect? {
        if let x = scrubX, let id = scrubId, let f = frames[id] {
            let lo = (frames.values.map(\.minX).min() ?? f.minX) + f.width / 2
            let hi = (frames.values.map(\.maxX).max() ?? f.maxX) - f.width / 2
            let cx = hi >= lo ? min(max(x, lo), hi) : f.midX
            return CGRect(x: cx - f.width / 2, y: f.minY, width: f.width, height: f.height)
        }
        return frames[selected]
    }

    /// The tap spring (slight overshoot), a tighter one that keeps up with a finger, and a short
    /// ease with Reduce Motion.
    private var moveAnimation: Animation {
        if reduceMotion { return .easeOut(duration: 0.15) }
        if scrubId != nil { return .interactiveSpring(response: 0.2, dampingFraction: 0.8) }
        return .spring(response: 0.35, dampingFraction: 0.75)
    }

    @ViewBuilder private func lens(_ frames: [String: CGRect]) -> some View {
        if let r = lensRect(frames) {
            let grow = lifted ? Self.liftGrow : 0
            Capsule()
                .fill(Color.clear)
                .glassEffect(.regular.tint(lensTint).interactive(), in: Capsule())
                .frame(width: r.width + grow * 2, height: r.height + grow * 2)
                // Wider and a little flatter while it travels, like a drop of liquid.
                .scaleEffect(x: stretch, y: 1 - (stretch - 1) * 0.5)
                .offset(x: r.minX - grow, y: r.minY - grow)
                .animation(moveAnimation, value: r)
                .animation(.spring(response: 0.25, dampingFraction: 1), value: lifted)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// A new tab was picked (tap, drag or the store): the lens lifts for 0.3 s and stretches out
    /// and back while the move spring carries it.
    private func hop() {
        guard !reduceMotion else { return }
        liftToken += 1
        let token = liftToken
        if scrubId == nil { lifted = true }
        withAnimation(.easeOut(duration: 0.12)) {
            stretch = 1.15
        } completion: {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) { stretch = 1 }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard token == liftToken, scrubId == nil else { return }
            lifted = false
        }
    }

    // MARK: Dragging the lens

    /// The tab whose frame holds `x`, else the nearest one.
    private func tabId(at x: CGFloat, _ frames: [String: CGRect]) -> String? {
        if let hit = frames.first(where: { $0.value.minX <= x && x < $0.value.maxX }) { return hit.key }
        return frames.min(by: { abs($0.value.midX - x) < abs($1.value.midX - x) })?.key
    }

    /// Carries the lens under the finger and picks the tab under it on release. `lensOnly`: start
    /// only on the selected tab (the scrolling row, where any other drag scrolls).
    private func scrub(_ space: String, _ frames: [String: CGRect], lensOnly: Bool) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(space))
            .onChanged { v in
                if scrubId == nil {
                    if lensOnly {
                        guard let f = frames[selected],
                              f.insetBy(dx: -4, dy: -8).contains(v.startLocation) else { return }
                    }
                    liftToken += 1
                    Haptics.prepare()
                    if !reduceMotion { lifted = true }
                    scrubId = tabId(at: v.startLocation.x, frames) ?? selected
                }
                if let id = tabId(at: v.location.x, frames), id != scrubId {
                    scrubId = id
                    UISelectionFeedbackGenerator().selectionChanged()
                }
                scrubX = v.location.x
            }
            .onEnded { _ in
                guard let id = scrubId else { return }
                scrubId = nil
                scrubX = nil
                lifted = false
                // Always called, the selected tab too: it also clears a filter picked in the Chats
                // menu (the store ignores a select of the tab already selected).
                onSelect(id)
            }
    }

    // MARK: Tabs

    private func tab(_ f: ChatFolder, fill: Bool) -> some View {
        let on = f.id == selected
        let n = stats[f.id]?.unread ?? 0
        let maxW: CGFloat? = fill ? .infinity : nil
        let space = fill ? Self.fitSpace : Self.scrollSpace
        let frames = fill ? fitFrames : scrollFrames
        // A tap on the selected tab still goes through: on All Chats it clears the menu's filter.
        return Button { onSelect(f.id) } label: {
            HStack(spacing: 6) {
                Text(f.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if n > 0 { badge(n) }
            }
            // The same colour in and out of the lens, as the reference app draws it.
            .foregroundStyle(Color(uiColor: .label))
            .padding(.vertical, 6)
            .padding(.horizontal, 16)
            .frame(maxWidth: maxW)
            // The lens is drawn once, behind the row (`lens`); a tab only says where it is.
            .background {
                GeometryReader { g in
                    Color.clear.preference(key: FolderTabFrames.self,
                                           value: [f.id: g.frame(in: .named(space))])
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        // The system menu: liquid glass on iOS 26, like every other menu in the app. Each glyph
        // carries its own ink (`MenuIcon(ink:)`), or UIKit paints it the presenting view's blue.
        .contextMenu { menu(f) }
        .contentShape(.contextMenuPreview, Capsule())
        // Tabs that fit: a drag from any tab, alongside the tab's own tap. Scrolling tabs: only
        // the selected one, and it takes the drag so the row does not scroll under it.
        .simultaneousGesture(scrub(space, frames, lensOnly: false), including: fill ? .all : .subviews)
        .gesture(scrub(space, frames, lensOnly: true), including: (!fill && on) ? .all : .subviews)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityValue(n > 0 ? "\(n) unread" : "")
    }

    /// The accent badge, on every tab. Height = ceil(caption1 line × 1.25), width at least the
    /// height, side padding half the height rounded up to an even number, fully round.
    private func badge(_ n: Int) -> some View {
        let size = min(typeSize, Self.typeCap)
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
        let line = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits).lineHeight
        let h = ceil(line * 1.25)
        let side = ceil(h * 0.5 / 2) * 2 / 2
        return Text(n > 99 ? "99+" : "\(n)")
            .font(.caption)
            .monospacedDigit()
            .lineLimit(1)
            .foregroundStyle(Color.onFariinAction)
            .padding(.horizontal, side)
            .frame(minWidth: h)
            .frame(height: h)
            .background(Capsule().fill(Color.fariinAction))
            .transaction { $0.animation = nil }
    }

    @ViewBuilder private func menu(_ f: ChatFolder) -> some View {
        let s = stats[f.id] ?? ChatFolderStats()
        if s.readable > 0 {
            Button { actions.markRead(f) } label: {
                Label { Text("Mark All as Read") } icon: { MenuIcon("ic_read_all", ink: .label) }
            }
        }
        // Hidden on an empty folder: there is nothing to mute.
        if s.total > 0 {
            if s.muted == s.total {
                Button { actions.unmute(f) } label: {
                    Label { Text("Unmute All") } icon: { MenuIcon("ic_menu_unmute", ink: .label) }
                }
            } else {
                // The same durations as a chat's own Mute menu.
                Menu {
                    Button("Mute for 1 hour") { actions.mute(f, 1) }
                    Button("Mute for 8 hours") { actions.mute(f, 8) }
                    Button("Mute for 1 week") { actions.mute(f, 168) }
                    Button("Mute Always") { actions.mute(f, nil) }
                } label: {
                    Label { Text("Mute All") } icon: { MenuIcon("ic_menu_mute", ink: .label) }
                }
            }
        }
        if f.kind == .all {
            Button { actions.manage() } label: {
                Label { Text("Folder Settings") } icon: { MenuIcon(system: "folder", ink: .label) }
            }
        } else {
            Button { actions.edit(f) } label: {
                Label { Text("Edit Folder") } icon: { MenuIcon(system: "pencil", ink: .label) }
            }
        }
    }
}

/// The tabs when they fit: the width shared, equal when the widest tab times the count fits,
/// otherwise in proportion to each tab's own width. Its ideal width is the sum of the tabs' own,
/// which is what `ViewThatFits` compares, so a row that does not fit falls back to the scroll.
struct FolderTabsFitLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let sum = sizes.reduce(CGFloat(0)) { $0 + $1.width }
        let h = sizes.map(\.height).max() ?? 0
        guard let w = proposal.width, w.isFinite else { return CGSize(width: sum, height: h) }
        return CGSize(width: w, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let ideal = subviews.map { $0.sizeThatFits(.unspecified).width }
        let total = bounds.width
        let count = CGFloat(subviews.count)
        let widest = ideal.max() ?? 0
        let sum = ideal.reduce(0, +)
        let widths: [CGFloat]
        if widest * count <= total {
            widths = ideal.map { _ in total / count }
        } else if sum > 0 {
            widths = ideal.map { $0 * total / sum }
        } else {
            widths = ideal
        }
        var x = bounds.minX
        for (i, s) in subviews.enumerated() {
            s.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                    proposal: ProposedViewSize(width: widths[i], height: bounds.height))
            x += widths[i]
        }
    }
}

/// Each folder tab's frame in its row, keyed by folder id. Merged: each tab sends one entry.
private struct FolderTabFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// The one capsule behind all tabs: regular glass on iOS 26 (not interactive: the tabs are the
/// controls), a solid raised capsule with a soft shadow before it.
private struct FolderBarCapsule: ViewModifier {
    /// A capsule with the tabs alone, radius 20 with the chat list card under them.
    let shape: RoundedRectangle

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(
                shape
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
                    .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
            )
        }
    }
}

/// The chips' numbers and menu facts, made once per change of the chat list or the folders (the
/// chat list's body runs on every typing dot). A plain class in `@State`, like `ChatListVisibleMemo`.
/// Badge rule (gap G11, decided): the chip counts unread CHATS, never muted ones, the same rule as
/// the Chats tab badge, whatever the folder's Include Muted switch says.
final class ChatFolderCountMemo {
    private var key: (Int, [ChatFolder], String, Conversation?)?
    private var value: [String: ChatFolderStats] = [:]

    /// `list` is the chat list's conversations; `official` is the official channel's row, which the
    /// list shows next to them (it is not in `repo.conversations`), so it is counted here too.
    @MainActor
    func stats(list: [Conversation], official: Conversation?, version: Int, folders: [ChatFolder],
               me: String) -> [String: ChatFolderStats] {
        if let k = key, k.0 == version, k.1 == folders, k.2 == me, k.3 == official { return value }
        let list = list + [official].compactMap { $0 }
        let now = Date().timeIntervalSince1970 * 1000
        let shown = list.filter { c in
            !c.isCleared(me) && !c.isArchived(me)
                && MessageRequests.stance(c, myUid: me) != .incoming
                && (Flags.groupsEnabled || !c.isGroup)
        }
        var out: [String: ChatFolderStats] = [:]
        for f in folders {
            var s = ChatFolderStats()
            for c in shown where f.contains(c, me: me, nowMs: now) {
                let muted = c.isMuted(me, now: now)
                let unread = !c.isBlockedByMe(me) && c.hasUnreadMark(me)
                s.total += 1
                if muted { s.muted += 1 }
                if unread { s.readable += 1 }
                if unread && !muted { s.unread += 1 }
            }
            out[f.id] = s
        }
        key = (version, folders, me, official)
        value = out
        return out
    }
}
