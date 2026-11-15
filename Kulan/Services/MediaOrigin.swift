import Foundation
import CryptoKit
import FirebaseAuth

/// ⛔ ONE FILE, ONE COPY ON THIS PHONE, HOWEVER MANY MESSAGES CARRY IT (owner 2026-11-15).
///
/// The caches were keyed by message (VideoCache by message id, DiskImageCache by download url), so
/// the same clip forwarded into three chats was downloaded three times, and a forward of a clip this
/// phone already holds was fetched again. The reference app keys its media cache by the file, not by
/// the message. Here every media message names its ORIGIN: a key made from the storage path of the
/// first upload of that file (`Message.origin`, written by a forward; a message without one uses the
/// key of its own path, see `Message.mediaOrigin`). This index remembers, per signed-in account,
/// which local file holds each origin, and the two caches ask it on a miss: a hit is cloned into the
/// asking message's slot as an ALIAS copy (APFS clone inside one folder) and nothing is downloaded.
///
/// Security:
///   · `origin` is a one-way key (`key(forPath:)`), never the path itself: a sealed message must not
///     tell anyone which chat the file came from. It is ONLY a local lookup key; nothing fetches a
///     different address because of it.
///   · Only a FORWARDED message may be served from another message's file, and only when its size
///     (and length, for a clip) matches. An alias copy is never forward input: the forward paths read
///     the message's own file only (`VideoCache.ownURL`, `DiskImageCache.ownRawData`).
///   · The index is one file per uid, loaded off the main thread; until it is loaded every lookup is
///     a miss. One account never finds another's pictures.
///   · The server copy is cleaned up by the server's delivery sweep on the read cursor, not by an
///     acknowledgement from the download, so a hit needs nothing extra for the mailman model.
enum MediaOrigin {
    /// One message's media slot: what file it carries, its size for the check, and whether it may
    /// be served from another message's file (forwards only).
    private struct Slot { let origin: String; let sig: String; let forwarded: Bool }
    /// Where this phone holds one origin: a VideoCache key and/or a DiskImageCache url.
    private struct Alias: Codable {
        var v: String? = nil, vs: String? = nil
        var i: String? = nil, isig: String? = nil
        var t: Double = 0
    }
    /// The persisted index: the aliases, and the slots whose copy was cleared (never re-filled).
    private struct Stored: Codable {
        var aliases: [String: Alias] = [:]
        var cleared: [String] = []
    }

    /// Slots kept in two generations: a lookup reads both, a full current one becomes the previous
    /// one and the oldest generation is dropped. A cheap LRU, at most 2 x `slotGeneration` entries.
    private struct Slots {
        var cur: [String: Slot] = [:]
        var old: [String: Slot] = [:]
        subscript(_ k: String) -> Slot? { cur[k] ?? old[k] }
        mutating func set(_ k: String, _ s: Slot) {
            cur[k] = s
            if cur.count > MediaOrigin.slotGeneration { old = cur; cur = [:] }
        }
        mutating func remove(_ k: String) { cur[k] = nil; old[k] = nil }
    }

    private static let lock = NSLock()
    private static var videoSlots = Slots()        // VideoCache key -> origin
    private static var imageSlots = Slots()        // image download url -> origin
    private static var aliases: [String: Alias] = [:]   // origin -> local copies (persisted)
    private static var cleared: Set<String> = []        // "v:<key>" / "i:<url>" cleared by the user
    /// The account the index in memory belongs to. nil = not loaded (yet): every lookup misses.
    private static var loadedUid: String?
    /// The account whose index is being read on `io`.
    private static var wantedUid: String?
    private static var saveQueued = false
    private static let io = DispatchQueue(label: "MediaOrigin.io", qos: .utility)
    private static let maxAliases = 4000
    fileprivate static let slotGeneration = 2500

    private static var dir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("media-origin", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var mutable = d; try? mutable.setResourceValues(values)
        return d
    }()

    private static func indexFile(_ uid: String) -> URL {
        let safe = uid.filter { $0.isLetter || $0.isNumber }
        return dir.appendingPathComponent("\(safe).json")
    }

    // MARK: - The key

    static let keyLength = 32

    /// The origin key of a storage path: base64url(SHA-256("fariin-origin|" + path)), first 32
    /// characters, no padding. One way: the path (and so the chat) cannot be read back from it.
    static func key(forPath path: String) -> String {
        let digest = SHA256.hash(data: Data(("fariin-origin|" + path).utf8))
        let b64 = Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return String(b64.prefix(keyLength))
    }

    /// An origin key and nothing else (32 base64url characters): a junk value is simply no origin.
    static func valid(_ s: String?) -> String? {
        guard let s, s.utf8.count == keyLength,
              s.utf8.allSatisfy({ c in
                  (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c == 45 || c == 95
              }) else { return nil }
        return s
    }

    static func videoSig(width: Double?, height: Double?, duration: Double?) -> String {
        "\(Int((width ?? 0).rounded()))x\(Int((height ?? 0).rounded()))d\(Int((duration ?? 0).rounded()))"
    }
    static func imageSig(width: Double?, height: Double?) -> String {
        "\(Int((width ?? 0).rounded()))x\(Int((height ?? 0).rounded()))"
    }

    // MARK: - Loading (off the main thread)

    /// Caller holds `lock`. The signed-in account changed (or was never loaded): drop what is in
    /// memory and read that account's index on `io`. Lookups miss until it lands.
    private static func switchAccountLocked(to uid: String?) {
        guard uid != wantedUid else { return }
        wantedUid = uid
        loadedUid = nil
        aliases = [:]; cleared = []; videoSlots = Slots(); imageSlots = Slots()
        guard let uid else { return }
        io.async {
            var stored = Stored()
            if let data = try? Data(contentsOf: MediaOrigin.indexFile(uid)),
               let read = try? JSONDecoder().decode(Stored.self, from: data) {
                stored = read
            }
            MediaOrigin.lock.lock()
            if MediaOrigin.wantedUid == uid {
                MediaOrigin.aliases = stored.aliases
                MediaOrigin.cleared = Set(stored.cleared)
                MediaOrigin.loadedUid = uid
            }
            MediaOrigin.lock.unlock()
        }
    }

    /// Start reading the signed-in account's index (launch, sign-in). Cheap to call again.
    static func warm() {
        let uid = Auth.auth().currentUser?.uid
        lock.lock(); defer { lock.unlock() }
        switchAccountLocked(to: (uid?.isEmpty == false) ? uid : nil)
    }

    /// Caller holds `lock`.
    private static func scheduleSaveLocked() {
        guard !saveQueued, let uid = loadedUid else { return }
        saveQueued = true
        io.asyncAfter(deadline: .now() + 2) {
            MediaOrigin.lock.lock()
            MediaOrigin.saveQueued = false
            guard MediaOrigin.loadedUid == uid else { MediaOrigin.lock.unlock(); return }
            if MediaOrigin.aliases.count > MediaOrigin.maxAliases {
                let keep = MediaOrigin.aliases.sorted { $0.value.t > $1.value.t }.prefix(MediaOrigin.maxAliases * 3 / 4)
                MediaOrigin.aliases = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
            }
            if MediaOrigin.cleared.count > MediaOrigin.maxAliases {
                MediaOrigin.cleared = Set(MediaOrigin.cleared.prefix(MediaOrigin.maxAliases / 2))
            }
            let snapshot = Stored(aliases: MediaOrigin.aliases, cleared: Array(MediaOrigin.cleared))
            MediaOrigin.lock.unlock()
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: MediaOrigin.indexFile(uid),
                            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    // MARK: - Slots (filled as messages are read)

    /// What `m`'s media slots carry. Called from `Message.init(id:data:cid:crypto:)` and when a chat
    /// is painted from its disk cache. The only place that asks who is signed in.
    static func note(_ m: Message) {
        var vids: [(String, Slot)] = []
        var imgs: [(String, Slot)] = []
        let fw = m.forwarded
        if m.type == "video", let o = m.mediaOrigin {
            vids.append((m.id, Slot(origin: o, sig: videoSig(width: m.width, height: m.height, duration: m.duration),
                                    forwarded: fw)))
        } else if m.type == "image", let u = m.imageUrl, !u.isEmpty, let o = m.mediaOrigin {
            imgs.append((u, Slot(origin: o, sig: imageSig(width: m.width, height: m.height), forwarded: fw)))
        }
        for (i, it) in m.album.enumerated() {
            guard let o = it.mediaOrigin else { continue }
            if it.isVideo {
                vids.append(("\(m.id)-\(i)", Slot(origin: o, sig: videoSig(width: it.width, height: it.height,
                                                                           duration: it.duration), forwarded: fw)))
            } else {
                imgs.append((it.imageUrl, Slot(origin: o, sig: imageSig(width: it.width, height: it.height),
                                               forwarded: fw)))
            }
        }
        guard !vids.isEmpty || !imgs.isEmpty else { return }
        let uid = Auth.auth().currentUser?.uid
        lock.lock(); defer { lock.unlock() }
        switchAccountLocked(to: (uid?.isEmpty == false) ? uid : nil)
        guard wantedUid != nil else { return }
        for (k, s) in vids where !cleared.contains("v:" + k) { videoSlots.set(k, s) }
        for (k, s) in imgs where !cleared.contains("i:" + k) { imageSlots.set(k, s) }
    }

    // MARK: - Videos (VideoCache keys). Hot paths: no Auth, no disk.

    /// The clip for slot `key` is on this phone as its own VideoCache file `file`.
    static func videoCached(key: String, file: String) {
        lock.lock(); defer { lock.unlock() }
        guard loadedUid != nil, let slot = videoSlots[key] else { return }
        var a = aliases[slot.origin] ?? Alias()
        if a.v == file, a.vs == slot.sig { return }
        a.v = file; a.vs = slot.sig; a.t = Date().timeIntervalSince1970
        aliases[slot.origin] = a
        scheduleSaveLocked()
    }

    /// Another VideoCache key holding the same file as `key`, or nil. Forwarded slots only.
    static func videoSource(for key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard loadedUid != nil, let slot = videoSlots[key], slot.forwarded, let a = aliases[slot.origin],
              let v = a.v, v != key, a.vs == slot.sig else { return nil }
        return v
    }

    /// The user cleared this clip: forget its slot so it is not filled again from another message.
    static func forget(videoKey key: String) {
        lock.lock(); defer { lock.unlock() }
        videoSlots.remove(key)
        guard loadedUid != nil else { return }
        cleared.insert("v:" + key)
        for (o, a) in aliases where a.v == key { aliases[o]?.v = nil; aliases[o]?.vs = nil }
        scheduleSaveLocked()
    }

    // MARK: - Pictures (DiskImageCache urls). Hot paths: no Auth, no disk.

    /// The picture for download url `url` is in DiskImageCache as its own file.
    static func imageCached(url: String) {
        lock.lock(); defer { lock.unlock() }
        guard loadedUid != nil, let slot = imageSlots[url] else { return }
        var a = aliases[slot.origin] ?? Alias()
        if a.i == url, a.isig == slot.sig { return }
        a.i = url; a.isig = slot.sig; a.t = Date().timeIntervalSince1970
        aliases[slot.origin] = a
        scheduleSaveLocked()
    }

    /// Another download url whose cached picture is the same file as `url`'s, or nil. Forwarded only.
    static func imageSource(for url: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard loadedUid != nil, let slot = imageSlots[url], slot.forwarded, let a = aliases[slot.origin],
              let i = a.i, i != url, a.isig == slot.sig else { return nil }
        return i
    }

    /// The picture for `url` was removed: forget its slot so it is not filled again.
    static func forget(imageURL url: String) {
        lock.lock(); defer { lock.unlock() }
        imageSlots.remove(url)
        guard loadedUid != nil else { return }
        cleared.insert("i:" + url)
        for (o, a) in aliases where a.i == url { aliases[o]?.i = nil; aliases[o]?.isig = nil }
        scheduleSaveLocked()
    }

    // MARK: - Sign-out

    /// Sign-out/delete: the index names files of this account's chats. Goes with them.
    static func removeAll() {
        lock.lock()
        let uid = loadedUid ?? wantedUid
        aliases = [:]; cleared = []; videoSlots = Slots(); imageSlots = Slots()
        loadedUid = nil; wantedUid = nil
        lock.unlock()
        guard let uid else { return }
        io.async { try? FileManager.default.removeItem(at: MediaOrigin.indexFile(uid)) }
    }
}
