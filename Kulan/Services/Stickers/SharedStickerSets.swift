import Foundation
import Observation
import FirebaseFirestore
import FirebaseFunctions

// SHARED STICKER SETS (owner 2026-12-04: "make a set, share a link, the other person adds it").
// A set of mine gets a public name; https://fariin.com/addstickers/<name> opens it in the app (or on the
// site), and Add makes it a tab in the other person's panel that follows the maker's changes.
// Server: groups stickerSet* callables (lib/sharedsets.js). Only stickers anyone can draw are shared:
// public ones (p:<sha>) and the app's own packs (b:). A sticker I made is shared as its public copy:
// `share` sends that copy first (stkPublishSign / stkPublish with link: true, live at once, outside
// Popular and search until the owner approves it), then names the set.

/// One shared set as the server shows it (a link's page, or a tab I added).
struct SharedStickerSet: Identifiable, Hashable {
    var key: String
    var name: String
    var title: String
    /// "live", "off" (the maker stopped sharing), "removed" (staff).
    var state: String
    var cover: String?
    var items: [StickerSetItem]
    var adds: Int
    var ownerName: String
    var ownerHandle: String
    var ownerPhoto: String
    var added: Bool
    var mine: Bool
    var id: String { key }
    var isLive: Bool { state == "live" }
    var url: String { "\(KulanApp.linkHost)/addstickers/\(name)" }

    var coverItem: StickerSetItem? {
        if let cover, let i = items.first(where: { $0.r == cover }) { return i }
        return items.first
    }

    static func parse(_ d: [String: Any], key: String? = nil) -> SharedStickerSet? {
        guard let name = d["name"] as? String, !name.isEmpty else { return nil }
        let owner = d["owner"] as? [String: Any] ?? [:]
        let items = ((d["items"] as? [Any]) ?? []).compactMap(StickerSetItem.parse)
        return SharedStickerSet(
            key: key ?? (d["key"] as? String) ?? name.lowercased(), name: name,
            title: (d["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name,
            state: d["state"] as? String ?? "live", cover: d["cover"] as? String, items: items,
            adds: (d["adds"] as? NSNumber)?.intValue ?? 0,
            ownerName: owner["name"] as? String ?? "", ownerHandle: owner["handle"] as? String ?? "",
            ownerPhoto: owner["photoUrl"] as? String ?? "",
            added: d["added"] as? Bool == true, mine: d["mine"] as? Bool == true)
    }
}

struct SharedSetError: LocalizedError {
    let code: String
    let message: String
    var errorDescription: String? { message }
}

@MainActor
@Observable
final class SharedStickerSets {
    static let shared = SharedStickerSets()
    private init() {}

    /// The sets I added, in tab order.
    private(set) var added: [SharedStickerSet] = []
    /// My shared sets: setId -> name.
    private(set) var myLinks: [String: String] = [:]
    @ObservationIgnored private var loadedAt: Date?
    @ObservationIgnored private let fns = Functions.functions(region: "me-central1")

    static let nameRule = "Use 4 to 32 letters, numbers or _, starting with a letter."

    static func validName(_ s: String) -> Bool {
        s.range(of: "^[A-Za-z][A-Za-z0-9_]{3,31}$", options: .regularExpression) != nil
    }

    /// A first suggestion for a set's link name: its words without spaces, letters and digits only.
    static func suggestName(_ setName: String) -> String {
        let words = setName.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map { w in w.prefix(1).uppercased() + w.dropFirst() }
        var s = String(words.joined().unicodeScalars.filter { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
            .map(Character.init))
        while let f = s.first, !f.isLetter { s.removeFirst() }
        if s.count < 4 { s += "Stickers" }
        return String(s.prefix(32))
    }

    private func call(_ name: String, _ args: [String: Any], timeout: TimeInterval = 20) async throws -> [String: Any] {
        let c = fns.httpsCallable(name)
        c.timeoutInterval = timeout
        do {
            return try await c.call(args).data as? [String: Any] ?? [:]
        } catch {
            let ns = error as NSError
            let details = ns.userInfo[FunctionsErrorDetailsKey] as? [String: Any]
            let code = details?["code"] as? String ?? (FunctionsErrorCode(rawValue: ns.code).map { "\($0)" } ?? "error")
            let msg = ns.domain == FunctionsErrorDomain && !ns.localizedDescription.isEmpty
                ? ns.localizedDescription : "Something went wrong. Try again."
            throw SharedSetError(code: code, message: msg)
        }
    }

    // MARK: The sets I added

    func refresh(force: Bool = false) {
        guard AuthService.shared.uid != nil, AppFeatures.stickerSets else { return }
        if !force, let at = loadedAt, Date().timeIntervalSince(at) < 60 { return }
        loadedAt = Date()
        Task {
            guard let d = try? await call("stickerSetSubs", [:]) else { loadedAt = nil; return }
            let list = ((d["sets"] as? [Any]) ?? []).compactMap { ($0 as? [String: Any]).flatMap { SharedStickerSet.parse($0) } }
            added = list.map { var s = $0; s.added = true; return s }
            NotificationCenter.default.post(name: StickerStore.packsChanged, object: nil)
            if let l = try? await call("stickerSetLinks", [:]), let links = l["links"] as? [String: String] {
                myLinks = links
                // Once a launch, each linked set catches up with edits made before this fix
                // (2026-12-08) or while offline.
                if !resyncedThisLaunch {
                    resyncedThisLaunch = true
                    for id in links.keys where StickerSets.shared.set(id) != nil { startResync(id) }
                }
            }
        }
    }

    func wipe() {
        added = []; myLinks = [:]; loadedAt = nil
        resyncedThisLaunch = false
        resyncTasks.values.forEach { $0.cancel() }
        resyncTasks = [:]
        wantsResync = []
        stopped = []
    }

    func isAdded(_ key: String) -> Bool { added.contains { $0.key == key } }

    func open(name: String) async throws -> SharedStickerSet {
        let d = try await call("stickerSetOpen", ["name": name])
        guard let s = SharedStickerSet.parse(d) else { throw SharedSetError(code: "bad-reply", message: "This set can't be opened.") }
        return s
    }

    func setAdded(_ set: SharedStickerSet, _ on: Bool) async throws {
        _ = try await call("stickerSetAdd", ["name": set.name, "on": on])
        if on {
            var s = set; s.added = true
            added.removeAll { $0.key == s.key }
            added.insert(s, at: 0)
        } else {
            added.removeAll { $0.key == set.key }
        }
        NotificationCenter.default.post(name: StickerStore.packsChanged, object: nil)
    }

    // MARK: Sharing one of my sets

    /// Names the set and returns its link. Stickers I made go first as public copies (`progress`
    /// counts them). Returns how many could not be shared (not uploaded yet, or not mine).
    func share(setId: String, name: String, progress: @escaping (Int, Int) -> Void,
               resync: Bool = false) async throws -> (url: String, skipped: Int) {
        if !resync { stopped.remove(setId) }
        var d = try await call("stickerSetShare", ["setId": setId, "name": name])
        var missing = (d["missing"] as? [String]) ?? []
        var skipped = 0
        if !missing.isEmpty {
            let total = missing.count
            var done = 0
            progress(0, total)
            for sid in missing {
                if await StickerLibrary.shared.sendLinkCopy(sid) { done += 1 } else { skipped += 1 }
                progress(done + skipped, total)
            }
            if resync && stopped.contains(setId) { throw CancellationError() }
            d = try await call("stickerSetShare", ["setId": setId, "name": name])
            missing = (d["missing"] as? [String]) ?? []
            skipped = missing.count
        }
        let finalName = d["name"] as? String ?? name
        // Never a live link with nothing in it (owner 2026-12-19: "0 stickers"). A first share whose
        // stickers all failed to go up takes its link down again and says why.
        if !resync, skipped > 0, (d["n"] as? Int ?? 0) == 0 {
            _ = try? await call("stickerSetUnshare", ["setId": setId])
            throw SharedSetError(code: "empty",
                                 message: "Your stickers haven't finished uploading. Stay online for a minute and share again.")
        }
        if resync && stopped.contains(setId) {
            // Stopped while this was on its way: take the link down again, keep it off here.
            _ = try? await call("stickerSetUnshare", ["setId": setId])
            throw CancellationError()
        }
        myLinks[setId] = finalName
        return ("\(KulanApp.linkHost)/addstickers/\(finalName)", skipped)
    }

    /// ⛔ A SHARED SET FOLLOWS ITS EDITS (owner 2026-12-08: the link said "0 stickers"). The link
    /// copied the set once, when it was shared; stickers added later never reached it. The server
    /// re-shares ITS saved copy of the set, so an edit only marks the set here, and the re-share runs
    /// once `StickerSets` has saved that edit (`setsSaved`), never on a timer that could beat it.
    @ObservationIgnored private var resyncedThisLaunch = false
    @ObservationIgnored private var resyncTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var wantsResync: Set<String> = []
    /// Stop Sharing pressed: a re-share already on its way must not bring the link back.
    @ObservationIgnored private var stopped: Set<String> = []

    /// An edit of set `setId` (add, remove, cover, order, rename): re-share after the save.
    func resyncSoon(_ setId: String) {
        guard myLinks[setId] != nil else { return }
        wantsResync.insert(setId)
    }

    /// `StickerSets` saved the sets on the server: the marked ones re-share now.
    func setsSaved() {
        let ids = wantsResync
        wantsResync = []
        for id in ids { startResync(id) }
    }

    private func startResync(_ setId: String) {
        guard let name = myLinks[setId] else { return }
        resyncTasks[setId]?.cancel()
        resyncTasks[setId] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, !Task.isCancelled, self.myLinks[setId] == name else { return }
            _ = try? await self.share(setId: setId, name: name, progress: { _, _ in }, resync: true)
            if !Task.isCancelled { self.resyncTasks[setId] = nil }
        }
    }

    func unshare(setId: String) async throws {
        stopped.insert(setId)
        resyncTasks[setId]?.cancel()
        resyncTasks[setId] = nil
        wantsResync.remove(setId)
        _ = try await call("stickerSetUnshare", ["setId": setId])
        myLinks[setId] = nil
    }
}

extension StickerLibrary {
    /// The sticker is in my server library (its upload `done`), pushing it there first if needed.
    func ensureInLibrary(_ s: Sticker) async -> Bool {
        let id = currentId(s.stickerId)
        if record(for: id)?.upload == .done { return true }
        if let r = record(for: id) {
            if r.upload == .failed { retry(s) } else if r.hold == true { release(id) } else { StickerOutbox.shared.kick() }
        } else {
            enqueue(s)
        }
        for _ in 0..<60 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            switch record(for: id)?.upload {
            case .done: return true
            case .failed: return false
            default: continue
            }
        }
        return false
    }

    /// A public copy of a sticker I made, for a shared set: reuses one that is already public, else
    /// sends one and waits (up to a minute) for the server to place it. True when it is live.
    func sendLinkCopy(_ sid: String) async -> Bool {
        guard let cur = StickerStore.shared.mineSticker(sid) else { return false }
        // ⛔ IN MY SERVER LIBRARY FIRST (owner 2026-12-19: "new" shared as "0 stickers"). Its three
        // stickers were on the phone but had never reached users/{uid}/stickerLib, and the server
        // makes a public copy only of a library sticker, so every copy was refused and the link went
        // out empty. A sticker not in the library yet is queued (or retried, or released) and waited
        // for, up to a minute, before its copy is asked for.
        guard await ensureInLibrary(cur) else { return false }
        let kind: StickerKind = cur.isVideo ? .video : .image
        let file = kind == .video ? StickerStore.mp4File(sid) : StickerStore.pngFile(sid)
        guard let bytes = try? Data(contentsOf: file) else { return false }
        do {
            let signed = try await StickerService.linkSign(sid: sid, kind: kind, bytes: bytes.count)
            switch signed {
            case .have:
                return true
            case .upload(let put, let headers, let uploadId):
                try await StickerService.put(bytes, to: put, contentType: kind == .video ? "video/mp4" : "image/png",
                                             headers: headers)
                let lang = Locale.current.language.languageCode?.identifier ?? "en"
                let ticket = try await StickerService.publish(uploadId: uploadId, sid: sid, emojis: cur.emojis ?? [cur.emoji],
                                                              tags: cur.keywords ?? [], caption: "", lang: lang, link: true)
                for _ in 0..<40 {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    let snap = try? await FirestoreHub.db.collection("stickerTickets").document(ticket).getDocument()
                    let state = snap?.data()?["state"] as? String ?? "checking"
                    if state == "checking" { continue }
                    return state == "pending" || state == "live" || state == "duplicate"
                }
                return false
            }
        } catch {
            return false
        }
    }
}
