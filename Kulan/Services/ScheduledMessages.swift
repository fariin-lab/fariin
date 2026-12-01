import Foundation
import UIKit
import Observation
import FirebaseFunctions
import FirebaseFirestore

// MARK: - Scheduled Messages (owner 2026-11-28: "build Scheduled Messages exactly like the reference app")
//
// The phone builds the message EXACTLY as a normal send would (same seals for 1:1 and groups, media
// uploaded first, same fields), but hands it to the server (functions-groups `scheduleMessage`)
// instead of writing it. The server keeps it in `scheduledMessages/{id}` (server-only, no rules) and
// writes it into the chat at the chosen time, or when the other person comes online.
// Contract: fariin-plans scheduled-messages contract v1 (scratchpad sched/CONTRACT.md).

/// What a send run with `capture:` hands over instead of writing (owner 2026-11-28). The keys the
/// server stamps itself (author, times, the optimistic bubble's id, the unread and silent marks)
/// are taken off here: the server refuses any key it does not expect. `mid` is the message id the
/// files were uploaded under; the server publishes the message at that same id, so every
/// per-message file clean-up finds them. `conv` = the chat-list picture fields a photo/video
/// send writes beside `lastMessage`.
final class ScheduleCapture: @unchecked Sendable {
    private(set) var msg: [String: Any] = [:]
    private(set) var summary: String = ""
    private(set) var files: [String] = []
    private(set) var mid: String?
    private(set) var conv: [String: Any]?
    /// The members a group message was sealed for (kept for the report; not sent in v1).
    private(set) var members: [String]?
    private(set) var taken = false

    func take(_ m: [String: Any], summary: String, files: [String] = [], members: [String]? = nil,
              mid: String? = nil, conv: [String: Any]? = nil) {
        var out = m
        for k in ["authorId", "createdAt", "clientTs", "clientId", "expiresAt", "uploading",
                  "sc", "nc", "silent", "scheduled", "viewOnce", "storyMention"] { out.removeValue(forKey: k) }
        Self.trimReply(&out)
        self.mid = mid
        self.conv = conv
        msg = out
        self.summary = summary
        self.files = files
        self.members = members
        taken = true
    }

    /// The server takes a reply as {id, authorId, text} only (SERVER-DONE 2026-11-28). The group
    /// replies chain id (`rootId`, 2026-12-01) goes too, whatever the server rule does with it, so
    /// a scheduled reply is never refused for it. It is then counted by the chain walk, like a
    /// reply from an older app.
    static func trimReply(_ m: inout [String: Any]) {
        guard var r = m["replyTo"] as? [String: Any] else { return }
        for k in ["isStatus", "isReaction", "storyThumb", "rootId"] { r.removeValue(forKey: k) }
        m["replyTo"] = r
    }
}

/// One message waiting to go out, as `listScheduledMessages` answers it.
struct ScheduledItem: Identifiable, Equatable {
    let id: String
    let cid: String
    var at: Date?
    var whenOnline: Bool
    var silent: Bool
    var authorId: String
    var createdAt: Date
    var msg: [String: Any]
    /// The msg map as JSON: compares two copies cheaply and is what the disk cache stores.
    var msgJSON: String

    static func == (l: ScheduledItem, r: ScheduledItem) -> Bool {
        l.id == r.id && l.at == r.at && l.whenOnline == r.whenOnline && l.silent == r.silent && l.msgJSON == r.msgJSON
    }

    var type: String { msg["type"] as? String ?? "text" }

    /// When it is due for the bubble and the sort: its time, or (when online) when it was made.
    var shownAt: Date { at ?? createdAt }

    init?(cid: String, row d: [String: Any], me: String) {
        guard let id = d["id"] as? String, !id.isEmpty, let msg = d["msg"] as? [String: Any] else { return nil }
        self.id = id
        self.cid = cid
        let atMs = (d["at"] as? NSNumber)?.doubleValue
        at = atMs.map { Date(timeIntervalSince1970: $0 / 1000) }
        whenOnline = d["whenOnline"] as? Bool ?? (atMs == nil)
        silent = d["silent"] as? Bool ?? false
        authorId = (d["authorId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? me
        let made = (d["createdAt"] as? NSNumber)?.doubleValue
        createdAt = made.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
        self.msg = msg
        // Checked first: on a value JSON cannot hold (a FieldValue, NaN) `data(withJSONObject:)`
        // raises an Objective-C exception, which `try?` does not catch (2026-11-29).
        let json = JSONSerialization.isValidJSONObject(msg)
            ? (try? JSONSerialization.data(withJSONObject: msg, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) }
            : nil
        msgJSON = json ?? id
    }

    /// The row as the disk cache keeps it (the same shape the server answers).
    var row: [String: Any] {
        var d: [String: Any] = ["id": id, "whenOnline": whenOnline, "silent": silent, "authorId": authorId,
                                "createdAt": (createdAt.timeIntervalSince1970 * 1000).rounded(), "msg": msg]
        if let at { d["at"] = (at.timeIntervalSince1970 * 1000).rounded() }
        return d
    }

    /// Our real `Message`, decoded and decrypted the way a chat message is (owner 2026-11-28: the
    /// screen draws our own bubbles), stamped with the scheduled time so the bubble shows it.
    func message() -> Message {
        var d = msg
        d["authorId"] = authorId
        d["createdAt"] = Timestamp(date: shownAt)
        d["clientTs"] = (shownAt.timeIntervalSince1970 * 1000).rounded()
        return Message(id: id, data: d, cid: cid, crypto: Crypto.shared)
    }
}

/// The phone's copy of each chat's scheduled messages: in memory, and a small file per account so
/// the field's clock icon is right the moment a chat opens (owner 2026-11-28). Cleared on sign-out
/// (`SessionWipe.wipeAccountData`).
@MainActor
@Observable
final class ScheduledMessages {
    static let shared = ScheduledMessages()

    private(set) var items: [String: [ScheduledItem]] = [:]
    @ObservationIgnored private var loadedFor: String?
    @ObservationIgnored private var refreshedAt: [String: Date] = [:]
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// Edits of one waiting message run one after another (DEEPCHECK-1129): the last edit asked
    /// for is the last one the server gets and the last one written here. `editChains` = the
    /// latest edit's task per item id (nil once it is done), `editGen` = how many edits were asked,
    /// `editedAt` = when an edit's words were last written here (a list asked for before that may
    /// still carry the older words).
    @ObservationIgnored private var editChains: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var editGen: [String: Int] = [:]
    @ObservationIgnored private var editedAt: [String: Date] = [:]
    /// Messages scheduled from the chat's own field that are still being sealed and handed to the
    /// server, per chat (owner 2026-11-29: the Scheduled sheet came up only after the server had
    /// answered). The sheet opens at once and draws these as sending bubbles, the way its own
    /// sends show (`ScheduledMessagesView.pending`); each goes once the server has it or refused it.
    private(set) var sending: [String: [PendingScheduled]] = [:]

    func addSending(_ p: PendingScheduled, cid: String) {
        sending[cid, default: []].append(p)
    }

    func removeSending(_ id: String, cid: String) {
        guard var list = sending[cid] else { return }
        list.removeAll { $0.id == id }
        if list.isEmpty { sending.removeValue(forKey: cid) } else { sending[cid] = list }
    }

    private var fn: Functions { Functions.functions(region: "me-central1") }
    private var me: String { AuthService.shared.uid ?? "" }

    /// The reference app's limit, said in its words.
    static let limitText = "Sorry, you can not schedule more than 100 messages."

    // MARK: Reading

    /// Items still waiting, soonest first, "when online" last. One already due is left out: the
    /// server is publishing it now, and the next list will not have it.
    func waiting(_ cid: String) -> [ScheduledItem] {
        let now = Date()
        return (items[cid] ?? []).filter { $0.whenOnline || ($0.at ?? now) > now.addingTimeInterval(-30) }
    }

    func hasScheduled(_ cid: String) -> Bool { !waiting(cid).isEmpty }

    /// The server's list for this chat. `force` = always ask; else at most once a minute per chat.
    func refresh(_ cid: String, force: Bool = false) async {
        loadDiskIfNeeded()
        guard !cid.isEmpty, !me.isEmpty else { return }
        if !force, let t = refreshedAt[cid], Date().timeIntervalSince(t) < 60 { return }
        let asked = Date()
        refreshedAt[cid] = asked
        do {
            let r = try await fn.httpsCallable("listScheduledMessages").call(["cid": cid])
            let rows = (r.data as? [String: Any])?["items"] as? [[String: Any]] ?? []
            let me = self.me
            // A row with an edit still saving, or one whose edit was written after this list was
            // asked for, keeps the phone's copy: the server's answer may hold the older words.
            let local = items[cid] ?? []
            let fresh: [ScheduledItem] = rows.compactMap { ScheduledItem(cid: cid, row: $0, me: me) }.map { row in
                let newer = editChains[row.id] != nil || (editedAt[row.id] ?? .distantPast) > asked
                if newer, let mine = local.first(where: { $0.id == row.id }) { return mine }
                return row
            }
            setItems(cid, fresh)
        } catch {
            refreshedAt[cid] = nil   // try again next time the chat opens
            debugLog("[sched] list failed:", error.localizedDescription)
        }
    }

    // MARK: Scheduling (the payload is built by the normal send path, `capture:`)

    /// Text from the composer, with its reply, mentions, bold and links. `at` nil + `whenOnline`.
    @discardableResult
    func scheduleText(cid: String, text: String, replyTo: ReplyRef? = nil, group: [String]? = nil,
                      mentions: [String] = [], bold: [NSRange] = [], links: [TextLink] = [],
                      at: Date?, whenOnline: Bool, silent: Bool) async throws -> String {
        let cap = ScheduleCapture()
        try await ChatService.sendText(cid: cid, text: text, replyTo: replyTo, group: group, mentions: mentions,
                                       bold: bold, links: links, capture: cap)
        return try await submit(cid: cid, cap, at: at, whenOnline: whenOnline, silent: silent)
    }

    /// One photo (sealed and uploaded now, exactly as a photo send).
    @discardableResult
    func schedulePhoto(cid: String, data: Data, caption: String, quality: PhotoQuality = .default,
                       scratch: ScratchCover? = nil,
                       at: Date?, whenOnline: Bool, silent: Bool) async throws -> String {
        let cap = ScheduleCapture()
        // `scratch`: a Scratch Card photo (owner 2026-12-01); needs the server's scheduleMessage
        // that knows the `scratch` field (functions-groups schedmsg KEYS).
        try await ChatService.sendImage(cid: cid, data: data, caption: caption, quality: quality, capture: cap,
                                        scratch: scratch)
        return try await submit(cid: cid, cap, at: at, whenOnline: whenOnline, silent: silent)
    }

    /// One video, transcoded like a chat video, uploaded whole now.
    @discardableResult
    func scheduleVideo(cid: String, url: URL, caption: String, at: Date?, whenOnline: Bool, silent: Bool) async throws -> String {
        guard let p = await VideoTranscoder.prepare(url) else { throw ScheduleError.media }
        // The chat's cap (ThreadView's video sends): refused here, not after a whole upload that
        // storage then turns down with a vague permission error.
        guard p.data.count <= Limits.videoMessageBytes else { throw ScheduleError.videoTooBig(p.data.count / 1_048_576) }
        let cap = ScheduleCapture()
        try await ChatService.sendVideo(cid: cid, video: p.data, thumbnail: p.thumbnail, duration: p.duration,
                                        width: p.width, height: p.height, caption: caption, capture: cap)
        return try await submit(cid: cid, cap, at: at, whenOnline: whenOnline, silent: silent)
    }

    /// One file, uploaded whole now.
    @discardableResult
    func scheduleFile(cid: String, data: Data, fileName: String, at: Date?, whenOnline: Bool, silent: Bool) async throws -> String {
        let cap = ScheduleCapture()
        try await ChatService.sendFile(cid: cid, data: data, fileName: fileName, capture: cap)
        return try await submit(cid: cid, cap, at: at, whenOnline: whenOnline, silent: silent)
    }

    /// One GIF (a public url, as the chat's GIF send), with its caption sealed like a photo's.
    @discardableResult
    func scheduleGif(cid: String, gif: GiphyService.Gif, caption: String,
                     at: Date?, whenOnline: Bool, silent: Bool) async throws -> String {
        let cap = ScheduleCapture()
        try await ChatService.sendGif(cid: cid, url: gif.url, width: gif.width, height: gif.height,
                                      caption: caption, capture: cap)
        return try await submit(cid: cid, cap, at: at, whenOnline: whenOnline, silent: silent)
    }

    private func submit(cid: String, _ cap: ScheduleCapture, at: Date?, whenOnline: Bool, silent: Bool) async throws -> String {
        guard cap.taken else { throw ScheduleError.nothing }
        var data: [String: Any] = ["cid": cid, "msg": cap.msg, "summary": cap.summary, "silent": silent]
        if whenOnline { data["whenOnline"] = true }
        else if let at { data["at"] = (at.timeIntervalSince1970 * 1000).rounded() }
        if !cap.files.isEmpty { data["files"] = cap.files }
        if let mid = cap.mid, !mid.isEmpty { data["mid"] = mid }
        if let conv = cap.conv, !conv.isEmpty { data["conv"] = conv }
        let r = try await fn.httpsCallable("scheduleMessage").call(FirestorePayload.callable(data, "scheduleMessage"))
        let id = (r.data as? [String: Any])?["id"] as? String ?? ""
        // Shown at once (the screen opens next), then the server's own list replaces it.
        if !id.isEmpty {
            var row: [String: Any] = ["id": id, "whenOnline": whenOnline, "silent": silent, "msg": cap.msg,
                                      "createdAt": (Date().timeIntervalSince1970 * 1000).rounded()]
            if !whenOnline, let at { row["at"] = (at.timeIntervalSince1970 * 1000).rounded() }
            if let item = ScheduledItem(cid: cid, row: row, me: me) {
                setItems(cid, (items[cid] ?? []).filter { $0.id != id } + [item])
            }
        }
        Task { await refresh(cid, force: true) }
        return id
    }

    // MARK: Managing

    func delete(_ ids: [String], cid: String) async throws {
        guard !ids.isEmpty else { return }
        _ = try await fn.httpsCallable("deleteScheduledMessages").call(["ids": ids])
        setItems(cid, (items[cid] ?? []).filter { !ids.contains($0.id) })
        Task { await refresh(cid, force: true) }
    }

    func sendNow(_ ids: [String], cid: String) async throws {
        guard !ids.isEmpty else { return }
        await editsDone(ids)   // the words the bubble shows are the words sent
        let r = try await fn.httpsCallable("sendScheduledNow").call(["ids": ids])
        let d = r.data as? [String: Any] ?? [:]
        // {sent: [id], failed: [{id, reason, message?}]}: a refusal leaves its row as it was.
        let failed = d["failed"] as? [[String: Any]] ?? []
        let sent: Set<String> = (d["sent"] as? [String]).map { Set($0) } ?? Set(ids).subtracting(failed.compactMap { $0["id"] as? String })
        setItems(cid, (items[cid] ?? []).filter { !sent.contains($0.id) })
        Task { await refresh(cid, force: true) }
        if let f = failed.first {
            throw SendNowRefused(text: (f["message"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                                 ?? "This message can't be sent now.")
        }
    }

    struct SendNowRefused: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    func reschedule(_ item: ScheduledItem, at: Date?, whenOnline: Bool) async throws {
        await editsDone([item.id])
        var data: [String: Any] = ["id": item.id]
        if whenOnline { data["whenOnline"] = true }
        else if let at { data["at"] = (at.timeIntervalSince1970 * 1000).rounded(); data["whenOnline"] = false }
        _ = try await fn.httpsCallable("updateScheduledMessage").call(data)
        var list = items[item.cid] ?? []
        if let i = list.firstIndex(where: { $0.id == item.id }) {
            list[i].at = whenOnline ? nil : at
            list[i].whenOnline = whenOnline
            setItems(item.cid, list)
        }
        Task { await refresh(item.cid, force: true) }
    }

    /// New words for a waiting message (a text, or a media item's caption). Sealed by the normal
    /// text path, so a 1:1 and a group get exactly the seal a send would. The rest of the message
    /// (reply, media, mentions) stays as it was; bold spans are dropped, since they belonged to the
    /// old words.
    func edit(_ item: ScheduledItem, text: String) async throws {
        let id = item.id
        let prev = editChains[id]
        let gen = (editGen[id] ?? 0) + 1
        editGen[id] = gen
        // Waits for the edit before it (done or refused), so the server gets them in order.
        let work = Task {
            await prev?.value
            try await self.performEdit(item, text: text, isLatest: { self.editGen[id] == gen })
        }
        editChains[id] = Task { _ = try? await work.value }
        defer { if editGen[id] == gen { editChains[id] = nil } }
        try await work.value
    }

    /// Waits for every edit still saving for these items.
    private func editsDone(_ ids: [String]) async {
        for id in ids { await editChains[id]?.value }
    }

    private func performEdit(_ given: ScheduledItem, text: String, isLatest: () -> Bool) async throws {
        // The newest copy here: an edit before this one may have changed it since `given` was taken.
        let item = items[given.cid]?.first(where: { $0.id == given.id }) ?? given
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty || item.type != "text" else { throw ScheduleError.nothing }
        var msg = item.msg
        var data: [String: Any] = ["id": item.id]
        if t.isEmpty {
            msg["text"] = ""
        } else {
            let cap = ScheduleCapture()
            try await ChatService.sendText(cid: item.cid, text: t, capture: cap)
            guard cap.taken else { throw ScheduleError.nothing }
            msg["text"] = cap.msg["text"] ?? ""
            if item.type == "text" { data["summary"] = cap.summary }   // a photo's line stays "📷 Photo"
        }
        msg.removeValue(forKey: "fmt")
        ScheduleCapture.trimReply(&msg)   // a copy listed back never re-sends a chain id
        data["msg"] = msg
        _ = try await fn.httpsCallable("updateScheduledMessage").call(FirestorePayload.callable(data, "updateScheduledMessage"))
        var list = items[item.cid] ?? []
        var row = item.row
        row["msg"] = msg
        if let i = list.firstIndex(where: { $0.id == item.id }), let fresh = ScheduledItem(cid: item.cid, row: row, me: me) {
            list[i] = fresh
            setItems(item.cid, list)
            editedAt[item.id] = Date()
        }
        // Only the last edit asks for the list; a newer one still saving will ask itself.
        if isLatest() { Task { await refresh(item.cid, force: true) } }
    }

    // MARK: Errors

    enum ScheduleError: LocalizedError {
        case nothing, media, photo, unreadable, fileTooBig
        /// The exported video's size in MB, over `Limits.videoMessageBytes`.
        case videoTooBig(Int)
        var errorDescription: String? {
            switch self {
            case .nothing: return "There is nothing to schedule."
            case .media: return "This video can't be sent."
            case .photo: return "This photo can't be sent."
            case .unreadable: return "This file can't be read."
            case .fileTooBig: return "File too large (max \(Limits.fileUploadBytes / (1024*1024)) MB)."
            case .videoTooBig(let mb):
                return "This video is \(mb) MB, and the most that can be sent is \(Limits.videoMessageBytes / 1_048_576) MB. Try a shorter clip."
            }
        }
    }

    /// Our words for a refused schedule (owner 2026-11-28): the reference app's limit line, the
    /// usual offline line, and the server's own reason for anything it refused on purpose.
    static func message(for error: Error) -> String {
        if let e = error as? ScheduleError { return e.errorDescription ?? "Couldn't schedule this message." }
        if let e = error as? SendNowRefused { return e.text }
        let ns = error as NSError
        if ns.domain == FunctionsErrorDomain {
            let details = ns.userInfo[FunctionsErrorDetailsKey] as? [String: Any]
            let reason = (details?["code"] as? String) ?? (details?["reason"] as? String) ?? ""
            let text = ns.localizedDescription
            if reason == "LIMIT" || text.contains("LIMIT") || text.contains("more than 100") { return limitText }
            switch FunctionsErrorCode(rawValue: ns.code) {
            case .resourceExhausted?: return limitText
            case .unavailable?, .deadlineExceeded?:
                return "No internet connection. Check your connection and try again."
            case .permissionDenied?:
                // The server says why in plain words (muted, not an admin, blocked...).
                return text.isEmpty ? "You can't send messages in this chat." : text
            case .notFound?, .unimplemented?:
                return "Scheduled messages aren't available yet. Try again later."
            case .invalidArgument?, .failedPrecondition?:
                return text.isEmpty ? "Couldn't schedule this message." : text
            default: break
            }
        }
        if ns.domain == NSURLErrorDomain || !NetworkState.shared.isOnline {
            return "No internet connection. Check your connection and try again."
        }
        return "Couldn't schedule this message. Try again."
    }

    // MARK: Disk (one small file per account)

    private func setItems(_ cid: String, _ list: [ScheduledItem]) {
        let sorted = list.sorted { a, b in
            if a.whenOnline != b.whenOnline { return !a.whenOnline }
            return a.shownAt < b.shownAt
        }
        if sorted.isEmpty { items.removeValue(forKey: cid) } else { items[cid] = sorted }
        scheduleSave()
    }

    private static var dir: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("scheduled", isDirectory: true)
    }

    private func fileURL(_ uid: String) -> URL? { Self.dir?.appendingPathComponent("\(uid).json") }

    private func loadDiskIfNeeded() {
        let uid = me
        guard !uid.isEmpty, loadedFor != uid else { return }
        loadedFor = uid
        items = [:]
        refreshedAt = [:]
        guard let url = fileURL(uid), let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: [[String: Any]]] else { return }
        var out: [String: [ScheduledItem]] = [:]
        for (cid, rows) in obj {
            let list = rows.compactMap { ScheduledItem(cid: cid, row: $0, me: uid) }
            if !list.isEmpty { out[cid] = list }
        }
        items = out
    }

    /// Called by the chat screen as it opens, so the clock icon has the saved answer at once.
    func warm() { loadDiskIfNeeded() }

    private func scheduleSave() {
        let uid = me
        guard !uid.isEmpty, let url = fileURL(uid) else { return }
        let snapshot = items.mapValues { $0.map(\.row) }
        saveTask?.cancel()
        saveTask = Task.detached(priority: .utility) {
            guard JSONSerialization.isValidJSONObject(snapshot),   // raises otherwise, past `try?`
                  let data = try? JSONSerialization.data(withJSONObject: snapshot) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    /// Sign-out (owner 2026-11-28): nothing of this account's waiting messages stays on the phone.
    func reset() {
        saveTask?.cancel()
        items = [:]
        sending = [:]
        refreshedAt = [:]
        editChains = [:]
        editGen = [:]
        editedAt = [:]
        loadedFor = nil
        if let dir = Self.dir { try? FileManager.default.removeItem(at: dir) }
    }
}
