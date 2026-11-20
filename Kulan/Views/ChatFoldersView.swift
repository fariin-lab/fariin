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
/// the reference app's tabs, studied). A glass pill per tab read as loose buttons, grey text and a
/// faint fill hid the selected one, and the weight change made widths jump. Now: one glass capsule
/// behind all tabs, every label `.label` and semibold, the selected tab a grey capsule fill that
/// swaps at once, accent badges on every tab, widths shared when the tabs fit (equal, else
/// proportional), a scroll that centres the selected tab only when they do not.
struct ChatFolderBar: View {
    let folders: [ChatFolder]
    let selected: String
    let stats: [String: ChatFolderStats]
    let actions: ChatFolderBarActions
    let onSelect: (String) -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    /// A first guess at the bar's height, used only until the chat list has measured the real one
    /// (`ChatsView.folderBarMeasured`): 4 + 4 + a 6/6-padded subheadline line + 4 + 8.
    static let slotHeight: CGFloat = 54
    /// The tabs' text size stops growing here (our choice).
    static let typeCap: DynamicTypeSize = .accessibility1

    var body: some View {
        ViewThatFits(in: .horizontal) {
            FolderTabsFitLayout {
                ForEach(folders) { f in tab(f, fill: true) }
            }
            scrolling
        }
        .padding(4)
        .clipShape(Capsule())
        .modifier(FolderBarCapsule())
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .dynamicTypeSize(...Self.typeCap)
    }

    /// The tabs do not fit: natural widths, scrolled, the selected one kept in the middle.
    private var scrolling: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(folders) { f in tab(f, fill: false).id(f.id) }
                }
            }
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

    /// #787880 at 16% light / 32% dark, 26% / 42% with Increase Contrast.
    private var selectedFill: Color {
        let dark = scheme == .dark
        let high = contrast == .increased
        let alpha: Double = dark ? (high ? 0.42 : 0.32) : (high ? 0.26 : 0.16)
        return Color(red: 120 / 255, green: 120 / 255, blue: 128 / 255).opacity(alpha)
    }

    private func tab(_ f: ChatFolder, fill: Bool) -> some View {
        let on = f.id == selected
        let n = stats[f.id]?.unread ?? 0
        let maxW: CGFloat? = fill ? .infinity : nil
        return Button { if !on { onSelect(f.id) } } label: {
            HStack(spacing: 6) {
                Text(f.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if n > 0 { badge(n) }
            }
            .foregroundStyle(Color(uiColor: .label))
            .padding(.vertical, 6)
            .padding(.horizontal, 16)
            .frame(maxWidth: maxW)
            .background { Capsule().fill(on ? selectedFill : Color.clear) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        // The system menu: liquid glass on iOS 26, like every other menu in the app. Each glyph
        // carries its own ink (`MenuIcon(ink:)`), or UIKit paints it the presenting view's blue.
        .contextMenu { menu(f) }
        .contentShape(.contextMenuPreview, Capsule())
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

/// The one capsule behind all tabs: regular glass on iOS 26 (not interactive: the tabs are the
/// controls), a solid raised capsule with a soft shadow before it.
private struct FolderBarCapsule: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content.background(
                Capsule()
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
                    .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
            )
        }
    }
}

/// The header's backing behind the folder tabs (owner 2026-11-20: rows readable through and between
/// the glass pills while scrolling). The tabs sit in the header area, so rows going under them get
/// the bar material, from the top of the screen down through the tabs and fading out just below
/// them, like the navigation bar's own soft edge. Shown only while rows are under the header: at
/// rest the list starts below the tabs and the header looks as it did without them.
struct ChatFolderBarBacking: View {
    let visible: Bool
    /// The soft edge under the tabs.
    static let fade: CGFloat = 10

    var body: some View {
        Rectangle()
            .fill(.bar)
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.fade)
                }
            }
            .padding(.bottom, -Self.fade)
            .ignoresSafeArea(.container, edges: .top)
            .opacity(visible ? 1 : 0)
            .animation(.easeOut(duration: 0.2), value: visible)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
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
