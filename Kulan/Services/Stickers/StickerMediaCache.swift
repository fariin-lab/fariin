import UIKit
import ImageIO
import CryptoKit

// ⛔ THE VIDEO STICKER FILES ON THIS PHONE — owner 2026-12-01 ("no lag"; vsticker SPEC 7.1
// StickerMediaCache, R13, R25, 6 "damaged files").
//
// Disk, under Caches/vstk (the system may clear it; everything here can be fetched again):
//   • files/  sticker MP4s ready to play (a private one DECRYPTED, written with file protection), LRU
//             60 MB (40 MB when the phone has < 500 MB free);
//   • pics/   posters and thumbs of PUBLIC stickers (a private one's poster lives in DiskImageCache
//             under its message link, as today), LRU 30 MB.
// Memory: the 24 px `mini` pictures (tiny, decoded once) and posters (NSCache 24 MB, dropped on a
// memory warning by NSCache itself).
//
// Rules:
//   • ONE fetch per file at a time (callers asking together share it);
//   • a file that downloaded but is not an MP4 / too big / would not decrypt is BROKEN for the rest
//     of the session: never fetched again per scroll (SPEC 6). A network failure may retry after 60 s;
//   • size and container are checked BEFORE anything decodes it;
//   • wiped at sign-out (StickerStore.wipe).
// The MP4 key is its own (`vstk:` + link), never the poster's, so a poster-only forward from an old
// build and a video message never share an entry (R13).
final class StickerMediaCache: @unchecked Sendable {
    static let shared = StickerMediaCache()

    private let fm = FileManager.default
    private let queue = DispatchQueue(label: "StickerMediaCache", qos: .utility)
    private let lock = NSLock()
    private var inflight: [String: Task<URL?, Never>] = [:]
    private var broken: Set<String> = []
    private var netFailedAt: [String: Date] = [:]
    private let minis = NSCache<NSString, UIImage>()
    private let posters = NSCache<NSString, UIImage>()

    private init() {
        minis.countLimit = 400
        posters.totalCostLimit = 24 * 1024 * 1024
    }

    // MARK: Folders

    static var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("vstk", isDirectory: true)
    }
    static var filesDir: URL { root.appendingPathComponent("files", isDirectory: true) }
    static var picsDir: URL { root.appendingPathComponent("pics", isDirectory: true) }

    private static func name(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).prefix(20).map { String(format: "%02x", $0) }.joined()
    }
    private static func videoFile(_ key: String) -> URL { filesDir.appendingPathComponent(name("vstk:" + key) + ".mp4") }
    private static func picFile(_ key: String) -> URL { picsDir.appendingPathComponent(name("pic:" + key) + ".img") }

    /// The poster of public sticker `sha` if it is on disk now (sync; StickerStore.fileURL).
    static func cachedPosterFile(sha: String) -> URL? {
        guard PublicSticker.isSha(sha) else { return nil }
        let f = picFile("poster:" + sha)
        return FileManager.default.fileExists(atPath: f.path) ? f : nil
    }

    // MARK: The MP4 to play

    /// Where the MP4 of `sticker` (as shown in a keyboard, Popular or search) is on disk, fetching a
    /// public one when needed. Mine: my own file. nil = not a video sticker, or not available now.
    func videoFile(for s: Sticker) async -> URL? {
        guard s.isVideo else { return nil }
        if s.source == .mine {
            return await MainActor.run { StickerStore.shared.videoFileURL(for: s) }
        }
        guard s.isPublic, let link = StickerURLs.publicMain(sha: s.stickerId, kind: .video) else { return nil }
        return await fetchVideo(key: link, link: link, via: nil, open: nil)
    }

    /// The MP4 of a sticker MESSAGE (chat bubble). Mine and still on this phone: that file. Private:
    /// fetched (through a signed link for "r2:"), opened with the message's key + the MP4 nonce
    /// (`StickerWire.videoMeta`). Public: fetched as is.
    func videoFile(for m: Message, cid: String) async -> URL? {
        guard let w = m.stickerWire, w.isVideo, let s = m.sticker else { return nil }
        // My own, before the link check: the bubble of a sticker I just sent has no `stkVideoUrl` yet
        // (the optimistic message), and it plays from my file at once (bubble builder, 2026-12-01).
        if s.source == .mine, m.authorId == ChatService.uid,
           let mine = await MainActor.run(body: { StickerStore.shared.videoFileURL(for: s) }) {
            return mine
        }
        // A public sticker's MP4 is built from its sha on our host, never taken from the message: a
        // sender could name any server there and every reader's phone would call it (deep check M2).
        if s.isPublic {
            guard PublicSticker.isSha(s.stickerId),
                  let link = StickerURLs.publicMain(sha: s.stickerId, kind: .video) else { return nil }
            return await fetchVideo(key: link, link: link, via: nil, open: nil)
        }
        guard let link = w.videoUrl, StickerURLs.isTrustedPrivateVideoLink(link, cid: cid) else { return nil }
        // A group that keeps its files in the clear: the MP4 is stored as it is (groups only, as
        // `Crypto.decryptBytes` rules for a plain file).
        if m.enc?.isPlain == true {
            guard Crypto.isGroupCid(cid) else { return nil }
            return await fetchVideo(key: link, link: link, via: (cid, m.id), open: nil)
        }
        guard let meta = w.videoMeta(from: m.enc) else { return nil }
        return await fetchVideo(key: link, link: link, via: (cid, m.id)) { cipher in
            await Crypto.shared.decryptBytes(cid, cipher: cipher, meta: meta)
        }
    }

    /// Already on disk (no fetch): for a tile that wants to know at once.
    func cachedVideoFile(link: String) -> URL? {
        let f = Self.videoFile(link)
        return fm.fileExists(atPath: f.path) ? f : nil
    }

    private func fetchVideo(key: String, link: String, via: (String, String)?,
                            open: ((Data) async -> Data?)?) async -> URL? {
        let file = Self.videoFile(key)
        if fm.fileExists(atPath: file.path) {
            touch(file)
            return file
        }
        if isBroken(key) { return nil }
        if let t = joinOrStart(key, { [weak self] in
            guard let self else { return nil }
            let data: Data
            do {
                data = try await MediaSession.fieldData(link, via: via.map { (cid: $0.0, mid: $0.1) })
            } catch {
                self.markNetFailure(key)
                return nil
            }
            // Size and container before anything reads it further.
            let maxCipher = VideoStickerSpec.maxBytes * 3   // a server cap of 400 KB plus slack for old files
            guard data.count > 16, data.count <= maxCipher else { self.markBroken(key); return nil }
            var plain = data
            if let open {
                guard let opened = await open(data) else { self.markBroken(key); return nil }
                plain = opened
            }
            guard Self.looksLikeMP4(plain) else { self.markBroken(key); return nil }
            do {
                try self.fm.createDirectory(at: Self.filesDir, withIntermediateDirectories: true)
                try plain.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch { return nil }
            self.trim(Self.filesDir, budget: self.videoBudget)
            return file
        }) {
            return await t.value
        }
        return nil
    }

    /// An ISO-BMFF file ("ftyp" box first). Anything else is never handed to a decoder.
    static func looksLikeMP4(_ d: Data) -> Bool {
        guard d.count > 12 else { return false }
        return d[d.startIndex + 4] == 0x66 && d[d.startIndex + 5] == 0x74
            && d[d.startIndex + 6] == 0x79 && d[d.startIndex + 7] == 0x70
    }

    // MARK: Pictures

    /// The 24 px mini as a picture (decoded once). nil = no mini or damaged.
    func mini(_ b64: String?) -> UIImage? {
        guard let b64, !b64.isEmpty, b64.count <= VideoStickerSpec.maxMiniChars else { return nil }
        let k = b64 as NSString
        if let img = minis.object(forKey: k) { return img }
        guard let d = Data(base64Encoded: b64), d.count < 2048, let img = UIImage(data: d) else { return nil }
        minis.setObject(img, forKey: k)
        return img
    }

    /// The still of a sticker for a keyboard / Popular / search tile: thumb (`small`) or poster.
    /// Mine: my own files. Public: fetched once into pics/. Decoded off the main thread, downsampled
    /// to `pixels` (the tile's pixel side).
    func still(for s: Sticker, small: Bool, pixels: CGFloat) async -> UIImage? {
        let memKey = "\(s.id)#\(small ? "t" : "p")#\(Int(pixels))" as NSString
        if let img = posters.object(forKey: memKey) { return img }
        var file: URL?
        if s.source == .mine || !s.isPublic {
            file = await MainActor.run { small ? StickerStore.shared.thumbFileURL(for: s) : StickerStore.shared.fileURL(for: s) }
        } else {
            let kind: StickerKind = s.isVideo ? .video : .image
            let sha = s.stickerId
            let link = small ? StickerURLs.publicThumb(sha: sha, kind: kind) : StickerURLs.publicPoster(sha: sha, kind: kind)
            if let link { file = await fetchPic(key: (small ? "thumb:" : "poster:") + sha, link: link) }
        }
        guard let file, let img = Self.downsample(file, pixels: pixels) else { return nil }
        posters.setObject(img, forKey: memKey, cost: Int(img.size.width * img.size.height * img.scale * img.scale * 4))
        return img
    }

    private func fetchPic(key: String, link: String) async -> URL? {
        let file = Self.picFile(key)
        if fm.fileExists(atPath: file.path) { touch(file); return file }
        if isBroken(key) { return nil }
        if let t = joinOrStart(key, { [weak self] in
            guard let self else { return nil }
            guard let d = try? await MediaSession.fieldData(link) else { self.markNetFailure(key); return nil }
            guard d.count <= 512 * 1024, Self.headerSize(d).map({ $0.width <= 4096 && $0.height <= 4096 }) == true else {
                self.markBroken(key); return nil
            }
            do {
                try self.fm.createDirectory(at: Self.picsDir, withIntermediateDirectories: true)
                try d.write(to: file, options: .atomic)
            } catch { return nil }
            self.trim(Self.picsDir, budget: 30 * 1024 * 1024)
            return file
        }) {
            return await t.value
        }
        return nil
    }

    /// Pixel size from the header only (no decode), so a hostile 8000 px header is refused first.
    static func headerSize(_ d: Data) -> CGSize? {
        guard let src = CGImageSourceCreateWithData(d as CFData, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, w > 0, h > 0 else { return nil }
        return CGSize(width: w, height: h)
    }

    static func downsample(_ file: URL, pixels: CGFloat) -> UIImage? {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(file as CFURL, opts as CFDictionary) else { return nil }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(32, min(pixels, 1024)),
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: Prefetch (SPEC 7.1: Stickers tab open = thumbs for the first 40, MP4s for the first 15)

    func prefetch(_ stickers: [Sticker], videos: Int = 15, stills: Int = 40, pixels: CGFloat = 140) {
        let lowData = Self.lowDataMode
        Task.detached(priority: .utility) {
            for s in stickers.prefix(stills) { _ = await self.still(for: s, small: true, pixels: pixels) }
            guard !lowData else { return }
            for s in stickers.prefix(videos) where s.isVideo && s.isPublic { _ = await self.videoFile(for: s) }
        }
    }

    /// Low Data Mode on the current path: thumbs only, videos on demand.
    static var lowDataMode: Bool { lowDataLock.withLock { lowDataOn } }
    static func setLowDataMode(_ on: Bool) { lowDataLock.withLock { lowDataOn = on } }
    private static let lowDataLock = NSLock()
    private static var lowDataOn = false

    // MARK: Sign-out

    func wipe() {
        lock.withLock {
            for t in inflight.values { t.cancel() }
            inflight = [:]
            broken = []
            netFailedAt = [:]
        }
        minis.removeAllObjects()
        posters.removeAllObjects()
        try? fm.removeItem(at: Self.root)
    }

    // MARK: Helpers

    private func joinOrStart(_ key: String, _ work: @escaping @Sendable () async -> URL?) -> Task<URL?, Never>? {
        lock.withLock {
            if let t = inflight[key] { return t }
            let t = Task<URL?, Never>(priority: .utility) { [weak self] in
                let out = await work()
                self?.lock.withLock { self?.inflight[key] = nil }
                return out
            }
            inflight[key] = t
            return t
        }
    }

    private func isBroken(_ key: String) -> Bool {
        lock.withLock {
            if broken.contains(key) { return true }
            if let t = netFailedAt[key], Date().timeIntervalSince(t) < 60 { return true }
            return false
        }
    }
    private func markBroken(_ key: String) { lock.withLock { _ = broken.insert(key) } }
    private func markNetFailure(_ key: String) { lock.withLock { netFailedAt[key] = Date() } }

    private func touch(_ file: URL) {
        queue.async { try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path) }
    }

    private var videoBudget: Int {
        let free = (try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? Int64.max
        return free < 500 * 1024 * 1024 ? 40 * 1024 * 1024 : 60 * 1024 * 1024
    }

    /// Oldest-used files out until the folder fits `budget`.
    private func trim(_ dir: URL, budget: Int) {
        queue.async {
            let fm = FileManager.default
            let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { return }
            var rows: [(url: URL, at: Date, size: Int)] = items.compactMap { u -> (url: URL, at: Date, size: Int)? in
                guard let v = try? u.resourceValues(forKeys: Set(keys)) else { return nil }
                return (u, v.contentModificationDate ?? .distantPast, v.fileSize ?? 0)
            }
            var total = rows.reduce(0) { $0 + $1.size }
            guard total > budget else { return }
            rows.sort { $0.at < $1.at }
            for r in rows where total > budget {
                try? fm.removeItem(at: r.url)
                total -= r.size
            }
        }
    }
}
