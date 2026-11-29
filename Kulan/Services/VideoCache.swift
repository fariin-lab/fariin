import Foundation

// Device-side store for chat videos (the "mailman" model): our storage only
// carries the encrypted video until it's delivered — each phone keeps its OWN decrypted
// copy here, permanently. Sender saves at send time; recipient saves on first download,
// then deletes the server object. Files live in Application Support (not Caches, so iOS
// never purges them behind our back), protected at rest, excluded from iCloud backup.
enum VideoCache {
    private static var dir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("chat-videos", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var mutable = d; try? mutable.setResourceValues(values)
        return d
    }()

    private static func fileURL(_ messageId: String) -> URL {
        // Message ids are Firestore doc ids (alphanumeric) — safe as file names.
        dir.appendingPathComponent("\(messageId).mp4")
    }

    /// The locally-stored decrypted video for this message, if this device has it.
    ///
    /// A miss asks `MediaOrigin` whether the same file is here under another message (a FORWARD of a
    /// clip this phone already holds, owner 2026-11-15); if so it is cloned into this message's ALIAS
    /// file and nothing is downloaded. A hit on the message's own file tells `MediaOrigin` where the
    /// file is. For playing and showing only: forward input reads `ownURL` (never an alias copy).
    static func url(for messageId: String) -> URL? {
        if let have = ownFile(messageId) {
            MediaOrigin.videoCached(key: messageId, file: have.deletingPathExtension().lastPathComponent) {
                fileBytes(have)
            }
            return have
        }
        let alias = aliasURL(messageId)
        if FileManager.default.fileExists(atPath: alias.path) { return alias }
        guard let other = MediaOrigin.videoSource(for: messageId), let src = ownFile(other) else { return nil }
        // A copy inside one folder: APFS clones it, so no bytes are written.
        try? FileManager.default.copyItem(at: src, to: alias)
        return FileManager.default.fileExists(atPath: alias.path) ? alias : nil
    }

    /// The clip this message's own download, send or stream put here, never an alias copy of another
    /// message's file. Forward input and storage counts read this.
    static func ownURL(for messageId: String) -> URL? { ownFile(messageId) }

    static func ownData(for messageId: String) -> Data? {
        ownFile(messageId).flatMap { try? Data(contentsOf: $0) }
    }

    /// Where an alias copy of another message's clip is kept for this message (`MediaOrigin`).
    private static func aliasURL(_ messageId: String) -> URL {
        dir.appendingPathComponent("\(messageId).alias.mp4")
    }

    /// The clip on disk under this key (or a one-item album's first tile), without `MediaOrigin`.
    private static func ownFile(_ messageId: String) -> URL? {
        let u = fileURL(messageId)
        if FileManager.default.fileExists(atPath: u.path) { return u }
        // ⛔ A ONE-ITEM ALBUM'S CLIP — owner, 2026-09-27: a video he had already downloaded showed
        // the spinner on every open. An album stores each clip as "<messageId>-<index>"; since
        // 2026-09-26 a one-item album is READ as a plain video (`Message.init`) and asked for by
        // the message id alone, so the copy on this phone was never found. Its first tile's key is
        // the same clip.
        let albumOne = fileURL("\(messageId)-0")
        return FileManager.default.fileExists(atPath: albumOne.path) ? albumOne : nil
    }

    static func data(for messageId: String) -> Data? {
        url(for: messageId).flatMap { try? Data(contentsOf: $0) }
    }

    /// Persist a decrypted video on this device (atomic + protected). Returns whether the file is
    /// really there afterwards: the write swallows a full disk, and under the mailman model the
    /// sender's copy is the only one left once the recipient picks the server object up, so the
    /// send paths must not carry on when this is false.
    @discardableResult
    static func store(_ data: Data, for messageId: String) -> Bool {
        let u = fileURL(messageId)
        try? data.write(to: u, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return url(for: messageId) != nil   // also records it for `MediaOrigin`
    }

    /// Take over a finished plain clip that was streamed into a partial file (`ChatVideoStream`), by
    /// moving it in. Both folders are in the app's container, so this is a rename: a reader that
    /// still has the file open keeps reading the same bytes. Returns where it now lives.
    @discardableResult
    static func adopt(_ file: URL, for messageId: String) -> URL? {
        let fm = FileManager.default
        if let have = url(for: messageId) {
            try? fm.removeItem(at: file)
            return have
        }
        let dest = fileURL(messageId)
        do { try fm.moveItem(at: file, to: dest) } catch { return nil }
        try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                              ofItemAtPath: dest.path)
        MediaOrigin.videoCached(key: messageId, file: messageId) { fileBytes(dest) }
        return dest
    }

    /// The clip this phone holds for `from`, also kept for `to` (an instant forward, owner
    /// 2026-11-13). A copy inside one folder: APFS clones it, so no bytes are written. Best effort.
    static func copy(from: String, to: String) {
        guard let have = ownFile(from), ownFile(to) == nil else { return }   // never an alias copy
        try? FileManager.default.copyItem(at: have, to: fileURL(to))
        MediaOrigin.videoCached(key: to, file: to) { fileBytes(fileURL(to)) }
    }

    /// L-43: an album clip moved to another place in its album ("id-i" -> "id-j"): its own copy goes
    /// with it, by a rename inside the folder. Never over a copy already at `to`, never an alias
    /// copy. True when the copy is now at `to`.
    @discardableResult
    static func rename(from: String, to: String) -> Bool {
        let fm = FileManager.default
        let src = fileURL(from), dest = fileURL(to)
        guard fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dest.path) else { return false }
        do { try fm.moveItem(at: src, to: dest) } catch { return false }
        try? fm.removeItem(at: aliasURL(from))
        MediaOrigin.videoCached(key: to, file: to) { fileBytes(dest) }
        return true
    }

    /// L-43: this key's own file is on the phone (not an alias, no one-item-album fallback).
    static func hasOwnFile(_ key: String) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(key).path)
    }

    /// Thrown by a send whose own copy could not be kept on this phone.
    struct NoRoomError: LocalizedError {
        var errorDescription: String? {
            "There isn't enough storage on this phone to keep a copy of this video. Free up some space and try again."
        }
    }

    static func remove(_ messageId: String) {
        try? FileManager.default.removeItem(at: fileURL(messageId))
        try? FileManager.default.removeItem(at: aliasURL(messageId))
        MediaOrigin.forget(videoKey: messageId)   // a clear sticks: not filled again from another message
    }

    /// Clears the clip of each id that still has one here (own file or alias copy). For the
    /// view-once sweep: a page killed with the app open left its clear copy behind.
    static func removePresent(_ messageIds: [String]) {
        let fm = FileManager.default
        for id in messageIds where ownFile(id) != nil || fm.fileExists(atPath: aliasURL(id).path) {
            remove(id)
        }
    }

    /// A file's byte count, nil when it is not there. For `MediaOrigin`'s size check (bug 4).
    private static func fileBytes(_ u: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? NSNumber)?.intValue
    }

    /// One clip's bytes on this phone, 0 when it is not here (a chat's "Storage used" row).
    static func diskBytes(for messageId: String) -> Int {
        guard let u = ownFile(messageId) else { return 0 }   // counting never clones
        return (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    }

    /// Total bytes on disk (Settings "storage used").
    static func diskBytes() -> Int {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return items.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
    }

    /// Sign-out/delete: these files are DECRYPTED chat videos — wipe with the account.
    static func removeAll() {
        let fm = FileManager.default
        MediaOrigin.removeAll()   // its index names these files
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for f in items { try? fm.removeItem(at: f) }
    }
}
