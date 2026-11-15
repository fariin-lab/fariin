import Foundation
import FirebaseFunctions

/// The Quotes sheet's first page per post, kept in memory and on disk (2026-11-15: the sheet sat on
/// its skeleton for 2-3 s, because `getPostQuotes` cold-starts on almost every open). The sheet draws
/// what is kept at once and refreshes quietly; one call per post is ever in flight, so a prefetch
/// started by the row coming on screen or by the tap is the same call the sheet then waits on.
final class QuotesCache: @unchecked Sendable {
    static let shared = QuotesCache()

    struct Page {
        var items: [QuotedInItem]
        var total: Int
        var hidden: Int
        var publicTotal: Int
        var next: String
        var at: Date

        init(_ d: [String: Any], at: Date = Date()) {
            items = ((d["items"] as? [[String: Any]]) ?? []).compactMap(QuotedInItem.init)
            total = (d["total"] as? NSNumber)?.intValue ?? items.count
            hidden = (d["hidden"] as? NSNumber)?.intValue ?? 0
            publicTotal = (d["publicTotal"] as? NSNumber)?.intValue ?? 0
            next = d["next"] as? String ?? ""
            self.at = at
        }
    }

    private let lock = NSLock()
    private var mem: [String: Page] = [:]
    private var inflight: [String: Task<Page, Error>] = [:]
    /// A prefetch within this long of the last answer is skipped (scrolling past the same post).
    private let fresh: TimeInterval = 60

    private static let dir: URL? = {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let d = base.appendingPathComponent("post-quotes", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private static func key(_ cid: String, _ mid: String) -> String { cid + "/" + mid }

    private static func file(_ key: String) -> URL? {
        let safe = key.replacingOccurrences(of: "/", with: "_")
        return dir?.appendingPathComponent(safe + ".json")
    }

    /// What is kept for this post: memory first, then the file (a few KB, read once).
    func cached(cid: String, mid: String) -> Page? {
        let k = Self.key(cid, mid)
        lock.lock()
        if let p = mem[k] { lock.unlock(); return p }
        lock.unlock()
        guard let url = Self.file(k), let data = try? Data(contentsOf: url),
              let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let at = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        let p = Page(d, at: at)
        lock.lock(); if mem[k] == nil { mem[k] = p }; lock.unlock()
        return p
    }

    /// The first page from the server. Joins a call already running for this post.
    func fetch(cid: String, mid: String) async throws -> Page {
        try await task(cid: cid, mid: mid).value
    }

    /// Starts the call in the background unless an answer is fresh or one is already running.
    func prefetch(cid: String, mid: String) {
        let k = Self.key(cid, mid)
        lock.lock()
        let skip = inflight[k] != nil || (mem[k].map { Date().timeIntervalSince($0.at) < fresh } ?? false)
        lock.unlock()
        if !skip { _ = task(cid: cid, mid: mid) }
    }

    private func task(cid: String, mid: String) -> Task<Page, Error> {
        let k = Self.key(cid, mid)
        lock.lock()
        defer { lock.unlock() }
        if let t = inflight[k] { return t }
        let t = Task<Page, Error> { [weak self] in
            defer { self?.finish(k) }
            let r = try await Functions.functions(region: "me-central1").httpsCallable("getPostQuotes")
                .call(["cid": cid, "mid": mid])
            let d = r.data as? [String: Any] ?? [:]
            let p = Page(d)
            self?.store(k, p, raw: d)
            return p
        }
        inflight[k] = t
        return t
    }

    private func finish(_ k: String) {
        lock.lock(); inflight[k] = nil; lock.unlock()
    }

    private func store(_ k: String, _ p: Page, raw: [String: Any]) {
        lock.lock(); mem[k] = p; lock.unlock()
        guard JSONSerialization.isValidJSONObject(raw),
              let data = try? JSONSerialization.data(withJSONObject: raw),
              let url = Self.file(k) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// Sign-out: the next account starts with nothing kept.
    func wipe() {
        lock.lock(); mem = [:]; inflight.values.forEach { $0.cancel() }; inflight = [:]; lock.unlock()
        if let d = Self.dir { try? FileManager.default.removeItem(at: d)
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    }
}
