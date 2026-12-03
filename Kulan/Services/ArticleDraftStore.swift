import Foundation
import UIKit
import Observation
import FirebaseFunctions

// ARTICLE DRAFTS: ON THIS PHONE FIRST, ON THE SERVER SECOND (SPEC.md 4.3.6, 4.3.7, decision 8).
//
// Phone: `Application Support/articles/{uid}/{cid}/{localId}.json`, plus the kept upload files of its
// pictures in `{localId}/`. Written atomically 1.5 s after the last change and at once when the app
// leaves the screen. File protection is `completeUntilFirstUserAuthentication` (saves and uploads run
// after the screen locks, R15); the folder is excluded from backup. Nothing is written, and nothing
// is created on the server, until the first meaningful input. Deleted when Publish / Update succeeds.
//
// Server: `articleDraftSave` with the WHOLE document on a debounce that grows with size (3 s under
// 64 KB, 8 s under 256 KB, 15 s above, R20), always on close and on background. Each attempt has a
// `saveId`, reused only by a retry of the SAME bytes (R11). The optimistic lock is `drev`.
//
// Nothing is ever silently overwritten and the app never asks "Discard?":
//   • ART_STALE (another device saved): `conflict` is set; the editor shows the alert and calls
//     `resolveOpenNewer()` or `resolveKeepMine()`. Both keep every word (one side goes to a copy).
//   • ART_TAKEN_OVER / ART_NOT_ADMIN: read only, the text stays on this phone.
//   • ART_GONE on a new draft (the 30-day sweep): a new server draft is made from this phone's copy and
//     its pictures are uploaded again from the kept files (R17).

// MARK: - The local file

struct ArticleLocalPicture: Codable, Equatable {
    /// The `local:<key>` a block or the cover holds until the upload lands.
    var key: String
    /// File name inside the draft's picture folder.
    var file: String
    var isCover: Bool
    var width: Int
    var height: Int
    var blurhash: String?
    var tint: String?
    /// The uploaded reference, once the upload landed (`r2:...` or the cover's Storage URL).
    var ref: String?
    var failed: Bool = false
}

struct ArticleLocalDraft: Codable, Equatable {
    var localId: String
    var uid: String
    var cid: String
    var aid: String?
    var mode: ArticleDraftMode
    var baseRev: Int?
    /// The server `drev` this copy is based on (the last save the server confirmed), nil = never saved.
    var drev: Int?
    /// `ArticleCodec.localJSON` of the document, as text.
    var doc: String
    /// Changed since the last confirmed server save.
    var dirty: Bool
    /// The save attempt in flight and the hash of the bytes it carried (a retry reuses it only for
    /// the same bytes, so a kill during a save cannot make the server keep an older text).
    var pendingSaveId: String?
    var pendingSaveHash: String?
    var pendingOpId: String?
    var pendingOpHash: String?
    var caretBlockId: String?
    var caretOffset: Int?
    var pictures: [ArticleLocalPicture]
    var title: String
    var updatedAt: Date
    /// When the server said I am no longer an admin; the copy is deleted 7 days later.
    var notAdminAt: Date?

    /// Changes the server copy does not hold: unsaved words, or a picture the text still shows that
    /// is only on this phone (a save leaves such pictures out, so `dirty` alone can be false).
    var hasChangesOnlyHere: Bool {
        dirty || pictures.contains { $0.ref == nil && doc.contains(ArticleImage.localPrefix + $0.key) }
    }
}

/// What changed on the server under this draft (ART_STALE), for the conflict alert.
struct ArticleConflict: Equatable {
    var savedAt: Date?
    var savedByName: String?
    var dev: String?
}

// MARK: - Files

enum ArticleDraftStore {
    private static let io = DispatchQueue(label: "ArticleDraftStore", qos: .utility)

    static func safe(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 128 && s.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil
    }

    static var root: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("articles", isDirectory: true)
    }

    static func channelFolder(uid: String, cid: String) -> URL? {
        guard safe(uid), safe(cid), let root else { return nil }
        return root.appendingPathComponent(uid, isDirectory: true).appendingPathComponent(cid, isDirectory: true)
    }

    static func fileURL(_ d: ArticleLocalDraft) -> URL? {
        guard safe(d.localId) else { return nil }
        return channelFolder(uid: d.uid, cid: d.cid)?.appendingPathComponent("\(d.localId).json")
    }

    static func pictureFolder(uid: String, cid: String, localId: String) -> URL? {
        guard safe(localId) else { return nil }
        return channelFolder(uid: uid, cid: cid)?.appendingPathComponent(localId, isDirectory: true)
    }

    static func pictureURL(_ d: ArticleLocalDraft, _ p: ArticleLocalPicture) -> URL? {
        pictureFolder(uid: d.uid, cid: d.cid, localId: d.localId)?.appendingPathComponent(p.file)
    }

    /// Creates the folder (excluded from backup) when missing.
    static func ensureFolder(_ url: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url, withIntermediateDirectories: true,
                                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        }
        if let root {
            var r = root
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? r.setResourceValues(values)
        }
    }

    /// Atomic write of the draft file (off the main thread).
    static func write(_ d: ArticleLocalDraft, completion: (() -> Void)? = nil) {
        guard let url = fileURL(d), let data = try? JSONEncoder().encode(d) else { completion?(); return }
        io.async {
            ensureFolder(url.deletingLastPathComponent())
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            completion?()
        }
    }

    /// Writes a picture's upload bytes next to the draft (synchronously: the block needs the file).
    static func writePicture(_ data: Data, to url: URL) throws {
        ensureFolder(url.deletingLastPathComponent())
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Removes a draft's file and its pictures.
    static func remove(_ d: ArticleLocalDraft) {
        let file = fileURL(d)
        let pics = pictureFolder(uid: d.uid, cid: d.cid, localId: d.localId)
        io.async {
            if let file { try? FileManager.default.removeItem(at: file) }
            if let pics { try? FileManager.default.removeItem(at: pics) }
        }
    }

    /// Every local draft of a channel, newest first. Drops copies 7 days past ART_NOT_ADMIN.
    static func localDrafts(uid: String, cid: String) -> [ArticleLocalDraft] {
        guard let folder = channelFolder(uid: uid, cid: cid),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        var out: [ArticleLocalDraft] = []
        for n in names where n.hasSuffix(".json") {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(n)),
                  let d = try? JSONDecoder().decode(ArticleLocalDraft.self, from: data) else { continue }
            if let at = d.notAdminAt, Date().timeIntervalSince(at) > 7 * 24 * 3600 { remove(d); continue }
            out.append(d)
        }
        return out.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Every local draft of an account (sign-out check).
    static func allLocalDrafts(uid: String) -> [ArticleLocalDraft] {
        guard safe(uid), let root,
              let cids = try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(uid).path) else { return [] }
        return cids.flatMap { localDrafts(uid: uid, cid: $0) }
    }

    /// Drafts whose words or pictures are only on this phone (an unconfirmed save or an upload still
    /// to do): the sign-out confirm counts these (R16).
    static func unsyncedDrafts(uid: String) -> [ArticleLocalDraft] {
        allLocalDrafts(uid: uid).filter { d in
            d.dirty || d.drev == nil || d.pictures.contains { $0.ref == nil }
        }
    }

    static func hasUnsyncedDrafts(uid: String) -> Bool { !unsyncedDrafts(uid: uid).isEmpty }

    /// This phone holds an unpublished working copy of a live article: its menus say "Continue
    /// editing" instead of "Edit article" (SPEC 4.3.2, 4.4.1). Read when a menu opens, never from a
    /// row's draw path.
    static func hasWorkingCopy(uid: String, cid: String, aid: String) -> Bool {
        guard !uid.isEmpty else { return false }
        return localDrafts(uid: uid, cid: cid).contains { $0.mode == .edit && $0.aid == aid }
    }

    /// All the words of the unsynced drafts, for the sign-out "Copy text" button.
    static func unsyncedText(uid: String) -> String {
        unsyncedDrafts(uid: uid).compactMap { d -> String? in
            guard let data = d.doc.data(using: .utf8), let doc = ArticleCodec.decodeDoc(json: data, context: .local) else { return nil }
            return ArticleCodec.plainText(doc)
        }.joined(separator: "\n\n\n")
    }

    /// Sign-out: every local draft of the account goes (the server copies stay).
    static func deleteAll(uid: String) {
        guard safe(uid), let folder = root?.appendingPathComponent(uid, isDirectory: true) else { return }
        io.async { try? FileManager.default.removeItem(at: folder) }
    }

    /// SHA-256-free change test: the bytes' length and a fast hash (only compared with itself).
    static func hash(_ data: Data) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in data { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return "\(data.count)-\(String(h, radix: 16))"
    }
}

// MARK: - One open draft

@MainActor @Observable final class ArticleDraftSession {
    enum Status: Equatable {
        case idle
        case saving(since: Date)
        case saved(Date?)
        /// Offline, or the server could not be reached: "Saved on this phone".
        case savedOnPhone
        /// Pictures still uploading: "Waiting for 2 pictures".
        case waitingForPictures(Int)
        /// A save failed for a reason the writer can fix (a bad link): "Can't save. Tap to retry".
        case cantSave(ArticleReason?, blockId: String?)
    }

    enum Event {
        /// A picture landed: the editor swaps `local:<key>` for `ref` in its own model.
        case pictureUploaded(key: String, ref: String)
        case pictureFailed(key: String)
        /// ART_STALE: show the conflict alert (`conflict` holds the details).
        case conflict(ArticleConflict)
        /// The editor must reload `doc` (after a conflict was resolved).
        case reloaded
        case takenOver(name: String?)
        case notAdmin
        /// "This draft was restored from your phone."
        case restored
        case gone
    }

    let cid: String
    let uid: String
    private(set) var local: ArticleLocalDraft
    private(set) var doc: ArticleDoc
    private(set) var status: Status = .idle
    private(set) var readOnly = false
    /// Why read only, in plain words, for the top row ("Hodan is writing this").
    private(set) var readOnlyNote: String?
    private(set) var conflict: ArticleConflict?
    /// Drafts of other admins open read only (`articleDraftGet` with canWrite false).
    private(set) var isOthersDraft = false
    /// The draft is being deleted, or was (here or from the Drafts list): nothing this session still
    /// has running may write the file back, save, upload, or make a new server draft.
    private(set) var deleted = false
    /// Server stats from the last save (words, read time).
    private(set) var stats: ArticleStats?
    var onEvent: ((Event) -> Void)?

    var aid: String? { local.aid }
    var mode: ArticleDraftMode { local.mode }

    private let deviceLabel: String
    private var localWriteTask: Task<Void, Never>?
    private var serverSaveTask: Task<Void, Never>?
    private var saving = false
    /// A Publish or Update call is out. No draft save, and no ART_GONE restore, may run meanwhile:
    /// the publish deletes the server draft, so a save landing after it answers ART_GONE, and the
    /// restore made a new server draft (a ghost copy of the article) under a new aid.
    private var sending = false
    private var saveAgain = false
    private var retryDelay: Double = 5
    private var creating: Task<String?, Never>?
    private var uploading: Set<String> = []
    private var lastLocalBytes = 0

    private init(cid: String, uid: String, local: ArticleLocalDraft, doc: ArticleDoc) {
        self.cid = cid
        self.uid = uid
        self.local = local
        self.doc = doc
        self.deviceLabel = UIDevice.current.model
    }

    // MARK: Opening

    /// A new, empty article. Nothing exists anywhere until the first meaningful input.
    static func startNew(cid: String, uid: String) -> ArticleDraftSession {
        let l = ArticleLocalDraft(localId: ArticleService.newOpId(), uid: uid, cid: cid, aid: nil, mode: .new,
                                  baseRev: nil, drev: nil, doc: "", dirty: false, pictures: [], title: "", updatedAt: Date())
        var doc = ArticleDoc()
        doc.blocks = [ArticleBlock.paragraph()]
        return ArticleDraftSession(cid: cid, uid: uid, local: l, doc: doc)
    }

    /// A local draft file (the drafts list showed one only this phone has).
    static func resume(_ l: ArticleLocalDraft) -> ArticleDraftSession {
        let doc = l.doc.data(using: .utf8).flatMap { ArticleCodec.decodeDoc(json: $0, context: .local) } ?? ArticleDoc()
        let s = ArticleDraftSession(cid: l.cid, uid: l.uid, local: l, doc: doc)
        s.doc = s.withUploadedRefs(doc)
        s.resumeWork()
        return s
    }

    /// A draft from the server list. Newer side wins silently; both changed since the same `drev` =
    /// the conflict alert (4.3.7 "Open"). Offline: this phone's copy when there is one.
    static func open(cid: String, uid: String, aid: String) async throws -> ArticleDraftSession {
        let mine = ArticleDraftStore.localDrafts(uid: uid, cid: cid).first { $0.aid == aid }
        do {
            let (draft, canWrite) = try await ArticleService.draftGet(cid: cid, aid: aid)
            if !canWrite {
                let s = fromServer(draft, cid: cid, uid: uid, localId: ArticleService.newOpId())
                s.readOnly = true
                s.isOthersDraft = true
                s.readOnlyNote = "Someone else is writing this"
                return s
            }
            if let mine {
                let s = resume(mine)
                let changed = mine.hasChangesOnlyHere
                if changed, let base = mine.drev, draft.drev > base {
                    s.raiseConflict(ArticleConflict(savedAt: draft.savedAt, savedByName: nil, dev: draft.dev))
                } else if !changed, draft.drev >= (mine.drev ?? 0) {
                    s.adoptServer(draft)
                }
                return s
            }
            let s = fromServer(draft, cid: cid, uid: uid, localId: draft.localId ?? ArticleService.newOpId())
            s.persistLocalSoon()
            return s
        } catch let e as ArticleError where e.offline || e.reason == .gone {
            guard let mine else { throw e }
            let s = resume(mine)
            if e.reason == .gone { await s.restoreUnlessPublished() } else { s.status = .savedOnPhone }
            return s
        }
    }

    /// The fast way in for a server draft that is also on this phone ("On this phone" in the
    /// list): the phone copy opens at once, and `checkServer()` runs behind it. Nil = no phone copy
    /// of this new-article draft, so `open` (which waits for the server) is the way in.
    static func openLocalFirst(cid: String, uid: String, aid: String) -> ArticleDraftSession? {
        guard let mine = ArticleDraftStore.localDrafts(uid: uid, cid: cid).first(where: { $0.aid == aid && $0.mode == .new })
        else { return nil }
        let s = resume(mine)
        Task { @MainActor [weak s] in await s?.checkServer() }
        return s
    }

    /// `open`'s server check for a session already on screen, with the same rules: newer server
    /// text and nothing changed here = take it (the editor reloads); both changed = the conflict
    /// alert; someone else holds it = read only; gone = restored from this phone; offline = "Saved
    /// on this phone". "Changed here" is read when the answer lands, so typing done meanwhile counts.
    func checkServer() async {
        guard let aid = local.aid, !readOnly, !deleted else { return }
        let base = local.drev ?? 0
        do {
            let (draft, canWrite) = try await ArticleService.draftGet(cid: cid, aid: aid)
            guard !deleted, !readOnly, local.aid == aid, conflict == nil else { return }
            if !canWrite {
                readOnly = true
                isOthersDraft = true
                readOnlyNote = "Someone else is writing this"
                serverSaveTask?.cancel()
                onEvent?(.takenOver(name: nil))
                return
            }
            guard draft.drev > base else { return }
            if local.hasChangesOnlyHere || saving {
                raiseConflict(ArticleConflict(savedAt: draft.savedAt, savedByName: nil, dev: draft.dev))
            } else {
                adoptServer(draft)
                writeLocal()
                onEvent?(.reloaded)
            }
        } catch let e as ArticleError {
            guard !deleted else { return }
            if e.reason == .gone { await restoreUnlessPublished() } else if e.offline { status = .savedOnPhone }
        } catch {
            status = .savedOnPhone
        }
    }

    enum EditOpen {
        case session(ArticleDraftSession)
        case editingBy(uid: String, name: String?, savedAt: Date?)
    }

    /// Edit a published article: its working copy (made from the live body on first open).
    static func openEdit(cid: String, uid: String, aid: String, takeOver: Bool = false) async throws -> EditOpen {
        let mine = ArticleDraftStore.localDrafts(uid: uid, cid: cid).first { $0.aid == aid && $0.mode == .edit }
        switch try await ArticleService.editStart(cid: cid, aid: aid, takeOver: takeOver) {
        case .editingBy(let who, let name, let at):
            return .editingBy(uid: who, name: name, savedAt: at)
        case .draft(_, let draft):
            if let mine, mine.hasChangesOnlyHere, let base = mine.drev {
                let s = resume(mine)
                // Not the copy this phone's text was based on: another device saved it (newer drev),
                // or it published an update and the server made a NEW working copy from the new live
                // version (new baseRev, drev back to 1). Either way the conflict alert now, never a
                // stale save or an Update over the other device's version later (bughunt-1203 M5).
                let baseMoved = mine.baseRev != nil && draft.baseRev != nil && mine.baseRev != draft.baseRev
                if draft.drev != base || baseMoved {
                    s.raiseConflict(ArticleConflict(savedAt: draft.savedAt, savedByName: nil, dev: draft.dev))
                }
                return .session(s)
            }
            if let mine { ArticleDraftStore.remove(mine) }
            let s = fromServer(draft, cid: cid, uid: uid, localId: ArticleService.newOpId())
            return .session(s)
        }
    }

    private static func fromServer(_ d: ArticleDraft, cid: String, uid: String, localId: String) -> ArticleDraftSession {
        let l = ArticleLocalDraft(localId: localId, uid: uid, cid: cid, aid: d.aid, mode: d.mode, baseRev: d.baseRev,
                                  drev: d.drev, doc: "", dirty: false, pictures: [], title: d.doc.title, updatedAt: Date())
        var doc = d.doc
        if doc.blocks.isEmpty { doc.blocks = [ArticleBlock.paragraph()] }
        let s = ArticleDraftSession(cid: cid, uid: uid, local: l, doc: doc)
        s.status = .saved(d.savedAt)
        return s
    }

    // MARK: Editing

    /// The editor hands over its model after every change (cheap: the work is debounced).
    func setDoc(_ newDoc: ArticleDoc, caretBlockId: String? = nil, caretOffset: Int? = nil) {
        guard !readOnly else { return }
        let resolved = withUploadedRefs(newDoc)
        if let caretBlockId { local.caretBlockId = caretBlockId; local.caretOffset = caretOffset }
        guard resolved != doc else { return }
        doc = resolved
        // The first meaningful input: nothing before it is kept anywhere (4.3.7).
        guard !(doc.isEmpty && local.aid == nil && local.pictures.isEmpty) else { return }
        local.dirty = true
        persistLocalSoon()
        scheduleServerSave()
        // A picture's `local:<key>` reaches the doc only here, after addPicture returned: the pump in
        // addPicture skipped it as not referenced yet, so start its upload now (idempotent).
        if local.aid == nil { ensureServerDraft() } else { pumpUploads() }
    }

    /// Adds a prepared picture: its bytes are kept next to the draft and uploaded in the background.
    /// Returns the `local:<key>` the caller puts in the block's (or cover's) `k`.
    func addPicture(_ p: ArticlePreparedPicture, isCover: Bool) throws -> String {
        let key = ArticleService.newOpId()
        let file = key + (p.isPNG ? ".png" : ".jpg")
        guard let url = ArticleDraftStore.pictureFolder(uid: uid, cid: cid, localId: local.localId)?.appendingPathComponent(file) else {
            throw ArticleMediaError.unreadable
        }
        try ArticleDraftStore.writePicture(p.data, to: url)
        local.pictures.append(ArticleLocalPicture(key: key, file: file, isCover: isCover, width: p.width, height: p.height,
                                                  blurhash: p.blurhash, tint: p.tint, ref: nil))
        local.dirty = true
        persistLocalSoon()
        if local.aid == nil { ensureServerDraft() } else { pumpUploads() }
        return ArticleImage.localPrefix + key
    }

    /// Tries a failed picture again ("Retry" pill).
    func retryPicture(key: String) {
        guard let i = local.pictures.firstIndex(where: { $0.key == key }) else { return }
        local.pictures[i].failed = false
        pumpUploads()
    }

    /// The kept file of a local picture, for drawing it before the upload lands.
    func localFile(forKey key: String) -> URL? {
        guard let p = local.pictures.first(where: { $0.key == key }) else { return nil }
        return ArticleDraftStore.pictureURL(local, p)
    }

    /// Pictures not uploaded yet (Next stays inactive while > 0) and failed ones (Retry pills).
    var picturesWaiting: Int { local.pictures.filter { $0.ref == nil && isReferenced($0) }.count }
    var picturesFailed: [String] { local.pictures.filter { $0.failed && $0.ref == nil && isReferenced($0) }.map(\.key) }

    /// Leaving the screen, or closing the editor: phone copy now, server save now (inside a
    /// background task so it finishes after the app goes away, R15).
    func flushNow() {
        guard !readOnly, local.aid != nil || !doc.isEmpty else { return }
        localWriteTask?.cancel()
        writeLocal()
        guard local.dirty, local.aid != nil, conflict == nil else { return }
        // When the time runs out first, the save stops and the task ends (iOS ends an app that keeps
        // one past its time). The draft stays dirty, so a later save sends it.
        let hold = ArticleBackgroundHold()
        serverSaveTask?.cancel()
        let task = Task { [weak self] in
            await self?.saveToServer()
            hold.end()
        }
        serverSaveTask = task
        hold.id = UIApplication.shared.beginBackgroundTask(withName: "articleDraftSave") {
            MainActor.assumeIsolated {
                task.cancel()
                hold.end()
            }
        }
    }

    /// The editor closed: save everything; the session may be dropped afterwards.
    func close() { flushNow() }

    // MARK: Publish / Update / Delete

    /// Publishes this new draft with the document ON SCREEN (R10). Throws `ArticleError` (validator
    /// reasons included, with `blockId` / `host` / `over` in `details`).
    func publish(silent: Bool) async throws -> Int {
        guard local.mode == .new else { throw ArticleError(reason: .stale) }
        let (aid, wire) = try await prepareSend(mode: .publish)
        let opId = opIdFor(wire)
        sending = true
        do {
            let rev = try await ArticleService.publish(cid: cid, aid: aid, drev: local.drev ?? 1, opId: opId, doc: wire, silent: silent)
            sending = false
            finishSent()
            return rev
        } catch {
            sending = false
            let e = ArticleError(error)
            // As submitUpdate: stale raises the conflict, gone restores, notAdmin turns read only.
            // A refusal without a reason (offline, server hiccup) leaves the saved status alone.
            if e.reason != nil { handleFlowError(e) }
            resumeAfterSend()
            throw e
        }
    }

    /// Updates the published article from this working copy. `force` only after "Replace their changes?".
    func submitUpdate(force: Bool = false) async throws -> Int {
        guard local.mode == .edit else { throw ArticleError(reason: .stale) }
        let (aid, wire) = try await prepareSend(mode: .publish)
        let opId = opIdFor(wire)
        sending = true
        do {
            let rev = try await ArticleService.update(cid: cid, aid: aid, drev: local.drev ?? 1, opId: opId, doc: wire, force: force)
            sending = false
            finishSent()
            return rev
        } catch {
            sending = false
            let e = ArticleError(error)
            handleFlowError(e)
            resumeAfterSend()
            throw e
        }
    }

    /// The send failed: changes typed while it was out (or a save it held back) go to the server now.
    private func resumeAfterSend() {
        if local.dirty { scheduleServerSave() }
    }

    /// Deletes this draft (server copy, phone copy, and its pictures). Discards changes in edit mode.
    func deleteDraft() async throws {
        markDeleted(true)
        if let aid = local.aid {
            do {
                try await ArticleService.draftDelete(cid: cid, aid: aid, opId: ArticleService.newOpId())
            } catch {
                markDeleted(false)
                throw error
            }
        }
        ArticleDraftStore.remove(local)
        readOnly = true
    }

    /// Stops (true) or restarts (false, the delete failed) everything this session still runs for
    /// its draft. The Drafts list calls it on a closed editor's kept session before deleting the row.
    func markDeleted(_ on: Bool) {
        deleted = on
        if on {
            serverSaveTask?.cancel()
            localWriteTask?.cancel()
        } else if !readOnly {
            persistLocalSoon()
            if local.dirty { scheduleServerSave() }
            pumpUploads()
        }
    }

    /// The Drafts list deleted this draft for good.
    func finishDeleted() {
        deleted = true
        readOnly = true
    }

    /// Another admin's draft: a copy of my own to edit (`articleDraftDuplicate`).
    func duplicateToEdit() async throws -> ArticleDraftSession {
        guard let aid = local.aid else { throw ArticleError(reason: .gone) }
        let localId = ArticleService.newOpId()
        let r = try await ArticleService.draftDuplicate(cid: cid, fromAid: aid, localId: localId,
                                                        opId: ArticleService.newOpId(), doc: nil)
        let l = ArticleLocalDraft(localId: localId, uid: uid, cid: cid, aid: r.aid, mode: .new, baseRev: nil, drev: r.drev,
                                  doc: "", dirty: false, pictures: [], title: r.doc.title, updatedAt: Date())
        let s = ArticleDraftSession(cid: cid, uid: uid, local: l, doc: r.doc)
        s.persistLocalSoon()
        return s
    }

    // MARK: Conflict (ART_STALE)

    /// "Open the newer one": my text goes to a new draft "<title> (copy)"; this editor reloads the
    /// server's version.
    func resolveOpenNewer() async throws {
        guard let aid = local.aid else { return }
        var mine = doc
        mine.title = copyTitle(mine.title)
        let copyLocalId = ArticleService.newOpId()
        let r = try await ArticleService.draftDuplicate(cid: cid, fromAid: aid, localId: copyLocalId,
                                                        opId: ArticleService.newOpId(),
                                                        doc: ArticleCodec.wireDoc(mine, forPublish: false))
        keepPhonePictures(of: mine, copyAid: r.aid, copyDrev: r.drev, copyDoc: r.doc, missing: r.missing, localId: copyLocalId)
        let (draft, _) = try await ArticleService.draftGet(cid: cid, aid: aid)
        conflict = nil
        adoptServer(draft)
        onEvent?(.reloaded)
    }

    /// "Keep mine": my text moves to a new draft and this editor continues on it; the other version
    /// stays where it is.
    func resolveKeepMine() async throws {
        guard let aid = local.aid else { return }
        let newLocal = ArticleService.newOpId()
        let r = try await ArticleService.draftDuplicate(cid: cid, fromAid: aid, localId: newLocal,
                                                        opId: ArticleService.newOpId(),
                                                        doc: ArticleCodec.wireDoc(doc, forPublish: false))
        let old = local
        // Server copies were made under the new aid: take their names by block id.
        var next = doc
        var newKeys: [String: String] = [:]
        for b in r.doc.blocks { if let k = b.image?.k { newKeys[b.id] = k } }
        for i in next.blocks.indices {
            guard case .image(var img) = next.blocks[i].kind, !img.isLocal else { continue }
            if let k = newKeys[next.blocks[i].id] { img.k = k; next.blocks[i].kind = .image(img) }
        }
        if let c = r.doc.cover, next.cover != nil, !(next.cover?.isLocal ?? true) { next.cover?.k = c.k }
        local.localId = newLocal
        local.aid = r.aid
        local.mode = .new
        local.baseRev = nil
        local.drev = r.drev
        local.pendingSaveId = nil
        local.pendingOpId = nil
        // Pictures the server could not copy: uploaded again from the kept files (found by the
        // reference the block had before the copy).
        for blockId in r.missing {
            guard let oldK = doc.blocks.first(where: { $0.id == blockId })?.image?.k,
                  let i = next.blocks.firstIndex(where: { $0.id == blockId }),
                  case .image(var img) = next.blocks[i].kind,
                  let p = local.pictures.firstIndex(where: { $0.ref == oldK }) else { continue }
            img.k = ArticleImage.localPrefix + local.pictures[p].key
            next.blocks[i].kind = .image(img)
            local.pictures[p].ref = nil
        }
        movePictures(from: old, to: local)
        doc = next
        conflict = nil
        local.dirty = true
        // The new file first, then the old one goes (one serial queue): a kill in between leaves
        // the old file or both, never neither with the pictures already moved.
        writeLocal()
        ArticleDraftStore.remove(old)
        scheduleServerSave()
        pumpUploads()
        onEvent?(.reloaded)
    }

    /// The server copy made by "Open the newer one" leaves out pictures that are only on this phone
    /// (and ones the server could not copy). The copy also gets a phone file that holds them, with their
    /// kept files, so opening it from Drafts uploads them and nothing is lost.
    private func keepPhonePictures(of mine: ArticleDoc, copyAid: String, copyDrev: Int, copyDoc: ArticleDoc,
                                   missing: [String], localId: String) {
        var next = mine
        var newKeys: [String: String] = [:]
        for b in copyDoc.blocks { if let k = b.image?.k { newKeys[b.id] = k } }
        var carry = local.pictures.filter { $0.ref == nil && isReferenced($0) }
        for i in next.blocks.indices {
            guard case .image(var img) = next.blocks[i].kind, !img.isLocal else { continue }
            if let k = newKeys[next.blocks[i].id] {
                img.k = k
            } else if missing.contains(next.blocks[i].id), let p = local.pictures.first(where: { $0.ref == img.k }) {
                img.k = ArticleImage.localPrefix + p.key
                var q = p
                q.ref = nil
                carry.append(q)
            } else { continue }
            next.blocks[i].kind = .image(img)
        }
        guard !carry.isEmpty, let to = ArticleDraftStore.pictureFolder(uid: uid, cid: cid, localId: localId) else { return }
        if let c = copyDoc.cover, next.cover != nil, !(next.cover?.isLocal ?? true) { next.cover?.k = c.k }
        var copy = ArticleLocalDraft(localId: localId, uid: uid, cid: cid, aid: copyAid, mode: .new, baseRev: nil,
                                     drev: copyDrev, doc: "", dirty: true, pictures: [], title: next.title, updatedAt: Date())
        ArticleDraftStore.ensureFolder(to)
        for p in carry {
            guard let from = ArticleDraftStore.pictureURL(local, p),
                  (try? FileManager.default.copyItem(at: from, to: to.appendingPathComponent(p.file))) != nil else { continue }
            var q = p
            q.failed = false
            copy.pictures.append(q)
        }
        guard let data = ArticleCodec.localJSON(next) else { return }
        copy.doc = String(data: data, encoding: .utf8) ?? ""
        ArticleDraftStore.write(copy)
    }

    private func copyTitle(_ t: String) -> String {
        let s = t.isEmpty ? "Untitled" : t
        let suffix = " (copy)"
        let room = ArticleLimits.titleMax - suffix.unicodeScalars.count
        return String(String.UnicodeScalarView(s.unicodeScalars.prefix(max(0, room)))) + suffix
    }

    // MARK: - Private: local file

    private func persistLocalSoon() {
        localWriteTask?.cancel()
        localWriteTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            self?.writeLocal()
        }
    }

    private func writeLocal() {
        guard !deleted, let data = ArticleCodec.localJSON(doc) else { return }
        lastLocalBytes = data.count
        local.doc = String(data: data, encoding: .utf8) ?? ""
        local.title = doc.title
        local.updatedAt = Date()
        ArticleDraftStore.write(local)
    }

    // MARK: - Private: server draft and saves

    /// Makes the server draft on the first meaningful input (idempotent on `localId`).
    private func ensureServerDraft() {
        guard local.aid == nil, creating == nil, !deleted else { return }
        creating = Task { [weak self] in
            guard let self else { return nil }
            defer { self.creating = nil }
            do {
                let r = try await ArticleService.draftCreate(cid: self.cid, localId: self.local.localId)
                if self.deleted {
                    // Deleted while the server made it: that server draft goes too.
                    try? await ArticleService.draftDelete(cid: self.cid, aid: r.aid, opId: ArticleService.newOpId())
                    return nil
                }
                self.local.aid = r.aid
                self.local.drev = r.drev
                self.persistLocalSoon()
                self.scheduleServerSave()
                self.pumpUploads()
                return r.aid
            } catch let e as ArticleError {
                guard !self.deleted else { return nil }
                if e.offline { self.status = .savedOnPhone; self.retryLater() } else { self.handleFlowError(e) }
                return nil
            } catch {
                return nil
            }
        }
    }

    private func scheduleServerSave() {
        guard local.aid != nil, !readOnly, !deleted, conflict == nil else { return }
        serverSaveTask?.cancel()
        let delay: Double = lastLocalBytes < 64 * 1024 ? 3 : (lastLocalBytes < 256 * 1024 ? 8 : 15)
        serverSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.saveToServer()
        }
    }

    private func saveToServer() async {
        // While Publish/Update is out the draft stays dirty; resumeAfterSend saves it if the send fails.
        guard let aid = local.aid, !readOnly, !deleted, !sending, conflict == nil, local.dirty else { return }
        if saving { saveAgain = true; return }
        saving = true
        defer {
            saving = false
            if saveAgain { saveAgain = false; scheduleServerSave() }
        }
        let wire = ArticleCodec.wireDoc(doc, forPublish: false)
        guard let bytes = ArticleCodec.jsonBytes(wire) else { return }
        if bytes.count > ArticleLimits.bytesMax {
            status = .cantSave(.tooBig, blockId: nil)
            return
        }
        let hash = ArticleDraftStore.hash(bytes)
        let saveId: String
        if let pending = local.pendingSaveId, local.pendingSaveHash == hash { saveId = pending } else {
            saveId = ArticleService.newOpId()
            local.pendingSaveId = saveId
            local.pendingSaveHash = hash
            writeLocal()   // the attempt id survives a kill
        }
        let sentDoc = doc
        status = .saving(since: Date())
        do {
            let r = try await ArticleService.draftSave(cid: cid, aid: aid, drev: local.drev ?? 1, saveId: saveId,
                                                       dev: deviceLabel, doc: wire)
            guard !deleted else { return }
            local.drev = r.drev
            local.pendingSaveId = nil
            local.pendingSaveHash = nil
            if let st = r.stats { stats = st }
            local.dirty = doc != sentDoc
            retryDelay = 5
            let waiting = picturesWaiting
            status = waiting > 0 ? .waitingForPictures(waiting) : .saved(r.savedAt ?? Date())
            writeLocal()
        } catch let e as ArticleError {
            guard !deleted else { return }
            if e.offline || e.reason == .rate || (e.reason == nil && e.code != .invalidArgument) {
                status = .savedOnPhone
                retryLater()
            } else {
                handleFlowError(e)
            }
        } catch {
            status = .savedOnPhone
            retryLater()
        }
    }

    private func retryLater() {
        guard !deleted else { return }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 120)
        serverSaveTask?.cancel()
        serverSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            if self.local.aid == nil { self.ensureServerDraft() } else { await self.saveToServer() }
            self.pumpUploads()
        }
    }

    private func handleFlowError(_ e: ArticleError) {
        // While Publish/Update is out, a side call (an upload's slot) hearing ART_GONE only means the
        // publish took the draft: its own answer decides (publish/submitUpdate clear `sending` first).
        guard !deleted, !sending else { return }
        switch e.reason {
        case .stale?:
            raiseConflict(ArticleConflict(savedAt: ArticleTime.date(e.details["savedAt"]),
                                          savedByName: e.details["savedByName"] as? String,
                                          dev: e.details["dev"] as? String))
        case .takenOver?:
            readOnly = true
            let name = e.details["byName"] as? String
            readOnlyNote = ArticleReason.takenOver.text(name: name)
            writeLocal()
            onEvent?(.takenOver(name: name))
        case .notAdmin?:
            readOnly = true
            readOnlyNote = ArticleReason.notAdmin.text()
            local.notAdminAt = Date()
            writeLocal()
            onEvent?(.notAdmin)
        case .gone?:
            if local.mode == .new {
                Task { [weak self] in await self?.restoreUnlessPublished() }
            } else {
                readOnly = true
                readOnlyNote = ArticleReason.gone.text()
                onEvent?(.gone)
            }
        case .notWriter?, .notEditor?, .off?, .channelBlocked?, .account?:
            readOnly = true
            readOnlyNote = e.text
            writeLocal()
        default:
            status = .cantSave(e.reason, blockId: e.blockId)
        }
    }

    private func raiseConflict(_ c: ArticleConflict) {
        conflict = c
        serverSaveTask?.cancel()
        writeLocal()
        onEvent?(.conflict(c))
    }

    /// Takes the server's draft as the current text (it was newer and this phone had no changes).
    private func adoptServer(_ d: ArticleDraft) {
        var next = d.doc
        if next.blocks.isEmpty { next.blocks = [ArticleBlock.paragraph()] }
        doc = next
        local.drev = d.drev
        local.mode = d.mode
        local.baseRev = d.baseRev
        local.dirty = false
        local.pendingSaveId = nil
        local.pendingSaveHash = nil
        status = .saved(d.savedAt)
        writeLocal()
        pumpUploads()
    }

    /// ART_GONE on a new draft after a Publish whose answer never reached the phone (a timeout, the
    /// owner's 2026-12-03 case): that publish may have gone through and deleted the draft. Restoring
    /// then made a second server draft with a new aid and a cleared opId, so the next Publish posted
    /// the article twice. Ask first: articlePublish answers an aid that is already published with its
    /// rev before it looks at anything else, and ART_GONE (writing nothing) when the draft is gone.
    private func restoreUnlessPublished() async {
        guard local.mode == .new, !deleted, !sending else { return }
        if let opId = local.pendingOpId, let aid = local.aid {
            sending = true
            do {
                let rev = try await ArticleService.publish(cid: cid, aid: aid, drev: local.drev ?? 1, opId: opId,
                                                           doc: ArticleCodec.wireDoc(doc, forPublish: true), silent: false)
                sending = false
                DiagLog.add("ARTICLE# gone draft was published cid=\(cid.suffix(5)) aid=\(aid.suffix(5)) rev=\(rev)")
                finishSent()
                readOnlyNote = "This article is published."
                onEvent?(.gone)
                return
            } catch {
                sending = false
                if ArticleError(error).reason != .gone {
                    // Can't tell yet (offline): keep everything as it is and ask again later.
                    status = .savedOnPhone
                    retryLater()
                    return
                }
            }
        }
        await restoreAfterGone()
    }

    /// ART_GONE on a new draft that this phone still holds (R17): a fresh server draft, every picture
    /// uploaded again under a new name from its kept file.
    private func restoreAfterGone() async {
        guard local.mode == .new, !deleted, !sending else { return }
        let old = local
        local.localId = ArticleService.newOpId()
        local.aid = nil
        local.drev = nil
        local.pendingSaveId = nil
        local.pendingOpId = nil
        var next = doc
        for i in local.pictures.indices {
            guard let ref = local.pictures[i].ref else { continue }
            let localK = ArticleImage.localPrefix + local.pictures[i].key
            for j in next.blocks.indices {
                if case .image(var img) = next.blocks[j].kind, img.k == ref {
                    img.k = localK
                    next.blocks[j].kind = .image(img)
                }
            }
            if next.cover?.k == ref { next.cover?.k = localK }
            local.pictures[i].ref = nil
            local.pictures[i].failed = false
        }
        doc = next
        movePictures(from: old, to: local)
        local.dirty = true
        writeLocal()
        ArticleDraftStore.remove(old)   // after the new file is queued, as in resolveKeepMine
        onEvent?(.reloaded)
        onEvent?(.restored)
        DiagLog.add("ARTICLE# restored from phone cid=\(cid.suffix(5)) old=\((old.aid ?? "-").suffix(5))")
        ensureServerDraft()
    }

    private func movePictures(from old: ArticleLocalDraft, to new: ArticleLocalDraft) {
        guard old.localId != new.localId,
              let from = ArticleDraftStore.pictureFolder(uid: old.uid, cid: old.cid, localId: old.localId),
              let to = ArticleDraftStore.pictureFolder(uid: new.uid, cid: new.cid, localId: new.localId),
              FileManager.default.fileExists(atPath: from.path) else { return }
        ArticleDraftStore.ensureFolder(to.deletingLastPathComponent())
        try? FileManager.default.moveItem(at: from, to: to)
    }

    /// Resumes uploads and saves after a relaunch.
    private func resumeWork() {
        if local.aid == nil, !doc.isEmpty || !local.pictures.isEmpty {
            ensureServerDraft()
        } else {
            pumpUploads()
            if local.dirty { scheduleServerSave() }
        }
    }

    // MARK: - Private: pictures

    private func isReferenced(_ p: ArticleLocalPicture) -> Bool {
        let k = ArticleImage.localPrefix + p.key
        if doc.cover?.k == k || (p.ref != nil && doc.cover?.k == p.ref) { return true }
        return doc.blocks.contains { $0.image?.k == k || (p.ref != nil && $0.image?.k == p.ref) }
    }

    /// `local:<key>` -> the uploaded reference, for every picture that has landed.
    private func withUploadedRefs(_ d: ArticleDoc) -> ArticleDoc {
        let done = Dictionary(local.pictures.compactMap { p in p.ref.map { (ArticleImage.localPrefix + p.key, $0) } },
                              uniquingKeysWith: { a, _ in a })
        guard !done.isEmpty else { return d }
        var out = d
        for i in out.blocks.indices {
            if case .image(var img) = out.blocks[i].kind, let ref = done[img.k] {
                img.k = ref
                out.blocks[i].kind = .image(img)
            }
        }
        if let k = out.cover?.k, let ref = done[k] { out.cover?.k = ref }
        return out
    }

    private func pumpUploads() {
        guard let aid = local.aid, !readOnly, !deleted else { return }
        for p in local.pictures where p.ref == nil && !p.failed && !uploading.contains(p.key) && isReferenced(p) {
            guard let url = ArticleDraftStore.pictureURL(local, p) else { continue }
            uploading.insert(p.key)
            let key = p.key
            let isCover = p.isCover
            Task { [weak self] in
                guard let self else { return }
                defer { self.uploading.remove(key) }
                guard let data = try? Data(contentsOf: url) else {
                    self.markFailed(key)
                    return
                }
                do {
                    let r: (ref: String, name: String)
                    if isCover {
                        r = try await ArticleMedia.shared.uploadCover(data, cid: self.cid, aid: aid, progressId: "article-\(key)")
                    } else {
                        r = try await ArticleMedia.shared.uploadBody(data, cid: self.cid, aid: aid, progressId: "article-\(key)")
                    }
                    // The draft may have moved to another aid meanwhile (keep mine / restore): this
                    // file belongs to the old one; the picture goes up again under the new aid.
                    // A new Task, so it runs after this one's `defer` has freed the key.
                    guard !self.deleted else { return }
                    guard self.local.aid == aid, let i = self.local.pictures.firstIndex(where: { $0.key == key }) else {
                        Task { [weak self] in self?.pumpUploads() }
                        return
                    }
                    self.local.pictures[i].ref = r.ref
                    self.doc = self.withUploadedRefs(self.doc)
                    self.local.dirty = true
                    self.writeLocal()
                    self.scheduleServerSave()
                    self.onEvent?(.pictureUploaded(key: key, ref: r.ref))
                    if case .waitingForPictures = self.status {
                        let n = self.picturesWaiting
                        self.status = n > 0 ? .waitingForPictures(n) : .saved(Date())
                    }
                } catch let e as ArticleError where e.offline {
                    self.status = .savedOnPhone
                    self.retryLater()
                } catch let e as ArticleError where e.reason != nil {
                    self.markFailed(key)
                    if e.reason == .notWriter || e.reason == .notAdmin || e.reason == .gone { self.handleFlowError(e) }
                } catch {
                    // A brief server or R2 hiccup tries again later; only a real refusal is final.
                    if articleUploadIsPassing(error) { self.status = .savedOnPhone; self.retryLater() } else { self.markFailed(key) }
                }
            }
        }
    }

    private func markFailed(_ key: String) {
        guard !deleted, let i = local.pictures.firstIndex(where: { $0.key == key }) else { return }
        local.pictures[i].failed = true
        writeLocal()
        onEvent?(.pictureFailed(key: key))
    }

    // MARK: - Private: publish / update

    /// Waits for a save in flight, checks the document as the server will, returns aid + wire doc.
    private func prepareSend(mode: ArticleValidator.Mode) async throws -> (String, [String: Any]) {
        guard !readOnly else { throw ArticleError(reason: .notWriter) }
        guard let aid = local.aid else { throw ArticleError(reason: .empty) }
        serverSaveTask?.cancel()
        // A draft save still on its way lands first (it moves drev). Bounded: a save that hangs must
        // not keep the Publish spinner turning; the writer sees a reason and can tap again.
        var waited = 0
        while saving {
            if waited >= 200 {
                var e = ArticleError(reason: nil)
                e.offline = true
                throw e
            }
            try await Task.sleep(nanoseconds: 100_000_000)
            waited += 1
        }
        if picturesWaiting > 0 { throw ArticleError(reason: .imgMissing) }
        if let issue = ArticleValidator.firstIssue(doc, mode: mode, cid: cid, aid: aid) {
            var details: [String: Any] = ["reason": issue.reason.rawValue]
            if let b = issue.blockId { details["blockId"] = b }
            if let h = issue.host { details["host"] = h }
            if let o = issue.over { details["over"] = o }
            throw ArticleError(reason: issue.reason, details: details)
        }
        return (aid, ArticleCodec.wireDoc(doc, forPublish: true))
    }

    /// One `opId` per attempt: a retry of the same bytes reuses it (R12, R13).
    private func opIdFor(_ wire: [String: Any]) -> String {
        let hash = ArticleCodec.jsonBytes(wire).map(ArticleDraftStore.hash) ?? ""
        if let id = local.pendingOpId, local.pendingOpHash == hash { return id }
        let id = ArticleService.newOpId()
        local.pendingOpId = id
        local.pendingOpHash = hash
        writeLocal()
        return id
    }

    private func finishSent() {
        serverSaveTask?.cancel()
        localWriteTask?.cancel()
        ArticleDraftStore.remove(local)
        local.dirty = false
        readOnly = true   // this session is done; a further edit starts from the published article
        // An upload still landing (a picture taken out of the text while it went up) or a failed
        // one would call writeLocal and bring the published draft back to the Drafts list as
        // "On this phone"; opening that ghost made a new server draft of the article.
        deleted = true
        status = .saved(Date())
    }
}

/// One background task, ended once (by the save finishing or by its expiration, whichever is first).
@MainActor private final class ArticleBackgroundHold {
    var id: UIBackgroundTaskIdentifier = .invalid

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// A picture upload error that passes by itself (no connection, server busy or down, R2 5xx): the
/// upload is tried again later. Refusals (permission denied, invalid argument / too big, PUT 403/409)
/// are final and get the Retry pill.
private func articleUploadIsPassing(_ error: Error) -> Bool {
    let passing: Set<Int> = [FunctionsErrorCode.unavailable.rawValue, FunctionsErrorCode.deadlineExceeded.rawValue,
                             FunctionsErrorCode.`internal`.rawValue, FunctionsErrorCode.resourceExhausted.rawValue]
    if let e = error as? ArticleError {
        guard e.reason == nil else { return false }
        if e.offline { return true }
        guard let c = e.code else { return false }
        return passing.contains(c.rawValue)
    }
    if let f = error as? R2Media.Failure {
        if case .http(let code) = f { return code == 0 || code >= 500 }
        return false
    }
    let ns = error as NSError
    if ns.domain == NSURLErrorDomain { return true }
    if ns.domain == FunctionsErrorDomain { return passing.contains(ns.code) }
    return false
}
