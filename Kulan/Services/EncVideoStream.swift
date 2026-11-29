import Foundation
import AVFoundation
import Sodium

/// PLAY A SEALED (encV 2) CHAT VIDEO WHILE IT IS STILL ARRIVING (owner 2026-11-29: "still can't
/// watch while downloading, make it like the reference app").
///
/// The sibling of `ChatVideoStream`, which streams clips stored in the clear. An encV 2 clip
/// (`EncV2`, CHUNKED-VIDEO-ENCRYPTION-SPEC.md) is sealed in 128 KiB chunks that each verify on their
/// own, so the player can be fed any part of it the moment that part has landed and checked:
///
///   * CIPHERTEXT ON DISK ONLY. One partial file per clip (`<id>.part` in Caches/chat-video-enc),
///     bytes at their real offsets, and a `ByteRangeMap` of what is there (`<id>.partmeta`). The key
///     never touches disk; it lives in the entry while a player holds the clip.
///   * THE PLAYER READS PLAINTEXT THROUGH A RESOURCE LOADER. AVFoundation asks for plaintext
///     ranges; each is mapped to its chunks, every chunk whose ciphertext is on disk is opened
///     (XChaCha20-Poly1305 through libsodium) and only verified bytes are handed over. The length is
///     `enc.ps`, known before a byte arrives. The last 8 opened chunks stay in memory.
///   * A CHUNK THAT FAILS TO VERIFY is dropped from the map and fetched once more; a second failure
///     fails the clip, and the viewer falls back to the full download (which refuses it too).
///     Unverified bytes never reach the player.
///   * FETCHING: HTTP Range on the download url, in pieces of 4 whole chunks (the header joins piece
///     0), up to 4 at once, the piece the player waits on first. An "r2:" reference is signed through
///     `R2Media.signedLink`, and signed again once after a 403 (an expired link).
///   * WHEN THE LAST BYTE LANDS, every chunk is opened (count and final flag checked) into a
///     plaintext file that `VideoCache.adopt` takes under the message id, the same cache the full
///     download fills. Save, Share, Forward and the next open find a normal clip.
///
/// One serial queue for everything (resource loader, URLSession delegate, public calls), as in
/// `ChatVideoStream`.
final class EncVideoStream: NSObject {
    static let shared = EncVideoStream()

    // MARK: - Switch

    /// An encV 2 clip this build can stream: the stream switch (`config/features.videoStream`) on, a
    /// v2 meta it reads, and an https url or an "r2:" reference.
    static func canStream(enc: EncMeta?, url: String?) -> Bool {
        guard ChatVideoStream.enabled, let enc, enc.isChunked, EncV2.layout(enc) != nil,
              EncV2.prefix(enc) != nil, let url, !url.isEmpty else { return false }
        if R2Media.isRef(url) { return true }
        guard let u = URL(string: url), u.scheme == "https" else { return false }
        return true
    }

    // MARK: - Tuning

    private static let scheme = "fariin-encvideo"
    private static let chunkCt: Int64 = EncV2.chunkSize + EncV2.tagSize
    /// A fetch piece: 4 whole chunks (about 512 KB, as the clear stream's piece).
    private static let pieceSize: Int64 = 4 * chunkCt
    private static let maxFetches = 4
    private static let readAheadPieces = 4
    /// What a row on screen fetches before the tap: header + 12 chunks (about 1.5 MB).
    private static let preloadBytes: Int64 = EncV2.headerSize + 12 * chunkCt
    private static let maxPreloads = 2
    private static let maxQueuedPreloads = 6
    private static let metaSaveEvery: Int64 = 512 * 1024
    private static let maxNetworkErrors = 3
    private static let servePerPass: Int64 = 8 << 20
    private static let openCacheSize = 8

    static func diag(_ line: @autoclosure () -> String) { ChatVideoStream.diag("enc " + line()) }

    // MARK: - State (queue only)

    private let queue = DispatchQueue(label: "chat.video.encstream", qos: .userInitiated)
    /// The whole-file open of a complete clip (`promoteIfComplete`) runs HERE, not on `queue`: it
    /// decrypts and writes the entire clip in one go, and `makeAsset` waits on `queue` from the
    /// main thread, so a 150 MB promotion there froze the next viewer opening behind it.
    private let promoteQueue = DispatchQueue(label: "chat.video.encstream.promote", qos: .utility)
    private static let sodium = Sodium()

    /// A file key copied into its own buffer, so zeroing it really clears the only copy (an array
    /// shares its storage with whatever it was assigned from until one side is written).
    private final class KeyCopy {
        var bytes: Bytes
        init(_ k: Bytes) { bytes = k.withUnsafeBufferPointer { Bytes($0) } }
        func zero() { EncVideoStream.sodium.utils.zero(&bytes) }
    }
    private let dir: URL
    private var entries: [String: Entry] = [:]
    private var fetches: [Int: Fetch] = [:]
    private var loaders: [ObjectIdentifier: Loader] = [:]
    private var preloadQueue: [String] = []
    private var runningPreloads = 0

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.default
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 20
        c.httpMaximumConnectionsPerHost = 6
        c.protocolClasses = [MediaHostGuard.self] + (c.protocolClasses ?? [])   // H-61
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.underlyingQueue = queue
        return URLSession(configuration: c, delegate: self, delegateQueue: q)
    }()

    private final class Entry {
        let id: String
        /// The message's url field: https, or an "r2:" reference.
        let urlString: String
        var via: (cid: String, mid: String)?
        let layout: EncV2.Layout
        let prefix: Bytes
        /// The open file key, only while a player holds the clip. Zeroed when the last one goes.
        var key: Bytes?
        /// A fetchable url (the https one, or the signed link of an "r2:" reference).
        var remote: URL?
        var signing = false
        /// One fresh signature per 403; a good answer allows the next.
        var resigned = false
        var dataURL: URL
        let metaURL: URL
        var handle: FileHandle?
        var map = ByteRangeMap()
        var unsaved: Int64 = 0
        var requests: [(r: AVAssetResourceLoadingRequest, owner: ObjectIdentifier)] = []
        var watchers = 0
        /// Ciphertext offset of the chunk the player last asked for.
        var playhead: Int64 = 0
        var errors = 0
        var failed = false
        var promoted = false
        /// A whole-file open is running on `promoteQueue`; the entry stays until it lands.
        var promoting = false
        /// False while a full download of the same clip runs beside the player (see `asset`).
        var fillAll = true
        var preloadEnd: Int64?
        var preloadCellular = false
        var holdsPreloadSlot = false
        /// Opened chunks, newest last.
        var opened: [(i: Int64, pt: Data)] = []
        /// Chunks that failed to verify, and how often.
        var bad: [Int64: Int] = [:]
        var total: Int64 { layout.cipherSize }
        init(id: String, urlString: String, via: (cid: String, mid: String)?, layout: EncV2.Layout,
             prefix: Bytes, dataURL: URL, metaURL: URL) {
            self.id = id; self.urlString = urlString; self.via = via; self.layout = layout
            self.prefix = prefix; self.dataURL = dataURL; self.metaURL = metaURL
            if !R2Media.isRef(urlString) { remote = URL(string: urlString) }
        }
    }

    private final class Fetch {
        let entryId: String
        let start: Int64
        var cursor: Int64
        var end: Int64
        let task: URLSessionDataTask
        let isPreload: Bool
        init(entryId: String, range: Range<Int64>, task: URLSessionDataTask, isPreload: Bool) {
            self.entryId = entryId; self.start = range.lowerBound; self.cursor = range.lowerBound
            self.end = range.upperBound; self.task = task; self.isPreload = isPreload
        }
        func covers(_ x: Int64) -> Bool { cursor <= x && x < end }
    }

    private final class Loader: NSObject, AVAssetResourceLoaderDelegate {
        unowned let owner: EncVideoStream
        let id: String
        var key: ObjectIdentifier?
        init(owner: EncVideoStream, id: String) { self.owner = owner; self.id = id }

        func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                            shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
            guard let key else { return false }
            owner.begin(request, id: id, key: key)
            return true
        }

        func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                            didCancel request: AVAssetResourceLoadingRequest) {
            owner.dropRequest(request, id: id)
        }
    }

    private override init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        dir = base.appendingPathComponent("chat-video-enc", isDirectory: true)
        super.init()
        let d = dir
        queue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
            let cutoff = Date().addingTimeInterval(-3 * 24 * 3600)
            let items = (try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for f in items where ((try? f.resourceValues(forKeys: [.contentModificationDateKey]))?
                                    .contentModificationDate ?? .distantPast) < cutoff {
                try? fm.removeItem(at: f)
            }
        }
    }

    // MARK: - Public API

    /// An asset that plays the encV 2 clip `enc` through its partial file, and the ciphertext bytes
    /// already held. `key` = the opened file key (`Crypto.openFileKey`); it is copied, so the caller
    /// zeroes its own. Nil: play it the old way. Call `release` with the asset when done.
    /// `fillAll` false: a full download of the same clip is already running (one he started), so
    /// fetch only what the player is waiting for and its read-ahead, never the rest of the file
    /// (that would bring the whole clip down a second time).
    static func asset(itemId: String, url: String, enc: EncMeta, key: Bytes,
                      via: (cid: String, mid: String)?, fillAll: Bool = true) -> (asset: AVURLAsset, held: Int64)? {
        shared.makeAsset(itemId, url, enc, key, via, fillAll: fillAll)
    }

    /// The player is gone: stop its transfers, keep what arrived. An asset of another stream is ignored.
    static func release(_ asset: AVAsset?) {
        guard let asset else { return }
        let key = ObjectIdentifier(asset)
        shared.queue.async { shared.detach(key) }
    }

    /// Fetch the opening (ciphertext only, no key needed) of a clip whose row came on screen.
    static func preload(itemId: String, url: String, enc: EncMeta, allowCellular: Bool) {
        shared.queue.async { shared.enqueuePreload(itemId, url, enc, cellular: allowCellular) }
    }

    static func cancelPreload(itemId: String) {
        shared.queue.async { shared.stopPreload(itemId) }
    }

    /// Sign-out and Clear Cache: every partial goes. Never call from the stream's own queue.
    /// Also waits for a promotion in flight (and its landing back on `queue`, which the wipe makes
    /// drop its clear file), so nothing decrypted is left behind or adopted after this returns.
    static func removeAll() {
        shared.queue.sync { shared.wipe() }
        shared.promoteQueue.sync {}
        shared.queue.sync {}
    }

    // MARK: - Assets

    private func makeAsset(_ id: String, _ url: String, _ enc: EncMeta, _ key: Bytes,
                           _ via: (cid: String, mid: String)?, fillAll: Bool) -> (asset: AVURLAsset, held: Int64)? {
        guard key.count == 32 else { return nil }
        // The custom scheme only makes AVFoundation ask us; the host part is never fetched as such.
        guard let masked = URL(string: "\(Self.scheme)://clip/\(Self.fileName(id)).mp4") else { return nil }
        let asset = AVURLAsset(url: masked)
        let loader = Loader(owner: self, id: id)
        let akey = ObjectIdentifier(asset)
        loader.key = akey
        let held: Int64? = queue.sync {
            guard let e = entry(id, url, enc, via) else { return nil }
            // A buffer of the entry's own, so `dropKey` zeroes the only copy (the caller zeroes its own).
            // The old key is zeroed in place: a local copy would share its storage, and zeroing
            // that copy would only clear a fresh copy-on-write buffer.
            if e.key != nil { Self.sodium.utils.zero(&e.key!) }
            e.key = key.withUnsafeBufferPointer { Bytes($0) }
            if let via { e.via = via }
            e.fillAll = fillAll
            e.watchers += 1
            e.failed = false
            e.errors = 0
            e.bad = [:]
            loaders[akey] = loader
            if !e.holdsPreloadSlot {
                e.preloadEnd = nil
                preloadQueue.removeAll { $0 == id }
            }
            for f in fetches.values where f.entryId == id { f.task.priority = URLSessionTask.highPriority }
            return e.map.count
        }
        guard let held else { return nil }
        asset.resourceLoader.setDelegate(loader, queue: queue)
        return (asset, held)
    }

    private func detach(_ key: ObjectIdentifier) {
        guard let loader = loaders.removeValue(forKey: key), let e = entries[loader.id] else { return }
        e.watchers = max(0, e.watchers - 1)
        let mine = e.requests.filter { $0.owner == key }
        e.requests.removeAll { $0.owner == key }
        mine.forEach { if !$0.r.isFinished && !$0.r.isCancelled { $0.r.finishLoading(with: URLError(.cancelled)) } }
        if e.watchers == 0 {
            for f in fetches.values where f.entryId == e.id && !f.isPreload { f.task.cancel() }
            flushMeta(e)
            promoteIfComplete(e)
            dropKey(e)
        }
        settle(e)
    }

    /// The key and the opened chunks leave memory when no player holds the clip, zeroed first.
    private func dropKey(_ e: Entry) {
        if e.key != nil { Self.sodium.utils.zero(&e.key!) }
        e.key = nil
        // In place, through the array: `serve` answers with its own copies, so each cached chunk's
        // buffer is held only here and the reset clears the real bytes.
        for i in e.opened.indices { Self.wipe(&e.opened[i].pt) }
        e.opened.removeAll()
    }

    /// Clears a cache-owned plaintext chunk in place before it is dropped.
    private static func wipe(_ d: inout Data) {
        d.resetBytes(in: d.startIndex ..< d.endIndex)
    }

    // MARK: - Resource loader

    fileprivate func begin(_ request: AVAssetResourceLoadingRequest, id: String, key: ObjectIdentifier) {
        guard let e = entries[id], loaders[key] != nil else {
            request.finishLoading(with: URLError(.cancelled)); return
        }
        if e.failed { request.finishLoading(with: URLError(.badServerResponse)); return }
        if let d = request.dataRequest, d.requestedOffset < e.layout.plainSize {
            e.playhead = cipherStart(e, chunk: e.layout.chunk(ofPlain: d.requestedOffset))
        }
        e.requests.append((r: request, owner: key))
        if serve(request, e) { e.requests.removeAll { $0.r === request } }
        pump(e)
    }

    fileprivate func dropRequest(_ request: AVAssetResourceLoadingRequest, id: String) {
        entries[id]?.requests.removeAll { $0.r === request }
    }

    /// Answer whatever of `request` is on disk and verified. True when it is finished.
    private func serve(_ request: AVAssetResourceLoadingRequest, _ e: Entry) -> Bool {
        if request.isCancelled || request.isFinished { return true }
        let plain = e.layout.plainSize
        if let info = request.contentInformationRequest, info.contentLength <= 0 {
            info.contentType = "public.mpeg-4"
            info.contentLength = plain
            info.isByteRangeAccessSupported = true
        }
        guard let d = request.dataRequest else { request.finishLoading(); return true }
        let end = d.requestsAllDataToEndOfResource
            ? plain : min(plain, d.requestedOffset + Int64(d.requestedLength))
        var at = d.currentOffset
        var budget = Self.servePerPass
        while at < end, budget > 0 {
            let i = e.layout.chunk(ofPlain: at)
            guard let pt = plainChunk(e, i) else { break }
            if e.failed { return true }
            let base = i * EncV2.chunkSize
            let lo = Int(at - base)
            let hi = Int(min(end, base + Int64(pt.count)) - base)
            guard lo < hi else { break }
            // A copy of its own for AVFoundation, so the cached chunk is never shared with a
            // buffer the player still holds and can be zeroed later.
            let part = pt.withUnsafeBytes { raw -> Data in
                Data(bytes: raw.baseAddress!.advanced(by: lo), count: hi - lo)
            }
            d.respond(with: part)
            at += Int64(hi - lo)
            budget -= Int64(hi - lo)
        }
        if e.failed { return true }
        if at >= end { request.finishLoading(); return true }
        if budget <= 0 {
            queue.async { [weak self, weak e] in
                guard let self, let e, self.entries[e.id] === e else { return }
                self.serveAll(e)
            }
        }
        return false
    }

    private func serveAll(_ e: Entry) {
        guard !e.requests.isEmpty else { return }
        let done = e.requests.filter { serve($0.r, e) }.map { ObjectIdentifier($0.r) }
        if !done.isEmpty { e.requests.removeAll { done.contains(ObjectIdentifier($0.r)) } }
    }

    /// Chunk `i` opened and verified, or nil when its ciphertext is not all here yet (or it failed:
    /// then it is dropped for one refetch, and a second failure fails the clip).
    private func plainChunk(_ e: Entry, _ i: Int64) -> Data? {
        if let hit = e.opened.firstIndex(where: { $0.i == i }) {
            let c = e.opened.remove(at: hit)
            e.opened.append(c)
            return c.pt
        }
        guard let key = e.key else { return nil }
        let r = e.layout.cipherRange(i)
        guard e.map.contains(r), let ct = read(e, r.lowerBound, r.upperBound - r.lowerBound),
              Int64(ct.count) == r.upperBound - r.lowerBound else { return nil }
        if let pt = EncV2.openChunk(ct, i: i, key: key, prefix: e.prefix, layout: e.layout) {
            e.opened.append((i, pt))
            if e.opened.count > Self.openCacheSize {
                Self.wipe(&e.opened[0].pt)
                e.opened.removeFirst()
            }
            return pt
        }
        let n = (e.bad[i] ?? 0) + 1
        e.bad[i] = n
        Self.diag("badchunk id=\(e.id) i=\(i) n=\(n)")
        if n >= 2 { fail(e, "chunk \(i) failed twice"); return nil }
        e.map = Self.subtract(e.map, r)
        saveMeta(e)
        return nil
    }

    private static func subtract(_ map: ByteRangeMap, _ cut: Range<Int64>) -> ByteRangeMap {
        var out: [Range<Int64>] = []
        for r in map.ranges {
            if r.upperBound <= cut.lowerBound || r.lowerBound >= cut.upperBound { out.append(r); continue }
            if r.lowerBound < cut.lowerBound { out.append(r.lowerBound ..< cut.lowerBound) }
            if r.upperBound > cut.upperBound { out.append(cut.upperBound ..< r.upperBound) }
        }
        return ByteRangeMap(out)
    }

    // MARK: - Scheduling (ciphertext offsets)

    /// Where chunk `i` starts in the stored file; chunk 0 starts with the header.
    private func cipherStart(_ e: Entry, chunk i: Int64) -> Int64 { i == 0 ? 0 : e.layout.cipherOffset(i) }

    private func pieceStart(_ j: Int64) -> Int64 { j == 0 ? 0 : EncV2.headerSize + j * Self.pieceSize }
    private func pieceIndex(_ x: Int64) -> Int64 { x < EncV2.headerSize ? 0 : (x - EncV2.headerSize) / Self.pieceSize }

    private func pump(_ e: Entry) {
        guard !e.failed else { return }
        if e.watchers == 0 {
            if e.preloadEnd != nil, e.holdsPreloadSlot, !fetches.values.contains(where: { $0.entryId == e.id }) {
                startPreloadFetch(e)
            }
            return
        }
        guard e.remote != nil else { sign(e); return }
        let total = e.total
        let mine = fetches.values.filter { $0.entryId == e.id }
        var free = Self.maxFetches - mine.count
        // Each waiting request, as the ciphertext offset of the first chunk it still lacks.
        let waits: [Int64] = e.requests.compactMap { req -> Int64? in
            guard let d = req.r.dataRequest, d.currentOffset < e.layout.plainSize else { return nil }
            return cipherStart(e, chunk: e.layout.chunk(ofPlain: d.currentOffset))
        }.sorted()
        var wanted: [(range: Range<Int64>, urgent: Bool)] = []
        for w in waits {
            let horizon = min(total, w + Self.pieceSize * Int64(Self.readAheadPieces))
            for (i, r) in missingPieces(e, from: w, upTo: horizon, max: Self.readAheadPieces).enumerated() {
                wanted.append((r, i == 0 && r.lowerBound < w + Self.chunkCt + EncV2.headerSize))
            }
        }
        if e.fillAll {
            let ph = min(e.playhead, total)
            wanted += missingPieces(e, from: ph, upTo: total, max: Self.maxFetches).map { ($0, false) }
            wanted += missingPieces(e, from: 0, upTo: ph, max: Self.maxFetches).map { ($0, false) }
        }

        for want in wanted {
            let live = fetches.values.filter { $0.entryId == e.id }
            if live.contains(where: { $0.covers(want.range.lowerBound) }) { continue }
            if free <= 0 {
                guard want.urgent else { break }
                let victim = live
                    .filter { f in !waits.contains(where: { f.covers($0) }) }
                    .max { $0.cursor < $1.cursor }
                guard let victim else { break }
                fetches.removeValue(forKey: victim.task.taskIdentifier)
                victim.task.cancel()
                if victim.isPreload { endPreload(e, fetched: victim.cursor - victim.start) }
                free += 1
            }
            var r = want.range
            if let next = live.map(\.cursor).filter({ $0 > r.lowerBound && $0 < r.upperBound }).min() {
                r = r.lowerBound ..< next
            }
            startFetch(e, r, urgent: want.urgent, isPreload: false)
            free -= 1
        }
    }

    private func missingPieces(_ e: Entry, from: Int64, upTo: Int64, max n: Int) -> [Range<Int64>] {
        guard from < upTo, n > 0 else { return [] }
        var out: [Range<Int64>] = []
        var j = pieceIndex(from)
        while out.count < n {
            let lo = Swift.max(pieceStart(j), from)
            guard lo < upTo else { break }
            let hi = Swift.min(pieceStart(j + 1), upTo)
            if lo < hi, let m = e.map.firstMissing(in: lo ..< hi) { out.append(m) }
            j += 1
        }
        return out
    }

    private func startFetch(_ e: Entry, _ r: Range<Int64>, urgent: Bool, isPreload: Bool) {
        guard !r.isEmpty else { return }
        guard let remote = e.remote else { sign(e); return }
        var req = URLRequest(url: remote)
        req.setValue("bytes=\(r.lowerBound)-\(r.upperBound - 1)", forHTTPHeaderField: "Range")
        if isPreload {
            req.allowsExpensiveNetworkAccess = e.preloadCellular
            req.allowsConstrainedNetworkAccess = e.preloadCellular
        }
        let task = session.dataTask(with: req)
        task.priority = urgent ? URLSessionTask.highPriority
            : (isPreload ? URLSessionTask.lowPriority : URLSessionTask.defaultPriority)
        fetches[task.taskIdentifier] = Fetch(entryId: e.id, range: r, task: task, isPreload: isPreload)
        task.resume()
    }

    /// An "r2:" reference gets its short link from the server, then the clip carries on.
    private func sign(_ e: Entry) {
        guard e.remote == nil, !e.signing, R2Media.isRef(e.urlString) else {
            if e.remote == nil, !R2Media.isRef(e.urlString) { fail(e, "bad url") }
            return
        }
        e.signing = true
        let ref = e.urlString, via = e.via, id = e.id
        Task { [weak self] in
            let link = try? await R2Media.signedLink(ref, via: via)
            self?.queue.async {
                guard let self, let e = self.entries[id] else { return }
                e.signing = false
                guard let link else {
                    if e.watchers > 0 { self.fail(e, "sign") } else { self.endPreload(e, fetched: 0); self.settle(e) }
                    return
                }
                e.remote = link.url
                self.pump(e)
                self.settle(e)
            }
        }
    }

    /// A 403 on a signed link: forget it and sign once more.
    private func resign(_ e: Entry) -> Bool {
        guard R2Media.isRef(e.urlString), !e.resigned else { return false }
        e.resigned = true
        e.remote = nil
        let ref = e.urlString, id = e.id
        e.signing = true
        Task { [weak self] in
            await R2Media.forget(ref)
            self?.queue.async {
                guard let self, let e = self.entries[id] else { return }
                e.signing = false
                self.sign(e)
            }
        }
        return true
    }

    // MARK: - Preload

    private func enqueuePreload(_ id: String, _ url: String, _ enc: EncMeta, cellular: Bool) {
        if VideoCache.url(for: id) != nil { return }
        guard let e = entry(id, url, enc, nil) else { return }
        let want = min(Self.preloadBytes, e.total)
        if e.promoted || e.map.contains(0 ..< want) || e.watchers > 0 { settle(e); return }
        if e.preloadEnd != nil { return }
        e.preloadEnd = want
        e.preloadCellular = cellular
        if runningPreloads < Self.maxPreloads {
            runningPreloads += 1
            e.holdsPreloadSlot = true
            startPreloadFetch(e)
        } else {
            preloadQueue.insert(id, at: 0)
            while preloadQueue.count > Self.maxQueuedPreloads, let dropped = preloadQueue.popLast() {
                if let d = entries[dropped] { d.preloadEnd = nil; settle(d) }
            }
        }
    }

    private func startPreloadFetch(_ e: Entry) {
        guard let end = e.preloadEnd else { return }
        guard e.remote != nil else { sign(e); return }
        let target = min(end, e.total)
        let from = e.map.contiguous(from: 0)
        guard from < target else { endPreload(e, fetched: 0); return }
        startFetch(e, from ..< target, urgent: false, isPreload: true)
    }

    private func stopPreload(_ id: String) {
        preloadQueue.removeAll { $0 == id }
        guard let e = entries[id], e.watchers == 0 else { return }
        let running = fetches.values.filter { $0.entryId == id && $0.isPreload }
        if running.isEmpty {
            if e.holdsPreloadSlot { endPreload(e, fetched: 0) } else { e.preloadEnd = nil }
            settle(e)
            return
        }
        running.forEach { $0.task.cancel() }
    }

    private func endPreload(_ e: Entry, fetched: Int64) {
        if e.holdsPreloadSlot {
            e.holdsPreloadSlot = false
            runningPreloads = max(0, runningPreloads - 1)
            Self.diag("preload id=\(e.id) bytes=\(fetched) held=\(e.map.count) total=\(e.total)")
        }
        e.preloadEnd = nil
        flushMeta(e)
        while runningPreloads < Self.maxPreloads, !preloadQueue.isEmpty {
            let id = preloadQueue.removeFirst()
            guard let next = entries[id], next.preloadEnd != nil else { continue }
            if next.watchers > 0 { next.preloadEnd = nil; continue }
            runningPreloads += 1
            next.holdsPreloadSlot = true
            startPreloadFetch(next)
        }
    }

    // MARK: - Entries and files

    private func entry(_ id: String, _ url: String, _ enc: EncMeta, _ via: (cid: String, mid: String)?) -> Entry? {
        guard let layout = EncV2.layout(enc), let prefix = EncV2.prefix(enc) else { return nil }
        if let e = entries[id] {
            // Same id, another file (an edit replaced the clip): start clean.
            if e.layout == layout, e.prefix == prefix, e.urlString == url { return e }
            guard e.watchers == 0 else { return nil }
            forget(e)
        }
        if !R2Media.isRef(url), URL(string: url) == nil { return nil }
        let name = Self.fileName(id)
        let e = Entry(id: id, urlString: url, via: via, layout: layout, prefix: prefix,
                      dataURL: dir.appendingPathComponent(name + ".part"),
                      metaURL: dir.appendingPathComponent(name + ".partmeta"))
        loadMeta(e)
        entries[id] = e
        return e
    }

    private func forget(_ e: Entry) {
        for f in fetches.values where f.entryId == e.id {
            fetches.removeValue(forKey: f.task.taskIdentifier)
            f.task.cancel()
            if f.isPreload { endPreload(e, fetched: 0) }
        }
        try? e.handle?.close()
        e.handle = nil
        dropKey(e)
        let fm = FileManager.default
        try? fm.removeItem(at: e.dataURL)
        try? fm.removeItem(at: e.metaURL)
        entries[e.id] = nil
    }

    private func settle(_ e: Entry) {
        guard entries[e.id] === e, e.watchers == 0, e.preloadEnd == nil, !e.signing, !e.promoting,
              !fetches.values.contains(where: { $0.entryId == e.id }) else { return }
        flushMeta(e)
        try? e.handle?.close()
        e.handle = nil
        dropKey(e)
        // The ciphertext has done its job once the clear clip is in VideoCache.
        if e.promoted {
            try? FileManager.default.removeItem(at: e.dataURL)
            try? FileManager.default.removeItem(at: e.metaURL)
        }
        entries[e.id] = nil
    }

    private static func fileName(_ id: String) -> String {
        String(id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
    }

    /// The map on disk names the layout it belongs to, so a partial of another file is never mixed in.
    private struct Meta: Codable {
        var size: Int64
        var n: String
        var ranges: [[Int64]]
    }

    private func loadMeta(_ e: Entry) {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: e.metaURL),
              let m = try? JSONDecoder().decode(Meta.self, from: data),
              m.size == e.total, m.n == Data(e.prefix).base64EncodedString() else {
            try? fm.removeItem(at: e.metaURL)
            try? fm.removeItem(at: e.dataURL)
            return
        }
        let map = ByteRangeMap(m.ranges.compactMap { $0.count == 2 && $0[0] < $0[1] ? $0[0] ..< $0[1] : nil })
        let size = ((try? fm.attributesOfItem(atPath: e.dataURL.path))?[.size] as? NSNumber)?.int64Value
        guard let size, size >= (map.ranges.last?.upperBound ?? 0) else {
            try? fm.removeItem(at: e.metaURL)
            try? fm.removeItem(at: e.dataURL)
            return
        }
        e.map = map
    }

    private func saveMeta(_ e: Entry) {
        guard !e.promoted else { return }
        let m = Meta(size: e.total, n: Data(e.prefix).base64EncodedString(),
                     ranges: e.map.ranges.map { [$0.lowerBound, $0.upperBound] })
        if let data = try? JSONEncoder().encode(m) { try? data.write(to: e.metaURL, options: .atomic) }
        e.unsaved = 0
    }

    private func flushMeta(_ e: Entry) {
        if e.unsaved > 0 { saveMeta(e) }
    }

    private func openHandle(_ e: Entry) -> FileHandle? {
        if let h = e.handle { return h }
        let fm = FileManager.default
        if !fm.fileExists(atPath: e.dataURL.path) {
            e.map = ByteRangeMap()
            e.unsaved = 0
            fm.createFile(atPath: e.dataURL.path, contents: nil,
                          attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        }
        e.handle = try? FileHandle(forUpdating: e.dataURL)
        return e.handle
    }

    private func read(_ e: Entry, _ offset: Int64, _ length: Int64) -> Data? {
        guard length > 0, let h = openHandle(e) else { return nil }
        do {
            try h.seek(toOffset: UInt64(offset))
            return try h.read(upToCount: Int(length))
        } catch {
            return nil
        }
    }

    private func write(_ e: Entry, _ offset: Int64, _ data: Data) {
        guard !data.isEmpty, !e.promoted, let h = openHandle(e) else { return }
        do {
            try h.seek(toOffset: UInt64(offset))
            try h.write(contentsOf: data)
            e.map.insert(offset ..< offset + Int64(data.count))
            e.unsaved += Int64(data.count)
            if e.unsaved >= Self.metaSaveEvery { saveMeta(e) }
        } catch {
            // Not recorded, so it is simply fetched again.
        }
    }

    /// Every ciphertext byte is here: open it all into the clip's normal cached copy. Needs the key,
    /// so only while a player holds the clip (a preload that happens to complete waits for the next
    /// open, or the full download opens it).
    private func promoteIfComplete(_ e: Entry) {
        guard !e.promoted, !e.promoting, let key = e.key, e.map.isComplete(total: e.total) else { return }
        if VideoCache.url(for: e.id) != nil { e.promoted = true; return }
        try? e.handle?.synchronize()
        let tmp = dir.appendingPathComponent(Self.fileName(e.id) + ".open.mp4")
        // The decrypt runs off `queue` with its own copy of the key (the entry's may be dropped
        // meanwhile); the result lands back on `queue`.
        e.promoting = true
        let k = KeyCopy(key)
        let src = e.dataURL, prefix = e.prefix, layout = e.layout
        promoteQueue.async { [weak self] in
            let ok = EncV2.openFile(src, to: tmp, key: k.bytes, prefix: prefix, layout: layout)
            k.zero()
            guard let self else { return }
            self.queue.async { self.finishPromote(e, tmp: tmp, ok: ok) }
        }
    }

    private func finishPromote(_ e: Entry, tmp: URL, ok: Bool) {
        e.promoting = false
        // Wiped or forgotten meanwhile: the clear file goes, nothing is adopted.
        guard entries[e.id] === e else { try? FileManager.default.removeItem(at: tmp); return }
        guard ok else {
            // A chunk that did not verify sits somewhere in the file: the player meets it chunk by
            // chunk anyway; the full download (which refuses it too) is the fallback.
            Self.diag("promote failed id=\(e.id)")
            settle(e)
            return
        }
        guard VideoCache.adopt(tmp, for: e.id) != nil else {
            try? FileManager.default.removeItem(at: tmp); settle(e); return
        }
        e.promoted = true
        e.unsaved = 0
        try? FileManager.default.removeItem(at: e.metaURL)
        Self.diag("complete id=\(e.id) bytes=\(e.layout.plainSize)")
        let url = e.urlString
        Task { @MainActor in MediaDownloads.shared.noteStoredElsewhere(url) }
        // Settle skipped this entry while the open ran; with no player left it goes now.
        settle(e)
    }

    private func fail(_ e: Entry, _ why: String) {
        guard !e.failed else { return }
        e.failed = true
        Self.diag("fail id=\(e.id) \(why) held=\(e.map.count)")
        for f in fetches.values where f.entryId == e.id {
            fetches.removeValue(forKey: f.task.taskIdentifier)
            f.task.cancel()
            if f.isPreload { endPreload(e, fetched: f.cursor - f.start) }
        }
        let stranded = e.requests
        e.requests.removeAll()
        stranded.forEach { $0.r.finishLoading(with: URLError(.badServerResponse)) }
        flushMeta(e)
    }

    private static func totalLength(_ http: HTTPURLResponse) -> Int64? {
        if let range = http.value(forHTTPHeaderField: "Content-Range"), let slash = range.range(of: "/") {
            let tail = range[slash.upperBound...]
            if tail != "*", let n = Int64(tail) { return n }
        }
        if http.statusCode == 200, http.expectedContentLength > 0 { return http.expectedContentLength }
        return nil
    }

    private func wipe() {
        for f in fetches.values { f.task.cancel() }
        fetches.removeAll()
        for e in entries.values {
            e.requests.forEach { $0.r.finishLoading(with: URLError(.cancelled)) }
            e.requests.removeAll()
            try? e.handle?.close()
            dropKey(e)
        }
        entries.removeAll()
        preloadQueue.removeAll()
        runningPreloads = 0
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: f)
        }
    }
}

// MARK: - Bytes arriving (on the same queue)

extension EncVideoStream: URLSessionDataDelegate {

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let f = fetches[dataTask.taskIdentifier], let e = entries[f.entryId],
              let http = response as? HTTPURLResponse else { completionHandler(.cancel); return }
        // The server's size must be the one `enc.ps` promises (spec section 5).
        if let t = Self.totalLength(http), t != e.total {
            fetches.removeValue(forKey: dataTask.taskIdentifier)
            completionHandler(.cancel)
            if f.isPreload { endPreload(e, fetched: 0) }
            if e.watchers > 0 { fail(e, "size \(t) != \(e.total)") } else { settle(e) }
            return
        }
        switch http.statusCode {
        case 206:
            e.resigned = false
        case 200:
            e.resigned = false
            f.cursor = 0
            f.end = f.isPreload ? min(e.total, e.preloadEnd ?? Self.preloadBytes) : e.total
        default:
            fetches.removeValue(forKey: dataTask.taskIdentifier)
            completionHandler(.cancel)
            if f.isPreload { endPreload(e, fetched: 0) }
            if http.statusCode == 403, e.watchers > 0 {
                // A transfer that left on a link already replaced, or while a new one is being
                // signed, just waits for the new link.
                if e.signing || dataTask.originalRequest?.url != e.remote { pump(e); return }
                if resign(e) { return }
            }
            if e.watchers > 0 { fail(e, "status=\(http.statusCode)") } else { settle(e) }
            return
        }
        completionHandler(.allow)
        serveAll(e)
        pump(e)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let f = fetches[dataTask.taskIdentifier], let e = entries[f.entryId] else {
            dataTask.cancel(); return
        }
        let room = f.end - f.cursor
        guard room > 0 else { dataTask.cancel(); return }
        let keep = Int64(data.count) > room ? data.prefix(Int(room)) : data
        write(e, f.cursor, Data(keep))
        f.cursor += Int64(keep.count)
        if f.cursor >= f.end, keep.count < data.count { dataTask.cancel() }
        serveAll(e)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let f = fetches.removeValue(forKey: task.taskIdentifier), let e = entries[f.entryId] else { return }
        let cancelled = (error as? URLError)?.code == .cancelled
        if f.isPreload { endPreload(e, fetched: f.cursor - f.start) }
        if let error, !cancelled, !f.isPreload, e.watchers > 0 {
            e.errors += 1
            Self.diag("neterr id=\(e.id) n=\(e.errors) \((error as? URLError)?.code.rawValue ?? -1)")
            if e.errors >= Self.maxNetworkErrors { fail(e, "network"); return }
            queue.asyncAfter(deadline: .now() + 0.5 * Double(e.errors)) { [weak self, weak e] in
                guard let self, let e, self.entries[e.id] === e else { return }
                self.pump(e)
            }
            return
        }
        if error == nil { e.errors = 0 }
        flushMeta(e)
        promoteIfComplete(e)
        serveAll(e)
        pump(e)
        settle(e)
    }
}
