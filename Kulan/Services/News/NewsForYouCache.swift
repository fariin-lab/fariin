import Foundation

// For you's files on this phone (newsfeed SPEC 6.6), next to Added's under
// `Application Support/News/<uid>/`: `foryou.json` (top 300 items), `hidden.json` (hidden channels,
// hidden posts, votes), `interests.json`, `outbox.json` (events + reads), `votes.json` (the vote
// queue). Encoded and written off the main thread, coalesced; read off the main thread.

/// Small JSON files of one account, written at most once a `delay` per file.
enum NewsDisk {
    private static let queue = DispatchQueue(label: "fariin.news.disk", qos: .utility)
    /// Encoders waiting, by "<uid>/<name>": only the newest one runs.
    nonisolated(unsafe) private static var pending: [String: () -> Data?] = [:]
    nonisolated(unsafe) private static var scheduled: Set<String> = []
    private static let lock = NSLock()

    static func file(uid: String, name: String, create: Bool) -> URL? {
        NewsFiles.folder(uid: uid, create: create)?.appendingPathComponent(name)
    }

    /// Saves `value` as JSON (encoded on the disk queue), coalesced per file.
    static func save<T: Encodable>(_ value: T, name: String, uid: String, delay: Double = 1.0) {
        guard !uid.isEmpty else { return }
        let key = uid + "/" + name
        let encode: () -> Data? = { try? JSONEncoder().encode(value) }
        lock.lock()
        pending[key] = encode
        let start = scheduled.insert(key).inserted
        lock.unlock()
        guard start else { return }
        queue.asyncAfter(deadline: .now() + delay) {
            NewsDisk.lock.lock()
            let job = NewsDisk.pending.removeValue(forKey: key)
            NewsDisk.scheduled.remove(key)
            NewsDisk.lock.unlock()
            guard let job, let data = job(), let url = NewsDisk.file(uid: uid, name: name, create: true) else { return }
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    static func loadNow<T: Decodable>(_ type: T.Type, name: String, uid: String) -> T? {
        guard let url = file(uid: uid, name: name, create: false), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    /// The file's value, read and decoded off the main thread.
    static func load<T: Decodable>(_ type: T.Type, name: String, uid: String) async -> T? {
        await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
            queue.async {
                cont.resume(returning: NewsDisk.loadNow(T.self, name: name, uid: uid))
            }
        }
    }

    /// Drops waiting writes of one account (nil = every account), so nothing is written back after a
    /// sign-out. The folder itself is removed by `NewsAddedCache.forget`.
    static func forget(uid: String?) {
        lock.lock()
        if let uid {
            let prefix = uid + "/"
            for k in pending.keys where k.hasPrefix(prefix) { pending[k] = nil }
            scheduled = scheduled.filter { !$0.hasPrefix(prefix) }
        } else {
            pending.removeAll()
            scheduled.removeAll()
        }
        lock.unlock()
    }
}

/// `foryou.json`: For you's top rows as last shown. Only posts and the interests block (never hidden
/// panels or status rows), filtered by the hidden sets on write and on read (SPEC 6.4 [M8]).
struct NewsForYouSnapshot: Codable, Equatable {
    static let version = 2
    static let name = "foryou.json"
    /// Items kept on disk.
    static let maxItems = 300

    var v: Int = NewsForYouSnapshot.version
    var posts: [NewsPost]
    /// The interests block goes before `posts[interestsAt]` (== posts.count: after the last).
    var interestsAt: Int?
    var savedAt: Int64

    init(v: Int = NewsForYouSnapshot.version, posts: [NewsPost], interestsAt: Int?, savedAt: Int64) {
        self.v = v; self.posts = posts; self.interestsAt = interestsAt; self.savedAt = savedAt
    }

    private enum CodingKeys: String, CodingKey { case v, posts, interestsAt, savedAt }
    private struct Lossy: Decodable {
        let post: NewsPost?
        init(from decoder: Decoder) throws { post = try? NewsPost(from: decoder) }
    }

    /// ⛔ ONE POST THAT NO LONGER DECODES MUST NOT EMPTY THE PAGE (owner 2026-12-04, "News posts
    /// loading takes more time"). The whole file failed on a single post an app update could not
    /// read, so News opened on the skeleton and waited for the server (2-4 s when it starts cold).
    /// Each post now decodes on its own; one that fails is left out.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v)
        posts = (try? c.decode([Lossy].self, forKey: .posts))?.compactMap(\.post) ?? []
        interestsAt = try? c.decodeIfPresent(Int.self, forKey: .interestsAt)
        savedAt = (try? c.decode(Int64.self, forKey: .savedAt)) ?? 0
        if let at = interestsAt, at > posts.count { interestsAt = posts.count }
    }

    /// The snapshot of `items`: its first 300 posts / interests items, hidden ones left out.
    static func make(items: [NewsItem], hiddenChannels: Set<String>, hiddenPostKeys: Set<String>, nowMs: Int64)
        -> NewsForYouSnapshot {
        var posts: [NewsPost] = []
        var at: Int? = nil
        var count = 0
        for item in items {
            guard count < maxItems else { break }
            switch item {
            case .post(let p):
                guard !hiddenChannels.contains(p.channel.cid), !hiddenPostKeys.contains(p.pk) else { continue }
                posts.append(p)
                count += 1
            case .interests:
                if at == nil { at = posts.count; count += 1 }
            case .status, .hidden:
                continue
            }
        }
        return NewsForYouSnapshot(posts: posts, interestsAt: at, savedAt: nowMs)
    }

    /// The items to show from this snapshot (hidden ones dropped again: the sets may have grown).
    func items(hiddenChannels: Set<String>, hiddenPostKeys: Set<String>) -> [NewsItem] {
        var out: [NewsItem] = []
        var seen = Set<String>()
        for (i, p) in posts.enumerated() {
            if interestsAt == i { out.append(.interests) }
            guard !hiddenChannels.contains(p.channel.cid), !hiddenPostKeys.contains(p.pk),
                  seen.insert(p.pk).inserted else { continue }
            out.append(.post(p))
        }
        if let at = interestsAt, at >= posts.count { out.append(.interests) }
        return out
    }
}

/// A channel the user chose "Don't show posts from" (the Hidden Channels page lists these).
struct NewsHiddenChannel: Codable, Hashable, Identifiable {
    let cid: String
    let title: String
    let photoRef: String?
    /// The post it was hidden from (`newsVote` takes a mid with the cid).
    let mid: String
    /// ms.
    let at: Int64

    var id: String { cid }
}

/// `hidden.json`: what For you must never show again on this phone, and the votes cast here.
struct NewsHiddenSnapshot: Codable, Equatable {
    static let version = 1
    static let name = "hidden.json"
    /// Each list keeps at most this many (oldest dropped), like the server's lists.
    static let cap = 500

    var v: Int = NewsHiddenSnapshot.version
    var channels: [NewsHiddenChannel]
    /// Post pks, oldest first.
    var postKeys: [String]
    /// pk -> "liked" / "disliked", with the order they were cast (oldest first).
    var votes: [String: NewsVoteState]
    var voteOrder: [String]
}
