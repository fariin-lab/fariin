import Foundation
import FirebaseAuth

/// ⛔ ONE FILE, ONE COPY ON THIS PHONE, HOWEVER MANY MESSAGES CARRY IT (owner 2026-11-15).
///
/// The caches were keyed by message (VideoCache by message id, DiskImageCache by download url), so
/// the same clip forwarded into three chats was downloaded three times, and a forward of a clip this
/// phone already holds was fetched again. The reference app keys its media cache by the file, not by
/// the message. Here every media message names its ORIGIN: the storage path of the first upload of
/// that file (`Message.origin`, written by a forward; a message without one is its own origin, see
/// `Message.mediaOrigin`). This index remembers, per signed-in account, which local file holds each
/// origin, and the two caches ask it on a miss: a hit is cloned into the asking message's own slot
/// (APFS clone inside one folder, no bytes written) and nothing is downloaded.
///
/// Security: `origin` is ONLY a local lookup key. It never makes anything fetch a different address,
/// it is checked against the message's own size (and length, for a clip) before a hit counts, and the
/// index is one file per uid, so one account never finds another's pictures. The server copy is
/// cleaned up by the server's delivery sweep on the read cursor, not by an acknowledgement from the
/// download, so a hit needs nothing extra for the mailman model.
enum MediaOrigin {
    /// One message's media slot: what file it carries, and its size for the check.
    private struct Slot { let origin: String; let sig: String }
    /// Where this phone holds one origin: a VideoCache key and/or a DiskImageCache url.
    private struct Alias: Codable {
        var v: String? = nil, vs: String? = nil
        var i: String? = nil, isig: String? = nil
        var t: Double = 0
    }

    private static let lock = NSLock()
    private static var videoSlots: [String: Slot] = [:]   // VideoCache key -> origin
    private static var imageSlots: [String: Slot] = [:]   // image download url -> origin
    private static var aliases: [String: Alias] = [:]     // origin -> local copies (persisted)
    private static var loadedUid: String?
    private static var saveQueued = false
    private static let io = DispatchQueue(label: "MediaOrigin.io", qos: .utility)
    private static let maxAliases = 4000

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

    /// A storage path of ours, nothing else: a lookup key only, so a junk value just never matches.
    static func valid(_ s: String?) -> String? {
        guard let s, s.hasPrefix("chat/"), s.count < 300, !s.contains("..") else { return nil }
        return s
    }

    static func videoSig(width: Double?, height: Double?, duration: Double?) -> String {
        "\(Int((width ?? 0).rounded()))x\(Int((height ?? 0).rounded()))d\(Int((duration ?? 0).rounded()))"
    }
    static func imageSig(width: Double?, height: Double?) -> String {
        "\(Int((width ?? 0).rounded()))x\(Int((height ?? 0).rounded()))"
    }

    /// Caller holds `lock`. Loads the signed-in account's index; a different account drops it all.
    /// false = nobody signed in, so no alias is read or written.
    private static func ensureLoadedLocked() -> Bool {
        guard let uid = Auth.auth().currentUser?.uid, !uid.isEmpty else {
            if loadedUid != nil { aliases = [:]; videoSlots = [:]; imageSlots = [:]; loadedUid = nil }
            return false
        }
        if loadedUid == uid { return true }
        videoSlots = [:]; imageSlots = [:]
        if let data = try? Data(contentsOf: indexFile(uid)),
           let read = try? JSONDecoder().decode([String: Alias].self, from: data) {
            aliases = read
        } else {
            aliases = [:]
        }
        loadedUid = uid
        return true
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
            let snapshot = MediaOrigin.aliases
            MediaOrigin.lock.unlock()
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: MediaOrigin.indexFile(uid),
                            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    // MARK: - Slots (filled as messages are read)

    /// What `m`'s media slots carry. Called from `Message.init(id:data:cid:crypto:)`.
    static func note(_ m: Message) {
        var vids: [(String, Slot)] = []
        var imgs: [(String, Slot)] = []
        if m.type == "video", let o = m.mediaOrigin {
            vids.append((m.id, Slot(origin: o, sig: videoSig(width: m.width, height: m.height, duration: m.duration))))
        } else if m.type == "image", let u = m.imageUrl, !u.isEmpty, let o = m.mediaOrigin {
            imgs.append((u, Slot(origin: o, sig: imageSig(width: m.width, height: m.height))))
        }
        for (i, it) in m.album.enumerated() {
            guard let o = it.mediaOrigin else { continue }
            if it.isVideo {
                vids.append(("\(m.id)-\(i)", Slot(origin: o, sig: videoSig(width: it.width, height: it.height,
                                                                           duration: it.duration))))
            } else {
                imgs.append((it.imageUrl, Slot(origin: o, sig: imageSig(width: it.width, height: it.height))))
            }
        }
        guard !vids.isEmpty || !imgs.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        guard ensureLoadedLocked() else { return }
        for (k, s) in vids { videoSlots[k] = s }
        for (k, s) in imgs { imageSlots[k] = s }
    }

    // MARK: - Videos (VideoCache keys)

    /// The clip for slot `key` is on this phone as VideoCache file `file`.
    static func videoCached(key: String, file: String) {
        lock.lock(); defer { lock.unlock() }
        guard ensureLoadedLocked(), let slot = videoSlots[key] else { return }
        var a = aliases[slot.origin] ?? Alias()
        if a.v == file, a.vs == slot.sig { return }
        a.v = file; a.vs = slot.sig; a.t = Date().timeIntervalSince1970
        aliases[slot.origin] = a
        scheduleSaveLocked()
    }

    /// Another VideoCache key holding the same file as `key`, or nil.
    static func videoSource(for key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard ensureLoadedLocked(), let slot = videoSlots[key], let a = aliases[slot.origin],
              let v = a.v, v != key, a.vs == slot.sig else { return nil }
        return v
    }

    // MARK: - Pictures (DiskImageCache urls)

    /// The picture for download url `url` is in DiskImageCache.
    static func imageCached(url: String) {
        lock.lock(); defer { lock.unlock() }
        guard ensureLoadedLocked(), let slot = imageSlots[url] else { return }
        var a = aliases[slot.origin] ?? Alias()
        if a.i == url, a.isig == slot.sig { return }
        a.i = url; a.isig = slot.sig; a.t = Date().timeIntervalSince1970
        aliases[slot.origin] = a
        scheduleSaveLocked()
    }

    /// Another download url whose cached picture is the same file as `url`'s, or nil.
    static func imageSource(for url: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard ensureLoadedLocked(), let slot = imageSlots[url], let a = aliases[slot.origin],
              let i = a.i, i != url, a.isig == slot.sig else { return nil }
        return i
    }

    // MARK: - Sign-out

    /// Sign-out/delete: the index names files of this account's chats. Goes with them.
    static func removeAll() {
        lock.lock()
        let uid = loadedUid ?? Auth.auth().currentUser?.uid
        aliases = [:]; videoSlots = [:]; imageSlots = [:]; loadedUid = nil
        lock.unlock()
        if let uid { try? FileManager.default.removeItem(at: indexFile(uid)) }
    }
}
