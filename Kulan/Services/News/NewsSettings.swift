import Foundation

/// NEWS SETTINGS (owner 2026-12-08: "add the features the reference app added, like settings").
/// Which of my channels feed the Added tab: archived ones or not, and only those in the chat
/// folders I pick (none picked = every channel). Kept on this phone, per account.
@MainActor @Observable
final class NewsSettings {
    static let shared = NewsSettings()

    private(set) var includeArchived: Bool
    /// Chat folder ids. Empty = every channel.
    private(set) var folderIds: Set<String>

    private static let archivedKey = "news.settings.includeArchived"
    private static let foldersKey = "news.settings.folderIds"

    private init() {
        let d = UserDefaults.standard
        includeArchived = d.object(forKey: Self.archivedKey) as? Bool ?? true
        folderIds = Set(d.stringArray(forKey: Self.foldersKey) ?? [])
    }

    func setIncludeArchived(_ on: Bool) {
        guard on != includeArchived else { return }
        includeArchived = on
        UserDefaults.standard.set(on, forKey: Self.archivedKey)
        NewsAddedStore.shared.settingsChanged()
    }

    func toggleFolder(_ id: String) {
        if folderIds.contains(id) { folderIds.remove(id) } else { folderIds.insert(id) }
        UserDefaults.standard.set(Array(folderIds), forKey: Self.foldersKey)
        NewsAddedStore.shared.settingsChanged()
    }

    func clearFolders() {
        guard !folderIds.isEmpty else { return }
        folderIds = []
        UserDefaults.standard.removeObject(forKey: Self.foldersKey)
        NewsAddedStore.shared.settingsChanged()
    }

    /// Sign-out: back to the defaults.
    func reset() {
        includeArchived = true
        folderIds = []
        UserDefaults.standard.removeObject(forKey: Self.archivedKey)
        UserDefaults.standard.removeObject(forKey: Self.foldersKey)
    }

    /// Does channel `cid` feed Added under these settings. `conv` is its chat-list row, when known.
    func allows(_ cid: String, conv: Conversation?, archived: Bool, me: String, nowMs: Double) -> Bool {
        if !includeArchived && archived { return false }
        guard !folderIds.isEmpty else { return true }
        // A folder that was deleted no longer narrows anything.
        let picked = ChatFoldersStore.shared.folders.filter { folderIds.contains($0.id) }
        guard !picked.isEmpty else { return true }
        guard let conv else { return false }
        return picked.contains { $0.contains(conv, me: me, nowMs: nowMs) }
    }
}
