import Foundation

// WHERE EACH ARTICLE WAS LEFT (SPEC.md 4.1, 4.2.8, R43).
//
// One small JSON file in Application Support: per article `{aid, rev, blockId, offset, pct, at}`, at
// most 1,000 entries and 180 days. Loaded ONCE into memory (first use, or `preload()` at launch, off
// the main thread); card rows read only that dictionary (`position(aid)`, a lock and a lookup) and
// never touch the disk. Writes come from the reader on close / background / every 5 s of scrolling;
// the file is written later on a utility queue. Cleared on sign-out.

struct ArticlePosition: Codable, Equatable {
    var aid: String
    var rev: Int
    /// The block the top of the screen was in, and how far into it (UTF-16 offset of the first
    /// visible character for text, 0 for objects).
    var blockId: String
    var offset: Int
    /// 0...1 of the whole body: the fallback when the block is gone, and the "read" amount for the ring.
    var pct: Double
    var at: Date
}

final class ArticlePositions {
    static let shared = ArticlePositions()

    static let maxEntries = 1_000
    static let maxAge: TimeInterval = 180 * 24 * 3600

    private let lock = NSLock()
    private var map: [String: ArticlePosition]?
    private let io = DispatchQueue(label: "ArticlePositions", qos: .utility)
    private var writeScheduled = false

    private init() {}

    private static var fileURL: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("articles", isDirectory: true).appendingPathComponent("positions.json")
    }

    /// Reads the file now (call at launch on a background queue so the first card never waits).
    func preload() { _ = snapshot() }

    /// The saved position of an article, or nil. Cheap: memory only after the first call.
    func position(_ aid: String) -> ArticlePosition? {
        snapshot()[aid]
    }

    /// How much of the article was read (0...1), for a card's ring; nil = never opened.
    func readFraction(_ aid: String) -> Double? { position(aid)?.pct }

    /// Records where the reader is. Ignored when nothing changed.
    func save(_ p: ArticlePosition) {
        lock.lock()
        var m = loadLocked()
        if let old = m[p.aid], old.blockId == p.blockId, old.offset == p.offset, old.rev == p.rev,
           abs(old.pct - p.pct) < 0.001 {
            lock.unlock()
            return
        }
        m[p.aid] = p
        if m.count > Self.maxEntries {
            let drop = m.values.sorted { $0.at < $1.at }.prefix(m.count - Self.maxEntries)
            for e in drop { m[e.aid] = nil }
        }
        map = m
        let schedule = !writeScheduled
        writeScheduled = true
        lock.unlock()
        if schedule { io.asyncAfter(deadline: .now() + 1) { [weak self] in self?.flush() } }
        // Cards on screen follow it ("Continue", the progress line), on main, never re-planned.
        let aid = p.aid
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .articlePositionChanged, object: aid)
        }
    }

    func remove(_ aid: String) {
        lock.lock()
        var m = loadLocked()
        m[aid] = nil
        map = m
        lock.unlock()
        io.async { [weak self] in self?.flush() }
    }

    /// Sign-out: every saved position goes (memory and file).
    func clearAll() {
        lock.lock()
        map = [:]
        writeScheduled = false
        lock.unlock()
        io.async {
            if let url = Self.fileURL { try? FileManager.default.removeItem(at: url) }
        }
    }

    // MARK: Private

    private func snapshot() -> [String: ArticlePosition] {
        lock.lock(); defer { lock.unlock() }
        return loadLocked()
    }

    /// Caller holds the lock.
    private func loadLocked() -> [String: ArticlePosition] {
        if let map { return map }
        var m: [String: ArticlePosition] = [:]
        if let url = Self.fileURL, let data = try? Data(contentsOf: url),
           let list = try? JSONDecoder().decode([ArticlePosition].self, from: data) {
            let cutoff = Date().addingTimeInterval(-Self.maxAge)
            for p in list where p.at > cutoff { m[p.aid] = p }
        }
        map = m
        return m
    }

    private func flush() {
        lock.lock()
        let list = Array((map ?? [:]).values)
        writeScheduled = false
        lock.unlock()
        guard let url = Self.fileURL, let data = try? JSONEncoder().encode(list) else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var u = url
        try? u.setResourceValues(values)
    }
}

extension Notification.Name {
    /// Posted on the main queue with the article id as `object` when a reading place is saved
    /// (`ArticlePositions.save`). Article cards on screen refresh their "Continue" state from it.
    static let articlePositionChanged = Notification.Name("fariin.articlePositionChanged")
}
