import Foundation

// News's files on this phone (newsfeed SPEC 6.6): `Application Support/News/<uid>/`, kept out of
// backups. ADDED keeps its newest 200 rows (`added.json`) so the page draws at once on open, with no
// skeleton. Read and written off the main thread; a file of another version is ignored.

enum NewsFiles {
    /// `Application Support/News/`, every account's folder under it.
    static var root: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return base.appendingPathComponent("News", isDirectory: true)
    }

    /// The account's folder, made (and kept out of backups) when `create`.
    static func folder(uid: String, create: Bool) -> URL? {
        guard !uid.isEmpty, !uid.contains("/"), !uid.contains(".."), var dir = root?.appendingPathComponent(uid, isDirectory: true)
        else { return nil }
        if create, !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
            if var top = root {
                try? top.setResourceValues(values)
            }
        }
        return dir
    }

    /// Removes one account's files (nil = every account's).
    static func remove(uid: String?) {
        let target: URL?
        if let uid { target = folder(uid: uid, create: false) } else { target = root }
        guard let target else { return }
        try? FileManager.default.removeItem(at: target)
    }
}

/// `added.json`: ADDED's window as it was last shown.
struct NewsAddedSnapshot: Codable, Equatable {
    static let version = 2
    /// Rows kept on disk (SPEC 6.6).
    static let maxEntries = 200

    var v: Int = NewsAddedSnapshot.version
    var entries: [NewsPost]
    /// The read mark as last known (stage 2); nil in stage 1.
    var readPk: String?
    var windowReadPk: String?
    /// ms.
    var savedAt: Int64
    /// The window had more older rows past the saved ones.
    var hasOlder: Bool?
}

enum NewsAddedCache {
    private static let queue = DispatchQueue(label: "fariin.news.cache", qos: .utility)
    /// Writes waiting, per account: only the newest one goes (coalesced 1 s).
    nonisolated(unsafe) private static var pending: [String: NewsAddedSnapshot] = [:]
    nonisolated(unsafe) private static var scheduled: Set<String> = []
    private static let lock = NSLock()

    private static func file(uid: String, create: Bool) -> URL? {
        NewsFiles.folder(uid: uid, create: create)?.appendingPathComponent("added.json")
    }

    /// The saved window, read off the main thread. nil when there is none or it is of another version.
    static func load(uid: String) async -> NewsAddedSnapshot? {
        await withCheckedContinuation { (cont: CheckedContinuation<NewsAddedSnapshot?, Never>) in
            queue.async {
                cont.resume(returning: NewsAddedCache.loadNow(uid: uid))
            }
        }
    }

    static func loadNow(uid: String) -> NewsAddedSnapshot? {
        guard let url = file(uid: uid, create: false), let data = try? Data(contentsOf: url),
              let snap = try? JSONDecoder().decode(NewsAddedSnapshot.self, from: data),
              snap.v == NewsAddedSnapshot.version else { return nil }
        return snap
    }

    /// Saves the window (its newest 200 rows), coalesced: at most one write a second per account.
    static func save(_ snap: NewsAddedSnapshot, uid: String) {
        guard !uid.isEmpty else { return }
        var s = snap
        if s.entries.count > NewsAddedSnapshot.maxEntries {
            s.entries = Array(s.entries.prefix(NewsAddedSnapshot.maxEntries))
            s.hasOlder = true
        }
        lock.lock()
        pending[uid] = s
        let start = scheduled.insert(uid).inserted
        lock.unlock()
        guard start else { return }
        queue.asyncAfter(deadline: .now() + 1.0) {
            let lock = NewsAddedCache.lock
            lock.lock()
            let next = NewsAddedCache.pending.removeValue(forKey: uid)
            NewsAddedCache.scheduled.remove(uid)
            lock.unlock()
            guard let next, let url = NewsAddedCache.file(uid: uid, create: true),
                  let data = try? JSONEncoder().encode(next) else { return }
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    /// Drops a waiting write and the file (sign-out). Runs on the cache queue after any write in flight.
    static func forget(uid: String?) {
        lock.lock()
        if let uid { pending[uid] = nil; scheduled.remove(uid) } else { pending.removeAll(); scheduled.removeAll() }
        lock.unlock()
        queue.async { NewsFiles.remove(uid: uid) }
    }
}
