import Foundation
import Observation
import FirebaseAuth
import FirebaseFirestore

// ⛔ THE STICKER KEYBOARD'S SHELF — owner 2026-10-17. Three lists:
//  - `packs`: the built-in packs, read once from the bundle (Resources/Stickers/packs/packs.json,
//    shipped as a folder reference so <packId>/<stickerId>.webp keeps its path). The art is our own
//    and lands later; an empty manifest is a normal state and the keyboard copes with it.
//  - `favorites`: stickers I made (a PNG on disk, source .mine) and stickers I saved from chats
//    (a bundled one is only a reference, no file copy). Newest first.
//  - `recents`: newest first, no duplicates, capped at StickerLimits.recents, as the reference app.
// Favorites and recents are the ACCOUNT's, so SessionWipe calls `wipe()` on sign-out.

@MainActor
@Observable
final class StickerStore {
    static let shared = StickerStore()

    private(set) var packs: [StickerPack] = []
    private(set) var favorites: [Sticker] = []
    private(set) var recents: [Sticker] = []

    /// The first name this list had (agent B's code reads it). Same list as `favorites`.
    var mine: [Sticker] { favorites }

    private struct Saved: Codable {
        var favorites: [Sticker]
        var recents: [Sticker]
    }

    private init() {
        shipped = Self.loadManifest()
        remote = Self.loadCatalog()
        rebuildPacks()
        load()
        loadAdded(uid: Auth.auth().currentUser?.uid)
        // The admin panel's catalog, live once someone is signed in (rules: signed-in read).
        authHandle = Auth.auth().addStateDidChangeListener { [weak self] _, user in
            let uid = user?.uid
            MainActor.assumeIsolated {
                self?.watchCatalog(signedIn: uid != nil)
                self?.loadAdded(uid: uid)   // the added packs are the account's (owner 2026-10-21)
                if let uid { self?.restoreFromAccount(uid) }   // 2026-10-27, see StickerBackup
                // 2026-12-01 server library + sync; on the next turn, never inside the store's own init.
                if let uid { Task { @MainActor in StickerLibrary.shared.start(uid: uid) } }
                // 2026-12-01 sticker sets: this account's sets, on the next turn too.
                if let uid { Task { @MainActor in StickerSets.shared.start(uid: uid) } }
            }
        }
        // 2026-10-20 (owner): after `FirestoreHub.swap` the catalog listener belongs to the stuck
        // client. Let go of it off-main and watch again on the fresh one. The catalog stays.
        swapObserver = NotificationCenter.default.addObserver(
            forName: FirestoreHub.swapped, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.catalogListener != nil else { return }
                FirestoreHub.drop([self.catalogListener])
                self.catalogListener = nil
                self.watchCatalog(signedIn: Auth.auth().currentUser != nil)
            }
        }
    }

    // MARK: Added packs (owner 2026-10-21)

    // ⛔ A PACK IS ADDED OR NOT, PER ACCOUNT — owner 2026-10-21, with two screenshots of the reference
    // app. Every pack starts NOT added: the panel shows its first two rows with a "+N" tile, and its
    // strip icon carries a small "+". "Add to my stickers" on the pack sheet shows it in full.
    // Recently Used, Favorites and stickers I made do not depend on this. Kept on this phone in
    // UserDefaults under the account's uid; a change posts `packsChanged` so the panel redraws.
    private(set) var addedPacks: Set<String> = []
    @ObservationIgnored private var addedUid: String?

    private static func addedKey(_ uid: String) -> String { "stickers.addedPacks.v1.\(uid)" }

    private func loadAdded(uid: String?) {
        let next = uid.map { Set(UserDefaults.standard.stringArray(forKey: Self.addedKey($0)) ?? []) } ?? []
        addedUid = uid
        guard next != addedPacks else { return }
        addedPacks = next
        NotificationCenter.default.post(name: Self.packsChanged, object: nil)
    }

    func isAdded(_ packId: String) -> Bool { addedPacks.contains(packId) }

    func setAdded(_ packId: String, _ on: Bool) {
        guard on != addedPacks.contains(packId) else { return }
        if on { addedPacks.insert(packId) } else { addedPacks.remove(packId) }
        if let uid = addedUid ?? Auth.auth().currentUser?.uid {
            UserDefaults.standard.set(addedPacks.sorted(), forKey: Self.addedKey(uid))
        }
        NotificationCenter.default.post(name: Self.packsChanged, object: nil)
    }

    // MARK: Packs from the admin panel (2026-10-18)

    // ⛔ STICKER PACKS MANAGED ONLINE — owner 2026-10-18: "add, remove and manage packs from the admin
    // panel without an app update; new stickers appear automatically; manage the existing ones too".
    // `stickerPacks/{id}` (functions-admin spack* ops): for a pack that ships in the app, an OVERRIDE
    // (title, order, on/off, hidden stickers); for a pack that lives on the server, the whole pack with
    // a download link per sticker. A server sticker is still `.bundled` to everything else: a message
    // carries its pack id, sticker id and that link (`StickerSend.publicURL`), so the receiving phone,
    // even a build older than this, draws it from the link the way it draws any pack it lacks.
    private struct RemotePack: Codable {
        struct Item: Codable {
            var id: String
            var emoji: String?
            var ext: String?
            var url: String?
            var animated: Bool?
            var hidden: Bool?
        }
        var id: String
        var kind: String
        var title: String
        var order: Int
        var enabled: Bool
        var deleted: Bool
        /// The panel's Hide pack (2026-10-19). The server also sets `enabled` to its opposite, for
        /// builds that read only that; nil on records from before and in older saved catalogs.
        var hidden: Bool?
        var stickers: [Item]

        var shown: Bool { enabled && hidden != true && !deleted }
    }

    private var shipped: [StickerPack] = []
    private var remote: [RemotePack] = []
    @ObservationIgnored private var authHandle: AuthStateDidChangeListenerHandle?
    @ObservationIgnored private var catalogListener: ListenerRegistration?
    @ObservationIgnored private var swapObserver: NSObjectProtocol?
    @ObservationIgnored private var downloading: Set<String> = []

    /// Bumped when a server sticker's file lands, so a grid can draw what was a shimmer.
    private(set) var artVersion = 0
    static let artArrived = Notification.Name("StickerStore.artArrived")
    static let packsChanged = Notification.Name("StickerStore.packsChanged")

    private func watchCatalog(signedIn: Bool) {
        catalogListener?.remove(); catalogListener = nil
        guard signedIn else { return }
        catalogListener = FirestoreHub.db.collection("stickerPacks").addSnapshotListener { [weak self] snap, _ in
            guard let snap else { return }   // refused or offline: keep the last catalog
            let packs: [RemotePack] = snap.documents.map { d in
                let x = d.data()
                let items: [RemotePack.Item] = ((x["stickers"] as? [[String: Any]]) ?? []).compactMap { st in
                    guard let id = st["id"] as? String, !id.isEmpty else { return nil }
                    return RemotePack.Item(id: id, emoji: st["emoji"] as? String, ext: st["ext"] as? String,
                                           url: st["url"] as? String, animated: st["animated"] as? Bool,
                                           hidden: st["hidden"] as? Bool)
                }
                return RemotePack(id: d.documentID, kind: x["kind"] as? String ?? "",
                                  title: x["title"] as? String ?? "", order: x["order"] as? Int ?? 0,
                                  enabled: x["enabled"] as? Bool ?? true, deleted: x["deleted"] as? Bool ?? false,
                                  hidden: x["hidden"] as? Bool, stickers: items)
            }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.remote = packs
                self.rebuildPacks()
                Self.saveCatalog(packs)
            }
        }
    }

    /// The keyboard's packs: the app's own with their overrides, then the server's, in panel order.
    private func rebuildPacks() {
        var urls: [String: String] = [:]
        var exts: [String: String] = [:]
        var entries: [(order: Int, pack: StickerPack)] = []
        var off: Set<String> = []   // Sticker.id of every sticker the panel hides, alone or with its pack
        var overrides: [String: RemotePack] = [:]
        for r in remote where r.kind == "bundled" { overrides[r.id] = r }
        for (i, p) in shipped.enumerated() {
            guard let o = overrides[p.id] else { entries.append((i, p)); continue }
            guard o.shown else { off.formUnion(p.stickers.map(\.id)); continue }
            let hidden = Set(o.stickers.filter { $0.hidden == true }.map(\.id))
            let kept = p.stickers.filter { !hidden.contains($0.stickerId) }
            off.formUnion(p.stickers.filter { hidden.contains($0.stickerId) }.map(\.id))
            if !kept.isEmpty {
                entries.append((o.order, StickerPack(id: p.id, title: o.title.isEmpty ? p.title : o.title, stickers: kept)))
            }
        }
        for r in remote where r.kind == "server" {
            // Every link is kept, hidden and removed packs included: messages already sent still need them.
            for it in r.stickers {
                if let u = it.url, !u.isEmpty { urls["\(r.id)/\(it.id)"] = u }
                exts["\(r.id)/\(it.id)"] = it.ext ?? "webp"
            }
            guard r.shown else { off.formUnion(r.stickers.map { "\(r.id)/\($0.id)" }); continue }
            off.formUnion(r.stickers.filter { $0.hidden == true }.map { "\(r.id)/\($0.id)" })
            let items = r.stickers.filter { $0.hidden != true && !($0.url ?? "").isEmpty }.map {
                Sticker(source: .bundled, packId: r.id, stickerId: $0.id, emoji: $0.emoji ?? "",
                        animated: $0.ext == "tgs" ? true : ($0.animated ?? false))   // owner 2026-10-21: .tgs moves
            }
            if !items.isEmpty {
                entries.append((r.order, StickerPack(id: r.id, title: r.title.isEmpty ? r.id : r.title, stickers: items)))
            }
        }
        StickerCatalogLinks.set(urls, exts: exts)
        let next = entries.enumerated().sorted { a, b in
            a.element.order != b.element.order ? a.element.order < b.element.order : a.offset < b.offset
        }.map(\.element.pack)
        guard next != packs || off != hiddenByPanel else { return }
        packs = next
        hiddenByPanel = off
        NotificationCenter.default.post(name: Self.packsChanged, object: nil)
    }

    /// Stickers the admin panel hides, one by one or with their whole pack (2026-10-19, owner: "I can't
    /// hide stickers"). Recently Used and Favorites keep them on disk, so showing them again brings them
    /// back, but the keyboard leaves them out. Messages already sent still draw them (`fileURL`).
    private(set) var hiddenByPanel: Set<String> = []

    var recentsShown: [Sticker] { recents.filter { $0.source != .bundled || !hiddenByPanel.contains($0.id) } }
    var favoritesShown: [Sticker] { favorites.filter { $0.source != .bundled || !hiddenByPanel.contains($0.id) } }

    /// Server stickers' files on this phone (Caches: not account data, and fine to lose).
    private static var catalogArtDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StickerCatalog", isDirectory: true)
    }
    private static var catalogURL: URL { catalogArtDir.appendingPathComponent("catalog.json") }

    private static func loadCatalog() -> [RemotePack] {
        guard let d = try? Data(contentsOf: catalogURL) else { return [] }
        return (try? JSONDecoder().decode([RemotePack].self, from: d)) ?? []
    }
    private static func saveCatalog(_ packs: [RemotePack]) {
        guard let d = try? JSONEncoder().encode(packs) else { return }
        try? FileManager.default.createDirectory(at: catalogArtDir, withIntermediateDirectories: true)
        try? d.write(to: catalogURL, options: .atomic)
    }

    /// The local copy of a server sticker, or nil while it downloads (the tile shimmers meanwhile and
    /// `artArrived` is posted when it lands).
    private func catalogFile(for s: Sticker) -> URL? {
        let key = "\(s.packId)/\(s.stickerId)"
        guard let link = StickerCatalogLinks.url(key), let remoteURL = URL(string: link),
              remoteURL.scheme == "https" else { return nil }
        let ext = StickerCatalogLinks.ext(key) ?? "webp"
        let dir = Self.catalogArtDir.appendingPathComponent(s.packId, isDirectory: true)
        let file = dir.appendingPathComponent("\(s.stickerId).\(ext)")
        if FileManager.default.fileExists(atPath: file.path) { return file }
        guard !downloading.contains(key) else { return nil }
        downloading.insert(key)
        Task.detached(priority: .utility) {
            var ok = false
            if let (data, resp) = try? await URLSession.shared.data(from: remoteURL),
               (resp as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                ok = (try? data.write(to: file, options: .atomic)) != nil
            }
            await MainActor.run {
                StickerStore.shared.downloading.remove(key)
                if ok {
                    StickerStore.shared.artVersion &+= 1
                    NotificationCenter.default.post(name: StickerStore.artArrived, object: key)
                }
            }
        }
        return nil
    }

    // MARK: Files

    nonisolated static var rootDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Stickers", isDirectory: true)
    }
    nonisolated static var mineDir: URL { rootDir.appendingPathComponent("mine", isDirectory: true) }
    private static var indexURL: URL { rootDir.appendingPathComponent("index.json") }

    // ⛔ A VIDEO STICKER'S FILES (2026-12-01, SPEC 1.2): `<id>.mp4` (the sticker), `<id>.p.jpg` (the
    // still poster = its decoded frame 0) and `<id>.t.jpg` (160 px thumb). An image sticker stays
    // `<id>.png`. `fileURL(for:)` is THE STILL PICTURE of any sticker (PNG, or the poster of a video
    // one), so every place that draws a still (info sheet, suggestions, reply quote, the old tile
    // path) keeps working on a video sticker; the MP4 is `videoFileURL(for:)`.
    nonisolated static func pngFile(_ id: String) -> URL { mineDir.appendingPathComponent("\(id).png") }
    nonisolated static func mp4File(_ id: String) -> URL { mineDir.appendingPathComponent("\(id).mp4") }
    nonisolated static func posterFile(_ id: String) -> URL { mineDir.appendingPathComponent("\(id).p.jpg") }
    nonisolated static func thumbFile(_ id: String) -> URL { mineDir.appendingPathComponent("\(id).t.jpg") }
    /// How a video sticker was made (trim, square, text), for Edit. Never uploaded.
    nonisolated static func recipeFile(_ id: String) -> URL { mineDir.appendingPathComponent("\(id).recipe.json") }

    /// Some file of this made sticker is on this phone (a PNG, or a video's MP4 / poster).
    nonisolated static func hasMineFile(_ id: String) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: pngFile(id).path) || fm.fileExists(atPath: posterFile(id).path)
            || fm.fileExists(atPath: mp4File(id).path)
    }

    func fileURL(for s: Sticker) -> URL? {
        switch s.source {
        case .bundled:
            if let u = Self.bundledFile(s.stickerId, pack: s.packId) { return u }
            // A public sticker (2026-12-01): its poster once StickerMediaCache holds it.
            if s.isPublic { return StickerMediaCache.cachedPosterFile(sha: s.stickerId) }
            return catalogFile(for: s)   // a pack from the admin panel
        case .mine:
            let fm = FileManager.default
            if s.isVideo || !fm.fileExists(atPath: Self.pngFile(s.stickerId).path) {
                let p = Self.posterFile(s.stickerId)
                if fm.fileExists(atPath: p.path) { return p }
            }
            let u = Self.pngFile(s.stickerId)
            return fm.fileExists(atPath: u.path) ? u : nil
        }
    }

    /// The MP4 of a video sticker I made or keep, when it is on this phone.
    func videoFileURL(for s: Sticker) -> URL? {
        guard s.source == .mine, s.isVideo else { return nil }
        let u = Self.mp4File(s.stickerId)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    /// The 160 px thumb of a made video sticker, else its still picture.
    func thumbFileURL(for s: Sticker) -> URL? {
        if s.source == .mine, s.isVideo {
            let t = Self.thumbFile(s.stickerId)
            if FileManager.default.fileExists(atPath: t.path) { return t }
        }
        return fileURL(for: s)
    }

    /// A built-in sticker's art in this build: WebP, or (owner 2026-10-21) an animated .tgs, which
    /// `TGSSticker` plays as vectors.
    nonisolated static func bundledFile(_ stickerId: String, pack: String) -> URL? {
        for ext in ["webp", "tgs"] {
            if let u = Bundle.main.url(forResource: stickerId, withExtension: ext, subdirectory: "packs/\(pack)") {
                return u
            }
        }
        return nil
    }

    func sticker(packId: String, stickerId: String) -> Sticker? {
        if let p = packs.first(where: { $0.id == packId }),
           let s = p.stickers.first(where: { $0.stickerId == stickerId }) { return s }
        return favorites.first { $0.packId == packId && $0.stickerId == stickerId }
    }

    // MARK: Favorites

    /// A sticker I drew, or one somebody made saved from a chat: written to disk, then first in
    /// Favorites.
    ///
    /// ⛔ ONE STICKER, ONE FAVORITE — owner 2026-10-19: the same custom sticker could be saved again
    /// from every message it came in, because the copy got a new id the message never matched, so
    /// the menu kept offering "Save to Favorites". `keepingId` (the message's own sticker id) makes
    /// the copy answer to that message; and a picture already kept, byte for byte, is moved to the
    /// front (taking that id) instead of being written a second time.
    @discardableResult
    /// `keywords`: the hidden search words the phone made from the picture (StickerAutoTerms).
    /// `origin`: where the picture came from; nil = made here (or kept from a chat with `keepingId`).
    /// `holdUpload`: made here, its search words still to come (`applyTerms` starts the upload).
    func addMine(png: Data, emoji: String, keepingId: String? = nil, keywords: [String] = [],
                 origin: StickerOrigin? = nil, holdUpload: Bool = false) throws -> Sticker {
        if let keepingId, let i = favorites.firstIndex(where: { $0.packId == "mine" && $0.stickerId == keepingId }) {
            let s = favorites.remove(at: i)
            favorites.insert(s, at: 0)
            save()
            return s
        }
        if let i = favorites.firstIndex(where: { $0.source == .mine && mineBytes($0) == png }) {
            var s = favorites.remove(at: i)
            if let keepingId, keepingId != s.stickerId, Self.safeStem(keepingId) {
                let from = Self.mineDir.appendingPathComponent("\(s.stickerId).png")
                let to = Self.mineDir.appendingPathComponent("\(keepingId).png")
                if (try? FileManager.default.moveItem(at: from, to: to)) != nil {
                    let old = s.id
                    s = Sticker(source: .mine, packId: "mine", stickerId: keepingId, emoji: s.emoji, animated: false)
                    recents = recents.map { $0.id == old ? s : $0 }
                }
            }
            favorites.insert(s, at: 0)
            save()
            return s
        }
        let id = keepingId.flatMap { Self.safeStem($0) ? $0 : nil } ?? UUID().uuidString.lowercased()
        try FileManager.default.createDirectory(at: Self.mineDir, withIntermediateDirectories: true)
        try png.write(to: Self.mineDir.appendingPathComponent("\(id).png"), options: .atomic)
        let s = Sticker(source: .mine, packId: "mine", stickerId: id, emoji: emoji, animated: false)
            .with(kind: .image, bytes: png.count, emojis: [emoji],
                  keywords: keywords.isEmpty ? nil : Array(keywords.prefix(VideoStickerSpec.maxKeywords)),
                  origin: origin ?? (keepingId == nil ? StickerOrigin.made : StickerOrigin.chat),
                  createdAt: Date().timeIntervalSince1970)
        favorites.insert(s, at: 0)
        save()
        if let uid = Auth.auth().currentUser?.uid { StickerBackup.uploadMine(png, id: id, uid: uid) }
        StickerLibrary.shared.enqueue(s, hold: holdUpload)   // 2026-12-01: kept on our server once (StickerOutbox)
        return s
    }

    // MARK: Made stickers with the new fields (video stickers, owner 2026-12-01)

    /// A sticker from the maker. Video: `main` = the MP4, `poster` = frame 0 of it (JPEG), `thumb` =
    /// 160 px JPEG; image: `main` = the PNG (poster and thumb are the PNG). Written to disk, first in
    /// Favorites, then queued for the server library (StickerOutbox). `origin` is `.made` for the maker;
    /// an edit passes the edited sticker's id as `sourceSid` and its origin is COPIED (R6).
    @discardableResult
    func addMade(kind: StickerKind, main: Data, poster: Data?, thumb: Data?, mini: String?,
                 durMs: Int?, emojis: [String], keywords: [String],
                 origin: StickerOrigin = .made, sourceSid: String? = nil,
                 intoSaved: Bool = true, holdUpload: Bool = false) throws -> Sticker {
        let emojiList = Array(emojis.filter { !$0.isEmpty }.prefix(VideoStickerSpec.maxEmojis))
        let emoji0 = emojiList.first ?? "🙂"
        var keptOrigin = origin
        if let sourceSid, let src = favorites.first(where: { $0.source == .mine && $0.stickerId == sourceSid }) {
            keptOrigin = src.originValue ?? .legacy
        }
        let id = UUID().uuidString.lowercased()
        try FileManager.default.createDirectory(at: Self.mineDir, withIntermediateDirectories: true)
        switch kind {
        case .image:
            try main.write(to: Self.pngFile(id), options: .atomic)
        case .video:
            guard let poster else { throw CocoaError(.fileWriteUnknown) }
            try main.write(to: Self.mp4File(id), options: .atomic)
            try poster.write(to: Self.posterFile(id), options: .atomic)
            if let thumb { try thumb.write(to: Self.thumbFile(id), options: .atomic) }
        }
        let s = Sticker(source: .mine, packId: StickerPackIds.mine, stickerId: id, emoji: emoji0, animated: false)
            .with(kind: kind, durMs: kind == .video ? durMs : nil, bytes: main.count, mini: mini,
                  emojis: emojiList.isEmpty ? [emoji0] : emojiList,
                  keywords: Array(keywords.prefix(VideoStickerSpec.maxKeywords)),
                  origin: keptOrigin, sourceSid: sourceSid, createdAt: Date().timeIntervalSince1970)
        // `intoSaved` false (2026-12-01 sticker sets): kept for a set only, not shown in Saved.
        if intoSaved {
            favorites.insert(s, at: 0)
            save()
        }
        // Old phones restore image stickers from the account copy (SPEC 2.5 keeps writing it for now).
        if kind == .image, let uid = Auth.auth().currentUser?.uid { StickerBackup.uploadMine(main, id: id, uid: uid) }
        StickerLibrary.shared.enqueue(s, hold: holdUpload)
        return s
    }

    /// ⛔ THE NEW STICKER IS IN AT ONCE (owner 2026-12-03: "it must appear immediately"). The maker
    /// adds it with `holdUpload` before the on-phone search words are made (StickerAutoTerms takes a
    /// second or two); they arrive here, go on the sticker, and only then does its upload start, so
    /// the sealed copy carries them. A sticker deleted meanwhile, or one not held (an existing
    /// sticker the same bytes matched), is left alone.
    func applyTerms(_ keywords: [String], to stickerId: String) {
        let lib = StickerLibrary.shared
        guard lib.isHeld(stickerId) else { return }
        let id = lib.currentId(stickerId)
        let words = Array(keywords.prefix(VideoStickerSpec.maxKeywords))
        if !words.isEmpty, var s = favorites.first(where: { $0.source == .mine && $0.stickerId == id })
                            ?? recents.first(where: { $0.source == .mine && $0.stickerId == id }) {
            s.keywords = words
            update(s)
        }
        lib.release(id)
    }

    /// A made sticker's fields changed (the library filled its sha, a migration set its origin...).
    /// Same id; replaced where it sits in Favorites and Recents.
    func update(_ s: Sticker) {
        var changed = false
        if let i = favorites.firstIndex(where: { $0.id == s.id }), favorites[i] != s { favorites[i] = s; changed = true }
        if let i = recents.firstIndex(where: { $0.id == s.id }), recents[i] != s { recents[i] = s; changed = true }
        if changed { save() }
    }

    /// A made sticker's id changes to the one the server gave it (StickerOutbox, after commit): its
    /// files are renamed, Favorites and Recents point at the new id. Returns the new sticker.
    @discardableResult
    func rekeyMine(from old: String, to new: String) -> Sticker? {
        guard old != new, Self.safeStem(new) else { return nil }
        guard let i = favorites.firstIndex(where: { $0.source == .mine && $0.stickerId == old }) else {
            // 2026-12-01 sticker sets: a made sticker only a set holds (not in Saved) still has files
            // here; they move to the new id and the sets follow.
            guard StickerSets.shared.holdsMine(old) else { return nil }
            let fm = FileManager.default
            let files: [(String) -> URL] = [Self.pngFile, Self.mp4File, Self.posterFile, Self.thumbFile, Self.recipeFile]
            for f in files where fm.fileExists(atPath: f(old).path) {
                try? fm.removeItem(at: f(new))
                try? fm.moveItem(at: f(old), to: f(new))
            }
            recents = recents.map { r in
                guard r.source == .mine, r.stickerId == old else { return r }
                var s = Sticker(source: .mine, packId: r.packId, stickerId: new, emoji: r.emoji, animated: r.animated)
                s.kind = r.kind; s.durMs = r.durMs; s.bytes = r.bytes; s.sha = r.sha; s.mini = r.mini
                s.emojis = r.emojis; s.keywords = r.keywords; s.origin = r.origin; s.sourceSid = r.sourceSid
                s.createdAt = r.createdAt
                return s
            }
            save()
            StickerSets.shared.rekeyMine(from: old, to: new)
            return nil
        }
        let fm = FileManager.default
        let files: [(String) -> URL] = [Self.pngFile, Self.mp4File, Self.posterFile, Self.thumbFile, Self.recipeFile]
        for f in files {
            let from = f(old), to = f(new)
            if fm.fileExists(atPath: from.path) {
                try? fm.removeItem(at: to)
                try? fm.moveItem(at: from, to: to)
            }
        }
        let o = favorites[i]
        var s = Sticker(source: .mine, packId: o.packId, stickerId: new, emoji: o.emoji, animated: o.animated)
        s.kind = o.kind; s.durMs = o.durMs; s.bytes = o.bytes; s.sha = o.sha; s.mini = o.mini
        s.emojis = o.emojis; s.keywords = o.keywords; s.origin = o.origin; s.sourceSid = o.sourceSid
        s.createdAt = o.createdAt
        favorites[i] = s
        recents = recents.map { $0.id == o.id ? s : $0 }
        save()
        StickerSets.shared.rekeyMine(from: old, to: new)   // 2026-12-01: every set follows (SEAM V1)
        return s
    }

    /// A sticker of my library that arrived from the server (another phone of this account), its
    /// files already written by StickerLibrary. Added at the end of Favorites unless already here.
    func adoptFromLibrary(_ s: Sticker) {
        guard s.source == .mine, Self.hasMineFile(s.stickerId), !favorites.contains(where: { $0.id == s.id }) else { return }
        // 2026-12-01 sticker sets: one a set holds is drawn from the set when it was taken out of
        // Saved. One the account's Saved list still has (in Saved AND a set on the other phone) is
        // added like any other, or a new phone would leave it out of Saved.
        guard !StickerSets.shared.holdsMine(s.stickerId)
                || (lastBackedUp?.contains(where: { $0.id == s.id }) ?? false) else { return }
        favorites.append(s)
        save()
    }

    /// A sticker I made, by id: from Saved, or from a set that holds it while Saved does not.
    func mineSticker(_ stickerId: String) -> Sticker? {
        favorites.first(where: { $0.source == .mine && $0.stickerId == stickerId })
            ?? StickerSets.shared.mineSticker(stickerId)
    }

    /// Taken out because it was deleted on another phone of this account (the library said so).
    /// Files and Recents go; nothing is sent back to the server.
    func dropDeletedElsewhere(_ stickerId: String) {
        let files: [(String) -> URL] = [Self.pngFile, Self.mp4File, Self.posterFile, Self.thumbFile, Self.recipeFile]
        guard let s = favorites.first(where: { $0.source == .mine && $0.stickerId == stickerId }) else {
            // 2026-12-01 sticker sets: one only a set held goes too (the set then draws a placeholder),
            // so a later set change cannot bring a deleted sticker back into Saved.
            if StickerSets.shared.holdsMine(stickerId) {
                for f in files { try? FileManager.default.removeItem(at: f(stickerId)) }
                recents.removeAll { $0.source == .mine && $0.stickerId == stickerId }
                save()
            }
            return
        }
        for f in files { try? FileManager.default.removeItem(at: f(stickerId)) }
        favorites.removeAll { $0.id == s.id }
        recents.removeAll { $0.id == s.id }
        save()
    }

    /// Saved from a chat. A built-in one is kept as a reference only; the caller has already put a
    /// received .mine sticker's PNG where `fileURL` finds it (or uses `addMine`).
    func addFavorite(_ s: Sticker) {
        favorites.removeAll { $0.id == s.id }
        favorites.insert(s, at: 0)
        save()
    }

    func isFavorite(_ s: Sticker) -> Bool { favorites.contains { $0.id == s.id } }

    // MARK: Saved and sticker sets (owner 2026-12-01, vsticker SETS-SPEC 1.5)

    /// Saved (the Favorites list, shown as "Saved") holds 200. New saves stop there; a longer list
    /// from before is never trimmed. Stickers kept by a set change and made stickers are never refused.
    var savedFull: Bool { favorites.count >= StickerSetLimits.saved }

    /// A made sticker a set change left in no list: back into Saved, whatever its size, never lost.
    func keepInSaved(_ s: Sticker) {
        guard !favorites.contains(where: { $0.id == s.id }) else { return }
        favorites.insert(s, at: 0)
        save()
    }

    /// Someone's custom sticker from a chat, kept for a set only (Add to Set): the same copy as Save
    /// (`addMine`) but NOT put in Saved. Already kept here (in Saved, or a file under the message's
    /// id): that one is used.
    @discardableResult
    func importMine(png: Data, emoji: String, keepingId: String) throws -> Sticker {
        if let f = favorites.first(where: { $0.source == .mine && $0.stickerId == keepingId }) { return f }
        if let f = favorites.first(where: { $0.source == .mine && mineBytes($0) == png }) { return f }
        let id = Self.safeStem(keepingId) ? keepingId : UUID().uuidString.lowercased()
        let s = Sticker(source: .mine, packId: StickerPackIds.mine, stickerId: id, emoji: emoji, animated: false)
            .with(kind: .image, bytes: png.count, emojis: [emoji], origin: StickerOrigin.chat,
                  createdAt: Date().timeIntervalSince1970)
        if FileManager.default.fileExists(atPath: Self.pngFile(id).path) { return s }
        try FileManager.default.createDirectory(at: Self.mineDir, withIntermediateDirectories: true)
        try png.write(to: Self.pngFile(id), options: .atomic)
        if let uid = Auth.auth().currentUser?.uid { StickerBackup.uploadMine(png, id: id, uid: uid) }
        StickerLibrary.shared.enqueue(s)
        return s
    }

    /// The red Delete of a sticker I made: out of Saved, every set and Recents; its files, server
    /// library copy and account copy go. The only way a made sticker is lost (owner 2026-10-27).
    func deleteEverywhere(_ s: Sticker) {
        if let ref = StickerRef.ref(for: s) { StickerSets.shared.removeEverywhere(ref) }
        if s.source == .mine, !favorites.contains(where: { $0.id == s.id }) {
            purgeMine(s)   // only a set held it: removeFavorites below has nothing to take
        }
        removeFavorites([s.id])
        removeFromRecents([s.id])
    }

    /// A made sticker's files, its server library record and its account copy.
    private func purgeMine(_ s: Sticker) {
        try? FileManager.default.removeItem(at: Self.mineDir.appendingPathComponent("\(s.stickerId).png"))
        let videoFiles: [(String) -> URL] = [Self.mp4File, Self.posterFile, Self.thumbFile, Self.recipeFile]
        for f in videoFiles { try? FileManager.default.removeItem(at: f(s.stickerId)) }
        StickerLibrary.shared.didDelete(s)
        if let uid = Auth.auth().currentUser?.uid { StickerBackup.deleteMine(id: s.stickerId, uid: uid) }
    }

    private func mineBytes(_ s: Sticker) -> Data? {
        try? Data(contentsOf: Self.mineDir.appendingPathComponent("\(s.stickerId).png"))
    }

    /// A sticker id from a message names a file here, so only a plain stem is used as one.
    private static func safeStem(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
    }
    /// The same check for the library (a server sid names files here too).
    nonisolated static func isSafeId(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" }
    }

    /// Takes stickers out of Favorites. A PNG I made goes with it (only source .mine owns a file),
    /// and so does its recents entry, since it would have no picture left to draw.
    ///
    /// ⛔ 2026-12-01 STICKER SETS (SETS-SPEC 1.5, SEAM V1): a made sticker that any set still holds
    /// only leaves Saved. Its files, server library record, account copy and Recents entry stay.
    func removeFavorites(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let sets = StickerSets.shared
        let held = Set(favorites.filter { ids.contains($0.id) && $0.source == .mine && sets.holdsMine($0.stickerId) }.map(\.id))
        // Deleting is the one way a sticker I made goes away (owner 2026-10-27), so it goes from the
        // account's copy too; a video sticker's files and the server library copy as well.
        for s in favorites where ids.contains(s.id) && s.source == .mine && !held.contains(s.id) {
            purgeMine(s)
        }
        let gone = Set(favorites.filter { ids.contains($0.id) && $0.source == .mine && !held.contains($0.id) }.map(\.id))
        favorites.removeAll { ids.contains($0.id) }
        if !gone.isEmpty { recents.removeAll { gone.contains($0.id) } }
        save()
    }

    /// The first name `removeFavorites` had.
    func deleteMine(_ ids: Set<String>) { removeFavorites(ids) }

    // MARK: Recents

    func noteUsed(_ s: Sticker) {
        recents.removeAll { $0.id == s.id }
        recents.insert(s, at: 0)
        if recents.count > StickerLimits.recents { recents = Array(recents.prefix(StickerLimits.recents)) }
        save()
    }

    /// Only the list; never a file.
    func removeFromRecents(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        recents.removeAll { ids.contains($0.id) }
        save()
    }

    // MARK: The account's copy (2026-10-27, StickerBackup)

    @ObservationIgnored private var lastBackedUp: [Sticker]?
    @ObservationIgnored private var restoring = false
    @ObservationIgnored private var restoredUid: String?
    /// The restore for `restoredUid` has finished. Until then nothing is uploaded, or an empty list on a
    /// fresh phone (a sticker used before the restore lands) would overwrite the account's copy.
    @ObservationIgnored private var backupReady = false
    /// Account entries whose picture this phone could not fetch at sign-in: not shown, but kept in
    /// every upload so the account's copy never gets shorter (2026-12-01).
    @ObservationIgnored private var heldFromAccount: [Sticker] = []
    /// What goes up as the account's list: Favorites, then the held entries not in it.
    private var backupList: [Sticker] {
        let shown = Set(favorites.map(\.id))
        return favorites + heldFromAccount.filter { !shown.contains($0.id) }
    }

    /// Signed in: bring back the account's Favorites, and the made stickers' pictures this phone does
    /// not hold. Merged, never replacing: anything already here stays, account entries this phone is
    /// missing are added in the account's order. Once per account per launch.
    private func restoreFromAccount(_ uid: String) {
        guard restoredUid != uid else { return }
        restoredUid = uid
        backupReady = false
        let dir = Self.mineDir
        Task { @MainActor in
            guard let got = await StickerBackup.restore(uid: uid, have: { s in
                FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(s.stickerId).png").path)
            }), Auth.auth().currentUser?.uid == uid else {
                // Could not read the account's copy (no network): nothing is uploaded this run, so a
                // good copy is never overwritten; the next launch tries again.
                restoredUid = nil
                return
            }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for (id, png) in got.pngs where Self.safeStem(id) {
                try? png.write(to: dir.appendingPathComponent("\(id).png"), options: .atomic)
            }
            // ⛔ ONE MERGE RULE FOR BOTH APPS (2026-12-01, with the android session): the account's
            // list in the account's order, then what only this phone had. Never shortened. An account
            // entry whose picture could not be fetched now (a weak signal) is HELD, not dropped: it is
            // not shown, but it stays in every upload, so the account never loses it; the next launch
            // fetches it again. (Before, it was filtered out and the shorter list uploaded over the
            // account's copy.)
            var phoneOnly = Dictionary(favorites.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var merged: [Sticker] = []
            var held: [Sticker] = []
            for s in got.list {
                if let here = phoneOnly.removeValue(forKey: s.id) {
                    merged.append(here)
                } else if s.source == .bundled
                            || Self.hasMineFile(s.stickerId) {   // a made VIDEO sticker has no PNG: its MP4 or poster counts
                    merged.append(s)
                } else {
                    held.append(s)
                }
            }
            merged += favorites.filter { phoneOnly[$0.id] != nil }
            restoring = true
            favorites = merged
            heldFromAccount = held
            save()
            restoring = false
            lastBackedUp = favorites
            backupReady = true
            // Something here the account did not have yet (made on this phone while signed out of
            // sync), or a different order: send the merged list up, held entries included.
            let upload = backupList
            if upload != got.list { StickerBackup.writeIndex(upload, uid: uid) }
            NotificationCenter.default.post(name: Self.packsChanged, object: nil)
        }
    }

    // MARK: Sign-out

    func wipe() {
        favorites = []
        recents = []
        addedPacks = []   // only in memory: the next account reads its own list (owner 2026-10-21)
        addedUid = nil
        // The account's copy stays in Storage; the next sign-in (of any account) restores its own.
        restoredUid = nil
        lastBackedUp = nil
        backupReady = false
        heldFromAccount = []
        StickerLibrary.shared.wipe()       // 2026-12-01: library records, keys, upload queue
        StickerMediaCache.shared.wipe()    // decrypted sticker videos and posters
        try? FileManager.default.removeItem(at: Self.rootDir)
        StickerSets.shared.wipe()          // 2026-12-01: sets.json went with the folder above
    }

    // MARK: Persistence

    private func load() {
        guard let data = try? Data(contentsOf: Self.indexURL),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        // A made sticker whose file went missing is dropped rather than drawn as a blank tile.
        let fm = FileManager.default
        let alive: (Sticker) -> Bool = { s in
            s.source == .bundled
                || fm.fileExists(atPath: Self.mineDir.appendingPathComponent("\(s.stickerId).png").path)
                || Self.hasMineFile(s.stickerId)   // 2026-12-01: a video sticker's MP4 / poster
        }
        favorites = saved.favorites.filter(alive)
        recents = Array(saved.recents.filter(alive).prefix(StickerLimits.recents))
        mergeDuplicateMine()
    }

    /// Copies of one picture saved before 2026-10-19 (see `addMine`): the first kept, the rest
    /// dropped with their files, recents pointed at the one kept.
    private func mergeDuplicateMine() {
        var seen: [Data: Sticker] = [:]
        var drop: [String: Sticker] = [:]
        for s in favorites where s.source == .mine {
            guard let bytes = mineBytes(s) else { continue }
            if let kept = seen[bytes] { drop[s.id] = kept } else { seen[bytes] = s }
        }
        guard !drop.isEmpty else { return }
        for s in favorites where drop[s.id] != nil {
            try? FileManager.default.removeItem(at: Self.mineDir.appendingPathComponent("\(s.stickerId).png"))
        }
        favorites.removeAll { drop[$0.id] != nil }
        var out: [Sticker] = []
        for r in recents {
            let s = drop[r.id] ?? r
            if !out.contains(where: { $0.id == s.id }) { out.append(s) }
        }
        recents = out
        save()
    }

    /// Written on a serial queue (owner 2026-10-23 sticker lag: a send wrote this twice on the main
    /// thread). Serial, so the last list written is the last list made.
    private static let saveQueue = DispatchQueue(label: "StickerStore.save", qos: .utility)
    private func save() {
        let saved = Saved(favorites: favorites, recents: recents)
        // The account's copy of Favorites follows every change (2026-10-27, StickerBackup). Only when
        // it changed, so a recents-only save does not upload. Not while a restore is filling the list.
        if backupReady, favorites != lastBackedUp, !restoring, let uid = Auth.auth().currentUser?.uid, uid == restoredUid {
            lastBackedUp = favorites
            StickerBackup.writeIndex(backupList, uid: uid)
        }
        let dir = Self.rootDir, url = Self.indexURL
        Self.saveQueue.async {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(saved)
                try data.write(to: url, options: .atomic)
            } catch {
                // Best effort: the lists in memory are still right for this run.
            }
        }
    }

    private struct Manifest: Decodable {
        struct Pack: Decodable {
            let id: String
            let title: String
            let stickers: [Item]
        }
        struct Item: Decodable {
            let id: String
            let emoji: String
            let animated: Bool?
        }
        let packs: [Pack]
    }

    private static func loadManifest() -> [StickerPack] {
        guard let url = Bundle.main.url(forResource: "packs", withExtension: "json", subdirectory: "packs"),
              let data = try? Data(contentsOf: url),
              let m = try? JSONDecoder().decode(Manifest.self, from: data) else { return [] }
        return m.packs.compactMap { p in
            // A pack with no art files in this build is left out, not shown as empty tiles.
            // A .tgs is always animated (owner 2026-10-21), whatever the manifest says.
            let present: [Sticker] = p.stickers.compactMap {
                guard let file = bundledFile($0.id, pack: p.id) else { return nil }
                return Sticker(source: .bundled, packId: p.id, stickerId: $0.id, emoji: $0.emoji,
                               animated: TGSSticker.isTGS(file) ? true : ($0.animated ?? true))
            }
            return present.isEmpty ? nil : StickerPack(id: p.id, title: p.title, stickers: present)
        }
    }
}

/// The download links of the panel's server stickers, by "pack/sticker". Read off the main actor too
/// (a received sticker's bytes load in the background), so it is its own small locked box.
enum StickerCatalogLinks {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var urls: [String: String] = [:]
    nonisolated(unsafe) private static var exts: [String: String] = [:]

    static func set(_ u: [String: String], exts e: [String: String]) {
        lock.lock(); urls = u; exts = e; lock.unlock()
    }
    static func url(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return urls[key] }
    static func ext(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return exts[key] }
}
