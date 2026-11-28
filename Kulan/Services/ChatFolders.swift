import Foundation
import FirebaseFunctions
import FirebaseCore
import FirebaseAuth
import SwiftUI

/// FARIIN PLUS: CHAT FOLDERS (feature `chatFolders`, owner 2026-11-19).
///
/// Chats sorted into folders that show as chips at the top of the chat list, in the person's own
/// order. The layout idea is the reference app's: All Chats always first, then folders made of whole
/// chat types plus chats picked one by one, minus chats left out. The suggested folders (1:1, Unread,
/// Groups, Channels) are only templates: adding one makes an ordinary folder the person can rename
/// and change like any other (round 2, 2026-11-19). "Unread" is only the Only Show Unread switch,
/// never a chat type of its own.
///
/// WHERE THEY LIVE: `plusFolders/{uid}` on the server, written only by `plusFoldersSet` and read
/// only by `plusFoldersGet` (functions-admin), so they follow the person to every phone. A copy is
/// kept on this phone per account for an instant start; the server's copy wins unless this phone has
/// a change it could not send yet.
///
/// WHO SEES THEM (owner 2026-11-28: "users can use this for free, but when they want to make their
/// own custom folder, that is premium"): EVERYONE may open Chat Folders, add the suggested folders,
/// see and use the tabs, reorder and delete. Making a folder of one's own and changing which chats a
/// folder holds needs Plus (`featureOn`). The server takes saves only from Plus (`plusFoldersSet`
/// refuses everyone else), so for anyone else the list lives in this phone's copy only and goes up
/// when Plus is on (merged by folder id, see `mergeRemote`). When Plus ends nothing is deleted: the
/// person's own folders stay on the tabs, read-only, and are editable again when Plus comes back.
struct ChatFolder: Codable, Equatable, Hashable, Identifiable {
    /// Only `.all` and `.custom` are made now. The other kinds are folders saved before round 2;
    /// `normalized()` turns each into the custom folder it meant, on every read.
    enum Kind: String, Codable, CaseIterable {
        case all, direct, unread, groups, channels, custom
    }
    /// Whole kinds of chat a custom folder takes in. `.unread` is only read from old saves
    /// (`normalized()` turns it into the switch); the picker never offers it.
    enum ChatType: String, Codable, CaseIterable {
        case direct, groups, channels, unread
        static let pickable: [ChatType] = [.direct, .groups, .channels]
    }

    var id: String
    var name: String
    var kind: Kind
    var types: [ChatType] = []
    var include: [String] = []
    var exclude: [String] = []
    var unreadOnly = false
    var includeMuted = true

    static let maxFolders = 20
    /// Characters as a person sees them (Swift `Character`, one grapheme cluster). The server counts
    /// the same unit (`Intl.Segmenter`), so a name the editor allows is never refused there.
    static let nameMax = 32
    /// Code points, the server's second cap: one "character" can hold many.
    static let nameRawMax = 128
    static let chatsMax = 200

    static let allChats = ChatFolder(id: "all", name: "All Chats", kind: .all)

    /// A suggested folder on the Chat Folders page: a template, not a folder. "Add" makes an
    /// ordinary custom folder from it (`make()`); it is offered again once no folder has its rule.
    struct Suggestion: Identifiable {
        let id: String
        let name: String
        let types: [ChatType]
        let unreadOnly: Bool
        let icon: (name: String, system: Bool)
        let summary: String

        func make() -> ChatFolder {
            ChatFolder(id: ChatFolder.newId(), name: name, kind: .custom, types: types, unreadOnly: unreadOnly)
        }

        /// The folder still has exactly this rule: these types, this switch, no chats picked or left out.
        func matches(_ f: ChatFolder) -> Bool {
            f.kind == .custom && f.include.isEmpty && f.exclude.isEmpty
                && Set(f.types) == Set(types) && f.unreadOnly == unreadOnly
        }
    }

    /// The suggestions, in that order.
    static let suggestions: [Suggestion] = [
        Suggestion(id: "direct", name: "1:1 Chats", types: [.direct], unreadOnly: false,
                   icon: ("person.fill", true), summary: "Only chats with one person"),
        Suggestion(id: "unread", name: "Unread", types: [.direct, .groups, .channels], unreadOnly: true,
                   icon: ("ic_menu_unread", false), summary: "Chats with unread messages"),
        Suggestion(id: "groups", name: "Groups", types: [.groups], unreadOnly: false,
                   icon: ("ic_gs_group_type", false), summary: "Only group chats"),
        Suggestion(id: "channels", name: "Channels", types: [.channels], unreadOnly: false,
                   icon: ("megaphone", true), summary: "Only channels"),
    ]

    /// The suggestion this folder still is, if any (it keeps that one's icon and grey line).
    var suggestion: Suggestion? { Self.suggestions.first { $0.matches(self) } }

    /// A name cleaned the way the server cleans it: control characters and line breaks become
    /// spaces, runs of spaces become one, ends trimmed, then cut to `nameMax` characters and
    /// `nameRawMax` code points. Empty when nothing is left.
    static func cleanName(_ raw: String) -> String {
        let space: Unicode.Scalar = " "
        var scalars = String.UnicodeScalarView()
        for u in raw.unicodeScalars {
            let v = u.value
            scalars.append(v < 32 || v == 127 || v == 0x2028 || v == 0x2029 ? space : u)
        }
        let collapsed = String(scalars).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        var out = String(collapsed.prefix(nameMax))
        while out.unicodeScalars.count > nameRawMax { out.removeLast() }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// Folders saved before round 2, read as what they meant: a preset kind becomes the custom
    /// folder with that rule (same id, same name), and the old "Unread" chat type becomes the
    /// Only Show Unread switch.
    func normalized() -> ChatFolder {
        var f = self
        switch kind {
        case .all, .custom: break
        case .direct: f.kind = .custom; f.types = [.direct]
        case .groups: f.kind = .custom; f.types = [.groups]
        case .channels: f.kind = .custom; f.types = [.channels]
        case .unread: f.kind = .custom; f.types = [.direct, .groups, .channels]; f.unreadOnly = true
        }
        if f.kind == .custom, f.types.contains(.unread) {
            let rest = f.types.filter { $0 != .unread }
            if rest.isEmpty {
                // "Unread" was the only type: every unread chat, which is now the switch.
                f.types = [.direct, .groups, .channels]
                f.unreadOnly = true
            } else {
                f.types = rest
            }
        }
        return f
    }

    /// A new id for a custom folder.
    static func newId() -> String {
        "f" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
    }

    /// The grey line under the name on the Chat Folders page.
    var summary: String? {
        switch kind {
        case .all: return nil
        case .direct, .unread, .groups, .channels: return normalized().summary
        case .custom:
            if let s = suggestion { return s.summary }
            var parts: [String] = []
            if !types.isEmpty { parts.append(types.count == 1 ? "1 Chat Type" : "\(types.count) Chat Types") }
            if !include.isEmpty { parts.append(include.count == 1 ? "1 Chat" : "\(include.count) Chats") }
            if !exclude.isEmpty { parts.append(exclude.count == 1 ? "1 Chat Excluded" : "\(exclude.count) Chats Excluded") }
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        }
    }

    /// The folder's icon: the same glyphs the chat list's filter menu uses where it has one.
    var icon: (name: String, system: Bool) {
        switch kind {
        case .all: return ("ic_menu_read", false)
        case .direct, .unread, .groups, .channels: return normalized().icon
        case .custom: return suggestion?.icon ?? ("folder", true)
        }
    }

    /// One of the folder's chat types takes this chat in.
    @MainActor func typeTakes(_ c: Conversation, me: String) -> Bool {
        let isChannel = c.isChannel || OfficialChannel.isOfficial(c.id)
        let isDirect = !c.isGroup && !isChannel
        let isGroup = c.isGroup && !isChannel
        return types.contains { t in
            switch t {
            case .direct: return isDirect
            case .groups: return isGroup
            case .channels: return isChannel
            case .unread: return !c.isBlockedByMe(me) && c.hasUnreadMark(me)   // old saves only
            }
        }
    }

    /// The folder takes this chat in at all, before the two switches: picked by hand or by a type,
    /// and not left out. "Add to Folder" ticks a folder by this and "Remove from This Folder" is
    /// offered by it, so neither depends on whether the chat happens to be unread right now.
    @MainActor func covers(_ c: Conversation, me: String) -> Bool {
        let f = normalized()
        switch f.kind {
        case .all: return true
        case .custom:
            if f.exclude.contains(c.id) { return false }
            return f.include.contains(c.id) || f.typeTakes(c, me: me)
        default: return false
        }
    }

    /// Does this chat show in the folder now. The reference app's rule:
    /// (picked by hand OR taken by a type) AND NOT left out AND (unread, when Only Show Unread is
    /// on) AND (not muted, when Include Muted is off). The two switches apply to EVERY chat in the
    /// folder, the hand-picked ones too (gap G4: they used to skip them).
    @MainActor func contains(_ c: Conversation, me: String, nowMs: Double) -> Bool {
        let f = normalized()
        if f.kind == .all { return true }
        guard f.covers(c, me: me) else { return false }
        if f.unreadOnly && (c.isBlockedByMe(me) || !c.hasUnreadMark(me)) { return false }
        if !f.includeMuted && c.isMuted(me, now: nowMs) { return false }
        return true
    }

    // MARK: - Server shape

    var dict: [String: Any] {
        ["id": id, "name": name, "kind": kind.rawValue, "types": types.map(\.rawValue),
         "include": include, "exclude": exclude, "unreadOnly": unreadOnly, "includeMuted": includeMuted]
    }

    init(id: String, name: String, kind: Kind, types: [ChatType] = [], include: [String] = [],
         exclude: [String] = [], unreadOnly: Bool = false, includeMuted: Bool = true) {
        self.id = id; self.name = name; self.kind = kind; self.types = types
        self.include = include; self.exclude = exclude
        self.unreadOnly = unreadOnly; self.includeMuted = includeMuted
    }

    init?(dict d: [String: Any]) {
        guard let id = d["id"] as? String, !id.isEmpty,
              let name = d["name"] as? String, !name.isEmpty,
              let kind = (d["kind"] as? String).flatMap(Kind.init(rawValue:)) else { return nil }
        self.init(id: id, name: name, kind: kind,
                  types: ((d["types"] as? [String]) ?? []).compactMap(ChatType.init(rawValue:)),
                  include: (d["include"] as? [String]) ?? [],
                  exclude: (d["exclude"] as? [String]) ?? [],
                  unreadOnly: (d["unreadOnly"] as? Bool) ?? false,
                  includeMuted: (d["includeMuted"] as? Bool) ?? true)
        self = normalized()
    }

    static func list(_ any: Any?) -> [ChatFolder] {
        ((any as? [Any]) ?? []).compactMap { ($0 as? [String: Any]).flatMap(ChatFolder.init(dict:)) }
    }
}

@MainActor @Observable
final class ChatFoldersStore {
    static let shared = ChatFoldersStore()

    /// The folders in their order, All Chats first. Empty until this account has saved any (or
    /// while nothing is known): the chat list then has nothing to show but its usual filter.
    private(set) var folders: [ChatFolder] = []
    /// The chip chosen on the chat list. Kept per account on this phone.
    private(set) var selectedId = ChatFolder.allChats.id
    /// A save the server refused with a reason the person can act on. The edit itself is kept.
    var saveError: String?
    /// A short line for the bar over the tab bar ("Added to Work"), cleared after a moment.
    private(set) var notice: String?

    @ObservationIgnored private var uid: String?
    /// This phone has a change the server has not taken yet.
    @ObservationIgnored private var dirty = false
    /// Every local change gets the next number; a server answer to an older save never overwrites it.
    @ObservationIgnored private var editSeq = 0
    /// The edit the server refused as invalid: not sent again until the person changes something.
    @ObservationIgnored private var refusedSeq: Int?
    /// The list as the server last gave it, and its `updatedAt` (gap G10). Saves send that time as
    /// `baseUpdatedAt`; when another phone saved since, the server refuses with its list and this
    /// phone merges by folder id against `base` before sending again.
    @ObservationIgnored private var base: [ChatFolder] = []
    @ObservationIgnored private var baseAt: Double?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var lastFetchAt: Date?
    @ObservationIgnored private var fetching = false

    private init() {
        // The tabs on the FIRST frame (owner 2026-11-28: "the folder bar appears late after the app
        // opens"). The phone's copy was only read on the first `refresh()` (a `.task`, after the
        // first frame) and the tabs also waited for PlusStore's first server answer. Like the
        // reference app, which draws its folder tabs from its cached state: the signed-in account's
        // copy is read here, before the chat list draws; the server answer then corrects it quietly.
        if FirebaseApp.app() != nil, let me = Auth.auth().currentUser?.uid, !me.isEmpty { switchTo(me) }
    }

    // MARK: - Who sees them

    private var plus: PlusStore { PlusStore.shared }

    /// Own folders may be made and any folder's chats changed (Plus, or the panel's "free").
    /// Suggested folders, tabs, order and delete need none of this (owner 2026-11-28).
    var featureOn: Bool { plus.visible && plus.state("chatFolders") == .on }
    /// Plus is shown to this account and own folders are locked: "Create a Folder" opens the locked
    /// Plus sheet. When Plus is not shown to the account at all the row is hidden instead (owner
    /// 2026-11-28: no gate for something they cannot buy).
    var customLocked: Bool { plus.visible && plus.state("chatFolders") == .locked }
    /// The server knows this account's folders (`plusFoldersGet` answers only while Plus is shown
    /// and the feature is not "off"). Everyone else keeps them on this phone only.
    var serverSync: Bool { plus.visible && plus.state("chatFolders") != .off }
    /// Changes when what may be done with the server changes: the chat list asks again then.
    var syncKey: Int { featureOn ? 2 : (serverSync ? 1 : 0) }
    /// The person has folders to show: more than All Chats (free for everyone, owner 2026-11-28).
    /// The Chats menu then offers Show / Hide Folder Tabs in place of its filter list.
    var hasFolders: Bool { folders.count > 1 }
    /// The tab row is on the chat list: folders to show and the tabs not hidden from the Chats menu
    /// (owner 2026-11-20: tabs come by themselves with the first folder; the menu only shows or
    /// hides them).
    var active: Bool { hasFolders && !tabsHidden }
    /// The Chats menu's filters that are already a tab (owner 2026-11-20): 1 Unread, 2 Groups,
    /// 3 Channels, as the menu numbers them. Matched by RULE, never by name: a folder whose chat
    /// types and Only Show Unread switch are exactly that filter's, with no chats picked or left out
    /// (`Suggestion.matches`), so a renamed "Unread" folder still counts and an edited one does not.
    /// Empty while the tabs are hidden, so the menu keeps every filter then.
    var menuFiltersTaken: Set<Int> {
        guard active else { return [] }
        var out = Set<Int>()
        for f in folders {
            switch f.suggestion?.id ?? "" {
            case "unread": out.insert(1)
            case "groups": out.insert(2)
            case "channels": out.insert(3)
            default: break
            }
        }
        return out
    }

    /// Hidden from the Chats menu. Per account on this phone; default shown.
    private(set) var tabsHidden = false

    func setTabsHidden(_ hidden: Bool) {
        guard tabsHidden != hidden else { return }
        tabsHidden = hidden
        // Hidden tabs: the list is All Chats, never a folder that cannot be seen.
        if hidden, selectedId != ChatFolder.allChats.id {
            selectedId = ChatFolder.allChats.id
            writeCache()
        }
        if let uid { UserDefaults.standard.set(hidden, forKey: Self.tabsHiddenKey(uid)) }
    }

    private static func tabsHiddenKey(_ uid: String) -> String { "chatFolderTabs.hidden." + uid }

    /// The chosen folder, nil for All Chats or while folders are not in use.
    var current: ChatFolder? {
        guard active else { return nil }
        return folders.first { $0.id == selectedId && $0.kind != .all }
    }

    /// The folders a chat can be added to or taken out of (all but All Chats).
    var customFolders: [ChatFolder] { folders.filter { $0.kind != .all } }

    /// Room for one more folder (a suggested one is free; own folders also check `featureOn`).
    var canAddFolder: Bool { max(folders.count, 1) < ChatFolder.maxFolders }

    // MARK: - Account

    /// Brings in this account's copy from the phone (once per account), then asks the server when
    /// the last answer is more than `maxAge` old. Cheap to call from any screen that shows folders.
    func refresh(maxAge: TimeInterval = 300) {
        guard let me = AuthService.shared.uid, !me.isEmpty else { return }
        if uid != me { switchTo(me) }
        // Not known to the server for this account (owner 2026-11-28): the phone's copy is the list.
        guard serverSync else { return }
        if let at = lastFetchAt, Date().timeIntervalSince(at) < maxAge, !dirty { return }
        fetch()
    }

    /// Sign-out (SessionWipe): nothing of the last account's folders stays in memory or on disk.
    func clear() {
        // Every account's copy, not only the one in memory: a copy from an earlier launch may be on
        // the phone even when this launch never opened the folders.
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix(Self.cachePrefix) || key.hasPrefix("chatFolderTabs.") {
            defaults.removeObject(forKey: key)
        }
        uid = nil
        saveTask?.cancel(); saveTask = nil
        dirty = false
        refusedSeq = nil
        base = []; baseAt = nil
        lastFetchAt = nil
        editSeq += 1
        if !folders.isEmpty { folders = [] }
        if selectedId != ChatFolder.allChats.id { selectedId = ChatFolder.allChats.id }
        if tabsHidden { tabsHidden = false }
        saveError = nil
        notice = nil
    }

    private func switchTo(_ me: String) {
        saveTask?.cancel(); saveTask = nil
        uid = me
        lastFetchAt = nil
        editSeq += 1
        refusedSeq = nil
        let cached = Self.readCache(me)
        folders = cached?.folders ?? []
        // The chosen tab lives in memory only (owner 2026-11-20, tabs redesign): every launch and
        // every account switch opens on All Chats.
        selectedId = ChatFolder.allChats.id
        tabsHidden = UserDefaults.standard.bool(forKey: Self.tabsHiddenKey(me))
        dirty = cached?.dirty ?? false
        base = cached?.base ?? []
        baseAt = cached?.baseAt
    }

    func select(_ id: String) {
        guard selectedId != id else { return }
        selectedId = id
        writeCache()
    }

    /// A short line in the bar over the tab bar, gone after two seconds.
    func say(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    // MARK: - Changes (the page calls these; each one saves)

    /// The list as it should be. All Chats is put back first if it went missing.
    func setFolders(_ list: [ChatFolder]) {
        var next = list.filter { $0.kind != .all }
        next.insert(folders.first(where: { $0.kind == .all }) ?? .allChats, at: 0)
        if next.count > ChatFolder.maxFolders { next = Array(next.prefix(ChatFolder.maxFolders)) }
        guard next != folders else { return }
        folders = next
        if !folders.contains(where: { $0.id == selectedId }) { selectedId = ChatFolder.allChats.id }
        editSeq += 1
        dirty = true
        writeCache()
        scheduleSave()
    }

    func upsert(_ f: ChatFolder) {
        var list = folders.isEmpty ? [.allChats] : folders
        if let i = list.firstIndex(where: { $0.id == f.id }) { list[i] = f } else { list.append(f) }
        setFolders(list)
    }

    func remove(_ id: String) {
        guard id != ChatFolder.allChats.id else { return }
        setFolders(folders.filter { $0.id != id })
    }

    func move(from: IndexSet, to: Int) {
        // All Chats stays first: the rows after it move among themselves.
        var rest = Array(folders.dropFirst())
        let src = IndexSet(from.compactMap { $0 >= 1 ? $0 - 1 : nil })
        rest.move(fromOffsets: src, toOffset: max(0, to - 1))
        setFolders([folders.first ?? .allChats] + rest)
    }

    /// Suggestions no folder has the exact rule of (gap G5: hidden by rule, not by kind, so renaming
    /// a suggested folder keeps it hidden and changing its chats brings the suggestion back).
    var missingSuggestions: [ChatFolder.Suggestion] {
        ChatFolder.suggestions.filter { s in
            !folders.contains { s.matches($0) }
                && (s.id != "groups" || Flags.groupsEnabled)
        }
    }

    /// "Add" on a suggestion: an ordinary folder with its rule. A second tap while the first is
    /// still on screen finds the folder already there and adds nothing (gap G12).
    func addSuggestion(_ s: ChatFolder.Suggestion) {
        guard canAddFolder, !folders.contains(where: { s.matches($0) }) else { return }
        upsert(s.make())
    }

    /// Long-press a chat > Add to Folder > a folder (gap G2). Picked by hand, and taken off the
    /// folder's left-out list. Says what happened.
    func add(chat c: Conversation, to folderId: String, me: String) {
        guard featureOn, var f = folders.first(where: { $0.id == folderId }), f.kind == .custom else { return }
        if f.covers(c, me: me) { say("Already in \(f.name)"); return }
        f.exclude.removeAll { $0 == c.id }
        if !f.include.contains(c.id) {
            guard f.include.count < ChatFolder.chatsMax else { say("\(f.name) is full"); return }
            f.include.append(c.id)
        }
        upsert(f)
        say("Added to \(f.name)")
    }

    /// Long-press a chat inside a folder > Remove from This Folder (gap G3). Off the hand-picked
    /// list; when one of the folder's types still takes it in, onto the left-out list so it stays out.
    func remove(chat c: Conversation, from folderId: String, me: String) {
        guard featureOn, var f = folders.first(where: { $0.id == folderId }), f.kind == .custom else { return }
        f.include.removeAll { $0 == c.id }
        if f.typeTakes(c, me: me), !f.exclude.contains(c.id) {
            guard f.exclude.count < ChatFolder.chatsMax else { say("\(f.name) is full"); return }
            f.exclude.append(c.id)
        }
        upsert(f)
        say("Removed from \(f.name)")
    }

    // MARK: - Server

    private func fetch() {
        guard let me = uid, !fetching else { return }
        fetching = true
        let seq = editSeq
        Task { @MainActor [weak self] in
            let r = try? await Functions.functions(region: "me-central1")
                .httpsCallable("plusFoldersGet").call([String: Any]())
            guard let self else { return }
            self.fetching = false
            guard self.uid == me, let d = r?.data as? [String: Any] else { return }
            self.lastFetchAt = Date()
            let list = ChatFolder.list(d["folders"])
            let at = (d["updatedAt"] as? NSNumber)?.doubleValue ?? 0
            // A change made here while the answer was on its way, or one never sent: it goes up,
            // merged with whatever another phone saved meanwhile (the save sends the base it knew).
            if self.dirty || seq != self.editSeq {
                if self.baseAt == nil || at > (self.baseAt ?? 0) { self.mergeRemote(list, at: at) }
                if self.featureOn { self.scheduleSave(after: 0) }
                return
            }
            self.base = list
            self.baseAt = at
            if list != self.folders {
                self.folders = list
                if !list.contains(where: { $0.id == self.selectedId }) { self.selectedId = ChatFolder.allChats.id }
            }
            self.writeCache()
        }
    }

    /// Another phone saved since this one last looked (gap G10). Folder by folder: one this phone
    /// changed (added, edited or deleted since `base`) keeps this phone's version; every other folder
    /// takes the server's. A folder deleted on either side stays deleted. The order is this phone's
    /// when it moved folders, otherwise the server's, with this phone's new folders at the end.
    private func mergeRemote(_ remote: [ChatFolder], at: Double) {
        let local = folders
        let baseById = Dictionary(base.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let localById = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let remoteById = Dictionary(remote.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let allIds = Set(baseById.keys).union(localById.keys).union(remoteById.keys)

        var merged: [String: ChatFolder] = [:]
        for id in allIds {
            let b = baseById[id], l = localById[id], r = remoteById[id]
            let changedHere = l != b
            if changedHere {
                // Deleted here: gone. Added here: kept. Edited here: kept, unless the other phone
                // deleted it (a delete beats an edit, as in the reference app).
                if let l, !(b != nil && r == nil) { merged[id] = l }
            } else if let r {
                merged[id] = r
            }
        }

        let common = { (list: [ChatFolder]) in list.map(\.id).filter { baseById[$0] != nil && localById[$0] != nil } }
        let movedHere = common(local) != common(base)
        let first = movedHere ? local.map(\.id) : remote.map(\.id)
        let second = movedHere ? remote.map(\.id) : local.map(\.id)
        var order: [String] = []
        for id in first + second where merged[id] != nil && !order.contains(id) { order.append(id) }

        var next = order.compactMap { merged[$0] }
        next.removeAll { $0.kind == .all }
        let allChats = remote.first(where: { $0.kind == .all }) ?? local.first(where: { $0.kind == .all }) ?? .allChats
        next.insert(allChats, at: 0)
        if next.count > ChatFolder.maxFolders { next = Array(next.prefix(ChatFolder.maxFolders)) }

        base = remote
        baseAt = at
        if next != folders {
            folders = next
            if !folders.contains(where: { $0.id == selectedId }) { selectedId = ChatFolder.allChats.id }
        }
        editSeq += 1
        dirty = true
        writeCache()
    }

    private func scheduleSave(after delay: Double = 0.8) {
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled, let self else { return }
            await self.send()
        }
    }

    private func send() async {
        guard let me = uid, featureOn, dirty else { return }
        let seq = editSeq
        // Refused as invalid before and not changed since: sending it again would only fail again.
        if refusedSeq == seq { return }
        // Nothing but All Chats: the server needs a list, and that list is just All Chats.
        let list = folders.isEmpty ? [ChatFolder.allChats] : folders
        var payload: [String: Any] = ["folders": list.map(\.dict)]
        // Always send a base. With none (the server list never arrived here: offline, still loading,
        // a reinstall) 0 means "I have seen nothing": the server refuses with STALE whenever it
        // holds a list, and mergeRemote keeps this phone's additions next to the other phone's
        // folders. Sending no base at all would overwrite every folder saved from another phone.
        payload["baseUpdatedAt"] = baseAt ?? 0
        do {
            let r = try await Functions.functions(region: "me-central1")
                .httpsCallable("plusFoldersSet").call(payload)
            guard uid == me else { return }
            saveError = nil
            lastFetchAt = Date()
            let d = r.data as? [String: Any]
            let clean = ChatFolder.list(d?["folders"])
            if !clean.isEmpty { base = clean }
            if let at = (d?["updatedAt"] as? NSNumber)?.doubleValue { baseAt = at }
            guard seq == editSeq else { writeCache(); return }   // changed again meanwhile: that save follows
            dirty = false
            if !clean.isEmpty, clean != folders { folders = clean }
            writeCache()
        } catch let e as NSError where e.domain == FunctionsErrorDomain {
            guard uid == me else { return }
            let details = e.userInfo[FunctionsErrorDetailsKey] as? [String: Any]
            switch FunctionsErrorCode(rawValue: e.code) {
            case .resourceExhausted?:
                scheduleSave(after: 1.2)
            case .failedPrecondition? where (details?["code"] as? String) == "STALE":
                // Another phone saved since this one last looked: merge folder by folder, send again.
                let remote = ChatFolder.list(details?["folders"])
                let at = (details?["updatedAt"] as? NSNumber)?.doubleValue ?? 0
                mergeRemote(remote, at: at)
                scheduleSave(after: 1.2)
            case .invalidArgument?:
                // A list the server will not take. Say why and KEEP the edit (gap G9: it used to go
                // back to the server's copy and the change was lost). Not sent again until the
                // person changes something; the cache keeps it as unsent.
                saveError = e.localizedDescription
                refusedSeq = seq
                writeCache()
            case .permissionDenied?, .notFound?:
                // Plus ended or the feature went away: keep the folders, stop trying until the next
                // refresh. Still marked unsent (owner 2026-11-28): suggested folders added for free
                // live only in this phone's copy, and a clean flag would let the next server answer
                // replace them with the server's list.
                writeCache()
            default:
                break   // offline or server trouble: still dirty, sent on the next refresh
            }
        } catch {
            // Not a server answer: still dirty, sent on the next refresh.
        }
    }

    // MARK: - This phone's copy

    private struct Cache: Codable {
        var folders: [ChatFolder]
        var selected: String
        var dirty: Bool
        var base: [ChatFolder]?
        var baseAt: Double?
    }

    private static let cachePrefix = "chatFolders.v1."
    private static func cacheKey(_ uid: String) -> String { cachePrefix + uid }

    private static func readCache(_ uid: String) -> Cache? {
        guard let data = UserDefaults.standard.data(forKey: cacheKey(uid)),
              var c = try? JSONDecoder().decode(Cache.self, from: data) else { return nil }
        // Saved before round 2: preset kinds and the Unread type read as what they meant.
        c.folders = c.folders.map { $0.normalized() }
        c.base = c.base?.map { $0.normalized() }
        return c
    }

    private func writeCache() {
        guard let uid else { return }
        let c = Cache(folders: folders, selected: selectedId, dirty: dirty, base: base, baseAt: baseAt)
        if let data = try? JSONEncoder().encode(c) {
            UserDefaults.standard.set(data, forKey: Self.cacheKey(uid))
        }
    }
}
