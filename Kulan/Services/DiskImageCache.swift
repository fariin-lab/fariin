import UIKit
import ImageIO
import CryptoKit

extension UIImage {
    // The standard quantized-decode idea: never hold a bitmap bigger than the screen needs. A 12MP photo
    // decodes to ~48MB; bounded to 2048px it's ~12MB with no visible difference in a bubble or a
    // full-screen view (deep pinch-zoom re-reads the full bytes from disk if ever needed).
    func boundedForDisplay(maxPixels: CGFloat = 2048) -> UIImage {
        let w = size.width * scale, h = size.height * scale
        let m = max(w, h)
        guard m > maxPixels else { return self }
        let f = maxPixels / m
        let target = CGSize(width: floor(w * f), height: floor(h * f))
        return preparingThumbnail(of: target) ?? self
    }
}

// Two-tier media cache: NSCache (memory) + persistent disk (app Caches dir).
//
// Once an image or story is fetched it is written to disk, so reopening a chat /
// story or relaunching the app loads it INSTANTLY from local storage with no
// network request — and it stays viewable offline (the standard messenger behaviour).
//
// Encrypted chat media is stored DECRYPTED but with iOS file protection
// (.completeFileProtectionUnlessOpen), so it is encrypted at rest while the device
// is locked — the standard approach used by secure messengers.
//
// A size budget (LRU by last-access date) keeps the cache from bloating storage;
// iOS may additionally purge the Caches dir under storage pressure, which is fine.
final class DiskImageCache {
    static let shared = DiskImageCache()

    private let mem = NSCache<NSString, UIImage>()
    /// Row pictures decoded at the size they are drawn (`fillImage`), keyed by url + pixel box.
    /// Separate from `mem` so a scroll through a channel of albums does not push the viewer's
    /// full-size copies out, and so a tile never holds a 2048 px bitmap to draw 600 px of it.
    private let fills: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()
    private let dir: URL
    // WRITES + TRIMMING stay SERIAL: two writers and the LRU trim must not interleave.
    private let io = DispatchQueue(label: "DiskImageCache.io", qos: .utility)
    // READS are CONCURRENT and user-initiated. They were on the serial `io` queue at .utility, so
    // after a relaunch - when the memory cache is empty and every visible photo needs a disk read -
    // all of them queued behind each other, one file read plus one full bitmap decode at a time, at a
    // QoS iOS deliberately throttles. That is what made already-seen photos fill in one by one from
    // grey placeholders. Nothing was being re-downloaded; the reads were just single-file.
    private let read = DispatchQueue(label: "DiskImageCache.read", qos: .userInitiated,
                                     attributes: .concurrent)
    // 500 MB, up from 250 when received chat photos joined the cache tier (audit M18): they share
    // the budget with avatars, stickers and previews, and the oldest download again when needed.
    private let maxBytes = 500 * 1024 * 1024

    /// What a decoded image holds in memory: its pixels times four bytes.
    private static func cost(_ img: UIImage) -> Int {
        let px = img.size.width * img.scale * img.size.height * img.scale
        return max(1, Int(px) * 4)
    }

    private init() {
        mem.countLimit = 250
        // AND A BYTE CEILING (audit 06 F7, 2026-10-23): 250 full-size photos decoded is far over a
        // gigabyte; MetricKit showed a 616 MB peak and background memory kills. Each entry is
        // costed by its decoded size, so NSCache evicts by memory, not by count alone.
        mem.totalCostLimit = 120 * 1024 * 1024
        // Application Support, NOT Caches: iOS reclaims Caches under storage pressure, which was making
        // cached photos/avatars re-download after the OS purged them. Application Support is permanent
        // (secure messengers store media here); the LRU budget below bounds growth ourselves. Excluded
        // from iCloud backup + file-protected at rest.
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        dir = base.appendingPathComponent("MediaCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var mutableDir = dir; try? mutableDir.setResourceValues(values)
        // One-time migration: move any files from the old Caches location so nothing re-downloads
        // on the first launch after this change.
        let oldDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MediaCache", isDirectory: true)
        if FileManager.default.fileExists(atPath: oldDir.path) {
            io.async { [dir] in
                let fm = FileManager.default
                if let items = try? fm.contentsOfDirectory(at: oldDir, includingPropertiesForKeys: nil) {
                    for u in items {
                        let dest = dir.appendingPathComponent(u.lastPathComponent)
                        if !fm.fileExists(atPath: dest.path) { try? fm.moveItem(at: u, to: dest) }
                    }
                }
                try? fm.removeItem(at: oldDir)
            }
        }
        // The standard LRU cache evacuates in the background: decoded UIImages are the app's biggest heap
        // objects, and a backgrounded app holding hundreds of them is first in line for jetsam (and
        // background thermal work). The disk tier stays, so reopening is still instant.
        // Evict on real MEMORY PRESSURE, not on every backgrounding. Clearing on background meant that
        // switching to another app and coming straight back re-shimmered every visible photo - the user
        // reported this as "restarting the app", but it fired far more often than that. NSCache already
        // evacuates itself under pressure and when the app is jetsam-eligible, so the original concern is
        // handled by the system; throwing the whole tier away on every app switch was pure cost.
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.mem.removeAllObjects()
        }
        seedIndex()   // one directory listing, no file reads — see isCached
    }

    // WHAT IS ON DISK, answerable synchronously and with ZERO file IO.
    //
    // The problem this solves: the only synchronous "do I already have this?" check in the app was
    // `memoryImage`, i.e. memory only - and memory is empty on every launch AND wiped on every
    // backgrounding (see the observer above). So a photo that has been on disk for a week still had no
    // way to say so before the first frame was committed, and every view fell through to a skeleton
    // shimmer and only swapped in the real image a frame or more later. Nothing was being re-downloaded;
    // the app simply could not tell.
    //
    // A `Set` of hashed filenames answers it instantly. It is seeded once from a SINGLE directory
    // listing - no file reads, no decodes - and kept in step by every path that adds or removes a file.
    // Deliberately NOT a disk probe per lookup: `fileExists` on the main thread during a scroll is the
    // kind of hitch this cache exists to avoid.
    private var index = Set<String>()
    private let indexLock = NSLock()
    /// The directory listing has landed in `index`. Under `indexLock`.
    ///
    /// ⛔ BEFORE IT HAS, AN EMPTY INDEX IS NOT "NOT ON DISK" (owner 2026-11-30, cold start: his own
    /// face on the pinned row and on the Settings tab grey for a second, the rows under it fine).
    /// `seedIndex` lists the folder on the background `io` queue, and this singleton is first
    /// touched by the very first avatar of the launch. That avatar asked `isCached` before the
    /// listing was back, got "no", drew the placeholder and waited for the async read. The rows
    /// built a moment later found the index filled. So until the seed is in, a miss probes the
    /// file itself (see `probeBeforeSeed`): a few `fileExists` calls in the first milliseconds of
    /// a launch, and none after.
    private var seeded = false

    private func indexInsert(_ k: String) { indexLock.lock(); index.insert(k); indexLock.unlock() }
    private func indexRemove(_ k: String) { indexLock.lock(); index.remove(k); indexLock.unlock() }

    /// Is this URL already on disk? Pure in-memory set lookup, safe to call on the main thread from a
    /// view body. A false positive is harmless: the view holds a blank frame instead of a shimmer and
    /// the normal async load fills it exactly as before.
    func isCached(_ url: String) -> Bool {
        if mem.object(forKey: url as NSString) != nil { return true }
        let k = key(url)
        indexLock.lock()
        let here = index.contains(k)
        let ready = seeded
        indexLock.unlock()
        if here { return true }
        if !ready, probeBeforeSeed(url, k) { return true }
        // The same picture cached under another message's url (a forward, `MediaOrigin`): the read
        // paths below clone it into this url's slot, so this counts as cached and nothing downloads.
        guard let other = MediaOrigin.imageSource(for: url) else { return false }
        let ok = key(other)
        indexLock.lock(); defer { indexLock.unlock() }
        return index.contains(ok)
    }

    /// ⛔ CACHE BY FILE, NOT BY MESSAGE (owner 2026-11-15). This url has no file yet but `MediaOrigin`
    /// knows the same picture under another url (forwards only): clone that message's OWN file into
    /// this url's ALIAS file (`.ali`, APFS clone, same folder). An alias file is for showing only:
    /// `ownRawData`, the forward input, never reads it. Runs on the read queue, before a read. Costs
    /// one dictionary lookup when there is no alias.
    private func adoptAliasIfMissing(_ url: String) {
        guard let other = MediaOrigin.imageSource(for: url) else { return }
        let fm = FileManager.default
        guard !fm.fileExists(atPath: fileURL(url, owned: true).path),
              !fm.fileExists(atPath: fileURL(url).path),
              !fm.fileExists(atPath: aliasFileURL(url).path) else { return }
        let src = ownFileURL(other)
        guard fm.fileExists(atPath: src.path) else { return }
        let dest = aliasFileURL(url)
        try? fm.copyItem(at: src, to: dest)
        if fm.fileExists(atPath: dest.path) { indexInsert(key(url)) }
    }

    private func seedIndex() {
        io.async { [weak self] in
            guard let self else { return }
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            // BOTH kinds seed the index — an owned photo is still "cached" for isCached's purposes.
            let keys = names.filter { $0.hasSuffix(".\(Self.cacheExt)") || $0.hasSuffix(".\(Self.ownedExt)")
                                      || $0.hasSuffix(".\(Self.aliasExt)") }
                .map { String($0.dropLast(4)) }
            indexLock.lock(); index.formUnion(keys); seeded = true; indexLock.unlock()
        }
    }

    /// `isCached` while the listing is still out: is this url's file (owned, cache or alias) there?
    /// A hit goes into the index so the next ask is the plain Set lookup.
    private func probeBeforeSeed(_ url: String, _ k: String) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL(url, owned: true).path)
                || fm.fileExists(atPath: fileURL(url).path)
                || fm.fileExists(atPath: aliasFileURL(url).path) else { return false }
        indexInsert(k)
        return true
    }

    private func key(_ url: String) -> String {
        let h = SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
        return Self.isStoryURL(url) ? Self.storyPrefix + h : h
    }

    // STORY FILES ARE NAMED APART (audit M19 check). The story row keeps card and cover bytes here,
    // and a plain Sign Out keeps this cache for the received chat photos, so the leaving account's
    // stories (close-friends ones included) stayed on the phone. A story url (its card key "url#600"
    // too) is stored as "s-<hash>", which `removeStoryEntries` can find without a list of urls.
    // Files cached under the old plain name are simply not found again and age out with the trim.
    private static let storyPrefix = "s-"
    private static func isStoryURL(_ url: String) -> Bool { url.contains("/o/stories%2F") }

    /// Sign-out (audit M19 check): every story file, and the memory tier, which cannot be searched by
    /// key and refills from disk. Synchronous, like `wipeEverything`.
    func removeStoryEntries() {
        mem.removeAllObjects()
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasPrefix(Self.storyPrefix) {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
            indexRemove((name as NSString).deletingPathExtension)
        }
        io.async { [weak self] in self?.cacheBytes = nil }   // the total lives on `io`
    }
    // TWO KINDS OF FILE IN ONE DIRECTORY, told apart by extension.
    //
    //   .img = CACHE. Re-downloadable (avatars, wallpapers, link previews, stickers). May be
    //          trimmed by the budget, swept by Keep Media, or wiped by Clear Cache.
    //   .own = OWNED. This phone's ONLY copy of a chat photo, the same promise VideoCache and
    //          AudioCache already make. NEVER deleted by trim, sweep or clear.
    //
    // The mailman model deletes the server object once the recipient has the file, so an owned
    // photo has nowhere to come back from. Every deleter below must skip `.own` or it is silent,
    // permanent data loss — exactly the bug that took Clear Cache off the About screen when it was
    // wiping voice notes.
    private static let cacheExt = "img"
    private static let ownedExt = "own"
    /// An alias copy of another message's picture (`MediaOrigin`, owner 2026-11-15). Cache tier: the
    /// trim, sweep and clear may take it, and it is cloned again from the source on the next read.
    private static let aliasExt = "ali"

    private func aliasFileURL(_ url: String) -> URL {
        dir.appendingPathComponent(key(url)).appendingPathExtension(Self.aliasExt)
    }

    /// This url's own bytes (owned, else cache copy), never an alias copy.
    private func ownFileURL(_ url: String) -> URL {
        let owned = fileURL(url, owned: true)
        return FileManager.default.fileExists(atPath: owned.path) ? owned : fileURL(url)
    }

    private func fileURL(_ url: String, owned: Bool = false) -> URL {
        dir.appendingPathComponent(key(url))
            .appendingPathExtension(owned ? Self.ownedExt : Self.cacheExt)
    }

    /// Where this url's bytes actually are: the owned copy wins, else the cache copy, else an alias
    /// copy (`MediaOrigin`). For showing; forward input uses `ownFileURL`.
    private func existingFileURL(_ url: String) -> URL {
        let own = ownFileURL(url)
        if FileManager.default.fileExists(atPath: own.path) { return own }
        let alias = aliasFileURL(url)
        return FileManager.default.fileExists(atPath: alias.path) ? alias : own
    }

    private static func isOwned(_ u: URL) -> Bool { u.pathExtension == ownedExt }

    // 2026-09-24 fix-all #209: a MEMORY hit refreshes the file's LRU date too. Only the disk-read
    // path touched it, so a photo seen every day but always served from memory kept its first
    // date and was the first thing the 250 MB trim deleted. Throttled to once per url per hour per
    // launch, and the file write goes to the serial `io` queue, so a scroll pays one dictionary
    // lookup per hit on the main thread and nothing else.
    private var lastTouch: [String: Date] = [:]
    private let touchLock = NSLock()
    private func touchOnHit(_ url: String) {
        let now = Date()
        touchLock.lock()
        if let t = lastTouch[url], now.timeIntervalSince(t) < 3600 { touchLock.unlock(); return }
        lastTouch[url] = now
        touchLock.unlock()
        guard isCached(url) else { return }
        io.async {
            try? FileManager.default.setAttributes([.modificationDate: now],
                                                   ofItemAtPath: self.existingFileURL(url).path)
        }
    }

    /// Synchronous MEMORY-only lookup (instant; safe on the main thread).
    func memoryImage(_ url: String) -> UIImage? {
        let m = mem.object(forKey: url as NSString)
        if m != nil { touchOnHit(url) }   // 2026-09-24 fix-all #209
        return m
    }

    /// SYNCHRONOUS first-frame read, for SMALL images only. Blocks the caller.
    ///
    /// `isCached` can already say "this file is on disk" instantly, but saying so is not enough: an
    /// AvatarView still had nothing to draw on the frame it was created, so every avatar rendered
    /// its coloured letter and then cross-faded to the real photo a frame or more later. On a cold
    /// launch that is EVERY avatar at once, because memory starts empty, and it reads as the app
    /// not knowing who its own contacts are (owner screenshots).
    ///
    /// Justified here because avatars are tiny. The `isCached` gate means a miss costs a Set lookup
    /// rather than a file probe, and the result is promoted to memory, so each url pays once per
    /// launch and every later row hits memory. Do NOT use this for full-size photos or video
    /// posters: those are big enough that reading them on the main thread would stutter a scroll.
    func smallImageSync(_ url: String) -> UIImage? {
        if let m = mem.object(forKey: url as NSString) { touchOnHit(url); return m }   // 2026-09-24 fix-all #209
        guard isCached(url), let data = try? Data(contentsOf: existingFileURL(url)),
              let raw = UIImage(data: data) else { return nil }
        let img = raw.boundedForDisplay() ?? raw
        mem.setObject(img, forKey: url as NSString, cost: Self.cost(img))
        touchOnHit(url)   // 2026-09-24 fix-all #209: a disk read is an access too
        return img
    }

    /// The file's bytes, synchronously, WITHOUT touching this cache's memory tier. For
    /// `ProfilePhotoLoader`, which keeps avatars in a memory cache of its own so gallery browsing
    /// cannot evict them. Gated on the index like `smallImageSync`, so a miss does no file IO.
    func bytesSync(_ url: String) -> Data? {
        guard isCached(url) || mem.object(forKey: url as NSString) != nil else { return nil }
        guard let data = try? Data(contentsOf: existingFileURL(url)) else { return nil }
        touchOnHit(url)
        return data
    }

    /// Bytes to disk only (no decoded copy in memory). See `bytesSync`.
    func storeBytes(_ bytes: Data, for url: String) {
        let f = fileURL(url)
        let k = key(url)
        io.async { [weak self] in
            try? bytes.write(to: f, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            self?.indexInsert(k)
            self?.trimIfNeeded(added: bytes.count)
        }
    }

    /// Memory only, and synchronous. For a view that has to draw on its FIRST frame: the async path
    /// below costs at least one frame even on a hit, and one frame of placeholder is a visible flash
    /// on anything that animates out of something already on screen. NSCache is thread-safe, so this
    /// is safe to call from a view's initialiser.
    func memoryImage(for url: String) -> UIImage? {
        let m = mem.object(forKey: url as NSString)
        if m != nil { touchOnHit(url) }   // 2026-09-24 fix-all #209
        return m
    }

    /// Memory hit → instant. Otherwise read from disk off-main, decode, and promote
    /// to memory. Returns nil if not cached anywhere (caller should then download).
    func image(for url: String) async -> UIImage? {
        if let m = mem.object(forKey: url as NSString) { touchOnHit(url); return m }   // 2026-09-24 fix-all #209
        return await withCheckedContinuation { cont in
            read.async {
                self.adoptAliasIfMissing(url)
                let f = self.existingFileURL(url)
                guard let data = try? Data(contentsOf: f), let raw = UIImage(data: data) else {
                    cont.resume(returning: nil); return
                }
                // Only this url's own file names it for other messages, never an alias copy.
                if f.pathExtension != Self.aliasExt { MediaOrigin.imageCached(url: url, bytes: data.count) }
                // Force the bitmap decode NOW (off-main) — UIImage(data:) is lazy and would
                // otherwise decode on the main thread at draw time, causing scroll hitches.
                // Bounded to display size so a huge original never becomes a huge bitmap in memory.
                let bounded = raw.boundedForDisplay()
                let img = (bounded === raw ? raw.preparingForDisplay() : bounded) ?? raw
                self.mem.setObject(img, forKey: url as NSString, cost: Self.cost(img))
                // Touch the file so LRU trimming keeps recently-viewed media.
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: f.path)
                cont.resume(returning: img)
            }
        }
    }

    // MARK: - Pictures at the size a row draws them

    /// ⛔ A ROW DRAWS A PHOTO AT ITS OWN SIZE, NOT AT 2048 px (owner 2026-11-11, build 1149: "channel
    /// scroll up and down is lag"). Album tiles and photo bubbles were handed the viewer's copy, a
    /// 2048 px bitmap (12 to 16 MB) for a tile of about 600 x 600 px. Two of those per channel post
    /// filled the 120 MB memory tier in four or five posts, so scrolling back re-read and re-decoded
    /// every photo and the GPU took a fresh 16 MB texture per tile, and each frame sampled the big
    /// texture down. The reference app decodes a row's picture once, off the main thread, at the
    /// size it is shown, and keeps it by url and size. Same here.
    ///
    /// The box is rounded UP to 64 px steps so a few points of layout difference share an entry.
    private static func fillBox(_ px: CGSize) -> (w: Int, h: Int) {
        func up(_ v: CGFloat) -> Int { max(64, Int((v / 64).rounded(.up)) * 64) }
        return (up(px.width), up(px.height))
    }
    private static func fillKey(_ url: String, _ box: (w: Int, h: Int)) -> NSString {
        "\(url)#fill\(box.w)x\(box.h)" as NSString
    }

    /// Memory only, synchronous: the picture for `url` decoded to cover `pixels` (aspect fill).
    func memoryFillImage(_ url: String, pixels: CGSize) -> UIImage? {
        guard pixels.width >= 1, pixels.height >= 1 else { return nil }
        return fills.object(forKey: Self.fillKey(url, Self.fillBox(pixels)))
    }

    /// The picture for `url`, decoded off the main thread at the smallest size that still covers
    /// `pixels` when aspect-filled. Made from the full copy when it is in memory (a download that
    /// just landed: its file may still be on the write queue), else straight from the file with
    /// ImageIO, which never builds the full bitmap. A picture already smaller than the box comes back
    /// through `image(for:)` unchanged. Nil when nothing is cached.
    func fillImage(for url: String, pixels: CGSize) async -> UIImage? {
        guard pixels.width >= 1, pixels.height >= 1 else { return await image(for: url) }
        let box = Self.fillBox(pixels)
        let key = Self.fillKey(url, box)
        if let hit = fills.object(forKey: key) { touchOnHit(url); return hit }
        let full = mem.object(forKey: url as NSString)
        let made: UIImage?? = await withCheckedContinuation { cont in
            read.async {
                let target = CGSize(width: box.w, height: box.h)
                // `.some(nil)`: the picture is not bigger than the box; the caller takes the full path.
                if let full {
                    let w = full.size.width * full.scale, h = full.size.height * full.scale
                    let s = max(target.width / max(w, 1), target.height / max(h, 1))
                    guard s < 0.9 else { cont.resume(returning: .some(nil)); return }
                    let size = CGSize(width: (w * s).rounded(.up), height: (h * s).rounded(.up))
                    cont.resume(returning: .some(full.preparingThumbnail(of: size)))
                    return
                }
                self.adoptAliasIfMissing(url)
                let f = self.existingFileURL(url)
                guard let src = CGImageSourceCreateWithURL(f as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                      let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                      var w = (props[kCGImagePropertyPixelWidth] as? NSNumber).map({ CGFloat($0.doubleValue) }),
                      var h = (props[kCGImagePropertyPixelHeight] as? NSNumber).map({ CGFloat($0.doubleValue) }),
                      w > 0, h > 0 else {
                    cont.resume(returning: nil); return
                }
                // EXIF orientations 5 to 8 are quarter turns: the shown width is the stored height.
                if let o = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue, o >= 5 { swap(&w, &h) }
                let s = max(target.width / w, target.height / h)
                guard s < 0.9 else { cont.resume(returning: .some(nil)); return }
                let maxPixel = (max(w, h) * s).rounded(.up)
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                ]
                guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
                    cont.resume(returning: .some(nil)); return
                }
                cont.resume(returning: .some(UIImage(cgImage: cg)))
            }
        }
        switch made {
        case .none:
            return nil                          // not cached anywhere
        case .some(.none):
            return await image(for: url)        // small already, or ImageIO refused: the full path
        case .some(.some(let img)):
            fills.setObject(img, forKey: key, cost: Self.cost(img))
            touchOnHit(url)
            return img
        }
    }

    /// The ORIGINAL bytes exactly as they were stored (see `store`), read off the main thread.
    /// For SHARING and exporting, where `image(for:)` would hand out the display-bounded copy —
    /// a downscaled version of the user's own photo — and where re-downloading the ciphertext to
    /// get the full one is a round trip for something already on this phone.
    func rawData(for url: String) async -> Data? {
        await withCheckedContinuation { cont in
            read.async {
                self.adoptAliasIfMissing(url)
                cont.resume(returning: try? Data(contentsOf: self.existingFileURL(url)))
            }
        }
    }

    /// `rawData`, but only this url's OWN bytes, never an alias copy of another message's picture.
    /// FORWARD INPUT reads this (owner 2026-11-15): what goes out is what this message carried.
    func ownRawData(for url: String) async -> Data? {
        await withCheckedContinuation { cont in
            read.async {
                cont.resume(returning: try? Data(contentsOf: self.ownFileURL(url)))
            }
        }
    }

    /// The byte count of this url's OWN file (never an alias copy), nil when it is not on disk. A
    /// forward writes it beside the origin key so a receiver reuses only the very same file (bug 4).
    func ownBytes(for url: String) -> Int? {
        let f = ownFileURL(url)
        guard let n = (try? FileManager.default.attributesOfItem(atPath: f.path)[.size] as? NSNumber)?.intValue,
              n > 0 else { return nil }
        return n
    }

    /// Store a decoded image in memory + persist its bytes to disk. Pass the original
    /// `data` when available to avoid a re-encode; otherwise it is JPEG-encoded.
    /// `owned: true` marks this as a chat photo the phone must KEEP (see the .own note above).
    func store(_ image: UIImage, data: Data? = nil, for url: String, owned: Bool = false) {
        mem.setObject(image, forKey: url as NSString, cost: Self.cost(image))
        let bytes = data ?? image.jpegData(compressionQuality: 0.85)
        guard let bytes else { return }
        MediaOrigin.imageCached(url: url, bytes: bytes.count)   // the bytes the file will hold (bug 4)
        let f = fileURL(url, owned: owned)
        // Promoting cache -> owned: drop the old .img so the photo is not stored twice.
        if owned { try? FileManager.default.removeItem(at: fileURL(url)) }
        let k = key(url)
        io.async { [weak self] in
            // completeFileProtectionUntilFirstUserAuthentication, matching VideoCache and AudioCache.
            // `UnlessOpen` files cannot be OPENED while the device is locked, so a push-triggered launch
            // on a locked phone read nil, concluded "not cached", and re-downloaded.
            try? bytes.write(to: f, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            self?.indexInsert(k)
            self?.trimIfNeeded(added: owned ? 0 : bytes.count)   // owned files are not the budget's
        }
    }

    /// Total bytes currently on disk (for the Settings "storage used" readout).
    func diskBytes() -> Int {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return items.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
    }

    /// One url's bytes on disk, for a chat's "Storage used" row (owner 2026-10-18, group info page).
    /// `total` counts both kinds; `cache` only the re-downloadable `.img` copy, the part a per-chat
    /// clear may take. Reads two file sizes, no image bytes.
    func diskBytes(for url: String) -> (total: Int, cache: Int) {
        func size(_ u: URL) -> Int { (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0 }
        let cache = size(fileURL(url))
        return (cache + size(fileURL(url, owned: true)), cache)
    }

    /// Removes the CACHE copy of one url and nothing else: an `.own` file is the phone's only copy
    /// of a chat photo (the note above `cacheExt`), so a per-chat clear must never reach it.
    func removeCacheCopy(url: String) {
        io.async { [weak self] in
            guard let self else { return }
            let owned = FileManager.default.fileExists(atPath: self.fileURL(url, owned: true).path)
            try? FileManager.default.removeItem(at: self.fileURL(url))
            try? FileManager.default.removeItem(at: self.aliasFileURL(url))
            MediaOrigin.forget(imageURL: url)   // a clear sticks
            // The owned copy still answers isCached and the memory image is still that picture.
            guard !owned else { return }
            self.mem.removeObject(forKey: url as NSString)
            self.indexRemove(self.key(url))
        }
    }

    /// Keep Media (Settings > Storage): drop cached files older than N days. Safe — this
    /// cache is re-downloadable by design (unlike the video/voice only-copies).
    func sweep(olderThanDays days: Int) {
        guard days > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        io.async { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            guard let items = try? fm.contentsOfDirectory(
                at: self.dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
            for u in items where !Self.isOwned(u) {
                if let d = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                   d < cutoff {
                    try? fm.removeItem(at: u)
                    self.indexRemove(u.deletingPathExtension().lastPathComponent)
                }
            }
            self.cacheBytes = nil   // recounted on the next write
        }
    }

    /// ⛔ REMOVE ONE PICTURE OUTRIGHT, OWNED COPY INCLUDED — for a message that has been destroyed.
    ///
    /// Every other removal in this file is a CACHE decision: the trim, the sweep and `clear()` all
    /// deliberately spare `.own` files, because an owned chat photo is the only copy left once the
    /// mailman model has deleted the server object. That rule is right for making room and wrong for
    /// a delete: when the message is gone, its picture is not a copy worth keeping, it is content
    /// the app has told both people no longer exists.
    ///
    /// So this is the one path that takes the owned file too, and it exists only for
    /// `ChatService.purgeLocalCopies`. Both tiers, because the in-memory image would otherwise still
    /// be handed out for the rest of the session.
    func remove(url: String) {
        mem.removeObject(forKey: url as NSString)
        fills.removeAllObjects()   // keyed by url + size, so not one key to drop; they rebuild on demand
        io.async { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            MediaOrigin.forget(imageURL: url)
            for u in [self.fileURL(url, owned: true), self.fileURL(url), self.aliasFileURL(url)] {
                try? fm.removeItem(at: u)
                self.indexRemove(u.deletingPathExtension().lastPathComponent)
            }
        }
    }

    /// ⛔ EVERYTHING, OWNED FILES INCLUDED — for sign-out and account deletion only.
    ///
    /// `clear()` below deliberately spares `.own` files, and so do the trim and the sweep, because an
    /// owned chat photo is the only copy left once the mailman model has removed the server object.
    /// That rule is right for making room and wrong for an account leaving the device: these are
    /// decrypted pictures from someone else's conversations, and the next person to sign in has no
    /// business having them on their phone.
    ///
    /// Synchronous, like the audio and video wipes it sits beside in `SessionWipe` — a queued delete
    /// can be lost if the app is terminated on the sign-out screen.
    func wipeEverything() {
        mem.removeAllObjects()
        fills.removeAllObjects()
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for u in items {
                try? fm.removeItem(at: u)
                indexRemove(u.deletingPathExtension().lastPathComponent)
            }
        }
        io.async { [weak self] in self?.cacheBytes = nil }   // the total lives on `io`
    }

    /// Wipe both tiers (Settings → Clear Cache).
    func clear() {
        mem.removeAllObjects()
        fills.removeAllObjects()
        io.async { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            if let items = try? fm.contentsOfDirectory(at: self.dir, includingPropertiesForKeys: nil) {
                // Clear Cache clears the CACHE. Owned chat photos survive it, the same reason the
                // About screen's Clear Cache button was removed when it was wiping voice notes.
                for u in items where !Self.isOwned(u) {
                    try? fm.removeItem(at: u)
                    self.indexRemove(u.deletingPathExtension().lastPathComponent)
                }
            }
            self.cacheBytes = nil   // recounted on the next write
        }
    }

    /// Running total of the `.img` files, so a write does not list the whole folder (audit L25: every
    /// write stat'ed every file, and photos loaded slower as the folder grew). Only touched on `io`.
    /// nil = not known: the next write counts the folder once. The removals that empty many files
    /// (clear, sweep, wipe) set it back to nil; a single removal leaves it as it is. Either way a
    /// stale total can only run HIGH (a removed file is still in it, a file written twice is added
    /// twice), and a high total only brings the next real count forward; it can never let the
    /// folder grow past the budget.
    private var cacheBytes: Int?

    // Drop the oldest files once the budget is exceeded (LRU by modification date).
    private func trimIfNeeded(added: Int) {
        if let known = cacheBytes {
            let total = known + added
            cacheBytes = total
            guard total > maxBytes else { return }
        }
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return }
        var files = items.compactMap { u -> (URL, Int, Date)? in
            guard !Self.isOwned(u) else { return nil }   // owned photos are not the budget's to spend
            guard let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = v.fileSize, let date = v.contentModificationDate else { return nil }
            return (u, size, date)
        }
        var total = files.reduce(0) { $0 + $1.1 }
        defer { cacheBytes = total }
        guard total > maxBytes else { return }
        files.sort { $0.2 < $1.2 }   // oldest first
        for (u, size, _) in files where total > maxBytes {
            try? fm.removeItem(at: u); total -= size
            indexRemove(u.deletingPathExtension().lastPathComponent)
        }
    }
}
