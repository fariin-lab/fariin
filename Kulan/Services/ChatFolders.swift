import Foundation
import FirebaseFunctions
import SwiftUI

/// FARIIN PLUS: CHAT FOLDERS (feature `chatFolders`, owner 2026-11-19).
///
/// Chats sorted into folders that show as chips at the top of the chat list, in the person's own
/// order. The layout idea is the reference app's: All Chats always first, presets for one-to-one
/// chats, unread, groups and channels, and custom folders made of whole chat types plus chats picked
/// one by one, minus chats left out.
///
/// WHERE THEY LIVE: `plusFolders/{uid}` on the server, written only by `plusFoldersSet` and read
/// only by `plusFoldersGet` (functions-admin), so they follow the person to every phone. A copy is
/// kept on this phone per account for an instant start; the server's copy wins unless this phone has
/// a change it could not send yet.
///
/// WHO SEES THEM: only while Plus is visible to this account and `chatFolders` is "on". The server
/// checks it again on every save. When Plus ends nothing is deleted: the chips hide, the chat list
/// shows today's filter again, and the same folders come back when Plus does.
struct ChatFolder: Codable, Equatable, Hashable, Identifiable {
    enum Kind: String, Codable, CaseIterable {
        case all, direct, unread, groups, channels, custom
    }
    /// Whole kinds of chat a custom folder takes in.
    enum ChatType: String, Codable, CaseIterable {
        case direct, groups, channels, unread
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
    static let nameMax = 32
    static let chatsMax = 200

    static let allChats = ChatFolder(id: "all", name: "All Chats", kind: .all)

    /// The presets the Chat Folders page offers, in that order.
    static let presets: [ChatFolder] = [
        ChatFolder(id: "direct", name: "1:1 Chats", kind: .direct),
        ChatFolder(id: "unread", name: "Unread", kind: .unread),
        ChatFolder(id: "groups", name: "Groups", kind: .groups),
        ChatFolder(id: "channels", name: "Channels", kind: .channels),
    ]

    /// A new id for a custom folder.
    static func newId() -> String {
        "f" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
    }

    /// The grey line under the name on the Chat Folders page.
    var summary: String? {
        switch kind {
        case .all: return nil
        case .direct: return "Only chats with one person"
        case .unread: return "Chats with unread messages"
        case .groups: return "Only group chats"
        case .channels: return "Only channels"
        case .custom:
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
        case .direct: return ("person.fill", true)
        case .unread: return ("ic_menu_unread", false)
        case .groups: return ("ic_gs_group_type", false)
        case .channels: return ("megaphone", true)
        case .custom: return ("folder", true)
        }
    }

    /// Does this chat belong in the folder. Chats picked one by one are always in (unless also
    /// left out); the unread and muted options apply to the chats a type brings in, as in the
    /// reference app.
    @MainActor func contains(_ c: Conversation, me: String, nowMs: Double) -> Bool {
        let official = OfficialChannel.isOfficial(c.id)
        let isChannel = c.isChannel || official
        let isDirect = !c.isGroup && !isChannel
        let isGroup = c.isGroup && !isChannel
        let unread = !c.isBlockedByMe(me) && c.hasUnreadMark(me)
        switch kind {
        case .all: return true
        case .direct: return isDirect
        case .unread: return unread
        case .groups: return isGroup
        case .channels: return isChannel
        case .custom:
            if exclude.contains(c.id) { return false }
            if include.contains(c.id) { return true }
            let byType = types.contains { t in
                switch t {
                case .direct: return isDirect
                case .groups: return isGroup
                case .channels: return isChannel
                case .unread: return unread
                }
            }
            guard byType else { return false }
            if unreadOnly && !unread { return false }
            if !includeMuted && c.isMuted(me, now: nowMs) { return false }
            return true
        }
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
    /// A save the server refused with a reason the person can act on.
    var saveError: String?

    @ObservationIgnored private var uid: String?
    /// This phone has a change the server has not taken yet.
    @ObservationIgnored private var dirty = false
    /// Every local change gets the next number; a server answer to an older save never overwrites it.
    @ObservationIgnored private var editSeq = 0
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var lastFetchAt: Date?
    @ObservationIgnored private var fetching = false

    private init() {}

    // MARK: - Who sees them

    private var plus: PlusStore { PlusStore.shared }

    /// The Settings row and the page: Plus visible and the feature not "off" (locked shows the page
    /// with the way to Plus; "on" lets the person build folders).
    var settingsShown: Bool { plus.visible && plus.state("chatFolders") != .off }
    /// Folders may be made, changed and shown.
    var featureOn: Bool { plus.visible && plus.state("chatFolders") == .on }
    /// The chips replace the chat list's filter: the feature is on and there is more than All Chats.
    var active: Bool { featureOn && folders.count > 1 }

    /// The chosen folder, nil for All Chats or while folders are not in use.
    var current: ChatFolder? {
        guard active else { return nil }
        return folders.first { $0.id == selectedId && $0.kind != .all }
    }

    // MARK: - Account

    /// Brings in this account's copy from the phone (once per account), then asks the server when
    /// the last answer is more than `maxAge` old. Cheap to call from any screen that shows folders.
    func refresh(maxAge: TimeInterval = 300) {
        guard let me = AuthService.shared.uid, !me.isEmpty else { return }
        if uid != me { switchTo(me) }
        guard settingsShown else { return }
        if let at = lastFetchAt, Date().timeIntervalSince(at) < maxAge, !dirty { return }
        fetch()
    }

    /// Sign-out (SessionWipe): nothing of the last account's folders stays in memory or on disk.
    func clear() {
        // Every account's copy, not only the one in memory: a copy from an earlier launch may be on
        // the phone even when this launch never opened the folders.
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(Self.cachePrefix) {
            defaults.removeObject(forKey: key)
        }
        uid = nil
        saveTask?.cancel(); saveTask = nil
        dirty = false
        lastFetchAt = nil
        editSeq += 1
        if !folders.isEmpty { folders = [] }
        if selectedId != ChatFolder.allChats.id { selectedId = ChatFolder.allChats.id }
        saveError = nil
    }

    private func switchTo(_ me: String) {
        saveTask?.cancel(); saveTask = nil
        uid = me
        lastFetchAt = nil
        editSeq += 1
        let cached = Self.readCache(me)
        folders = cached?.folders ?? []
        selectedId = cached?.selected ?? ChatFolder.allChats.id
        dirty = cached?.dirty ?? false
    }

    func select(_ id: String) {
        guard selectedId != id else { return }
        selectedId = id
        writeCache()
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

    /// Presets not on the list yet.
    var missingPresets: [ChatFolder] {
        ChatFolder.presets.filter { p in
            !folders.contains { $0.kind == p.kind }
                && (p.kind != .groups || Flags.groupsEnabled)
        }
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
            // A change made here while the answer was on its way, or one never sent: this phone's
            // copy is the newer one, so it goes up instead of being replaced.
            if self.dirty || seq != self.editSeq {
                if self.featureOn { self.scheduleSave(after: 0) }
                return
            }
            let list = ((d["folders"] as? [Any]) ?? []).compactMap { ($0 as? [String: Any]).flatMap(ChatFolder.init(dict:)) }
            if list != self.folders {
                self.folders = list
                if !list.contains(where: { $0.id == self.selectedId }) { self.selectedId = ChatFolder.allChats.id }
                self.writeCache()
            }
        }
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
        // Nothing but All Chats: the server needs a list, and that list is just All Chats.
        let list = folders.isEmpty ? [ChatFolder.allChats] : folders
        let seq = editSeq
        do {
            let r = try await Functions.functions(region: "me-central1")
                .httpsCallable("plusFoldersSet").call(["folders": list.map(\.dict)])
            guard uid == me else { return }
            saveError = nil
            lastFetchAt = Date()
            guard seq == editSeq else { return }   // changed again meanwhile: that save follows
            dirty = false
            if let d = r.data as? [String: Any] {
                let clean = ((d["folders"] as? [Any]) ?? []).compactMap { ($0 as? [String: Any]).flatMap(ChatFolder.init(dict:)) }
                if !clean.isEmpty, clean != folders { folders = clean }
            }
            writeCache()
        } catch let e as NSError where e.domain == FunctionsErrorDomain {
            guard uid == me else { return }
            switch FunctionsErrorCode(rawValue: e.code) {
            case .resourceExhausted?:
                scheduleSave(after: 1.2)
            case .invalidArgument?:
                // A list the server will never take: say why, and go back to what it holds.
                saveError = e.localizedDescription
                dirty = false
                editSeq += 1
                fetch()
            case .permissionDenied?, .notFound?:
                // Plus ended or the feature went away: keep the folders, stop trying. The page and
                // the chips follow PlusStore and hide.
                dirty = false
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
    }

    private static let cachePrefix = "chatFolders.v1."
    private static func cacheKey(_ uid: String) -> String { cachePrefix + uid }

    private static func readCache(_ uid: String) -> Cache? {
        guard let data = UserDefaults.standard.data(forKey: cacheKey(uid)) else { return nil }
        return try? JSONDecoder().decode(Cache.self, from: data)
    }

    private func writeCache() {
        guard let uid else { return }
        let c = Cache(folders: folders, selected: selectedId, dirty: dirty)
        if let data = try? JSONEncoder().encode(c) {
            UserDefaults.standard.set(data, forKey: Self.cacheKey(uid))
        }
    }
}
