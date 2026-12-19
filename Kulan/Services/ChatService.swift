import Foundation
import UIKit
import ImageIO       // stripping metadata from an image UIKit could not decode
import PDFKit
import FirebaseAuth
import FirebaseFirestore
import FirebaseStorage
import FirebaseFunctions
import CryptoKit     // MD5 only, to recognise our own upload after a lost reply (not for security)

/// Write-side operations (port of the RN Db writes). All E2EE goes through Crypto.
enum ChatService {
    static var db: Firestore { FirestoreHub.db }
    // Falls back to AuthService.shared.uid so this is NEVER empty when signed in (incl. the
    // Firebase-free demo, where currentUser is nil but AuthService holds "demo-me"). An empty uid
    // built dotted field paths like "unreadCount." — an INVALID Firestore path that raises an ObjC
    // NSException (which `try?` can't catch) → crash on chat open.
    static var uid: String { Auth.auth().currentUser?.uid ?? AuthService.shared.uid ?? "" }

    static func convId(_ a: String, _ b: String) -> String {
        [a, b].sorted().joined(separator: "_")
    }

    // MARK: - Username (handle) policy: letters a-z in EITHER case, 0-9, underscore.
    // Owner, 2026-10-07: "REALWARYA or Realwarya … big letters or small or both". The large
    // messengers' rule: the name SHOWS as typed, but it is ONE name whatever the case, so
    // "Realwarya" and "realwarya" can never belong to two people (uniqueness, lookups and links all
    // go through the lowercase form: `usernames/{lower}`, `handleLower`, `findByHandle`).
    static let handleAllowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_")
    /// Strip anything not allowed as the user types (no spaces, dashes, emojis…). Case is kept.
    static func sanitizeHandle(_ raw: String) -> String {
        String(raw.filter { handleAllowed.contains($0) }.prefix(Limits.usernameMaxChars))
    }
    /// What the SERVER will say no to, checked here so the app does not ask about a name that cannot
    /// work. Mirrors `invalidReason` in the backend deliberately — the server is the one that counts,
    /// this one exists so typing feels instant and we do not spend a round trip to be told the
    /// obvious. Returns nil when the shape is fine.
    static func handleShapeProblem(_ h: String) -> String? {
        if h.count < Limits.usernameMinChars { return nil }   // still typing — say nothing yet
        if h.count > Limits.usernameMaxChars { return "Usernames are at most \(Limits.usernameMaxChars) characters." }
        if h.hasPrefix("_") || h.hasSuffix("_") { return "Usernames can't start or end with _." }
        if h.contains("__") { return "Usernames can't contain two _ in a row." }
        // AT LEAST ONE LETTER, matching the server. Not the same as "not only digits": `123_456` has
        // no letter yet is not all digits, and it reads like an account or phone number.
        if !h.contains(where: \.isLetter) { return "Usernames need at least one letter." }
        return nil
    }

    /// Ask the server whether a name is free FOR ME. Never trusted for the claim — see `claimHandle`.
    static func checkHandleAvailable(_ h: String) async throws -> (available: Bool, reason: String?) {
        let res = try await Functions.functions(region: "me-central1")
            .httpsCallable("checkUsername").call(["username": h])
        let d = res.data as? [String: Any] ?? [:]
        return (d["available"] as? Bool ?? false, d["reason"] as? String)
    }

    /// Whether a rename is allowed right now, asked when the Username page opens (owner 2026-11-14:
    /// say so up front, not after Done). nil = allowed, or the server could not say; the page then
    /// works as before and Done still asks `claimUsername`, which decides.
    struct UsernameLock: Equatable {
        enum Reason: String { case hoarding, daily }
        let reason: Reason
        let until: Date?
        /// Given-up names still in their hold that may be taken back (lowercase).
        let takeBack: [String]
    }
    static func usernameChangeStatus() async -> UsernameLock? {
        guard let res = try? await Functions.functions(region: "me-central1")
            .httpsCallable("usernameChangeStatus").call() else { return nil }
        let d = res.data as? [String: Any] ?? [:]
        guard (d["canChange"] as? Bool) == false else { return nil }
        let reason = UsernameLock.Reason(rawValue: d["reason"] as? String ?? "") ?? .daily
        let until = (d["until"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        let back = (d["takeBack"] as? [String] ?? []).map { $0.lowercased() }
        return UsernameLock(reason: reason, until: until, takeBack: back)
    }

    /// TAKE it. One transaction on the server decides, so two people pressing Done on the same name
    /// at the same instant cannot both win. Throws with the server's own words on failure.
    static func claimHandle(_ h: String) async throws {
        _ = try await Functions.functions(region: "me-central1")
            .httpsCallable("claimUsername").call(["username": h])
    }

    /// The server's reason a display name is refused, or nil when it may be used. A failed or slow
    /// check (5 s) counts as passed: the server's guard still stands behind it (SettingsView `save`).
    static func displayNameRefusal(_ name: String) async -> String? {
        let check = Functions.functions(region: "me-central1").httpsCallable("checkDisplayName")
        check.timeoutInterval = 5
        guard let r = try? await check.call(["name": name]),
              let d = r.data as? [String: Any], (d["ok"] as? Bool) == false else { return nil }
        return (d["message"] as? String) ?? "That name can\u{2019}t be used."
    }

    static func isValidHandle(_ h: String) -> Bool {
        if h.lowercased() == ownerShortHandle { return true }   // @v, the admin's own name (server-enforced)
        return h.count >= Limits.usernameMinChars && h.count <= Limits.usernameMaxChars && h.allSatisfy { handleAllowed.contains($0) }
    }
    /// The admin account's one-letter username (owner, 2026-10-07). Only the account that holds or
    /// held @realwarya may claim it: the SERVER decides (`claimUsername`, OWNER_NAMES). Here it is
    /// only let through the length checks so it can be looked up, linked and typed.
    static let ownerShortHandle = "v"
    /// Me: the admin account, under either of its names.
    static var iAmOwnerAccount: Bool {
        let h = (ProfileStore.shared.me?.handle ?? "").lowercased()
        return ownerHandles.contains(h)
    }
    /// Every name the admin account has gone by (owner 2026-11-28: @v became @nan). The account's
    /// owner-only extras (demo mode, Glow demo, demo group call) follow any of them.
    static let ownerHandles: Set<String> = ["realwarya", ownerShortHandle, "nan"]

    /// Create (or touch) a 1:1 conversation. Only writes photo keys we actually have,
    /// so re-opening never wipes an existing photo (parity with the RN fix).
    @discardableResult
    static func openConversation(other: UserProfile) async throws -> String {
        let cid = convId(uid, other.id)
        let me = await ProfileStore.shared.fetch(uid)
        var photos: [String: String] = [:]
        if let p = me?.photoUrl, !p.isEmpty { photos[uid] = p }
        if let p = other.photoUrl, !p.isEmpty { photos[other.id] = p }

        // SEED unreadCount/typing ONLY ON CREATION. A merge write of a MAP field writes every key in
        // it, so doing this on every open zeroed `unreadCount.<other>` — wiping the other person's
        // badge for messages they never read — and forced their typing flag to false. Every entry
        // point calls this unconditionally (New Chat, @search, a kulan:// link, a contact tap), so
        // it fired constantly (audit). Names/photos still refresh on every open, as before.
        let ref = db.collection("conversations").document(cid)
        // "DOES NOT EXIST" AND "I COULD NOT FIND OUT" ARE DIFFERENT ANSWERS, and this line used to
        // collapse them into one. A failed read became `exists = false`, which on a fresh install
        // with no cache and no network is exactly what happens for a chat that exists perfectly well
        // on the server — and the seed below would then have stamped a running conversation as a
        // brand-new request. The rules refuse the worst of it, but the app should not be asking.
        let snapshot = try? await ref.getDocument()
        let exists = snapshot?.exists ?? false
        let answered = snapshot != nil
        // H-23: once the chat exists, my own name and photo entry is written, and the other
        // person's entry only while the chat has none (seeded as before, so the list shows a
        // name). An entry that already exists is theirs (their phone keeps it current) and is
        // never overwritten. The creating write still seeds both.
        let myName = me?.name ?? "Me"
        let otherName = other.name.isEmpty ? other.handle : other.name
        // The names and photos maps to write over a chat whose stored maps are `data` (nil = the
        // chat is new). `photos` is nil when there is nothing to write: a merge with an empty map
        // would wipe the field.
        func entries(over data: [String: Any]?) -> (names: [String: String], photos: [String: String]?) {
            guard let data else { return ([uid: myName, other.id: otherName], photos.isEmpty ? nil : photos) }
            var n: [String: String] = [uid: myName]
            let haveName = ((data["names"] as? [String: Any])?[other.id] as? String).map { !$0.isEmpty } ?? false
            if !haveName { n[other.id] = otherName }
            var ph = photos.filter { $0.key == uid }
            let havePhoto = ((data["photos"] as? [String: Any])?[other.id] as? String).map { !$0.isEmpty } ?? false
            if !havePhoto, let p = photos[other.id] { ph[other.id] = p }
            return (n, ph.isEmpty ? nil : ph)
        }
        let first = entries(over: exists ? (snapshot?.data() ?? [:]) : nil)
        var seed: [String: Any] = [
            "users": [uid, other.id],
            "names": first.names,
        ]
        if let ph = first.photos { seed["photos"] = ph }
        // ⛔ OPENING A CHAT DOES NOT MOVE IT — owner 2026-10-28: tapping an old chat far down the
        // list (no message sent) put it at the top with the time of the tap. The list sorts by
        // `updatedAt`, and this write stamped it on every open. Only the creating write stamps it
        // now (and a read that did not answer, as before: then we do not know the chat exists).
        if !exists { seed["updatedAt"] = FieldValue.serverTimestamp() }
        if !exists {
            seed["unreadCount"] = [uid: 0, other.id: 0]
            seed["typing"] = [uid: false, other.id: false]
            // A brand-new 1:1 is a REQUEST until the other person answers. Stamped once, here, on
            // the only write that can create the document — so the two fields can never be added
            // later to a conversation that was already running. See [MessageRequests].
            //
            // ONLY WHEN THE READ ACTUALLY ANSWERED. If it did not, we do not know this is new, and
            // guessing wrong turns somebody's real chat into a pending request. Creating a genuinely
            // new chat while offline is then refused by the rules, which is the safe way to be wrong.
            // owner 2026-10-21: kept on mere open, on purpose. The create rule refuses a new 1:1
            // without it, so it says "who tapped first", not "who spoke"; `MessageRequests.rawStance`
            // reads a chat with no message yet as nobody's request (either side may knock).
            if answered {
                seed["startedBy"] = uid
                seed["accepted"] = false
                // The Settings default timer, born with the chat (see `applyDefaultDisappear`). In
                // the creating write, not a follow-up: a new 1:1 is a request, and the notice a
                // follow-up would post is refused on a request (it is not plain text).
                let def = UserDefaults.standard.integer(forKey: "defaultDisappearSeconds")
                if def > 0 { seed["disappearSeconds"] = def }
            }
        }
        // ⛔ AND WHEN THE STAMP IS WHAT THE RULES REFUSED, WRITE THE REST — audit C2, 2026-09-11.
        //
        // The pre-read can answer "not there" for a conversation that very much is: a stale cache,
        // or the split second after `verifyChatPin` created it on the server. The seed then carries
        // `accepted: false`, the rules refuse to walk an accepted chat back to a request (correctly),
        // and the WHOLE write is lost — including the names and photos every chat list draws from,
        // which had nothing to do with the stamp and which nothing else on this path rewrites.
        //
        // So a refusal is retried once without the two request fields. If that also fails, the
        // throw is the caller's as before; every call site wraps this in `try?` already.
        do {
            try await ref.setData(seed, merge: true)
        } catch {
            // 2026-09-24 fix-all: the creation seeds go too. The rules now refuse lowering another
            // member's badge, and a seed written over a chat that already exists sets their
            // `unreadCount` back to 0, so on this path it would refuse the retry as well.
            guard seed["unreadCount"] != nil else { throw error }
            seed.removeValue(forKey: "startedBy")
            seed.removeValue(forKey: "accepted")
            seed.removeValue(forKey: "unreadCount")
            seed.removeValue(forKey: "typing")
            seed.removeValue(forKey: "disappearSeconds")   // the chat existed: its timer is its own
            // H-23: the chat exists after all. Read what it holds so an entry the other person
            // already has is left alone; if that read fails, write only my own entries.
            let fresh = try? await ref.getDocument(source: .server)
            let again = entries(over: fresh?.data() ?? [
                "names": [other.id: otherName], "photos": [other.id: "-"],
            ])
            seed["names"] = again.names
            if let ph = again.photos { seed["photos"] = ph } else { seed.removeValue(forKey: "photos") }
            try await ref.setData(seed, merge: true)
        }
        // 2026-09-26 block rebuild: a block is NOT copied onto the chat any more (the person blocked
        // is a member and could read it). The thread and every list ask `BlockList` directly.
        return cid
    }

    /// ⛔ THE SETTINGS DEFAULT TIMER, ON EVERY CHAT I START — owner, 2026-09-26: "disappearing
    /// messages in Settings is not working". It was applied in one place, the FIRST TEXT's own
    /// conversation seed, and only when that send found no chat. But starting a chat goes through
    /// `openConversation`, which creates the chat before anything is sent, so by the first message
    /// the chat existed and the default was never written. Now applied when a chat is CREATED
    /// (1:1 in `openConversation`, groups in `createGroup`). A group goes through `setDisappear`, so the members get the same
    /// "set disappearing message time" notice as for any timer change — never silent. A new 1:1
    /// takes it in its creating write instead (see `openConversation`): it is born a request, and
    /// a request refuses the notice.
    static func applyDefaultDisappear(_ cid: String) async {
        let def = UserDefaults.standard.integer(forKey: "defaultDisappearSeconds")
        guard def > 0 else { return }
        await setDisappear(cid, seconds: def)
    }

    /// `openConversation` for a place that holds only the other person's uid (a group member, a
    /// shared contact card). 2026-09-24 audit: those places set `pendingChatId` and nothing else,
    /// so the chat document did not exist and the first send created it without `startedBy` /
    /// `accepted`, which the create rule refuses: the first message to a group member you had
    /// never messaged failed on every retry.
    static func openConversation(uid other: String) async {
        guard let p = await ProfileStore.shared.fetch(other) else { return }
        _ = try? await openConversation(other: p)
    }

    /// Create a GROUP conversation: random doc id, N members, creator is the sole admin.
    /// Returns the new conversation id.
    @discardableResult
    /// ⛔ FAST, THE REFERENCE APP'S WAY (owner 2026-10-18, build 969: "create takes many seconds").
    /// The chat opens on the LOCAL write: Firestore applies it on this phone at once and sends it in
    /// order, so the member names are read side by side and the group is returned without waiting for
    /// the server's answer. The greeting, the timer and the photo follow in the background, in that
    /// order, behind it. `disappearSeconds`: the creator's choice (0 = off), written in the same
    /// record, so there is no second write or second notice for it.
    static func createGroup(title: String, memberIds: [String], avatarUrl: String? = nil,
                            disappearSeconds: Int = 0,
                            permissions: [String: Bool] = [:],
                            createdText: String? = nil) async throws -> String {
        // Their "Groups" privacy first (owner 2026-10-26: No One still let people add him).
        let refused = await groupAddRefusers(memberIds.filter { $0 != uid })
        var memberSet = Set(memberIds).subtracting(refused.keys); memberSet.insert(uid)
        let users = Array(memberSet)
        if !refused.isEmpty { await sayRefused(Array(refused.values)) }

        var names: [String: String] = [:]
        var photos: [String: String] = [:]
        await withTaskGroup(of: (String, UserProfile?).self) { g in
            for u in users { g.addTask { (u, await ProfileStore.shared.fetch(u)) } }
            for await (u, p) in g {
                guard let p else { continue }
                names[u] = p.name.isEmpty ? p.handle : p.name
                if let ph = p.photoUrl, !ph.isEmpty { photos[u] = ph }
            }
        }
        var unread: [String: Int] = [:]
        var typing: [String: Bool] = [:]
        for u in users { unread[u] = 0; typing[u] = false }

        let ref = db.collection("conversations").document()
        var data: [String: Any] = [
            "type": "group",
            // The same cap the rename keeps to (remote limit groupNameChars, default 100), and no
            // name made of line breaks (audit 2026-10-20).
            "title": String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Limits.groupNameChars)),
            "users": users,
            "admins": [uid],
            "createdBy": uid,
            "createdAt": FieldValue.serverTimestamp(),
            "names": names,
            "photos": photos,
            "unreadCount": unread,
            "typing": typing,
            "updatedAt": FieldValue.serverTimestamp(),
        ]
        if let avatarUrl, !avatarUrl.isEmpty { data["avatarUrl"] = avatarUrl }
        // The member switches picked on the New Group page, in the group from its first write.
        for (k, v) in permissions where k != "e2ee" { data[k] = v }
        // 2026-10-19 groups v2 (owner): a new group is not end-to-end encrypted from its first write
        // (the rules take `false` and nothing else here). Known locally at once, so the first message,
        // sent before the server has answered, goes in the clear too (groupIsPlain).
        data["e2ee"] = false
        sealMembersLock.withLock { _ = plainGroups.insert(ref.documentID) }
        // Not awaited: the write is on this phone now and the listener sees it; the server's answer
        // comes behind (a refusal is logged; the chat then simply does not stay).
        // Refused: said, not only logged (audit 2026-10-20: the chat opened and then went away).
        ref.setData(data) { err in
            guard let err else { return }
            debugLog("[createGroup] write refused: \(err.localizedDescription)")
            Task { @MainActor in ToastNotice.show("Could not create the group. Try again.") }
        }
        let cid = ref.documentID
        Task.detached(priority: .userInitiated) {
            // Greet the new group with a system event (also gives the chat list a real preview).
            try? await writeSystemMessage(cid: cid, text: createdText ?? "\(myName()) created the group")
            if disappearSeconds > 0 { await setDisappear(cid, seconds: disappearSeconds) }
        }
        return cid
    }

    // MARK: - Media upload (the one path everything encrypted goes through)

    /// Upload encrypted bytes to `path` and return the download URL.
    ///
    /// **`putFile`, not `putData`**, for three reasons that all bite hardest on a weak connection:
    /// the bytes stop sitting in RAM (a 100MB video was held as plaintext AND as a second encrypted
    /// copy at the same time), GTMSessionUploadFetcher persists FILE-backed uploads so it can
    /// restore one after the app is reopened, and the upload becomes a real task rather than a
    /// handle we throw away.
    ///
    /// **It does NOT resume from a byte offset, and cannot.** Firebase's iOS SDK sets the upload
    /// chunk size to `LLONG_MAX`, so nothing is ever chunked and there is no offset to resume from
    /// (firebase-ios-sdk issue 10137). A dropped upload starts over. What this adds is that it
    /// starts over BY ITSELF with jittered backoff instead of failing the send, and keeps going for
    /// the grace period iOS grants after the user leaves the app.
    /// `progressId` is the optimistic bubble's clientId. Pass it and the bubble shows a ring that
    /// FILLS instead of a spinner that only says "busy".
    static func uploadEncrypted(_ bytes: Data, to path: String,
                                contentType: String = "application/octet-stream",
                                progressId: String? = nil,
                                attach: BackgroundUploader.Attach? = nil,
                                trace: UploadTrace? = nil) async throws -> String {
        let ref = Storage.storage().reference().child(path)
        let meta = StorageMetadata(); meta.contentType = contentType

        let bg = await beginUploadAssertion()
        defer {
            Task { @MainActor in
                endUploadAssertion(bg)
                if let progressId { UploadProgress.shared.finish(progressId) }
            }
        }

        return try await withStagedFile(bytes) { tmp in
            // ⛔ WRITE DOWN WHAT THIS UPLOAD IS FOR, background engine or not (owner 2026-11-09).
            // The message is already out; if the app dies between "bytes landed" and the attach
            // write, the next launch finishes it from this record (`resumePendingUploads`). The
            // background engine writes its own record, so only the ordinary path does it here.
            // A kill skips the `defer`, which is exactly when the record has to stay.
            var foregroundJob: String?
            if let attach, !UploadEngine.backgroundEnabled {
                let id = UUID().uuidString
                PendingUploadStore.add(PendingUpload(id: id, uploadURL: URL(string: "about:blank")!,
                                                     bucket: ref.bucket, storagePath: path,
                                                     filePath: tmp.path, cid: attach.cid,
                                                     messageId: attach.messageId,
                                                     urlField: attach.urlField, enc: attach.enc,
                                                     startedAt: Date(), foreground: true))
                foregroundJob = id
            }
            defer { if let foregroundJob { PendingUploadStore.remove(foregroundJob) } }
            var attempt = 0
            while true {
                do {
                    // A RETRY RESTARTS FROM ZERO, and the ring has to say so. Firebase's iOS SDK sets
                    // the chunk size to LLONG_MAX, so nothing is ever chunked and a dropped upload
                    // starts over — a ring left at 80% while the bytes go again would be a lie.
                    if let progressId, attempt > 0 { await UploadProgress.shared.reset(progressId) }
                    trace?.set { $0.attempts = attempt + 1 }
                    // THE SWITCH, AND IT SHIPS OFF. `BackgroundUploader` hands the file to iOS, so
                    // the transfer survives leaving the app and a broken connection resumes from
                    // where it stopped instead of from zero — the two things this loop cannot fix by
                    // trying harder. It is new code on the path every photo, video, voice note and
                    // document takes, and it could not be compiled or run where it was written, so
                    // it is opt-in until a real phone has proved it. Settings → Storage and Data.
                    // Chat media to Cloudflare R2 while config/features.r2Media is on (R2Media).
                    // TODO: no background resume on this path yet; a killed upload is finished on
                    // Storage by the pending-upload record, which still works.
                    if R2Media.takes(path: path) {
                        let url = try await R2Media.upload(bytes, path: path, contentType: contentType,
                                                           progressId: progressId)
                        trace?.set { $0.url = Date() }
                        return url
                    }
                    if UploadEngine.backgroundEnabled {
                        let url = try await BackgroundUploader.shared.upload(file: tmp, to: path,
                                                                             contentType: contentType,
                                                                             progressId: progressId,
                                                                             attach: attach)
                        trace?.set { $0.url = Date() }
                        return url
                    }
                    let token = try await putFileReportingProgress(ref, from: tmp, metadata: meta,
                                                                   progressId: progressId, trace: trace)
                    // ⛔ NO SECOND ROUND TRIP FOR THE ADDRESS (owner, 2026-10-17). The put's own reply
                    // already carries the download token, so the URL is built here exactly the way
                    // `BackgroundUploader` builds it. `downloadURL()` is only the fallback for a reply
                    // that came back without a token.
                    let url: String
                    if let token, !token.isEmpty {
                        url = BackgroundUploader.tokenURL(bucket: ref.bucket, path: ref.fullPath,
                                                          token: token)
                    } else {
                        url = try await ref.downloadURL().absoluteString
                    }
                    trace?.set { $0.url = Date() }
                    return url
                } catch {
                    // ⛔ OUR OWN EARLIER ATTEMPT MAY HAVE LANDED. A put that reached the server but
                    // lost its reply leaves the object in place, and the create-only rule then
                    // refuses the retry as if a stranger owned the path: a red bubble for a clip
                    // that was delivered, and an orphan object nobody points at. On a refusal, ask
                    // what is there; if it is byte-for-byte ours (same MD5), that is our upload.
                    if !isRetryableUpload(error), !Task.isCancelled,
                       let url = await alreadyUploaded(ref, bytes: bytes) {
                        return url
                    }
                    attempt += 1
                    // ⛔ SIX, NOT FOUR, AND A MINUTE OF PATIENCE (owner, 2026-08-25: "every corner,
                    // even bad network"). Four tries over about half a minute is tuned for a
                    // connection that hiccups. On a phone that loses signal for a minute at a time it
                    // simply runs out of attempts and hands back a red bubble, and the person is then
                    // waiting on a finger. Six tries reach roughly two minutes, which covers a lift,
                    // a tunnel or a cell handover — and `autoRetryFailedMedia` picks up whatever is
                    // still failing after that, the moment the signal is genuinely back.
                    // A send cancelled by hand does not try again, registered task or not.
                    guard attempt < 6, !Task.isCancelled, !SendCancel.isCancelled(progressId),
                          isRetryableUpload(error, attempt: attempt) else {
                        if !Task.isCancelled { Telemetry.event(.error, component: "media", code: "upload_" + Telemetry.code(error), detail: ["attempt": String(attempt)]) }   // owner 2026-10-21
                        throw error
                    }
                    await Backoff.sleep(attempt: attempt, base: 2, cap: 60)
                }
            }
        }
    }

    /// Timestamps for the hidden PHOTO# diagnostic line (owner, 2026-10-17): where a slow photo
    /// send spends its time. Times only, never content or keys.
    final class UploadTrace: @unchecked Sendable {
        struct Marks { var bytes100: Date?; var putOK: Date?; var url: Date?; var attempts = 0 }
        private let lock = NSLock()
        private var marks = Marks()
        func set(_ change: (inout Marks) -> Void) { lock.lock(); change(&marks); lock.unlock() }
        var snapshot: Marks { lock.lock(); defer { lock.unlock() }; return marks }
    }

    /// `putFileAsync` is the reason the bubble could only ever show a spinner: the async wrapper
    /// throws the task away, and the task is the only thing that reports bytes. The observable form
    /// gives the same result and hands back progress on the way.
    private static func putFileReportingProgress(_ ref: StorageReference, from tmp: URL,
                                                 metadata: StorageMetadata,
                                                 progressId: String?,
                                                 trace: UploadTrace? = nil) async throws -> String? {
        let task = ref.putFile(from: tmp, metadata: metadata)
        // ⛔ A STALLED TRANSFER IS RESTARTED, NOT WAITED OUT — owner, 2026-10-10 ("the image upload
        // never ends", ring frozen part-way; the reference app restarts a stuck part in seconds). The SDK
        // retries a stalled transfer silently for `maxUploadRetryTime` (120 s) per attempt, and the
        // caller's loop then started again up to six times: many minutes of a frozen ring. Now no new
        // bytes for `stallLimit` ends this attempt with a timeout (retryable), the task is cancelled,
        // and the caller's loop starts a fresh transfer about two seconds later.
        final class Box: @unchecked Sendable {
            let lock = NSLock(); var done = false; var lastBytes: Int64 = -1; var lastMove = Date()
            var allSent = false
        }
        let box = Box()
        let stallLimit: TimeInterval = 20
        // ⛔ ALL BYTES SENT IS NOT A STALL (owner, 2026-10-17). Once 100% has gone, no new bytes is
        // the normal wait for the server to finish and reply; cutting it at 20 s threw away a
        // finished upload and sent the whole photo again. That phase gets its own, longer limit.
        let finishingLimit: TimeInterval = 60
        // Exactly one resume: success, failure and the stall check race, and only the first one
        // counts (`box.done`). Observers are torn down so a retry's task cannot report into it.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String?, Error>) in
                let finish: (Result<String?, Error>) -> Void = { result in
                    box.lock.lock()
                    if box.done { box.lock.unlock(); return }
                    box.done = true
                    box.lock.unlock()
                    task.removeAllObservers()
                    cont.resume(with: result)
                }
                task.observe(.progress) { snap in
                    guard let p = snap.progress else { return }
                    box.lock.lock()
                    if p.completedUnitCount != box.lastBytes { box.lastBytes = p.completedUnitCount; box.lastMove = Date() }
                    let firstFull = !box.allSent && p.totalUnitCount > 0 && p.completedUnitCount >= p.totalUnitCount
                    if firstFull { box.allSent = true }
                    box.lock.unlock()
                    if firstFull { trace?.set { $0.bytes100 = Date() } }
                    guard let progressId, p.totalUnitCount > 0 else { return }
                    let fraction = Double(p.completedUnitCount) / Double(p.totalUnitCount)
                    Task { @MainActor in UploadProgress.shared.report(progressId, fraction) }
                }
                task.observe(.success) { snap in
                    trace?.set { $0.putOK = Date() }
                    // The download token from the put's own reply (first of a comma list), so the
                    // caller can skip `downloadURL()`. nil when the reply has none.
                    let tokens = snap.metadata?.dictionaryRepresentation()["downloadTokens"] as? String
                    finish(.success(tokens?.split(separator: ",").first.map(String.init)))
                }
                task.observe(.failure) { snap in
                    finish(.failure(snap.error ?? NSError(domain: StorageErrorDomain, code: -1)))
                }
                Task.detached {
                    while true {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        box.lock.lock()
                        let done = box.done, idle = Date().timeIntervalSince(box.lastMove)
                        let limit = box.allSent ? finishingLimit : stallLimit
                        box.lock.unlock()
                        if done { return }
                        if idle >= limit {
                            debugLog("[Upload] no progress for \(Int(idle)) s, restarting the transfer")
                            finish(.failure(URLError(.timedOut)))   // retryable: a fresh attempt follows
                            task.cancel()
                            return
                        }
                    }
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// Runs `body` with `bytes` staged to a protected temp file, and removes that file afterwards on
    /// EVERY exit path: success, throw, or cancellation. A leaked temp file is a sealed copy of a
    /// private message left sitting in tmp.
    ///
    /// Split out from the Storage call on purpose. The cleanup guarantee is the part worth testing,
    /// and inline it could only be tested by actually uploading something.
    static func withStagedFile<T>(_ bytes: Data, _ body: (URL) async throws -> T) async throws -> T {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-\(UUID().uuidString).enc")
        try bytes.write(to: tmp, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        defer { try? FileManager.default.removeItem(at: tmp) }
        return try await body(tmp)
    }

    /// ⛔ FINISH WHAT A DEAD PROCESS STARTED. Called once at launch.
    ///
    /// `BackgroundUploader` keeps the transfer alive when the app is merely backgrounded; this is
    /// for when the app was KILLED. Each job carries the private upload address, the staged
    /// ciphertext, and which field on which message the finished URL belongs in. Ask what landed,
    /// send the rest, attach it.
    ///
    /// Silent by design: a job that cannot be finished is LEFT for the next launch rather than
    /// deleted, unless its staged file is gone, in which case there is nothing left to send and the
    /// message takes the ordinary failed-and-retry path it would have taken anyway.
    static func resumePendingUploads() async {
        // A cancelled send's upload is not finished (owner 2026-11-22), and its message comes down.
        for job in PendingUploadStore.all() where SendCancel.isCancelledMessage(job.messageId) {
            PendingUploadStore.remove(job.id)
            try? FileManager.default.removeItem(atPath: job.filePath)
        }
        Task { await takeDownCancelledSends() }
        for job in PendingUploadStore.all() {
            guard FileManager.default.fileExists(atPath: job.filePath) else {
                PendingUploadStore.remove(job.id)
                continue
            }
            do {
                let url: String
                if job.foreground == true {
                    // The ordinary upload's record: no resumable address. If our bytes already
                    // landed (the case that stranded Roodo's video), just take their URL;
                    // otherwise send the staged file again.
                    let bytes = try Data(contentsOf: URL(fileURLWithPath: job.filePath))
                    let ref = Storage.storage().reference().child(job.storagePath)
                    if let landed = await alreadyUploaded(ref, bytes: bytes) {
                        url = landed
                    } else {
                        url = try await uploadEncrypted(bytes, to: job.storagePath)
                    }
                } else {
                    url = try await BackgroundUploader.shared.finish(job)
                }
                var fields: [String: Any] = [job.urlField: url]
                if let enc = job.enc { fields["enc"] = enc.asDict }
                let msgRef = db.collection("conversations").document(job.cid)
                    .collection("messages").document(job.messageId)
                try await attachMedia(fields, to: msgRef)
                PendingUploadStore.remove(job.id)
                try? FileManager.default.removeItem(atPath: job.filePath)
            } catch {
                // 2026-09-24 audit: a job whose message was deleted meanwhile was kept "for the next
                // launch", so it uploaded again and failed again on EVERY launch, forever. The attach
                // write fails as not-found (5) or, through the rules reading a missing doc, as
                // permission-denied (7); either way ask the server whether the message is still
                // there, and drop the job only on a definite "no". Offline stays queued as before.
                let ns = error as NSError
                if ns.domain == FirestoreErrorDomain, ns.code == 5 || ns.code == 7,
                   let snap = try? await db.collection("conversations").document(job.cid)
                       .collection("messages").document(job.messageId).getDocument(source: .server),
                   !snap.exists {
                    PendingUploadStore.remove(job.id)
                    try? FileManager.default.removeItem(atPath: job.filePath)
                    continue
                }
                debugLog("resumePendingUploads: \(job.storagePath) not finished yet:", error)
            }
        }
    }

    /// A refusal is not a network problem. Retrying an unauthorized or over-quota upload only burns
    /// the user's data and delays the error they actually need to see, so those fail immediately.
    /// Anything we cannot identify is treated as transport and retried.
    ///
    /// `attempt` is how many tries have failed so far (1 after the first).
    private static func isRetryableUpload(_ error: Error, attempt: Int = 1) -> Bool {
        // The background engine talks to the REST endpoint and reports a rules refusal as a plain
        // HTTP status, which fell through to "transport" below: the same create-only denial the SDK
        // path fails on at once spent all six attempts and about two minutes here.
        if case BackgroundUploadError.badStatus(let code)? = error as? BackgroundUploadError {
            return !(code == 401 || code == 403)
        }
        // 2026-11-26 (audit A48): the R2 path's own errors. Everything outside Storage's domain used
        // to count as transport, so a refusal (removed from the group, a file over the size limit,
        // someone else's file at the path) spun the ring through all six tries, over a minute.
        if let r2 = error as? R2Media.Failure {
            switch r2 {
            case .badReply: return false   // the server answered, with nothing usable
            case .http(let code):
                // 409 = another file at the path. 403 once: every try signs a fresh link, which
                // cures a link that ran out on a slow connection; a second 403 is a refusal.
                if code == 403 { return attempt <= 1 }
                return code == 0 || code == 408 || code == 429 || code >= 500
            }
        }
        let ns = error as NSError
        if ns.domain == FunctionsErrorDomain {   // mediaSign
            switch FunctionsErrorCode(rawValue: ns.code) {
            // resourceExhausted = the server's hourly/daily upload budget is spent (review
            // 2026-11-26): retrying inside a minute cannot help, so it fails at once.
            case .permissionDenied, .unauthenticated, .invalidArgument, .failedPrecondition,
                 .alreadyExists, .notFound, .cancelled, .resourceExhausted: return false
            default: return true   // unavailable, deadlineExceeded, internal, unknown
            }
        }
        guard ns.domain == StorageErrorDomain else { return true }
        switch StorageErrorCode(rawValue: ns.code) {
        case .unauthorized, .unauthenticated, .quotaExceeded, .cancelled, .objectNotFound: return false
        default: return true
        }
    }

    /// The download address of the object at `ref` IF it is exactly `bytes` (Storage's MD5 of the
    /// stored object against ours), else nil. Every chat object is fresh ciphertext under a new
    /// message id, so a match means our own earlier attempt, never somebody else's file.
    private static func alreadyUploaded(_ ref: StorageReference, bytes: Data) async -> String? {
        guard let meta = try? await ref.getMetadata(), let stored = meta.md5Hash else { return nil }
        let ours = Data(Insecure.MD5.hash(data: bytes)).base64EncodedString()
        guard stored == ours else { return nil }
        return try? await ref.downloadURL().absoluteString
    }

    /// Holds the app awake for the short grace period iOS grants after the user leaves, so
    /// backgrounding mid-send does not kill the upload outright.
    @MainActor private static func beginUploadAssertion() -> UIBackgroundTaskIdentifier {
        var id: UIBackgroundTaskIdentifier = .invalid
        id = UIApplication.shared.beginBackgroundTask(withName: "fariin-media-upload") {
            // iOS is about to reclaim it; ending it ourselves avoids the watchdog kill.
            if id != .invalid { UIApplication.shared.endBackgroundTask(id); id = .invalid }
        }
        return id
    }

    @MainActor private static func endUploadAssertion(_ id: UIBackgroundTaskIdentifier) {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
    }

    /// Upload a group avatar (plain image, like profile photos). Stored under the existing
    /// `profiles/` Storage path (so no rule change) keyed by cid, then set as the conv avatarUrl.
    /// Admin-gated by the conversation update rule (avatarUrl isn't a non-admin field).
    @discardableResult
    static func uploadGroupAvatar(cid: String, data rawData: Data) async throws -> String {
        let data = ProfileStore.squareJPEG(rawData)
        let ref = Storage.storage().reference().child("profiles/group_\(cid).jpg")
        let meta = StorageMetadata(); meta.contentType = "image/jpeg"
        _ = try await ref.putDataAsync(data, metadata: meta)
        // ⛔ A NEW LINK FOR EVERY NEW PHOTO (owner 2026-11-28: "when I change the channel's picture it is
        // not real time"). The file is overwritten in place and Storage keeps the same download
        // token, so the link never changed: every phone, this one included, kept drawing the picture
        // it had cached for that link. A version on the end of the link (Storage ignores it) makes
        // each photo its own address, so everyone fetches the new one at once.
        let base = try await ref.downloadURL().absoluteString
        let url = base + (base.contains("?") ? "&" : "?") + "v=\(Int(Date().timeIntervalSince1970 * 1000))"
        // In the image cache before the group says its new address, so every avatar shows it at once
        // instead of downloading the photo this phone just sent (owner 2026-10-29).
        if let ui = UIImage(data: data) { DiskImageCache.shared.store(ui, data: data, for: url, owned: true) }
        // No `updatedAt` (audit H4 follow-up): see setGroupPermission.
        try await db.collection("conversations").document(cid).updateData([
            "avatarUrl": url,
        ])
        return url
    }

    /// Remove the group's photo (owner 2026-10-20): the field goes and so does the file.
    static func removeGroupAvatar(cid: String) async throws {
        try await db.collection("conversations").document(cid).updateData([
            "avatarUrl": FieldValue.delete(),
            "updatedAt": FieldValue.serverTimestamp(),
        ])
        try? await Storage.storage().reference().child("profiles/group_\(cid).jpg").delete()
        try? await writeSystemMessage(cid: cid, text: "\(myName()) removed the group photo")
    }

    /// GROUP WALLPAPER — owner 2026-10-18: "only the owner or an admin can change it; when an admin
    /// changes it, everyone sees that wallpaper when they enter the group". The picture goes up as
    /// `profiles/group_<cid>-wp<millis>.jpg` (storage.rules `groupWallpaperEditor`, the same people
    /// the group photo allows). A NEW name per wallpaper, so the download link changes with it and
    /// every phone knows to fetch the new one (an overwrite keeps the old link and token).
    /// The JPEG is already downscaled by the caller (`WallpaperStore.sharedUploadJPEG`).
    static func uploadGroupWallpaper(cid: String, jpeg: Data) async throws -> String {
        let stamp = Int64(Date().timeIntervalSince1970 * 1000)
        let ref = Storage.storage().reference().child("profiles/group_\(cid)-wp\(stamp).jpg")
        let meta = StorageMetadata(); meta.contentType = "image/jpeg"
        _ = try await ref.putDataAsync(jpeg, metadata: meta)
        // Without the SDK's ":443" (owner 2026-10-27, "Unknown wallpaper."): the rules and the
        // server check the plain host, and the link opens the same either way.
        return try await ref.downloadURL().absoluteString
            .replacingOccurrences(of: "firebasestorage.googleapis.com:443/", with: "firebasestorage.googleapis.com/")
    }

    /// Write the group's shared wallpaper (`ChatWallpaper.stored`, or "u:<download link>" for a
    /// photo) plus one notice line, the way `renameGroup` does it. The rules let only the people
    /// who may change group info write it (firestore.rules `nonOwnerAdminWriteOK`, and the
    /// members-can-edit-info branch). The previous photo file is removed best-effort.
    static func setGroupWallpaper(cid: String, stored: String, previous: String?) async throws {
        // ⛔ THROUGH THE SERVER (owner 2026-10-27: "I still can't set my group's wallpaper from
        // photos"). The direct write was refused on a real group (FIRFirestoreErrorDomain 7) though the
        // rules allow it: the group update rule reads several documents and Firestore stops a check at
        // 10, which the rules test tool does not enforce. functions-groups setGroupWallpaper makes the
        // same checks (lib/groupwallpaper.js) and writes it.
        _ = try await Functions.functions(region: "me-central1")
            .httpsCallable("setGroupWallpaper").call(["cid": cid, "wallpaper": stored])
        let text = stored == "none" ? "\(myName()) removed the group wallpaper"
                                    : "\(myName()) changed the group wallpaper"
        // A channel writes no line (owner 2026-11-07: followers saw it in the chat list). The
        // channel itself hid it already; Recent Actions keeps its own record.
        if !Conversation.Right.isChannel(cid) {
            try? await writeSystemMessage(cid: cid, text: text)
        }
        if let previous, previous.hasPrefix("u:"), previous != stored,
           let old = Storage.storage().safeReference(forURL: String(previous.dropFirst(2))) {
            try? await old.delete()
        }
    }

    // MARK: - Who may add whom to a group

    /// ⛔ THE "GROUPS" PRIVACY ROW, ENFORCED WHEN ADDING (owner 2026-10-26: "even if I make it No
    /// One, users can still add me"). It was saved and never read. Their `privacy.groups` from
    /// their users document: Everyone lets anyone add them, My Chats only people they have an
    /// accepted one-to-one chat with (the same test as every other My Chats, a shared group does not
    /// count), No One nobody; they join by a link instead. Returns uid -> name for each refusal.
    /// A read that fails lets the add go, as the call-privacy check does.
    static func groupAddRefusers(_ ids: [String]) async -> [String: String] {
        var out: [String: String] = [:]
        await withTaskGroup(of: (String, String)?.self) { g in
            for u in ids where !u.isEmpty && u != ChatService.uid {
                g.addTask {
                    guard let snap = try? await ChatService.db.collection("users").document(u).getDocument(),
                          let d = snap.data() else { return nil }
                    let privacy = (d["privacy"] as? [String: String]) ?? [:]
                    let contact = await MainActor.run { PrivacyPrefs.isContact(u) }
                    guard !PrivacyPrefs.allows(privacy, "groups", contactOfMine: contact) else { return nil }
                    let name = (d["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (d["handle"] as? String) ?? "This person"
                    return (u, name)
                }
            }
            for await r in g { if let (u, n) = r { out[u] = n } }
        }
        return out
    }

    static func refusedSentence(_ names: [String]) -> String {
        let who = names.count <= 2 ? names.joined(separator: " and ") : "\(names[0]) and \(names.count - 1) others"
        return "\(who) can't be added because of their privacy settings. You can send them the group link instead."
    }

    private static func sayRefused(_ names: [String]) async {
        let text = refusedSentence(names)
        await MainActor.run { ToastNotice.show(text) }
    }

    // MARK: - Group management (each writes a system event message + updates the conv)

    /// Add members + a "X added Y" system message. New members can't read prior history
    /// (their per-message wraps don't exist) — honest and expected, like sender keys.
    /// Returns the display names of added members who have NO published key yet (they won't see
    /// messages until they open Fariin) so the UI can warn the adder honestly.
    @discardableResult
    static func addGroupMembers(cid: String, add: [String]) async throws -> [String] {
        let asked = add.filter { !$0.isEmpty }
        guard !asked.isEmpty else { return [] }
        // Their "Groups" privacy (owner 2026-10-26: No One still let people add him). Nobody
        // allowed: the add stops with the sentence; some allowed: they go in and the rest is said.
        let refused = await groupAddRefusers(asked)
        let newOnes = asked.filter { refused[$0] == nil }
        if newOnes.isEmpty {
            throw NSError(domain: "ChatService", code: 31,
                          userInfo: [NSLocalizedDescriptionKey: refusedSentence(Array(refused.values))])
        }
        if !refused.isEmpty { await sayRefused(Array(refused.values)) }
        forgetSealMembers(cid)   // 2026-09-24 fix-all #111: the next seal re-reads the member list
        let convRef = db.collection("conversations").document(cid)
        // The member cap on growth: config/limits.group_members_max (admin panel), fallback 30. The
        // rules hold the same number on every add; this check only gives a clear message first.
        // Owner 2026-10-29: a channel's users[] is its admins, not a member list, so the group cap
        // and its "members" sentence never apply to a channel.
        let maxMembers = AppLimits.shared.groupMembersMax
        let known = ConversationsRepository.shared.conversations.first(where: { $0.id == cid })
        var isChannel = known?.isChannel ?? false
        var currentCount = known?.users.count ?? 0
        if currentCount == 0 {
            let data = (try? await convRef.getDocument())?.data()
            currentCount = (data?["users"] as? [String])?.count ?? 0
            isChannel = isChannel || (data?["channel"] as? Bool ?? false)
        }
        if !isChannel && currentCount + newOnes.count > maxMembers {
            throw NSError(domain: "ChatService", code: 30,
                          userInfo: [NSLocalizedDescriptionKey: "A group can have at most \(maxMembers) members."])
        }
        var update: [String: Any] = [
            "users": FieldValue.arrayUnion(newOnes),
            "updatedAt": FieldValue.serverTimestamp(),
        ]
        // Re-adding a removed member lifts their ban — but ONLY when an ADMIN adds. A non-admin member
        // (membersCanAdd) writes through a field-whitelisted rule branch that forbids `bannedUids`, so
        // touching it would reject the whole add. Admins write through the any-field admin branch.
        // 2026-09-24 audit: the rules now hold an admin to their rights, and an admin without Add
        // members adds through the membersCanAdd branch, so the test is the right, not the badge.
        let iAmGroupAdmin = known?.adminCan(uid, .inviteUsers) ?? false
        // Lifting a ban takes the remove right, not the add right (2026-11-01): otherwise one admin
        // undoes another's removal. The server closed the same door on join requests on 2026-10-25.
        // Only when someone here really is banned: an arrayRemove on a group with no list writes an
        // empty one, and the members-can-add rule refuses any change to that field.
        let lifted = newOnes.filter { known?.bannedUids.contains($0) == true }
        if lifted.isEmpty {
        } else if known?.adminCan(uid, .banUsers) == true {
            update["bannedUids"] = FieldValue.arrayRemove(lifted)
        } else {
            throw NSError(domain: "ChatService", code: 31, userInfo: [NSLocalizedDescriptionKey:
                "An admin removed this person. Only an admin who can remove members can add them back."])
        }
        var addedNames: [String] = []
        var keyless: [String] = []
        for u in newOnes {
            if let p = await ProfileStore.shared.fetch(u) {
                let nm = p.name.isEmpty ? p.handle : p.name
                update["names.\(u)"] = nm
                addedNames.append(nm)
                if let ph = p.photoUrl, !ph.isEmpty { update["photos.\(u)"] = ph }
                // 2026-09-25 photo audit: the large photo too, so a new member's profile opens with
                // their poster instead of waiting for their next photo change. ADMIN ONLY: the
                // members-can-add rule does not list `posters`, and one refused field would refuse
                // the whole add. Everyone else's gap is closed by the member's own phone
                // (`ProfileStore.healMyMirrors`), which the own-entry rule allows.
                if iAmGroupAdmin, let pu = p.posterUrl, !pu.isEmpty { update["posters.\(u)"] = pu }
                if (p.publicKeyB64 ?? "").isEmpty { keyless.append(nm) }   // hasn't opened Fariin
            } else {
                addedNames.append("New member")   // fallback so the event isn't blank
                keyless.append("New member")
            }
            update["unreadCount.\(u)"] = 0
        }
        // 2026-09-24 fix-all: ONE BATCH, the fix `removeGroupMember` and `leaveGroup` already got. The
        // add and its "X added Y" notice were two awaited writes, so a kill or a dropped signal between
        // them left new members in the group with no notice ever shown. The notice's preview rides on
        // the same update (the membersCanAdd rule branch admits `lastMessage`/`lastSender` = me); the
        // message rule reads the conversation as it was before the batch, where I am already a member.
        // A member the message rule would refuse (announcement mode, or muted) still adds, without the
        // notice, exactly as before, instead of the refused notice taking the whole add down with it.
        let conv = ConversationsRepository.shared.conversations.first(where: { $0.id == cid })
        let canNotice = conv?.canSend(uid, now: Date().timeIntervalSince1970 * 1000) ?? true
        let batch = db.batch()
        if canNotice, !addedNames.isEmpty {
            // owner 2026-10-25 ("make the text short"): two names, then how many more.
            let who = addedNames.count <= 3
                ? addedNames.joined(separator: ", ")
                : "\(addedNames.prefix(2).joined(separator: ", ")) and \(addedNames.count - 2) others"
            let text = "\(myName()) added \(who)"
            batch.setData(["text": text, "authorId": uid, "type": "system",
                           "createdAt": FieldValue.serverTimestamp()],
                          forDocument: convRef.collection("messages").document())
            update["lastMessage"] = text
            update["lastSender"] = uid
        }
        batch.updateData(update, forDocument: convRef)
        try await batch.commit()
        // Again once the add has landed: a send between the top of this function and the commit
        // would have cached the old list for its ten seconds, leaving the new members without wraps.
        forgetSealMembers(cid)
        return keyless
    }

    /// Remove a member (admin) + system message.
    ///
    /// ONE BATCH (2026-09-24 audit), the same fix `leaveGroup` got. It was two awaited writes, the
    /// "X removed Y" notice first, so a kill or a dropped signal between them left the notice in
    /// the chat while Y was still a member and not banned. The removal goes through the admin
    /// branch of the conversation rule (any field), so the notice's preview fields ride on the same
    /// update; the message rule reads the conversation as it was before the batch.
    static func removeGroupMember(cid: String, uid removed: String, name: String) async throws {
        forgetSealMembers(cid)   // 2026-09-24 fix-all #111: the next seal re-reads the member list
        let convRef = db.collection("conversations").document(cid)
        let text = "\(myName()) removed \(name)"
        // 2026-10-19: no notice when the message rule would refuse mine (admins-only sending and
        // I'm not one, muted, or the group suspended), the same `canNotice` addGroupMembers uses, so
        // a refused notice cannot take the removal down with it. The removed member's badge key goes
        // only with the notice: the rules let a group write touch another member's `unreadCount`
        // key only inside a send by me (`lastSender` = me).
        // The group's own doc when the list has no copy (audit 2026-10-20: a group below the
        // list's window read as "may notice", and in a suspended group the refused notice took
        // the whole removal down). No answer at all: no notice, so the removal still goes through.
        var conv = ConversationsRepository.shared.conversations.first(where: { $0.id == cid })
        if conv == nil, let snap = try? await convRef.getDocument(), let data = snap.data() {
            conv = Conversation(id: cid, data: data)
        }
        let canNotice = conv.map {
            $0.canSend(uid, now: Date().timeIntervalSince1970 * 1000) && !$0.groupMod.blocksSending()
        } ?? false
        var update: [String: Any] = [
            "users": FieldValue.arrayRemove([removed]),
            "admins": FieldValue.arrayRemove([removed]),
            // Ban the removed user so they can't rejoin via an invite link (a "kick" must stick). Re-adding
            // them (Add Members) or approving a join request lifts the ban. Clear their admin/restriction state.
            "bannedUids": FieldValue.arrayUnion([removed]),
            "adminRights.\(removed)": FieldValue.delete(),
            "adminBy.\(removed)": FieldValue.delete(),   // owner 2026-10-18
            "restrictedFlags.\(removed)": FieldValue.delete(),
            "restrictedUntil.\(removed)": FieldValue.delete(),
            "updatedAt": FieldValue.serverTimestamp(),
        ]
        let batch = db.batch()
        if canNotice {
            batch.setData(["text": text, "authorId": uid, "type": "system",
                           "createdAt": FieldValue.serverTimestamp()],
                          forDocument: convRef.collection("messages").document())
            update["lastMessage"] = text
            update["lastSender"] = uid
            update["unreadCount.\(removed)"] = FieldValue.delete()
        }
        batch.updateData(update, forDocument: convRef)
        try await batch.commit()
    }

    /// Leave a group (remove self). Writes the system message FIRST (while still a member,
    /// so the message-create rule passes), then removes self.
    ///
    /// ONE BATCH (2026-09-24 audit). It was three awaited writes, so a kill or a dropped signal
    /// between them left "X left" in the chat while X was still a member. The message rule reads
    /// the conversation with `get()`, which sees the state BEFORE the batch, so I still count as a
    /// member for the two notices; the self-leave update branch limits no other keys.
    ///
    /// A TRANSACTION, NOT A BATCH (2026-09-24 audit). "Am I the last admin?" was answered from the
    /// local cache, so two admins leaving at the same moment each saw the other still listed, both
    /// skipped the heir, and the group was left with no admin. The answer now comes from the server
    /// read inside the transaction, and a concurrent leave makes it retry against the new state.
    /// The rules refuse an admin-emptying leave as well. Cost: leaving needs a connection.
    static func leaveGroup(cid: String) async throws {
        let convRef = db.collection("conversations").document(cid)
        let me = uid
        await MainActor.run { LiveLocationSharer.shared.endBeforeLeaving(cid: cid) }   // H-83: while I may still write it
        let left = "\(myName()) left"
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            db.runTransaction({ txn, errPtr -> Any? in
                let snap: DocumentSnapshot
                do { snap = try txn.getDocument(convRef) } catch {
                    errPtr?.pointee = error as NSError
                    return nil
                }
                let data = snap.data() ?? [:]
                let users = data["users"] as? [String] ?? []
                let admins = data["admins"] as? [String] ?? []
                let names = data["names"] as? [String: String] ?? [:]
                // 2026-10-19: the notices only when the message rule would take mine (read from the
                // server copy just fetched): a member of an admins-only group, a muted member, or a
                // suspended group leaves without them instead of the refused notice refusing the leave.
                let fresh = Conversation(id: cid, data: data)
                let canNotice = fresh.canSend(me, now: Date().timeIntervalSince1970 * 1000)
                    && !fresh.groupMod.blocksSending()
                func notice(_ text: String) {
                    guard canNotice else { return }
                    txn.setData(["text": text, "authorId": me, "type": "system",
                                 "createdAt": FieldValue.serverTimestamp()],
                                forDocument: convRef.collection("messages").document())
                }
                var convUpdate: [String: Any] = [
                    "users": FieldValue.arrayRemove([me]),
                    "admins": FieldValue.arrayRemove([me]),
                    "updatedAt": FieldValue.serverTimestamp(),
                ]
                // If I'm the LAST admin, promote a remaining member in the same write so the group
                // never ends up with no one who can manage it.
                let owner = data["createdBy"] as? String ?? ""
                let ownerHeir: String? = (!owner.isEmpty && owner == me)
                    ? (admins.first(where: { $0 != me && users.contains($0) }) ?? users.first(where: { $0 != me }))
                    : nil
                if admins.filter({ $0 != me }).isEmpty,
                   let heir = users.first(where: { $0 != me }) {
                    convUpdate["admins"] = [heir]   // one field cannot take arrayUnion and arrayRemove at once
                    // Tell everyone who inherited admin (otherwise the heir never learns). 2026-10-19:
                    // not when the same person is also named the owner below; that line says it all.
                    if ownerHeir != heir { notice("\(names[heir] ?? "A member") is now an admin") }
                }
                // 2026-09-24 decision D23: the OWNER leaving hands ownership on in this same write:
                // to the longest-serving admin (`admins` keeps promotion order, arrayUnion appends),
                // else the longest-serving member (`users` keeps join order), who was made admin just
                // above. Before this `createdBy` kept naming the leaver, and the rules' keep-the-owner
                // check then refused every other admin's write. The rules allow exactly this hand-off.
                if let heir = ownerHeir {
                    convUpdate["createdBy"] = heir
                    // The rules want the new owner in `admins` after the write.
                    if !admins.contains(heir) { convUpdate["admins"] = admins.filter { $0 != me } + [heir] }
                    // The owner holds every right; drop a limited-admin entry so no screen shows one.
                    convUpdate["adminRights.\(heir)"] = FieldValue.delete()
                    convUpdate["adminBy.\(heir)"] = FieldValue.delete()   // owner 2026-10-18
                    notice("\(names[heir] ?? "A member") is now the owner")
                }
                notice(left)
                if canNotice {
                    convUpdate["lastMessage"] = left
                    convUpdate["lastSender"] = me
                }
                txn.updateData(FirestorePayload.update(convUpdate, "leave"), forDocument: convRef)
                return nil
            }, completion: { _, error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
        // Out: the link card and search forget I was in it, so they offer Join again (owner 2026-10-25).
        await MainActor.run {
            GroupDirectory.noteLeft(cid: cid)
            GroupLinkDoor.noteLeft(cid: cid)
            NotificationCleaner.clear(cid: cid)   // its banners go with it (bug hunt K-31)
        }
    }

    /// Announcement mode (admin): when true, only admins may send. Enforced in the message
    /// CREATE rule (real, not just UI) + a system message so members know.
    static func setOnlyAdminsSend(cid: String, _ value: Bool) async throws {
        try await db.collection("conversations").document(cid).updateData([
            "onlyAdminsSend": value,
            "updatedAt": FieldValue.serverTimestamp(),
        ])
        try await writeSystemMessage(cid: cid, text: value
            ? "\(myName()) restricted messaging to admins only"
            : "\(myName()) allowed everyone to send messages")
    }

    /// What members may send (owner 2026-10-19): the whole `memberSend` map in one write, and the
    /// group told in one line when a mode was picked (`notice`), as Announcement mode is.
    static func setMemberSend(cid: String, _ send: [String: Bool], notice: String? = nil) async throws {
        // No `updatedAt` (audit H4 follow-up): the notice below, when there is one, stamps it.
        try await db.collection("conversations").document(cid).updateData([
            "memberSend": send,
        ])
        if let notice { try await writeSystemMessage(cid: cid, text: "\(myName()) \(notice)") }
    }

    /// One kind only (audit 2026-10-20): a field-path write, so two admins flipping different kinds
    /// at once do not overwrite each other. Photos/videos also drop the old `media` key.
    static func setMemberSendKind(cid: String, _ kind: String, _ on: Bool, pair: (String, Bool)? = nil) async throws {
        // No `updatedAt` (audit H4 follow-up): see setGroupPermission.
        var data: [String: Any] = ["memberSend.\(kind)": on]
        // The old `media` key goes; `pair` keeps the other of photos/videos what it said.
        if let pair {
            data["memberSend.\(pair.0)"] = pair.1
            data["memberSend.media"] = FieldValue.delete()
        }
        try await db.collection("conversations").document(cid).updateData(data)
    }

    /// Slow mode (2026-10-20): seconds between a member's messages, 0 = off, with a line in the group.
    static func setGroupSlowMode(cid: String, seconds: Int) async throws {
        try await db.collection("conversations").document(cid).updateData([
            "slowMode": seconds,
            "updatedAt": FieldValue.serverTimestamp(),
        ])
        let what = seconds == 0 ? "turned off slow mode"
            : seconds < 60 ? "set slow mode to \(seconds) seconds"
            : seconds < 3600 ? "set slow mode to \(seconds / 60) minute\(seconds == 60 ? "" : "s")"
            : "set slow mode to 1 hour"
        try await writeSystemMessage(cid: cid, text: "\(myName()) \(what)")
    }

    /// End Group (owner 2026-10-20): the owner closes the group for everyone, for good. Server-side
    /// (functions-groups endGroup), which checks the owner and writes the notice line.
    static func endGroup(cid: String) async throws {
        _ = try await Functions.functions(region: "me-central1").httpsCallable("endGroup").call(["cid": cid])
    }

    /// Clear Messages (owner 2026-11-08): the OWNER deletes every message or post of this group or
    /// channel for everyone, on the server (groups:clearGroupMessages). A big chat takes more than
    /// one call: the server answers `more` with its cut-off, and the next call carries it, so a
    /// message sent meanwhile is kept. Then this phone's copies go (ThreadRepository.clearedOnServer).
    /// `before` (server ms): the cut from the moment Clear was confirmed, so a message sent during
    /// the 5 s Undo window stays (the server takes it when it is within the last hour, else now).
    static func clearGroupMessages(cid: String, before: Double? = nil) async throws {
        let call = Functions.functions(region: "me-central1").httpsCallable("clearGroupMessages")
        call.timeoutInterval = 540
        var data: [String: Any] = ["cid": cid]
        if let before, before > 0 { data["before"] = Int64(before) }
        for _ in 0..<12 {
            let res = try await call.call(data)
            let d = res.data as? [String: Any] ?? [:]
            guard (d["more"] as? Bool) == true else { break }
            if let before = d["before"] { data["before"] = before }
        }
        await MainActor.run { ThreadRepository.clearedOnServer(cid) }
    }

    /// Block Group (owner 2026-10-20): nobody in it can add me back (the server reads this list when
    /// someone adds me), then I leave. Joining again by a link stays my own choice.
    static func blockGroup(cid: String) async throws {
        guard let me = Auth.auth().currentUser?.uid else { return }
        // Out first: a leave that fails leaves no block behind on a group I am still in (audit).
        // A channel I follow is left by unfollowing (2026-10-28); addChannelFollowers reads the block.
        if followedChannelPosts(cid) != nil { try await ChannelService.unfollow(cid: cid) } else { try await leaveGroup(cid: cid) }
        try await db.collection("users").document(me).collection("blockedGroups").document(cid)
            .setData(["at": FieldValue.serverTimestamp()])
    }

    /// Chat history for new members (owner 2026-10-20): Hidden stamps the moment (server time);
    /// Visible removes it. The group is told in one line, as other settings do.
    static func setHideHistory(cid: String, hidden: Bool) async throws {
        try await db.collection("conversations").document(cid).updateData([
            "hideHistoryAt": hidden ? FieldValue.serverTimestamp() : FieldValue.delete(),
            "updatedAt": FieldValue.serverTimestamp(),
        ])
        try? await writeSystemMessage(cid: cid, text: hidden
            ? "\(myName()) hid chat history from new members"
            : "\(myName()) made chat history visible to new members")
    }

    /// Toggle a member permission (admin): "membersCanAdd" or "membersCanEditInfo".
    static func setGroupPermission(cid: String, key: String, _ value: Bool) async throws {
        // No `updatedAt` (audit H4 follow-up): a setting change is not a message. Bumping it moved the
        // group up the list and turned the sender's read ticks grey until everyone opened it again.
        // The list tick reads `lastRead` against `updatedAt`, so only a write that adds a message stamps it.
        try await db.collection("conversations").document(cid).updateData([
            key: value,
        ])
    }

    /// Set the group description / "about" (admin). No system message (low-signal change).
    /// F-45: a channel's is cut at channelDescChars, the editor's and Android's number (255), a
    /// group's at group_desc_max. `channel` nil = what my chat list says of `cid`.
    static func setGroupDescription(cid: String, text: String, channel: Bool? = nil) async throws {
        let isChannel = channel ?? (ConversationsRepository.shared.conversations.first(where: { $0.id == cid })?.isChannel == true)
        let cap = isChannel ? Limits.channelDescChars : AppLimits.shared.groupDescMax
        let desc = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(cap))
        // No `updatedAt` (audit H4 follow-up): see setGroupPermission.
        try await db.collection("conversations").document(cid).updateData([
            "desc": desc,
        ])
    }

    /// Rename a group (admin) + system message.
    static func renameGroup(cid: String, title: String) async throws {
        let t = String(title.trimmingCharacters(in: .whitespaces).prefix(Limits.groupNameChars))   // remote limit groupNameChars
        guard !t.isEmpty else { return }
        let convRef = db.collection("conversations").document(cid)
        try await convRef.updateData(["title": t, "updatedAt": FieldValue.serverTimestamp()])
        try? await writeSystemMessage(cid: cid, text: "\(myName()) renamed the group to “\(t)”")
    }

    struct LimitReached: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Promote a member to admin (owner, or an admin with "Add new admins") + system message.
    /// owner 2026-10-18: the new admin's rights are written out (`rights`, default
    /// `Conversation.Right.defaults`), with `adminBy` = me and `adminEdit` naming them, which is what
    /// firestore.rules `delegatedAdminEditOK` holds a non-owner promoter to. A non-owner passes only
    /// rights they hold themselves.
    static func promoteGroupAdmin(cid: String, uid promoted: String, name: String,
                                  rights: [String] = Conversation.Right.defaults.map(\.rawValue)) async throws {
        let convRef = db.collection("conversations").document(cid)
        // groupAdminsMax (owner 2026-11-13, same words as Android). The owner is not counted.
        // Counted from the group already on the phone (loading audit 2026-11-17: the extra read
        // was a round trip before every promote); read from the server only when it is not there.
        let conv = await MainActor.run { ConversationsRepository.shared.conversations.first { $0.id == cid } }
        if Limits.groupAdmins > 0 {
            var admins: [String]? = conv?.admins
            var owner: String? = conv?.createdBy
            if admins == nil, let snap = try? await convRef.getDocument() {
                admins = snap.data()?["admins"] as? [String]
                owner = snap.data()?["createdBy"] as? String
            }
            // 0 = no limit (owner 2026-11-13: keep today's behaviour unless the Controls page sets one).
            if let admins, !admins.contains(promoted),
               admins.filter({ $0 != owner }).count >= Limits.groupAdmins {
                let noun = Conversation.Right.isChannel(cid) ? "channel" : "group"
                throw LimitReached(message: "A \(noun) can have at most \(Limits.groupAdmins) admins.")
            }
        }
        var data: [String: Any] = [
            "admins": FieldValue.arrayUnion([promoted]),
            "adminRights.\(promoted)": rights,
            "adminBy.\(promoted)": uid,
            "adminEdit": ["uid": promoted, "by": uid],
        ]   // no `updatedAt` (audit H4 follow-up): see setGroupPermission
        // An admin is never restricted: clear any lingering mute so a later demote can't silently
        // re-apply a stale "forever" restriction. Only someone who may lift restrictions writes
        // these (the rules want Remove members for them); for anyone else they stay, harmlessly,
        // since admins are exempt (audit 2026-10-20: a delegated admin's promote was refused).
        let me = uid
        if conv?.isOwner(me) == true || conv?.adminCan(me, .banUsers) == true {
            data["restrictedFlags.\(promoted)"] = FieldValue.delete()
            data["restrictedUntil.\(promoted)"] = FieldValue.delete()
        }
        try await convRef.updateData(data)
        // Owner 2026-10-23: making someone an admin is not news for the whole group, as in the
        // reference app. No line in the chat; only the person who did it is told, on their phone.
        await MainActor.run { ToastNotice.show("\(name) is now an admin") }
    }

    /// Demote an admin back to a regular member (the owner, or the admin who promoted them) + system
    /// message. Clears any per-flag grant and who promoted them.
    static func demoteGroupAdmin(cid: String, uid demoted: String, name: String) async throws {
        let convRef = db.collection("conversations").document(cid)
        try await convRef.updateData([
            "admins": FieldValue.arrayRemove([demoted]),
            "adminRights.\(demoted)": FieldValue.delete(),
            "adminBy.\(demoted)": FieldValue.delete(),
            "adminEdit": ["uid": demoted, "by": uid],
        ])   // no `updatedAt` (audit H4 follow-up): see setGroupPermission
        // Owner 2026-10-23: as with a promotion, no line for the group; only I am told.
        await MainActor.run { ToastNotice.show("\(name) is no longer an admin") }
    }

    /// Set an admin's granted per-flag rights (the owner, or the admin who promoted them). `rights`
    /// is a subset of Conversation.Right raw values; a non-owner may list only rights they hold.
    static func setAdminRights(cid: String, uid target: String, rights: [String]) async throws {
        try await db.collection("conversations").document(cid).updateData([
            "adminRights.\(target)": rights,
            "adminEdit": ["uid": target, "by": uid],
        ])   // no `updatedAt` (audit H4 follow-up): see setGroupPermission
    }

    /// owner 2026-10-18: LET A REMOVED PERSON BACK (Removed Users). Takes them off `bannedUids`, so
    /// an invite link or a join request works for them again; it does not add them to the group.
    /// firestore.rules: the remove-members right, or the add-members right (which may only shrink it).
    static func unbanGroupMember(cid: String, uid target: String) async throws {
        try await db.collection("conversations").document(cid).updateData([
            "bannedUids": FieldValue.arrayRemove([target]),
        ])   // no `updatedAt` (audit H4 follow-up): see setGroupPermission
    }

    /// owner 2026-10-25: TRANSFER OWNERSHIP IS THE SERVER'S (groups:transferGroupOwnership). The
    /// rules refuse a client write of `createdBy` now, except the owner's own leave. The server asks
    /// for: me the owner, them a member, a password on my account that is older than 5 hours, and a
    /// password sign-in in the last 5 minutes (`AuthService.reauthPassword` right before). It writes
    /// the hand-off: they own it, I stay an admin with the usual rights (no "Add new admins").
    struct OwnershipRefusal: LocalizedError {
        /// The server's reason ("no-password", "password-created-recently", ...), "" when unknown.
        let reason: String
        let message: String
        var errorDescription: String? { message }
        var needsPassword: Bool { reason == "no-password" }
    }

    /// Everything but the password proof, so the page can say "create a password first" or "wait"
    /// before it asks for one.
    static func checkOwnershipTransfer(cid: String, to heir: String) async throws {
        try await callOwnershipTransfer(["cid": cid, "to": heir, "check": true])
    }

    static func transferGroupOwnership(cid: String, to heir: String) async throws {
        try await callOwnershipTransfer(["cid": cid, "to": heir])
    }

    /// owner 2026-10-27: the new owner hands the group back within 48 hours of a transfer
    /// (groups:rejectGroupOwnership; the Reject Ownership button on the Fariin note). The server
    /// decides who gets it: the previous owner if still in the group, else the longest-standing
    /// admin. True = it went back to the previous owner.
    static func rejectGroupOwnership(cid: String) async throws -> Bool {
        do {
            let result = try await Functions.functions(region: "me-central1")
                .httpsCallable("rejectGroupOwnership").call(["cid": cid])
            return (result.data as? [String: Any])?["returning"] as? Bool ?? true
        } catch {
            let ns = error as NSError
            let details = ns.userInfo["details"] as? [String: Any]
            let reason = details?["reason"] as? String ?? ""
            if ns.domain == FunctionsErrorDomain, !reason.isEmpty {
                throw OwnershipRefusal(reason: reason, message: ns.localizedDescription)
            }
            throw OwnershipRefusal(reason: "", message: "Could not reject ownership. Check your connection and try again.")
        }
    }

    private static func callOwnershipTransfer(_ payload: [String: Any]) async throws {
        do {
            _ = try await Functions.functions(region: "me-central1")
                .httpsCallable("transferGroupOwnership").call(payload)
        } catch {
            let ns = error as NSError
            // The literal "details" (see ChatPin.lockDeadline). A refusal carries its reason; its
            // message is written for the person. Anything else (offline, not deployed) gets ours.
            let details = ns.userInfo["details"] as? [String: Any]
            let reason = details?["reason"] as? String ?? ""
            if ns.domain == FunctionsErrorDomain, !reason.isEmpty {
                throw OwnershipRefusal(reason: reason, message: ns.localizedDescription)
            }
            throw OwnershipRefusal(reason: "", message: "Could not transfer ownership. Check your connection and try again.")
        }
    }

    /// Restrict a member with an auto-expiring timeout (the reference app bannedRights model). `flags` is a
    /// subset of Conversation.Restrict raw values; `until` is an absolute ms timestamp (0 = clear).
    static func restrictMember(cid: String, uid: String, name: String, flags: [String], until: Double) async throws {
        let convRef = db.collection("conversations").document(cid)
        // The server's clock, which the rules judge `until` by (audit 2026-10-20: a phone running
        // behind made a 1 hour mute already over when it landed).
        if flags.isEmpty || until <= ServerClock.now.timeIntervalSince1970 * 1000 {
            try await convRef.updateData([
                "restrictedFlags.\(uid)": FieldValue.delete(),
                "restrictedUntil.\(uid)": FieldValue.delete(),
                "updatedAt": FieldValue.serverTimestamp(),
            ])
            try? await writeSystemMessage(cid: cid, text: "\(myName()) lifted the restrictions on \(name)")
        } else {
            try await convRef.updateData([
                "restrictedFlags.\(uid)": flags,
                "restrictedUntil.\(uid)": until,
                "updatedAt": FieldValue.serverTimestamp(),
            ])
            try? await writeSystemMessage(cid: cid, text: "\(myName()) restricted \(name)")
        }
    }

    /// Convenience: fully mute a member (block all sending) for `seconds` (0 = forever).
    static func muteMember(cid: String, uid: String, name: String, seconds: Double) async throws {
        let forever = 60.0 * 60 * 24 * 365 * 50   // ~50y sentinel = "forever"
        let until = (ServerClock.now.timeIntervalSince1970 + (seconds > 0 ? seconds : forever)) * 1000
        try await restrictMember(cid: cid, uid: uid, name: name, flags: Conversation.muteAllFlags, until: until)
    }

    /// Lift all restrictions on a member.
    static func unmuteMember(cid: String, uid: String, name: String) async throws {
        try await restrictMember(cid: cid, uid: uid, name: name, flags: [], until: 0)
    }

    private static func myName() -> String {
        let n = ProfileStore.shared.me?.name ?? ""
        return n.isEmpty ? "Someone" : n
    }

    /// A system-event message: PLAINTEXT (membership/rename events aren't private content),
    /// shown centered in the thread. Also updates the chat-list preview.
    /// `extra` rides on the message document beside the text, for notices that carry a value the
    /// reader's phone needs in order to word the line itself. `preview`, when given, is the chat
    /// list's line instead of the sentence (the shared wallpaper's "Wallpaper changed").
    private static func writeSystemMessage(cid: String, text: String, extra: [String: Any] = [:],
                                           preview: String? = nil) async throws {
        let convRef = db.collection("conversations").document(cid)
        let msgRef = convRef.collection("messages").document()
        let batch = db.batch()
        var doc: [String: Any] = [
            "text": text,
            "authorId": uid,
            "type": "system",
            "createdAt": FieldValue.serverTimestamp(),
        ]
        doc.merge(extra) { _, new in new }
        batch.setData(doc, forDocument: msgRef)
        batch.updateData([
            "lastMessage": preview ?? text,
            "lastSender": uid,
            "updatedAt": FieldValue.serverTimestamp(),
        ], forDocument: convRef)
        try await batch.commit()
    }

    /// SHARED WALLPAPER NOTICE (owner 2026-11-20, Fariin Plus `sharedWallpaper`): when one person sets
    /// or removes the wallpaper both of them see, both get a small pill in the chat saying why it
    /// changed. Written by the setter's phone right after `plusSharedWallpaper` succeeds, exactly as
    /// the Restricted chat line is: a plain `type: "system"` notice signed by me, with no secret in
    /// it (only my name and the fact), so the chat's end-to-end encryption is untouched. The pill
    /// is worded per reader ("You ..." / "<Name> ...") in `MessageRowModelBuilder`; the chat list
    /// shows "Wallpaper changed" / "Wallpaper removed". One line per change: the caller skips it
    /// when the same wallpaper was set again, and a removal only when the server removed one.
    static let pairWallpaperSetAction = "set a new wallpaper for this chat"
    static let pairWallpaperRemovedAction = "removed the chat wallpaper"
    static func notePairWallpaper(cid: String, removed: Bool) async {
        let action = removed ? pairWallpaperRemovedAction : pairWallpaperSetAction
        try? await writeSystemMessage(cid: cid, text: "\(myName()) \(action)",
                                      preview: removed ? "Wallpaper removed" : "Wallpaper changed")
    }

    /// Encrypt + send a text message and bump the conversation. Throws
    /// MissingRecipientKeyError if the recipient has no key yet (never sends plaintext).
    /// Sender-fetched link preview attached to a text send (the reference app's model — see LinkPreviewService).
    struct OutgoingLinkPreview {
        let url: String
        let title: String
        let desc: String
        let imageJPEG: Data?
    }

    /// Seal + upload a composer link-preview draft for one message: text fields sealed exactly like
    /// the caption, the image encrypted + uploaded exactly like a photo. Best-effort — a nil return
    /// (or a failed image upload) never blocks the text itself.
    private static func sealLinkPreview(_ p: OutgoingLinkPreview, cid: String, members: [String]?,
                                        msgId: String) async -> [String: Any]? {
        func seal(_ s: String) async -> String? {
            guard !s.isEmpty else { return nil }
            if let members { return try? await Crypto.shared.sealForGroup(s, members: members, cid: cid) }
            return try? await Crypto.shared.encryptForConversation(cid, s)
        }
        guard let cu = await seal(p.url) else { return nil }
        var d: [String: Any] = ["url": cu]
        if let ct = await seal(p.title) { d["title"] = ct }
        if let cd = await seal(p.desc) { d["desc"] = cd }
        if let jpeg = p.imageJPEG {
            do {
                let cipher: Data, meta: EncMeta
                if let members { (cipher, meta) = try await Crypto.shared.sealBytesForGroup(jpeg, members: members, cid: cid) }
                else { (cipher, meta) = try await Crypto.shared.encryptBytes(cid, jpeg) }
                let url = try await uploadEncrypted(cipher, to: "chat/\(cid)/\(msgId)-lp.enc")
                // Seed the cache so the sender's own card swaps from draft to server image invisibly.
                if let ui = UIImage(data: jpeg) { DiskImageCache.shared.store(ui, for: url, owned: true) }
                d["imageUrl"] = url
                d["imageEnc"] = meta.asDict
            } catch { /* the card ships without its image */ }
        }
        return d
    }

    /// 2026-10-23 (owner, build 1014): THE CARD FOLLOWS THE TEXT, the reference app's way. A text
    /// holding a link is written at once (`sendText` with no preview) and its card is added here,
    /// in one update of `linkPreview` on that same message, once it has been fetched, sealed and its
    /// image uploaded. The rules take this once, from the author, within two minutes of the send.
    /// Best effort: false means the message simply stays without a card.
    /// Not on a 1:1 request still waiting for its answer (a request is one short text), and not for
    /// a group member kept from sending links.
    @discardableResult
    static func attachLinkPreview(cid: String, clientId: String, preview: OutgoingLinkPreview,
                                  group: [String]?) async -> Bool {
        guard !clientId.isEmpty, !clientId.contains("/") else { return false }
        let convRef = db.collection("conversations").document(cid)
        var members = await freshGroupMembers(cid, group)
        if members == nil, !cid.contains("_") { members = try? await groupDocMembers(cid) }
        if members == nil, !cid.contains("_") { return false }
        let me = uid
        let local = await MainActor.run { ConversationsRepository.shared.conversations.first { $0.id == cid } }
        if members != nil {
            if local?.isRestricted(me, .sendLinks, now: Date().timeIntervalSince1970 * 1000) == true { return false }
        } else {
            func open(_ c: Conversation) -> Bool { c.startedBy.isEmpty || c.accepted || c.reqOff }
            if !(local.map(open) ?? false) {
                // The phone's copy can be a beat behind (my reply that accepts rides the send).
                guard let d = (try? await convRef.getDocument(source: .server))?.data(),
                      open(Conversation(id: cid, data: d)) else { return false }
            }
        }
        guard let lp = await sealLinkPreview(preview, cid: cid, members: members, msgId: clientId) else { return false }
        do {
            try await convRef.collection("messages").document(clientId).updateData(["linkPreview": lp])
            return true
        } catch {
            DiagLog.add("LINK# card not attached cid=\(cid) err=\((error as NSError).code)")
            return false
        }
    }

    /// ⛔ `countsAsUnread` — a NOTICE IS NOT A MESSAGE. Pin notices, poll cards and location markers
    /// all route through here, and this unconditionally incremented the other person's unread badge,
    /// so pinning something in an already-read chat lit up their chat row with a "1" for a message
    /// they had not been sent. The reaction path already refuses to do this and says why ("a reaction
    /// shouldn't reorder chats or re-arm unread"); the intent existed and these three callers simply
    /// were not covered by it.
    ///
    /// owner audit 2026-10-06 chat #24: `tapTs` is when Send was tapped (ms epoch) and `turn` is the
    /// place in this chat's send line taken at that tap. Both are optional: a caller without them is
    /// stamped and queued on entry here, which is still before every await below.
    static func sendText(cid: String, text: String, replyTo: ReplyRef? = nil, clientId: String? = nil, group: [String]? = nil, mentions: [String] = [], preview: OutgoingLinkPreview? = nil, forwarded: Bool = false, countsAsUnread: Bool = true,
                         tapTs: Double? = nil, turn: SendTurn? = nil,
                         storyMention: StoryMentionRef? = nil,
                         quote: String? = nil, style taken: BubbleStyles.Snapshot? = nil,
                         bold: [NSRange] = [], links: [TextLink] = [], fx: String? = nil,
                         silent: Bool = false, capture: ScheduleCapture? = nil) async throws {
        if !forwarded { RecentTags.recordSoon(text) }   // composer tag suggestions (local)
        // owner 2026-11-28 (Scheduled Messages): `silent` = Send Without Sound, the message carries
        // `silent: true` and the server sends no banner for it. `capture` = Schedule Message: the
        // message is built exactly as below (same seals, same fields) and handed to `capture`
        // instead of being written; nothing is written to the chat. Both default off, and then
        // this function does exactly what it always did.
        // owner audit 2026-10-06 chat #24: stamped and queued BEFORE the first await. `clientTs` used
        // to be read after encryption and the server reads, so of two quick sends whichever cleared
        // those awaits first took the earlier stamp, and nothing kept their writes in tap order.
        let clientTs = tapTs ?? Date().timeIntervalSince1970 * 1000
        let turn = turn ?? SendTurn.take(cid)
        defer { turn.finish() }   // every exit, thrown or returned, lets the next send go
        // SENDT# (speed plan, chat): tap to the member lookup, and tap to the server's answer (or the
        // refusal). Short ids and milliseconds only, never the text.
        var lookupMs = -1
        defer {
            let endMs = Int(Date().timeIntervalSince1970 * 1000 - clientTs)
            DiagLog.add("SENDT# text cid=\(cid.suffix(5)) id=\((clientId ?? "-").suffix(5)) lookup=\(lookupMs) end=\(endMs)")
        }
        // My bubble style, taken now (after the stamp above) unless the composer already took it
        // when the message was written.
        let style: BubbleStyles.Snapshot
        if let taken { style = taken } else { style = await BubbleStyles.snapshotForSending(cid: cid) }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // A quoted channel post may go with no words of mine (owner 2026-11-06).
        let quote = quote.flatMap { QuoteStore.isQid($0) ? $0 : nil }
        guard !t.isEmpty || quote != nil else { return }
        // Group path: per-member encryption + unread fan-out. 1:1 path below is untouched.
        // Resolve members even if the caller didn't pass them (e.g. the very first message
        // right after creation, before the conversations listener has the doc). A group cid
        // is a random id with no "_", so that distinguishes it from a 1:1 "uidA_uidB" cid.
        var members = await freshGroupMembers(cid, group)   // 2026-09-24 fix-all #111
        if members == nil, !cid.contains("_") { members = try await groupDocMembers(cid) }
        lookupMs = Int(Date().timeIntervalSince1970 * 1000 - clientTs)
        if let members {
            try await sendGroupText(cid: cid, members: members, text: t, replyTo: replyTo, clientId: clientId, mentions: mentions, preview: preview, forwarded: forwarded,
                                    countsAsUnread: countsAsUnread,
                                    clientTs: clientTs, turn: turn, quote: quote, style: style, bold: bold, links: links, fx: fx,
                                    silent: silent, capture: capture)
            return
        }

        let cipher = try await Crypto.shared.encryptForConversation(cid, t)
        // Bold spans (owner 2026-11-11), sealed for the pair exactly like the text, never in the clear.
        let fmt = try await sealedPairFormat(bold, links: links, text: t, cid: cid)
        // A quote with no words of mine: the chat list says "Quoted post" (owner 2026-11-06).
        // A forward's line carries the mark INSIDE the seal (owner 2026-11-14, Conversation.forwardMark).
        let summary = t.isEmpty && quote != nil ? try await Crypto.shared.encryptForConversation(cid, "Quoted post")
            : forwarded ? try await Crypto.shared.encryptForConversation(cid, Conversation.forwardMark + t) : cipher
        var replyEnc: [String: Any]?
        if let r = replyTo {
            let rc = try await Crypto.shared.encryptForConversation(cid, r.text)
            var e: [String: Any] = ["id": r.id, "authorId": r.authorId, "text": rc]
            if r.isStatus { e["isStatus"] = true }
            if r.isReaction == true { e["isReaction"] = true }   // the story react bar (see ReplyRef)
            if let thumb = r.storyThumbUrl, !thumb.isEmpty { e["storyThumb"] = thumb }   // plaintext story URL (not E2EE)
            r.addRoot(to: &e)   // the reply chain's first message (group replies, 2026-12-01)
            replyEnc = e
        }

        let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
        let convRef = db.collection("conversations").document(cid)

        // A KNOCK COUNTS AGAINST THE DAY — owner's spec, 2026-09-11 §25. The one message to a
        // stranger bumps `users/{me}/limits/requests` before it goes, and the message rule reads
        // that counter. The local mirror answers first; a chat born a moment ago that the listener
        // has not delivered yet is read from the server, because that brand-new chat is exactly
        // the case this counts. See `MessageRequests.countKnock` for why it is best effort.
        // owner 2026-10-18: `rawStance`, not `stance`. With Message Requests switched off in the
        // admin panel the first message to a stranger is still a new chat with a stranger, and the
        // rules still hold it to the day's budget, so it is still counted.
        // ...and `answering`: a reply to somebody else's unanswered chat carries `accepted: true`
        // in the same write. With requests on the composer only exists after Accept, so this
        // changes nothing; with them off it is the one moment "friends" begins.
        var knocking: Bool?
        var answering = false
        let localConv = await MainActor.run { ConversationsRepository.shared.conversations.first { $0.id == cid } }
        if let localConv {
            let raw = MessageRequests.rawStance(localConv)
            knocking = raw == .firstMessage
            answering = raw == .incoming
        }
        if knocking == nil, let d = (try? await convRef.getDocument())?.data() {
            let raw = MessageRequests.rawStance(Conversation(id: cid, data: d))
            knocking = raw == .firstMessage
            answering = raw == .incoming
        }
        // A scheduled message (owner 2026-11-28) is no knock yet: it counts when it goes out.
        if knocking == true, capture == nil { await MessageRequests.countKnock(clientId: clientId) }   // 2026-09-24 feature-audit: once per clientId

        // Brand-new chat? The "Disappearing Messages for new chats" default applies only to chats
        // born here. This asked the LOCAL mirror, which is EMPTY until the first conversations
        // snapshot lands — so a send into an EXISTING chat during that window (cold start, opened
        // straight from @search) wrote the default timer onto a conversation both people had
        // already configured, silently, with none of the system notices setDisappear insists on
        // (audit). Ask the server, and treat "couldn't tell" as not-new so we never flip it blind.
        let localSaysNew = await MainActor.run {
            !ConversationsRepository.shared.conversations.contains { $0.id == cid }
        }
        var isNewConv = localSaysNew
        if localSaysNew, let snap = try? await convRef.getDocument() {
            isNewConv = !snap.exists
        } else if localSaysNew {
            isNewConv = false   // the check itself failed — never seed on a guess
        }

        // ⛔ THE LIVE SWITCH BEFORE A FIRST MESSAGE — owner 2026-10-21. The listener (and the copy
        // saved on the phone) can be behind a flip in the panel, and the rules read the live one,
        // so a first message asks the server once (2s at most, then the cache) for the switch and,
        // if never seen, the recipient's own override. Everything below that depends on "are
        // requests on for them" (the link card, the `reqOff` stamp) then reads the truth.
        let firstMessage = knocking == true || isNewConv
        if firstMessage { await MsgPolicy.shared.confirm(for: other) }
        // owner 2026-10-21 (his decision): a chat whose first message goes while Message Requests
        // are OFF for the recipient stays an ordinary chat if they come back on. Marked `reqOff`,
        // in the same write as the rest of the seed; the rules allow it only while the switch is
        // really off for them and nobody has written yet (see `firestore.rules`, reqOffStampOk).
        let stampReqOff = firstMessage && !MsgPolicy.shared.requestsOn(for: other) && localConv?.reqOff != true

        // Ensure the conversation exists BEFORE the message. The rules require
        // convData().users to authorize a message create; on a brand-new chat the
        // create otherwise loses the race and is rolled back server-side (message
        // "sends" locally then silently vanishes). Awaiting this first send keeps
        // the writes ordered so the conv is committed before the message.
        var convSeed: [String: Any] = [
            "users": [uid, other],
            "updatedAt": FieldValue.serverTimestamp(),
        ]
        if isNewConv {
            let def = UserDefaults.standard.integer(forKey: "defaultDisappearSeconds")
            if def > 0 { convSeed["disappearSeconds"] = def }
            // 2026-09-24 audit: a new 1:1 is born a request, and the create rule refuses one without
            // these two, so a chat reached without `openConversation` could never send its first
            // message. `isNewConv` is true only when the server read answered "not there", the same
            // condition `openConversation` stamps on.
            convSeed["startedBy"] = uid
            convSeed["accepted"] = false
        }
        if stampReqOff { convSeed["reqOff"] = true }
        // A chat already in this phone's list with both of us in it exists on the server: the seed
        // would only cost a round trip before the message and a second chat-list write (audit 04 F3).
        let seedNeeded = isNewConv || stampReqOff
            || !(localConv.map { $0.users.contains(uid) && $0.users.contains(other) } ?? false)
        // owner 2026-11-28: a scheduled message writes nothing now, the seed included.
        if seedNeeded, capture == nil {
        do {
            do {
                try await convRef.setData(convSeed, merge: true)
            } catch let e where stampReqOff && SendQueue.isPermanentRefusal(e) {
                // owner 2026-10-21: the stamp alone was refused (the switch came back on, or the
                // other person wrote first): the message still goes, as an ordinary first message.
                convSeed.removeValue(forKey: "reqOff")
                DiagLog.add("REQ# reqOff stamp refused cid=\(cid)")
                try await convRef.setData(convSeed, merge: true)
            }
        } catch {
            // Owner, 2026-10-08: a refused seed write is a refused send; wake the recovery net.
            await MainActor.run { SessionRecovery.noteRefusal(error, "send") }
            throw error
        }
        }
        // ...and that first message is a knock, which the check above could not see (no document yet).
        if isNewConv && knocking == nil && capture == nil { await MessageRequests.countKnock(clientId: clientId) }

        let msgRef = textMessageRef(convRef, clientId: clientId)   // owner audit 2026-10-06 chat #77
        let batch = db.batch()
        var msg: [String: Any] = [
            "text": cipher,
            "authorId": uid,
            "createdAt": FieldValue.serverTimestamp(),
            "clientTs": clientTs,   // tap time — display order is send order (chat #24: stamped at the tap)
        ]
        if let clientId { msg["clientId"] = clientId }   // lets the client reconcile its optimistic copy
        if let replyEnc { msg["replyTo"] = replyEnc }
        if !mentions.isEmpty { msg["mentions"] = mentions }
        if forwarded {
            msg["forwarded"] = true
            if let fwd = await sealedForwardSource(cid: cid, members: members) { msg["fwd"] = fwd }
        }
        // A story mention card (`Message.storyMention`, owner 2026-10-16). 1:1 only, like replies.
        if let storyMention { msg["storyMention"] = ["id": storyMention.id, "thumb": storyMention.thumbUrl] }
        // A quoted channel post: the server snapshot's id (owner 2026-11-06, `QuoteStore`), and the
        // card's copy where messages go in the clear (2026-11-19, `quoteWire`; a 1:1 never does).
        if let quote { msg["quote"] = await quoteWire(quote, cid: cid) }
        if let bs = style.id {   // my bubble style (owner 2026-11-06), as taken when written
            msg["bs"] = bs
            if style.decor { msg["bsd"] = true }
        }
        if let fmt { msg["fmt"] = fmt }   // bold spans, sealed (owner 2026-11-11)
        // A send effect (Fariin Plus sendEffects, owner 2026-11-19), in the clear like `bs`: only a
        // receiver whose `plusEffects` answer names this message plays it (`SendEffects`).
        if let fx, SendEffect(rawValue: fx) != nil { msg["fx"] = fx }
        // 2026-09-24 feature-audit: a knock carries no link card. The rules take a request's one
        // message as plain short text and refuse `linkPreview` on it, so the card turned every first
        // message holding a link into a send that failed on every Resend. Stripped here rather than
        // only in the composer, so a queued retry or a forward is covered too; the link stays in the text.
        // owner 2026-10-18: not with Message Requests off for them (MsgPolicy); the rules take any
        // first message then, card included.
        let knockPreview = ((knocking == true || isNewConv) && MsgPolicy.shared.requestsOn(for: other)) ? nil : preview
        if let knockPreview, let lp = await sealLinkPreview(knockPreview, cid: cid, members: nil, msgId: msgRef.documentID) {
            msg["linkPreview"] = lp
        }
        // 2026-11-26 (audit A1 follow-up): a notice says so in the clear, `nc: 1` ("does not count"),
        // so the server's uncount on delete/expiry skips it. It never added 1, so it must not take 1 off.
        if !countsAsUnread { msg["nc"] = 1 }
        if silent { msg["silent"] = true }   // Send Without Sound (owner 2026-11-28)
        // Schedule Message (owner 2026-11-28): this exact message and chat-list line go to the
        // server, which writes them at the chosen time. Nothing is written here.
        if let capture { capture.take(msg, summary: summary, mid: msgRef.documentID); return }
        batch.setData(msg, forDocument: msgRef)
        var convUpdate: [String: Any] = [
            "lastMessage": summary,
            "lastSender": uid,                 // drives the read-receipt ticks in the chat list
            "updatedAt": FieldValue.serverTimestamp(),
        ]
        if countsAsUnread { convUpdate["unreadCount.\(other)"] = FieldValue.increment(Int64(1)) }
        if answering { convUpdate["accepted"] = true }   // owner 2026-10-18, see `answering` above
        batch.updateData(FirestorePayload.update(convUpdate, "conv"), forDocument: convRef)
        try await commitTextInTurn(batch, turn: turn, clientId: clientId)
    }

    /// 2026-09-24 fix-all #111: the member list a group message is sealed to, read from the SERVER
    /// rather than taken from the screen's cached conversation. A member removed on another device
    /// stayed in that cache until this phone's listener caught up, and anything sent in that window
    /// was still wrapped for them. One server read per group, reused for 10 seconds so a burst of
    /// sends (an album, a forward to one group) pays once. Offline, the cached list is used: the
    /// send is queued either way. A 1:1 cid ("uidA_uidB") passes straight through.
    private static let sealMembersLock = NSLock()
    private static var sealMembersConfirmed: [String: (users: [String], at: Date)] = [:]
    /// The members from the group's own doc, for a send that had none. A group I was removed from,
    /// or one deleted, while the send waited offline throws a refusal, so the queue marks it failed
    /// instead of retrying it on every launch down the 1:1 path (audit 2026-10-20). Offline is not
    /// a refusal: nil, and the send keeps its retry.
    static func groupDocMembers(_ cid: String) async throws -> [String]? {
        do {
            let snap = try await db.collection("conversations").document(cid).getDocument()
            if !snap.exists, !snap.metadata.isFromCache {
                throw NSError(domain: FirestoreErrorDomain, code: FirestoreErrorCode.permissionDenied.rawValue,
                              userInfo: [NSLocalizedDescriptionKey: "This group is no longer available."])
            }
            return (snap.data()?["users"] as? [String]).map(SafeId.members)   // H-44
        } catch let e as NSError where e.domain == FirestoreErrorDomain
                    && e.code == FirestoreErrorCode.permissionDenied.rawValue {
            throw e
        } catch {
            return nil
        }
    }

    static func freshGroupMembers(_ cid: String, _ cached: [String]?) async -> [String]? {
        // A caller's list is cleaned like a server read (H-44): a "" or "~*/[]" entry would make
        // "unreadCount.<id>" a field path Firestore raises on (crash 2026-11-29).
        guard !cid.contains("_") else { return cached.map(SafeId.members) }
        if let hit = sealMembersLock.withLock({ sealMembersConfirmed[cid] }),
           Date().timeIntervalSince(hit.at) < 10 {
            return hit.users
        }
        // Speed (plan item 12): a group that sends in the clear seals nothing for its members, so
        // the list only feeds the unread fan-out, and the list already on this phone (the caller's,
        // else the chat list's) is enough: no server round trip before every send. An ENCRYPTED
        // group keeps the server read below, because a stale list would seal for the wrong people.
        // "Plain" only ever goes one way (groupIsPlain), so it never goes stale. A local list
        // without me falls through to the server read, which is what decides a removal.
        if !GroupCrypto.sealNewMessages, await groupIsPlain(cid) {
            var local = cached.map(SafeId.members) ?? []
            if local.isEmpty {
                let listed = await MainActor.run {
                    ConversationsRepository.shared.conversations.first { $0.id == cid }?.users
                }
                local = listed.map(SafeId.members) ?? []
            }
            if !local.isEmpty, local.contains(uid) {
                DiagLog.add("SENDT# members cid=\(cid.suffix(5)) src=local n=\(local.count)")
                return local
            }
        }
        let readStart = Date()
        guard let snap = try? await db.collection("conversations").document(cid).getDocument(source: .server),
              let users = (snap.data()?["users"] as? [String]).map(SafeId.members) else { return cached.map(SafeId.members) }   // H-44
        let plain = (snap.data()?["e2ee"] as? Bool) == false
        sealMembersLock.withLock {
            sealMembersConfirmed[cid] = (users, Date())
            if plain { plainGroups.insert(cid) }
        }
        DiagLog.add("SENDT# members cid=\(cid.suffix(5)) src=server ms=\(Int(Date().timeIntervalSince(readStart) * 1000)) n=\(users.count)")
        return users
    }

    /// 2026-10-19 groups v2 (owner): GROUPS ARE NO LONGER END-TO-END ENCRYPTED for new messages.
    /// A group whose document says `e2ee == false` (written by the server's groupsE2eeOff step, or
    /// by createGroup for a new group) sends text and files in the clear; the database rules refuse
    /// plain text in a group that has not switched, so anything unsure seals as before. The answer
    /// comes from the server read `freshGroupMembers` makes before every group send, else from the
    /// chat list's copy. The switch only ever goes one way, so a remembered "plain" never goes stale.
    /// A 1:1 cid ("uidA_uidB") is never plain.
    private static var plainGroups: Set<String> = []
    static func groupIsPlain(_ cid: String) async -> Bool {
        guard !cid.contains("_") else { return false }
        if sealMembersLock.withLock({ plainGroups.contains(cid) }) { return true }
        let listed = await MainActor.run {
            ConversationsRepository.shared.conversations.first { $0.id == cid }?.e2eeOff ?? false
        }
        if listed { sealMembersLock.withLock { _ = plainGroups.insert(cid) } }
        return listed
    }

    /// The `quote` map for a message into `cid` (2026-11-19). The card's copy (`QuoteCard.wire`) only
    /// where messages go in the clear: a channel or a group that stopped end-to-end encryption
    /// (`groupIsPlain`, the same answer that decides whether the text is sealed). A 1:1 and a group
    /// still sealed get `{ qid }` alone, so no quoted words sit unsealed in an encrypted chat.
    /// `mediaOnly`: the quote's text was hidden (2026-11-21, `QuoteStore.wire`); a quote this phone
    /// sent that way is also known by its id (nil takes that stored choice).
    static func quoteWire(_ qid: String, cid: String, mediaOnly: Bool? = nil) async -> [String: Any] {
        let plain = await groupIsPlain(cid)
        return await QuoteStore.wire(qid, withCopy: plain, mediaOnly: mediaOnly)
    }

    /// Drop the reused list when this device changes membership itself.
    static func forgetSealMembers(_ cid: String) {
        _ = sealMembersLock.withLock { sealMembersConfirmed.removeValue(forKey: cid) }
    }

    /// A caption's Format spans (owner 2026-12-19): the caption field noted them under these exact
    /// words (`CaptionFormat`); sealed like a text message's. Nil when there are none, or they
    /// belong to other words, so the caption goes out plain.
    private static func captionFormat(_ trimmed: String, members: [String]?, cid: String) async -> String? {
        guard !trimmed.isEmpty, let f = CaptionFormat.take(for: trimmed) else { return nil }
        if let members { return try? await sealedFormat(f.bold, links: f.links, text: trimmed, members: members, cid: cid) }
        return try? await sealedPairFormat(f.bold, links: f.links, text: trimmed, cid: cid)
    }

    /// Bold spans for `fmt` (TextFormat), sealed the way the text is; nil when nothing is bold.
    private static func sealedFormat(_ bold: [NSRange], links: [TextLink] = [], text t: String, members: [String], cid: String) async throws -> String? {
        let n = (t as NSString).length
        guard let json = TextFormat.json(TextFormat.normalized(bold, length: n),
                                         links: TextFormat.normalizedLinks(links, length: n)) else { return nil }
        return try await Crypto.shared.sealForGroup(json, members: members, cid: cid)
    }

    /// The same for a 1:1 (owner 2026-11-11): sealed for the pair like the text. Nil when nothing
    /// is bold, or when the seal did not come out sealed: bold is never written in the clear there.
    private static func sealedPairFormat(_ bold: [NSRange], links: [TextLink] = [], text t: String, cid: String) async throws -> String? {
        let n = (t as NSString).length
        guard let json = TextFormat.json(TextFormat.normalized(bold, length: n),
                                         links: TextFormat.normalizedLinks(links, length: n)) else { return nil }
        let sealed = try await Crypto.shared.encryptForConversation(cid, json)
        return sealed.hasPrefix("enc1:") ? sealed : nil
    }

    /// Group text send: encrypt once per member, fan out the unread increment to everyone
    /// but me. The conversation already exists (created by createGroup), so no users write.
    private static func sendGroupText(cid: String, members: [String], text t: String,
                                      replyTo: ReplyRef?, clientId: String?, mentions: [String] = [],
                                      preview: OutgoingLinkPreview? = nil, forwarded: Bool = false,
                                      countsAsUnread: Bool = true,
                                      clientTs: Double, turn: SendTurn, quote: String? = nil,
                                      style: BubbleStyles.Snapshot, bold: [NSRange] = [],
                                      links: [TextLink] = [], fx: String? = nil,
                                      silent: Bool = false, capture: ScheduleCapture? = nil) async throws {
        let cipher = try await Crypto.shared.sealForGroup(t, members: members, cid: cid)
        let fmt = try await sealedFormat(bold, links: links, text: t, members: members, cid: cid)
        let summary = t.isEmpty && quote != nil ? try await Crypto.shared.sealForGroup("Quoted post", members: members, cid: cid)
            : forwarded ? try await Crypto.shared.sealForGroup(Conversation.forwardMark + t, members: members, cid: cid) : cipher
        var replyEnc: [String: Any]?
        if let r = replyTo {
            let rc = try await Crypto.shared.sealForGroup(r.text, members: members, cid: cid)
            var e: [String: Any] = ["id": r.id, "authorId": r.authorId, "text": rc]
            if r.isStatus { e["isStatus"] = true }
            if r.isReaction == true { e["isReaction"] = true }   // the story react bar (see ReplyRef)
            if let thumb = r.storyThumbUrl, !thumb.isEmpty { e["storyThumb"] = thumb }
            r.addRoot(to: &e)   // the reply chain's first message (group replies, 2026-12-01)
            replyEnc = e
        }
        let convRef = db.collection("conversations").document(cid)
        let msgRef = textMessageRef(convRef, clientId: clientId)   // owner audit 2026-10-06 chat #77
        let batch = db.batch()
        var msg: [String: Any] = [
            "text": cipher,
            "authorId": uid,
            "createdAt": FieldValue.serverTimestamp(),
            "clientTs": clientTs,   // tap time — display order is send order (chat #24: stamped at the tap)
        ]
        if let clientId { msg["clientId"] = clientId }
        if let replyEnc { msg["replyTo"] = replyEnc }
        if !mentions.isEmpty { msg["mentions"] = mentions }
        // H-24: a "hide who voted" poll says so in the clear, so the server can count it and the
        // rules can keep each member to their own vote. The poll itself stays sealed.
        if PollCard.parse(t)?.hideVoters == true { msg["pollAnon"] = true }
        if forwarded {
            msg["forwarded"] = true
            if let fwd = await sealedForwardSource(cid: cid, members: members) { msg["fwd"] = fwd }
        }
        if let quote { msg["quote"] = await quoteWire(quote, cid: cid) }   // a quoted channel post (owner 2026-11-06) + its card's copy (2026-11-19)
        if let bs = style.id {   // my bubble style (owner 2026-11-06), as taken when written
            msg["bs"] = bs
            if style.decor { msg["bsd"] = true }
        }
        if let fmt { msg["fmt"] = fmt }   // bold spans (owner 2026-11-07)
        if let fx, SendEffect(rawValue: fx) != nil { msg["fx"] = fx }   // a send effect (owner 2026-11-19, `SendEffects`)
        // 2026-09-24 decision D-composer-3: a poll says in the clear only whether it takes one answer
        // or several, so the rules can hold a single-answer vote to one option. The question and the
        // options stay sealed in `text`.
        if t.hasPrefix(Message.pollMarker),
           let data = Data(base64Encoded: String(t.dropFirst(Message.pollMarker.count))),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            msg["pollMulti"] = (obj["multi"] as? Bool) ?? false
            // 2026-10-19: the end time in the clear too, so the rules stop late votes.
            if let ends = (obj["ends"] as? NSNumber)?.int64Value, ends > 0 { msg["pollEndsAt"] = ends }
        }
        // 2026-09-24 feature-audit: a member an admin has kept from sending media sends the link as
        // plain text. The rules count a link card as media (`sendMedia`), so it was refused on every
        // Resend while the same words without a link went through.
        let me = uid
        let mediaBarred = await MainActor.run {
            ConversationsRepository.shared.conversations.first { $0.id == cid }?
                // owner 2026-10-18: `sendLinks` (also true under the old all-media `sendMedia`).
                .isRestricted(me, .sendLinks, now: Date().timeIntervalSince1970 * 1000) ?? false
        }
        if !mediaBarred, let preview,
           let lp = await sealLinkPreview(preview, cid: cid, members: members, msgId: msgRef.documentID) {
            msg["linkPreview"] = lp
        }
        // 2026-11-26 (audit A1): a notice (a pin line) raises nobody's unread count in a group either.
        // `countsAsUnread` used to stop at the 1:1 branch, so every group pin wrote sc:1 (the server
        // then counted it for every member) or bumped every member's count from the phone. The text is
        // sealed, so the server cannot tell a notice apart; not marking it is the only signal it needs.
        // Follow-up: the sealed text hides the notice from the server's uncount on delete/expiry too,
        // so a notice carries a plain `nc: 1` ("does not count") that the uncount skips.
        if !countsAsUnread { msg["nc"] = 1 }
        if silent { msg["silent"] = true }   // Send Without Sound (owner 2026-11-28)
        // Schedule Message (owner 2026-11-28): sealed for today's members, handed over, not written.
        if let capture {
            capture.take(countsAsUnread ? ServerUnread.mark(msg, group: true) : msg, summary: summary, members: members,
                         mid: msgRef.documentID)
            return
        }
        batch.setData(countsAsUnread ? ServerUnread.mark(msg, group: true) : msg, forDocument: msgRef)
        var convUpdate: [String: Any] = [
            "lastMessage": summary,
            "lastSender": uid,
            "updatedAt": FieldValue.serverTimestamp(),
        ]
        // 2026-10-19 groups v2: words in the clear say they are a member's (Conversation.lastPlainTag).
        if !summary.hasPrefix("enc") { convUpdate["lastPlainTag"] = Conversation.plainTag(summary) }
        if countsAsUnread { ServerUnread.bump(&convUpdate, members: members, me: uid) }   // H-6
        batch.updateData(FirestorePayload.update(convUpdate, "conv"), forDocument: convRef)
        try await commitTextInTurn(batch, turn: turn, clientId: clientId)
    }

    // MARK: - Text send order, cancel and retry safety (owner audit 2026-10-06, chat #23 #24 #77)

    /// owner audit 2026-10-06 chat #77: a text with a clientId is written at `messages/{clientId}`.
    /// The id used to be random, so a send re-driven after a kill (the SDK replaying its own queued
    /// write while `SendQueue.alreadySent` asked the server too early) wrote a SECOND document.
    /// With one fixed address the replay and the retry name the same document: the second write is
    /// an update the rules refuse, the batch with its unread increment is rolled back, and the
    /// person gets one message. The pending bubble already uses the clientId as its id.
    private static func textMessageRef(_ convRef: DocumentReference, clientId: String?) -> DocumentReference {
        let messages = convRef.collection("messages")
        guard let clientId, !clientId.isEmpty, !clientId.contains("/") else { return messages.document() }
        return messages.document(clientId)
    }

    /// owner audit 2026-10-06 chat #24: one line of text sends per chat, in tap order. The server
    /// stamps `createdAt` when the write arrives and the SDK sends writes in the order they were
    /// committed, so holding each commit until the send tapped before it has committed keeps the
    /// server order equal to the tap order. Only the hand-off to the SDK waits, never the server's
    /// answer, and never longer than `maxWait`: a send stuck behind a dead one goes anyway.
    final class SendTurn: @unchecked Sendable {
        private static let lock = NSLock()
        private static var tails: [String: SendTurn] = [:]
        private static let maxWait: TimeInterval = 10

        private let cid: String
        private var previous: SendTurn?
        private var done = false

        private init(cid: String, previous: SendTurn?) {
            self.cid = cid
            self.previous = previous
        }

        /// The next place in `cid`'s line. Call it at the tap, on the main thread, so the line is the
        /// order the taps happened in.
        static func take(_ cid: String) -> SendTurn {
            lock.withLock {
                let turn = SendTurn(cid: cid, previous: tails[cid])
                tails[cid] = turn
                return turn
            }
        }

        var isDone: Bool { Self.lock.withLock { done } }

        /// Lets the next send in the line go. Safe to call more than once.
        func finish() {
            Self.lock.withLock {
                guard !done else { return }
                done = true
                previous = nil   // a finished turn holds nothing, so the line never grows
                if Self.tails[cid] === self { Self.tails[cid] = nil }
            }
        }

        /// 2026-10-20 (owner): after `FirestoreHub.swapped`. Turns taken on the stuck client end their
        /// lines, so the first send on the fresh client does not sit out `maxWait` behind them.
        static func releaseAll() {
            lock.withLock { tails.removeAll() }
        }

        /// Waits until the send before this one has committed (or given up), at most `maxWait`.
        func waitForPrevious() async {
            let deadline = Date().addingTimeInterval(Self.maxWait)
            while let prev = Self.lock.withLock({ previous }), !prev.isDone, Date() < deadline {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
    }

    /// owner audit 2026-10-06 chat #23: text sends the user deleted before they went out, and the
    /// clientIds whose write has already been handed to the SDK.
    private static let textSendLock = NSLock()
    private static var cancelledTextSends = Set<String>()
    private static var committedTextSends = Set<String>()

    /// owner audit 2026-10-06 chat #23. Deleting an unsent text dropped its bubble and its queue
    /// entry, but a send suspended in this process (offline, waiting inside `sendText`) still wrote
    /// the message when the signal came back. Called by the delete: a send that has not committed
    /// yet now stops at its commit; one whose write the SDK already holds is taken back by deleting
    /// its document (the author may delete their own message; it lives at `messages/{clientId}`).
    static func cancelTextSend(cid: String, clientId: String) {
        let alreadyCommitted = textSendLock.withLock { () -> Bool in
            cancelledTextSends.insert(clientId)
            return committedTextSends.contains(clientId)
        }
        if alreadyCommitted {
            Task { await cancelAnnounced(cid: cid, messageId: clientId) }
        }
    }

    /// Waits for this send's turn, then hands the batch to the SDK unless the send was deleted
    /// meanwhile. The turn is released the moment the SDK holds the write, before the server answers.
    private static func commitTextInTurn(_ batch: WriteBatch, turn: SendTurn, clientId: String?) async throws {
        await turn.waitForPrevious()
        if let clientId {
            let cancelled = textSendLock.withLock { () -> Bool in
                if cancelledTextSends.contains(clientId) { return true }
                committedTextSends.insert(clientId)
                return false
            }
            if cancelled { turn.finish(); return }   // deleted before it went: nothing is written
        }
        // Owner, 2026-10-08: a send the server never answers looked sent forever and woke nothing.
        // After 15s with no answer, while the app is in front, tell the recovery net once. The local
        // write stays queued in the SDK and goes out by itself after recovery: nothing is dropped
        // and nothing is sent twice.
        let answered = StallFlag()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            if !answered.isSet, UIApplication.shared.applicationState == .active {
                debugLog("[Recovery] send unanswered for 15s")
                SessionRecovery.noteStall("send")
            }
        }
        do {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                batch.commit { error in
                    if let error { c.resume(throwing: error) } else { c.resume() }
                }
                turn.finish()   // the SDK holds the write now, in order
            }
            answered.set()
        } catch {
            answered.set()
            // Why the server said no (owner 2026-10-21, first messages vanishing): code 7 is the
            // rules; the text says which (including "evaluation limit").
            let ns = error as NSError
            DiagLog.add("SEND# refused code=\(ns.code) \(ns.localizedDescription.prefix(200))")
            Telemetry.event(.error, component: "send", code: Telemetry.code(error))   // owner 2026-10-21: code only, never the text
            DiagUpload.flag()   // sent within seconds, so the cause can be read the same day
            await MainActor.run { SessionRecovery.noteRefusal(error, "send") }
            throw error
        }
    }

    /// Set once a send's server answer (or error) has arrived; read by the 15s stall watch.
    private final class StallFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    /// Encrypt + send a photo. The JPEG bytes are sealed with Crypto.encryptBytes
    /// and the ciphertext is uploaded to Storage; the server never sees the image.
    /// Downscale + recompress a photo before encrypting/uploading. Cuts upload size
    /// (and failure rate) massively; full-res camera/library photos are huge.
    /// Global Sent Media Quality (Settings > Storage and Data). For photos it only sets where the
    /// HD button starts (see `PhotoQuality`); for video, High is 1080p.
    static var highQualitySends: Bool { PhotoQuality.default == .high }

    /// The photo-SEND compression (thumbnails/stories/wallpapers keep their own explicit calls).
    /// Size and quality come from `PhotoQuality`; an encode over its byte ceiling is redrawn smaller.
    static func sendJPEG(_ data: Data, quality: PhotoQuality = .default) -> Data {
        var side = quality.maxSide
        var out = downscaledJPEG(data, maxDimension: side, quality: quality.jpegQuality)
        while out.count > quality.maxBytes, let next = PhotoQuality.nextSide(after: side) {
            side = next
            out = downscaledJPEG(data, maxDimension: side, quality: quality.jpegQuality)
        }
        return out
    }

    /// ⛔ THE PICTURE THAT TRAVELS WITH THE MESSAGE. About 40px on its long side at low quality is
    /// 600 to 900 bytes of JPEG, so it fits inside the message document beside the caption and is on
    /// the recipient's screen the instant the bubble is — no URL, no download, no auto-download
    /// policy to satisfy. That is the whole of the owner's report (2026-08-25): a spinner on an empty
    /// box until the full file lands.
    ///
    /// The reference goes one further and strips the JPEG's header off the wire, rebuilding it on the
    /// phone, which saves a few hundred more bytes. Not copied: sealed and base64'd this is around a
    /// kilobyte either way, and a hand-rebuilt header is a decode failure waiting to happen.
    ///
    /// Rebuilt from raw pixels like every other send path here, so the camera's metadata does not
    /// ride along inside the preview.
    static func inlineThumb(_ data: Data, maxDimension: CGFloat = 40) -> String? {
        guard let img = UIImage(data: data) else { return nil }
        let longest = max(img.size.width, img.size.height)
        guard longest > 0 else { return nil }
        let scale = min(1, maxDimension / longest)
        let size = CGSize(width: max(1, (img.size.width * scale).rounded()),
                          height: max(1, (img.size.height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1        // 40 POINTS would be 120 pixels on a 3x phone, and three times the bytes
        format.opaque = true    // no alpha channel: this is a JPEG and a photo has no transparency
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            img.draw(in: CGRect(origin: .zero, size: size))
        }
        return small.jpegData(compressionQuality: 0.45)?.base64EncodedString()
    }

    static func downscaledJPEG(_ data: Data, maxDimension: CGFloat = 1600, quality: CGFloat = 0.72) -> Data {
        // The three `?? data` fallbacks used to hand back the ORIGINAL FILE. Photos are normally
        // rebuilt from raw pixels here, which drops the camera's metadata as a side effect — but on
        // those fallback paths the original went out untouched, GPS coordinates and all, the same
        // leak that video had until this session. Rare (an image UIKit cannot decode, or an encode
        // that fails) is not the same as never, and a privacy promise that holds "almost always" is
        // not a privacy promise. `stripped` is the fallback now.
        guard let img = UIImage(data: data) else { return stripped(data) }
        let longEdge = max(img.size.width, img.size.height)
        let scale = min(1, maxDimension / longEdge)
        if scale >= 1 { return img.jpegData(compressionQuality: quality) ?? stripped(data) }
        let newSize = CGSize(width: (img.size.width * scale).rounded(),
                             height: (img.size.height * scale).rounded())
        // ⛔ SCALE 1, NOT THE SCREEN'S (owner, 2026-10-17). With no format the renderer draws at 3x
        // on a modern phone, so "1600" came out as 4800 pixels and a 4032px photo went up BIGGER
        // than it started. `UIImage(data:)` is scale 1, so `img.size` is already pixels.
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        if let alpha = img.cgImage?.alphaInfo {
            format.opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(alpha)
        }
        let resized = UIGraphicsImageRenderer(size: newSize, format: format).image { _ in
            img.draw(in: CGRect(origin: .zero, size: newSize))
        }
        return resized.jpegData(compressionQuality: quality) ?? stripped(data)
    }

    /// Re-write an image file keeping the pixels and dropping everything else.
    ///
    /// Uses ImageIO rather than UIKit precisely because this runs when UIKit has ALREADY failed —
    /// ImageIO reads formats UIImage will not, which is the case that lands here. Copying an image
    /// source to a destination does not carry the source's metadata dictionary across unless it is
    /// asked to, so the location, the device and the timestamps are gone.
    ///
    /// Returns the original ONLY if the file cannot be read as an image at all, in which case it is
    /// not a photo and there is nothing to leak from.
    private static func stripped(_ data: Data) -> Data {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(src),
              let out = CFDataCreateMutable(nil, 0),
              let dest = CGImageDestinationCreateWithData(out, type, 1, nil) else { return data }
        // An empty properties dictionary, not nil: nil means "carry the source's properties over".
        CGImageDestinationAddImageFromSource(dest, src, 0, [:] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return data }
        return out as Data
    }

    /// HOW MANY UPLOADS MAY RUN AT ONCE inside one album.
    ///
    /// Nothing stops a person selecting thirty photos — the grid draws ten and puts "+20" on the
    /// last tile, which is the right behaviour and stays. But thirty simultaneous uploads on mobile
    /// data do not go faster than ten; they share one pipe and make every one of them slower, which
    /// is the opposite of what releasing them together was for.
    ///
    /// ⚠️ The comment beside the album's task group already asserted "our album caps at ten, so
    /// releasing them together sits inside their number". That was an assumption, not a rule —
    /// nothing enforced it anywhere. This is the rule, so the sentence is now true.
    static let maxAlbumUploadsInFlight = 10

    /// ⛔ TEN UPLOADS, TWO DECODES (audit M16). Each album photo is decoded at full size to be
    /// resized, about 48 MB for a 12 MP picture, and all ten tiles used to do it together: over
    /// a gigabyte for a ten-photo album, enough for the system to end the app mid-send. The
    /// uploads still run ten at a time; only the resize waits its turn here.
    actor AlbumEncodeGate {
        static let shared = AlbumEncodeGate(limit: 2)
        private let limit: Int
        private var running = 0
        private var waiting: [CheckedContinuation<Void, Never>] = []
        init(limit: Int) { self.limit = limit }

        /// `work` runs in the caller's task, not on this actor, so two can run side by side.
        static func run<T>(_ work: () -> T) async -> T {
            await shared.acquire()
            let out = work()
            await shared.release()
            return out
        }

        private func acquire() async {
            if running < limit { running += 1; return }
            await withCheckedContinuation { waiting.append($0) }
        }

        private func release() {
            if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }
        }
    }

    /// Pixel size WITHOUT decoding the image.
    ///
    /// An album writes its tile aspects before uploading anything, and `UIImage(data:)` on every
    /// picture just to measure them would decode the whole batch twice. `CGImageSource` reads the
    /// header only. The resize that happens later preserves aspect, so these are the same ratios the
    /// finished grid is solved from.
    static func pixelSize(_ data: Data) -> CGSize? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Double,
              let h = props[kCGImagePropertyPixelHeight] as? Double,
              w > 0, h > 0 else { return nil }
        return CGSize(width: w, height: h)
    }

    /// ⛔ THE MESSAGE IS OUT, SO THE FILE MUST FOLLOW (bug search 2026-11-01). A voice note or file
    /// is written before its upload ends. If that upload failed, Retry and the queue both saw a
    /// message already on the server and stood down, so the other phone spun for ever. This keeps
    /// trying over about four minutes before it gives up.
    private static func retryUpload(_ bytes: Data, to path: String, after first: Error) async throws -> String {
        var last = first
        for wait in [3, 10, 30, 60, 120] as [UInt64] {
            try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
            try Task.checkCancellation()   // a cancelled send does not start its bytes again
            do { return try await uploadEncrypted(bytes, to: path) } catch { last = error }
        }
        DiagLog.add("UPLOAD# gave up after retries: \(path.suffix(24))")
        throw last
    }

    /// FINISH A MEDIA MESSAGE that was written before its bytes existed.
    ///
    /// Every media send now writes its message the instant Send is tapped, so the recipient sees a
    /// real bubble — the waveform, the file name, the blurred photo — while the upload runs. This is
    /// the second write that attaches the media.
    ///
    /// ⚠️ Clearing `uploading` happens HERE, in the same write as the media, and that pairing is not
    /// tidiness: the firestore.rules branch that permits this update requires both, which is what
    /// makes it usable exactly once on a message still waiting for its bytes, and useless for
    /// editing a delivered one.
    private static func attachMedia(_ fields: [String: Any],
                                    to msgRef: DocumentReference,
                                    conv: [String: Any]? = nil,
                                    convRef: DocumentReference? = nil,
                                    cid: String? = nil, clientId: String? = nil) async throws {
        // A send cancelled while its bytes went up attaches nothing: its files and message go.
        let landed = mediaStorageURLs(in: fields)
        if let cid { try await takeDownIfCancelled(cid: cid, messageId: msgRef.documentID, clientId: clientId, landed: landed) }
        var payload = fields
        payload["uploading"] = FieldValue.delete()
        let batch = db.batch()
        batch.updateData(payload, forDocument: msgRef)
        if let conv, let convRef, !conv.isEmpty { batch.updateData(conv, forDocument: convRef) }
        try await batch.commit()
        if let cid { try await takeDownIfCancelled(cid: cid, messageId: msgRef.documentID, clientId: clientId, landed: landed) }
        if let clientId { SendCancel.delivered(clientId) }
    }

    /// `prepared`: `rawData` already went through `sendJPEG` (the thread does it once and shows the
    /// same bytes in the bubble, and a retry resends those bytes), so it is uploaded as it is rather
    /// than decoded and encoded a second time.
    /// 2026-11-14: one poll option's picture. Downscaled to 512px, sealed exactly like a photo in
    /// this chat (1:1 sealed, sealed group sealed for its members, plain group or channel in the
    /// clear) and stored where a photo is, `chat/{cid}/{id}.enc`, under a fresh message-style id.
    /// Uploaded before the poll is sent; the poll's sealed text then carries the url and key.
    /// `prepared`: the composer already made `rawData` the 512px JPEG, so it is not encoded again.
    /// H-77: with `messageId` (the poll's own id, chosen by the composer) the file is
    /// `chat/{cid}/{messageId}.o{slot}.enc`, which the storage rules can tie to the poll's author.
    static func uploadPollImage(cid: String, data rawData: Data, group: [String]?, prepared: Bool = false,
                                messageId: String? = nil, slot: Int = 0) async throws -> PollImage {
        let data = prepared ? rawData : downscaledJPEG(rawData, maxDimension: 512, quality: 0.75)
        guard !data.isEmpty else {
            throw NSError(domain: "Poll", code: 1, userInfo: [NSLocalizedDescriptionKey: "That picture could not be read."])
        }
        var members = await freshGroupMembers(cid, group)
        if members == nil, !cid.contains("_") { members = try await groupDocMembers(cid) }
        let cipher: Data, meta: EncMeta
        if let members {
            (cipher, meta) = try await Crypto.shared.sealBytesForGroup(data, members: members, cid: cid)
        } else {
            (cipher, meta) = try await Crypto.shared.encryptBytes(cid, data)
        }
        let fileId = messageId.map { "\($0).o\(slot)" }
            ?? db.collection("conversations").document(cid).collection("messages").document().documentID
        let url = try await uploadEncrypted(cipher, to: "chat/\(cid)/\(fileId).enc")
        // This phone already has the picture: seed the cache so the bubble draws it at once.
        if let ui = UIImage(data: data) {
            DiskImageCache.shared.store(ui.preparingForDisplay() ?? ui, data: data, for: url, owned: true)
        }
        return PollImage(url: url, enc: meta.isPlain ? nil : meta)
    }

    /// H-77: the message id a poll with pictures was given by its composer, handed to the send.
    @MainActor private static var pollMessageIds: [String: String] = [:]
    @MainActor static func notePollMessageId(_ marker: String, _ mid: String) { pollMessageIds[marker] = mid }
    @MainActor static func takePollMessageId(_ marker: String) -> String? { pollMessageIds.removeValue(forKey: marker) }

    static func sendImage(cid: String, data rawData: Data, replyTo: ReplyRef? = nil, clientId: String? = nil, group: [String]? = nil, viewOnce: Bool = false, caption: String = "", forwarded: Bool = false,
                          quality: PhotoQuality = .default, prepared: Bool = false, quote: String? = nil,
                          capture: ScheduleCapture? = nil, scratch: ScratchCover? = nil,
                          scratchId: String? = nil) async throws {
        if !forwarded { RecentTags.recordSoon(caption) }
        // A Scratch Card photo (2026-11-29) is never also view-once, and publishes no picture of
        // itself to the chat list (see `hidesThumb`): the list would show what the cover hides.
        // `scratchId` (a forward, 2026-11-30 audit A20): the stored cover id as it came, so a cover a
        // later build added survives the forward instead of going out as Plain.
        let scratch: String? = viewOnce ? nil : (scratchId ?? scratch?.rawValue)
        let hidesThumb = viewOnce || scratch != nil   // composer tag suggestions (local)
        // owner 2026-11-28 (Scheduled Messages): with `capture` the photo is sealed and uploaded as
        // always, and the finished message goes to `capture` instead of the chat.
        // A scheduled send (owner 2026-11-28) shows no "sending a photo…": nothing is being sent now.
        let upTok = capture == nil ? UploadActivity.begin(cid, .photo) : nil
        defer { if let upTok { UploadActivity.end(cid, upTok) } }   // "sending a photo…"
        let clientTs = Date().timeIntervalSince1970 * 1000   // captured BEFORE the upload — order is when send was tapped
        let tap = Date(), trace = UploadTrace()             // PHOTO# timings, 2026-10-17
        let data = prepared ? rawData : sendJPEG(rawData, quality: quality)
        var members = await freshGroupMembers(cid, group)   // 2026-09-24 fix-all #111
        if members == nil, !cid.contains("_") { members = try await groupDocMembers(cid) }
        let convRef = db.collection("conversations").document(cid)
        let cipher: Data, meta: EncMeta
        // THE CONVERSATION TOUCH IS NOT A PREREQUISITE OF THE UPLOAD. It only ensures the 1:1 doc
        // carries `users` + `updatedAt`, which the message write needs — not the Storage put. It was
        // awaited inline, so a full round trip stood between the finished ciphertext and the first
        // byte leaving the phone. Started here, awaited just before the batch that actually needs it.
        var ensureConv: Task<Void, Error>?
        if let members {
            (cipher, meta) = try await Crypto.shared.sealBytesForGroup(data, members: members, cid: cid)
        } else {
            (cipher, meta) = try await Crypto.shared.encryptBytes(cid, data)
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            ensureConv = Task {
                try await convRef.setData(["users": [uid, other]], merge: true)   // no `updatedAt` until the message lands (audit H4)
            }
        }
        let encDone = Date()

        let msgRef = convRef.collection("messages").document()

        // THE BYTES GO NOW. Everything below this line — the caption seal, the reply seal, the
        // BlurHash — was computed AFTER the upload returned, and none of it has ever depended on the
        // upload. On a photo with a caption and a reply that is three more seals plus a BlurHash
        // encode (which decodes and downsamples the image again) added onto the end of the slowest
        // step, instead of hidden underneath it. They run together now, so the send costs the upload
        // and not the upload plus the paperwork.
        async let uploadedURL = uploadEncrypted(cipher,
                                                to: "chat/\(cid)/\(msgRef.documentID).enc",
                                                progressId: clientId,
                                                // Where this URL belongs if the app dies before it
                                                // lands — see `PendingUpload`. The photo's own seal
                                                // is already in the message write below, so no enc.
                                                // A scheduled photo has no message to attach to yet
                                                // (owner 2026-11-28): the upload is awaited instead.
                                                attach: capture == nil ? BackgroundUploader.Attach(cid: cid, messageId: msgRef.documentID,
                                                                                                   urlField: "imageUrl", enc: nil) : nil,
                                                trace: trace)

        // Caption travels INSIDE the image message (the caption is the message body) — sealed
        // exactly like a text message.
        var captionCipher = ""
        let trimmedCaption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCaption.isEmpty {
            if let members {
                captionCipher = (try? await Crypto.shared.sealForGroup(trimmedCaption, members: members, cid: cid)) ?? ""
            } else {
                captionCipher = (try? await Crypto.shared.encryptForConversation(cid, trimmedCaption)) ?? ""
            }
        }

        // Encrypt the reply snippet the same way as the conversation (group vs 1:1) —
        // replying to a message WITH a photo, like every standard messenger.
        var replyEnc: [String: Any]?
        if let r = replyTo {
            let rc: Any
            if let members { rc = try await Crypto.shared.sealForGroup(r.text, members: members, cid: cid) }
            else { rc = try await Crypto.shared.encryptForConversation(cid, r.text) }
            var e: [String: Any] = ["id": r.id, "authorId": r.authorId, "text": rc]
            r.addRoot(to: &e)   // the reply chain's first message (group replies, 2026-12-01)
            replyEnc = e
        }

        // BlurHash: a ~28-char sketch of the photo, sealed like the caption, so the recipient's
        // bubble shows a real blurred preview before any bytes download. Computed here, still
        // alongside the upload, rather than after it.
        let sized = UIImage(data: data)
        var blurSealed: String?
        if !viewOnce, let ui = sized, let hash = BlurHash.encode(ui) {
            blurSealed = members != nil
                ? (try? await Crypto.shared.sealForGroup(hash, members: members!, cid: cid))
                : (try? await Crypto.shared.encryptForConversation(cid, hash))
        }
        // And the real one. Same moment, same seal, same reason as the blurhash above — this is just
        // a picture instead of a sketch of one. A view-once photo publishes neither: both are a copy
        // the recipient would keep after the single view is spent.
        var thumbSealed: String?
        if !viewOnce, let tiny = inlineThumb(data) {
            thumbSealed = members != nil
                ? (try? await Crypto.shared.sealForGroup(tiny, members: members!, cid: cid))
                : (try? await Crypto.shared.encryptForConversation(cid, tiny))
        }

        // ⛔ THE MESSAGE IS WRITTEN ONLY AFTER THE UPLOAD HAS FINISHED — owner, 2026-10-10,
        // reversing 2026-08-16: "do not deliver the image while the upload is in progress; the moment
        // it reaches 100%, deliver it". The reference messengers do the same: the sender sees their
        // photo with its progress ring (the optimistic bubble, unchanged), the recipient gets nothing
        // until the bytes are there, and a Cancel before that point sends nothing at all. The old
        // order put a blurred bubble with a spinner on the recipient's phone during the whole upload.
        try await ensureConv?.value
        let url = try await uploadedURL
        if let clientId { await MediaSend.shared.markItemDone(clientId) }
        // Seed the cache with the plaintext image under its URL so when the optimistic bubble
        // reconciles to the server message, SecureImageView renders instantly (no shimmer / re-download).
        // Perf audit 2026-11-11 M10: the SENT bytes go to disk as they are (no decode + re-encode,
        // no second compression of this phone's copy), and the memory copy is decoded here, off
        // the main thread, so the bubble that picks it up draws without decoding on main.
        if let ui = UIImage(data: data) {
            DiskImageCache.shared.store(ui.preparingForDisplay() ?? ui, data: data, for: url, owned: true)
        }

        // The LAST moment Cancel can win: after this the message is committed whole.
        try Task.checkCancellation()
        let batch = db.batch()
        var imgMsg: [String: Any] = [
            "type": "image", "enc": meta.asDict, "text": captionCipher, "imageUrl": url,
            "authorId": uid, "createdAt": FieldValue.serverTimestamp(), "clientTs": clientTs,
        ]
        // The caption's Format spans (owner 2026-12-19, `CaptionFormat`), sealed like the caption.
        if let fmt = await captionFormat(trimmedCaption, members: members, cid: cid) { imgMsg["fmt"] = fmt }
        if let replyEnc { imgMsg["replyTo"] = replyEnc }
        if let clientId { imgMsg["clientId"] = clientId }   // reconcile the optimistic bubble
        if viewOnce { imgMsg["viewOnce"] = true }           // view-once photo
        if let scratch { imgMsg["scratch"] = ScratchCard.wire(id: scratch) }   // Scratch Card (2026-11-29)
        if let o = await sealedOrigin(forwardOriginNow, cid: cid, members: members) { imgMsg["origin"] = o }   // sealed in a sealed chat (bug 3)
        if forwarded {
            imgMsg["forwarded"] = true
            if let fwd = await sealedForwardSource(cid: cid, members: members) { imgMsg["fwd"] = fwd }
        }
        if let ui = sized {                                 // natural aspect ratio
            imgMsg["width"] = Double(ui.size.width); imgMsg["height"] = Double(ui.size.height)
        }
        if let blurSealed, !blurSealed.isEmpty { imgMsg["blurhash"] = blurSealed }
        if let thumbSealed, !thumbSealed.isEmpty { imgMsg["thumb"] = thumbSealed }
        if let quote, QuoteStore.isQid(quote) { imgMsg["quote"] = await quoteWire(quote, cid: cid) }   // a quoted channel post (owner 2026-11-07) + its card's copy (2026-11-19)
        if let capture {   // Schedule Message (owner 2026-11-28): handed over, not written
            capture.take(ServerUnread.mark(imgMsg, group: !cid.contains("_")),
                         summary: (forwarded ? Conversation.forwardMark : "") + (viewOnce ? "View-once photo" : "📷 Photo"),
                         files: ["chat/\(cid)/\(msgRef.documentID).enc"], members: members, mid: msgRef.documentID,
                         conv: hidesThumb ? nil : (["lastImageUrl": url, "lastImageEnc": meta.asDict] as [String: Any]))
            return
        }
        batch.setData(ServerUnread.mark(imgMsg, group: !cid.contains("_")), forDocument: msgRef)
        // A VIEW-ONCE photo publishes NO thumbnail to the conversation doc (audit): lastImageUrl +
        // lastImageEnc are a decryptable copy both sides keep forever.
        var convUpdate: [String: Any] = [
            "lastMessage": (forwarded ? Conversation.forwardMark : "") + (viewOnce ? "View-once photo" : "📷 Photo"),
            "lastSender": uid,
            "updatedAt": FieldValue.serverTimestamp(),
        ]
        if !hidesThumb {
            convUpdate["lastImageUrl"] = url; convUpdate["lastImageEnc"] = meta.asDict
        } else if scratch != nil {
            // A Scratch Card's line reads "📷 Photo", so the list draws whatever picture is left on
            // the doc: an earlier photo stood in for this one (2026-11-29 check). Cleared, as the
            // delete-rebuild path does. (View-once reads "View-once photo", which draws none.)
            convUpdate["lastImageUrl"] = FieldValue.delete()
            convUpdate["lastImageEnc"] = FieldValue.delete()
            convUpdate["lastImages"] = FieldValue.delete()
        }
        if let members {
            ServerUnread.bump(&convUpdate, members: members, me: uid)
        } else {
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            convUpdate["unreadCount.\(other)"] = FieldValue.increment(Int64(1))
        }
        batch.updateData(FirestorePayload.update(convUpdate, "conv"), forDocument: convRef)
        try await commitMediaMessage(batch, cid: cid, msgRef: msgRef, clientId: clientId, whole: true)

        // Hidden diagnostic (owner, 2026-10-17): ms since the send tap for each step. Sizes and
        // times only. -1 means the step was not seen (the background uploader reports no bytes).
        let m = trace.snapshot
        func ms(_ d: Date?) -> Int { d.map { Int($0.timeIntervalSince(tap) * 1000) } ?? -1 }
        let px = sized.map { "\(Int($0.size.width))x\(Int($0.size.height))" } ?? "?"
        DiagLog.add("PHOTO# raw=\(rawData.count) sent=\(cipher.count) px=\(px) enc=\(ms(encDone)) "
                    + "bytes100=\(ms(m.bytes100)) putOK=\(ms(m.putOK)) url=\(ms(m.url)) "
                    + "commit=\(ms(Date())) attempts=\(m.attempts)")
    }

    /// Send 2+ photos as ONE album message (grid + one caption), as standard messengers do. Each photo is
    /// E2EE'd + uploaded separately; a single message doc carries the array of {imageUrl, enc, w, h}.
    /// The `replyTo` map a text writes (`id`, `authorId`, the quote words sealed like the chat), for
    /// any media send (2026-11-22, shared with Android: albums, videos and files lost their reply).
    static func sealedReply(_ r: ReplyRef, cid: String, members: [String]?) async throws -> [String: Any] {
        let rc: Any
        if let members { rc = try await Crypto.shared.sealForGroup(r.text, members: members, cid: cid) }
        else { rc = try await Crypto.shared.encryptForConversation(cid, r.text) }
        var e: [String: Any] = ["id": r.id, "authorId": r.authorId, "text": rc]
        r.addRoot(to: &e)   // the reply chain's first message (group replies, 2026-12-01)
        return e
    }

    static func sendAlbum(cid: String, images: [Data], caption: String, clientId: String? = nil, group: [String]? = nil,
                          quality: PhotoQuality = .default, quote: String? = nil, replyTo: ReplyRef? = nil) async throws {
        RecentTags.recordSoon(caption)   // composer tag suggestions (local)
        let upTok = UploadActivity.begin(cid, .photo); defer { UploadActivity.end(cid, upTok) }   // "sending a photo…"
        let clientTs = Date().timeIntervalSince1970 * 1000   // captured BEFORE the uploads
        var members = await freshGroupMembers(cid, group)   // 2026-09-24 fix-all #111
        if members == nil, !cid.contains("_") { members = try await groupDocMembers(cid) }
        let convRef = db.collection("conversations").document(cid)
        let msgRef = convRef.collection("messages").document()

        // ONCE, NOT PER ITEM — same note as sendMixedAlbum. This upsert lived inside the loop below,
        // so a ten-photo album wrote the same two fields ten times.
        if members == nil {
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            try await convRef.setData(["users": [uid, other]], merge: true)   // no `updatedAt` until the message lands (audit H4)
        }
        // Immutable snapshots for the concurrent tiles: `members` is a `var` and `msgRef` is a
        // Firebase reference, and neither can be captured by them.
        let sealMembers = members
        let msgId = msgRef.documentID

        // Upload + seal every photo (natural aspect kept for the grid). Each item uploads under its
        // own progress key ("clientId#i") — this was the ONE send path that never passed a
        // progressId, which is why an album's ring only ever spun — and in its own child task, so
        // the X on one tile can abort exactly that upload while the rest of the album keeps going.
        //
        // EVERY TILE AT ONCE, AND THIS IS THE PATH THAT MATTERS. ThreadView sends a photos-only
        // album through here and only reaches sendMixedAlbum when a video is in the selection, so
        // this serial loop was the actual cause of "one photo is instant, a group of them you can
        // watch" (owner). The reference app's own ceiling is twelve concurrent uploads and our album
        // caps at ten, so releasing them together sits inside their number.
        //
        // Re-sorted by index afterwards: a task group finishes in whatever order the network feels
        // like, and an album that arrives shuffled is worse than a slow one.
        // ⛔ THE MESSAGE GOES OUT BEFORE THE TILES DO — the last of the five media paths, and the
        // one that gained the most. Every tile had to finish before anything was written, so ONE
        // slow photo held up the whole set and the recipient saw nothing until the last byte of the
        // last picture landed.
        //
        // Aspects are read off the source images first (header only, no decode) so the placeholder
        // grid is solved by the SAME layout, with the SAME ratios, as the album that replaces it.

        let tileWork: Task<[AlbumTile], Error> = Task { try await withThrowingTaskGroup(of: AlbumTile?.self) { group in
            // BOUNDED. Start at most `maxAlbumUploadsInFlight`, then add one more each time a tile
            // finishes, so a thirty-photo album still uploads ten at a time instead of thirty.
            var started = 0
            func startTile(_ i: Int) {
                let raw = images[i]
                group.addTask {
                    // A whole-message Cancel cancels the group; each tile lands on it here.
                    try Task.checkCancellation()
                    let itemKey = clientId.map { MediaSend.itemKey($0, i) }
                    if let itemKey, await MediaSend.shared.isItemCancelled(itemKey) { return nil }
                    // Ten uploads at once, but only two full-size decodes (audit M16).
                    let data = await AlbumEncodeGate.run { sendJPEG(raw, quality: quality) }
                    let cipher: Data, meta: EncMeta
                    if let sealMembers { (cipher, meta) = try await Crypto.shared.sealBytesForGroup(data, members: sealMembers, cid: cid) }
                    else { (cipher, meta) = try await Crypto.shared.encryptBytes(cid, data) }
                    let path = "chat/\(cid)/\(msgId)-\(i).enc"
                    let up: Task<String, Error> = Task { try await uploadEncrypted(cipher, to: path, progressId: itemKey) }
                    if let itemKey { await MediaSend.shared.registerItem(itemKey, up) }
                    let url: String
                    do {
                        url = try await up.value
                        if let itemKey {
                            await MediaSend.shared.finishItem(itemKey)
                            await MediaSend.shared.markItemDone(itemKey)   // this tile's ring comes off NOW
                        }
                    } catch {
                        // THIS tile's X: skip the item, the album goes on without it. Any other failure
                        // (or a whole-message Cancel, which cancels item tasks too) fails the send.
                        if let itemKey, await MediaSend.shared.isItemCancelled(itemKey) { return nil }
                        throw error
                    }
                    // The X can land in the instant the upload completes — honour it even then.
                    if let itemKey, await MediaSend.shared.isItemCancelled(itemKey) { return nil }
                    // Instant reconcile from the bytes that were SENT: caching the camera original
                    // decoded and re-encoded it full size, once per tile, all at the same time.
                    let sent = UIImage(data: data)
                    if let sent { DiskImageCache.shared.store(sent, data: data, for: url, owned: true) }
                    let sz = sent?.size ?? CGSize(width: 1, height: 1)
                    return AlbumTile(index: i, imageUrl: url, imageEnc: meta,
                                     width: Double(sz.width), height: Double(sz.height),
                                     videoUrl: nil, videoEnc: nil, duration: 0)
                }
                started += 1
            }
            // Prime the pipe, then top it up as each one lands.
            while started < images.count && started < maxAlbumUploadsInFlight { startTile(started) }
            var acc: [AlbumTile] = []
            for try await tile in group {
                if let tile { acc.append(tile) }
                if started < images.count { startTile(started) }
            }
            return acc.sorted { $0.index < $1.index }
        } }

        // Caption sealed like a text body (one body for the album).
        var captionCipher = ""
        let trimmed = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            if let members { captionCipher = (try? await Crypto.shared.sealForGroup(trimmed, members: members, cid: cid)) ?? "" }
            else { captionCipher = (try? await Crypto.shared.encryptForConversation(cid, trimmed)) ?? "" }
        }

        // Owner, 2026-10-10: the album reaches the recipient only once EVERY photo has uploaded
        // (see sendImage). Cancelled tiles drop out; all cancelled = nothing is sent at all.
        let tiles = try await tileWork.value
        let items: [[String: Any]] = tiles.map {
            ["imageUrl": $0.imageUrl, "enc": $0.imageEnc.asDict, "width": $0.width, "height": $0.height]
        }
        guard !items.isEmpty else { throw CancellationError() }

        let batch = db.batch()
        var msg: [String: Any] = [
            "type": "album", "albumSizes": tiles.map { [$0.width, $0.height] }, "text": captionCipher, "album": items,
            "authorId": uid, "createdAt": FieldValue.serverTimestamp(), "clientTs": clientTs,
        ]
        // The caption's Format spans (owner 2026-12-19, `CaptionFormat`), sealed like the caption.
        if let fmt = await captionFormat(trimmed, members: members, cid: cid) { msg["fmt"] = fmt }
        // The album's FIRST tile, blurred, for the same reason a photo and now a video carry one:
        // without it the grid falls through to the grey shimmer while its bytes arrive. One hash for
        // the message, matching the model, which holds a single `blurhash` per message.
        if let firstData = images.first, let ui = UIImage(data: firstData), let hash = BlurHash.encode(ui) {
            let sealed = members != nil
                ? (try? await Crypto.shared.sealForGroup(hash, members: members!, cid: cid))
                : (try? await Crypto.shared.encryptForConversation(cid, hash))
            if let sealed, !sealed.isEmpty { msg["blurhash"] = sealed }
        }
        // The same first tile as a real picture instead of a sketch — one per message, matching the
        // model, and drawn on the grid's first cell while every tile's bytes are still coming.
        if let firstData = images.first, let tiny = inlineThumb(firstData) {
            let sealed = members != nil
                ? (try? await Crypto.shared.sealForGroup(tiny, members: members!, cid: cid))
                : (try? await Crypto.shared.encryptForConversation(cid, tiny))
            if let sealed, !sealed.isEmpty { msg["thumb"] = sealed }
        }
        if let clientId { msg["clientId"] = clientId }
        if let replyTo { msg["replyTo"] = try await sealedReply(replyTo, cid: cid, members: members) }   // a reply rides any media (2026-11-22)
        // The LAST moment Cancel can win. Without this, a Cancel that lands while the caption is
        // being sealed still commits, and the album he cancelled appears a minute later anyway.
        try Task.checkCancellation()
        if let quote, QuoteStore.isQid(quote) { msg["quote"] = await quoteWire(quote, cid: cid) }   // a quoted channel post (owner 2026-11-07) + its card's copy (2026-11-19)
        batch.setData(ServerUnread.mark(msg, group: !cid.contains("_")), forDocument: msgRef)
        var convUpdate: [String: Any] = [
            "lastMessage": items.count == 1 ? "📷 Photo" : "📷 \(items.count) Photos", "lastSender": uid,
            "updatedAt": FieldValue.serverTimestamp(),
        ]
        if let first = items.first, let u = first["imageUrl"], let e = first["enc"] {
            convUpdate["lastImageUrl"] = u
            convUpdate["lastImageEnc"] = e
        }
        if items.count > 1 {
            convUpdate["lastImages"] = items.prefix(3).map { ["imageUrl": $0["imageUrl"] as Any, "enc": $0["enc"] as Any] }
        }
        if let members { ServerUnread.bump(&convUpdate, members: members, me: uid) }
        else {
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            convUpdate["unreadCount.\(other)"] = FieldValue.increment(Int64(1))
        }
        batch.updateData(FirestorePayload.update(convUpdate, "conv"), forDocument: convRef)
        try await commitMediaMessage(batch, cid: cid, msgRef: msgRef, clientId: clientId, whole: true)
    }

    // One item to send inside a MIXED album (photos + videos in ONE message group).
    enum AlbumSendItem {
        case image(Data)                                                        // jpeg bytes
        case video(Data, thumbnail: Data, duration: Double, width: Double, height: Double)  // mp4 + poster
    }

    /// Send images AND videos together as ONE album message (standard mixed grouping). Every
    /// item is E2EE'd + uploaded independently, then a single doc carries the mixed array; videos
    /// store {kind:"video", imageUrl=poster, videoUrl, videoEnc, duration}. One caption, one timestamp,
    /// one delivery status — the group never splits into separate messages.
    /// One finished album tile, in a shape a task group can hand back.
    ///
    /// Deliberately NOT the `[String: Any]` the message actually carries: a dictionary of `Any` is
    /// not Sendable, so building it inside the group would not compile. The dictionaries are
    /// assembled from these afterwards, in index order.
    private struct AlbumTile: Sendable {
        let index: Int
        let imageUrl: String
        let imageEnc: EncMeta
        let width: Double
        let height: Double
        /// Present only on a video tile; a photo tile leaves all three nil/zero.
        let videoUrl: String?
        let videoEnc: EncMeta?
        let duration: Double
    }

    static func sendMixedAlbum(cid: String, items: [AlbumSendItem], caption: String,
                               clientId: String? = nil, group: [String]? = nil, forwarded: Bool = false,
                               quality: PhotoQuality = .default, quote: String? = nil, replyTo: ReplyRef? = nil) async throws {
        if !forwarded { RecentTags.recordSoon(caption) }   // composer tag suggestions (local)
        let upKind: UploadActivity.Kind = items.contains { if case .video = $0 { return true }; return false } ? .video : .photo
        let upTok = UploadActivity.begin(cid, upKind); defer { UploadActivity.end(cid, upTok) }   // "sending a video/photo…"
        let clientTs = Date().timeIntervalSince1970 * 1000   // captured BEFORE the uploads
        var members = await freshGroupMembers(cid, group)   // 2026-09-24 fix-all #111
        if members == nil, !cid.contains("_") { members = try await groupDocMembers(cid) }
        let convRef = db.collection("conversations").document(cid)
        let msgRef = convRef.collection("messages").document()

        // ONCE, NOT PER ITEM. This upsert used to live inside `seal`, which is called for every tile
        // in the album — so a ten-photo album made ten identical writes of the same two fields, and
        // a video tile made two of them by itself (poster, then clip). It has nothing to do with the
        // bytes being sealed; it is the 1:1 conversation existing, which is true once for the album.
        if members == nil {
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            try await convRef.setData(["users": [uid, other]], merge: true)   // no `updatedAt` until the message lands (audit H4)
        }

        // IMMUTABLE SNAPSHOTS, taken before the tiles below start running together. `members` is a
        // `var` and `msgRef` is a Firebase reference; neither can be captured by the concurrent
        // closures. Everything the tiles need is a plain value from here on.
        let sealMembers = members
        let msgId = msgRef.documentID

        @Sendable func seal(_ data: Data) async throws -> (Data, EncMeta) {
            if let sealMembers { return try await Crypto.shared.sealBytesForGroup(data, members: sealMembers, cid: cid) }
            return try await Crypto.shared.encryptBytes(cid, data)
        }

        // Per-item progress keys and per-item cancellable uploads, exactly as sendAlbum does them —
        // see the note there. A video item's poster is quick and unkeyed; the clip itself carries
        // the item's progress key, so the tile's ring fills with the part that takes the time.
        // EVERY TILE AT ONCE. This was a plain `for` loop — seal, upload, wait, next — so a five-photo
        // album made five transfers end to end while a single photo (one transfer) looked instant.
        // That is exactly what the owner saw: "single photo you can't catch the ring, a group you
        // can". Nothing in the loop ever depended on the tile before it. The FORWARD path in this
        // same file was parallelised for this reason and says so; sending was never given the same
        // treatment.
        //
        // Indexed and re-sorted afterwards, because a task group finishes in whatever order the
        // network feels like and an album that arrives shuffled is worse than a slow one — the same
        // rule the forward path already follows.
        //
        // Cancellation is unchanged in meaning: a tile that was X'd returns nil and is dropped, and
        // anything that throws cancels its siblings and propagates, so a partial album still cannot
        // be delivered.
        let tiles: [AlbumTile] = try await withThrowingTaskGroup(of: AlbumTile?.self) { group in
            for (i, item) in items.enumerated() {
                group.addTask {
                    try Task.checkCancellation()
                    let itemKey = clientId.map { MediaSend.itemKey($0, i) }
                    if let itemKey, await MediaSend.shared.isItemCancelled(itemKey) { return nil }
                    /// One upload as a child task filed under this item's key, so the tile's X can abort
                    /// exactly this transfer. Returns nil when the item was X'd (skip it); rethrows all else.
                    func uploadItem(_ cipher: Data, _ suffix: String, keyed: Bool) async throws -> String? {
                        let up: Task<String, Error> = Task {
                            try await uploadEncrypted(cipher, to: "chat/\(cid)/\(msgId)-\(suffix).enc",
                                                      progressId: keyed ? itemKey : nil)
                        }
                        if let itemKey { await MediaSend.shared.registerItem(itemKey, up) }
                        do {
                            let url = try await up.value
                            if let itemKey { await MediaSend.shared.finishItem(itemKey) }
                            // Done = the KEYED transfer only. A video item uploads its poster first through
                            // this same func with keyed=false — marking that would kill the ring before the
                            // clip, the part the ring is FOR, had sent its first byte.
                            if keyed, let itemKey { await MediaSend.shared.markItemDone(itemKey) }
                            if let itemKey, await MediaSend.shared.isItemCancelled(itemKey) { return nil }
                            return url
                        } catch {
                            if let itemKey, await MediaSend.shared.isItemCancelled(itemKey) { return nil }
                            throw error
                        }
                    }
                    switch item {
                    case .image(let raw):
                        let data = await AlbumEncodeGate.run { sendJPEG(raw, quality: quality) }   // audit M16
                        let (cipher, meta) = try await seal(data)
                        guard let url = try await uploadItem(cipher, "\(i)", keyed: true) else { return nil }
                        let sent = UIImage(data: data)   // the sent bytes, not the original (see sendAlbum)
                        if let sent { DiskImageCache.shared.store(sent, data: data, for: url, owned: true) }
                        let sz = sent?.size ?? CGSize(width: 1, height: 1)
                        return AlbumTile(index: i, imageUrl: url, imageEnc: meta,
                                         width: Double(sz.width), height: Double(sz.height),
                                         videoUrl: nil, videoEnc: nil, duration: 0)
                    case .video(let mp4, let thumb, let duration, let w, let h):
                        // Poster thumbnail (shown in the grid) + the encrypted video clip.
                        let thumbJpeg = downscaledJPEG(thumb)
                        let (thumbCipher, thumbMeta) = try await seal(thumbJpeg)
                        guard let thumbUrl = try await uploadItem(thumbCipher, "\(i)-thumb", keyed: false) else { return nil }
                        if let ui = UIImage(data: thumb) { DiskImageCache.shared.store(ui, for: thumbUrl, owned: true) }
                        let (vidCipher, vidMeta) = try await seal(mp4)
                        guard let vidUrl = try await uploadItem(vidCipher, "\(i)-video", keyed: true) else { return nil }
                        // KEEP THE SENDER'S OWN COPY, like sendVideo does (audit). The mailman model has the
                        // recipient DELETE the server object once they've watched it, which is only safe
                        // because the sender kept a local copy — sendVideo stores one, this path did not, so
                        // the sender's own album video 404'd forever after the other side pressed play (and
                        // forwarding that album failed for good). Keyed by the synthetic album-child id the
                        // viewer and cache use: "<parentId>-<index>".
                        guard VideoCache.store(mp4, for: "\(msgId)-\(i)") else { throw VideoCache.NoRoomError() }
                        return AlbumTile(index: i, imageUrl: thumbUrl, imageEnc: thumbMeta,
                                         width: w, height: h,
                                         videoUrl: vidUrl, videoEnc: vidMeta, duration: duration)
                    }
                }
            }
            var acc: [AlbumTile] = []
            for try await tile in group { if let tile { acc.append(tile) } }
            return acc
        }
        .sorted { $0.index < $1.index }

        // The dictionaries, built here rather than in the group, because `[String: Any]` is not
        // Sendable. Order is the album's own order, restored by the sort above.
        let out: [[String: Any]] = tiles.map { t in
            guard let vurl = t.videoUrl, let venc = t.videoEnc else {
                return ["kind": "image", "imageUrl": t.imageUrl, "enc": t.imageEnc.asDict,
                        "width": t.width, "height": t.height]
            }
            return ["kind": "video", "imageUrl": t.imageUrl, "enc": t.imageEnc.asDict,
                    "videoUrl": vurl, "videoEnc": venc.asDict, "duration": MediaDuration.clean(t.duration) ?? 0,
                    "width": t.width, "height": t.height]
        }
        let videoCount = tiles.filter { $0.videoUrl != nil }.count
        let photoCount = tiles.count - videoCount

        // Every tile was X'd → there is no album left to send.
        guard !out.isEmpty else { throw CancellationError() }

        var captionCipher = ""
        let trimmed = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            if let members { captionCipher = (try? await Crypto.shared.sealForGroup(trimmed, members: members, cid: cid)) ?? "" }
            else { captionCipher = (try? await Crypto.shared.encryptForConversation(cid, trimmed)) ?? "" }
        }

        let batch = db.batch()
        var msg: [String: Any] = [
            "type": "album", "album": out, "text": captionCipher,
            "authorId": uid, "createdAt": FieldValue.serverTimestamp(), "clientTs": clientTs,
        ]
        // The caption's Format spans (owner 2026-12-19, `CaptionFormat`), sealed like the caption.
        if let fmt = await captionFormat(trimmed, members: members, cid: cid) { msg["fmt"] = fmt }
        // The album's FIRST tile, blurred, for the same reason a photo and now a video carry one:
        // without it the grid falls through to the grey shimmer while its bytes arrive. One hash for
        // the message, matching the model, which holds a single `blurhash` per message.
        let firstTile: Data? = items.first.flatMap { item in
            switch item {
            case .image(let d): return d
            case .video(_, let thumbnail, _, _, _): return thumbnail
            }
        }
        if let firstTile, let ui = UIImage(data: firstTile), let hash = BlurHash.encode(ui) {
            let sealed = members != nil
                ? (try? await Crypto.shared.sealForGroup(hash, members: members!, cid: cid))
                : (try? await Crypto.shared.encryptForConversation(cid, hash))
            if let sealed, !sealed.isEmpty { msg["blurhash"] = sealed }
        }
        // And as a picture. `firstTile` is already a photo or a video's poster, so one call covers
        // a mixed album the same way the hash above does.
        if let firstTile, let tiny = inlineThumb(firstTile) {
            let sealed = members != nil
                ? (try? await Crypto.shared.sealForGroup(tiny, members: members!, cid: cid))
                : (try? await Crypto.shared.encryptForConversation(cid, tiny))
            if let sealed, !sealed.isEmpty { msg["thumb"] = sealed }
        }
        if let clientId { msg["clientId"] = clientId }
        if let replyTo { msg["replyTo"] = try await sealedReply(replyTo, cid: cid, members: members) }   // a reply rides any media (2026-11-22)
        if forwarded {
            msg["forwarded"] = true
            if let fwd = await sealedForwardSource(cid: cid, members: members) { msg["fwd"] = fwd }
        }
        // The LAST moment Cancel can win — same line, same reason as sendAlbum's.
        try Task.checkCancellation()
        if let quote, QuoteStore.isQid(quote) { msg["quote"] = await quoteWire(quote, cid: cid) }   // a quoted channel post (owner 2026-11-07) + its card's copy (2026-11-19)
        batch.setData(ServerUnread.mark(msg, group: !cid.contains("_")), forDocument: msgRef)
        // Chat-list preview: describe the mix (counts reflect what actually shipped, X'd tiles out).
        let preview: String = {
            if videoCount > 0 && photoCount > 0 { return "🎬 \(out.count) Media" }
            if videoCount > 0 { return "🎥 \(videoCount) Video\(videoCount > 1 ? "s" : "")" }
            return "📷 \(photoCount) Photos"
        }()
        var convUpdate: [String: Any] = [
            "lastMessage": (forwarded ? Conversation.forwardMark : "") + preview, "lastSender": uid, "updatedAt": FieldValue.serverTimestamp(),
        ]
        // Refresh the chat-list thumbnail (photo parity with sendImage): first image in the mix,
        // else the first video's poster — both carry {imageUrl, enc}, which is all the list needs.
        if let firstThumb = out.first(where: { ($0["kind"] as? String) == "image" }) ?? out.first,
           let u = firstThumb["imageUrl"], let e = firstThumb["enc"] {
            convUpdate["lastImageUrl"] = u
            convUpdate["lastImageEnc"] = e
            // The list's overlapped stack (owner, 2026-10-04): that same first picture, then the
            // next ones, 3 at most. Only the cover pictures: {imageUrl, enc}, nothing playable.
            let rest = out.filter { ($0["imageUrl"] as? String) != (u as? String) }
            convUpdate["lastImages"] = ([firstThumb] + rest).prefix(3).compactMap { t -> [String: Any]? in
                guard let tu = t["imageUrl"], let te = t["enc"] else { return nil }
                return ["imageUrl": tu, "enc": te]
            }
        }
        if let members { ServerUnread.bump(&convUpdate, members: members, me: uid) }
        else {
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            convUpdate["unreadCount.\(other)"] = FieldValue.increment(Int64(1))
        }
        batch.updateData(FirestorePayload.update(convUpdate, "conv"), forDocument: convRef)
        try await commitMediaMessage(batch, cid: cid, msgRef: msgRef, clientId: clientId, whole: true)
    }

    /// Encrypt + send a voice note. Same E2EE pipeline as photos: the m4a bytes
    /// are sealed and the ciphertext uploaded; the server never hears the audio.
    static func sendAudio(cid: String, data: Data, duration: Double, waveform: [Int] = [], replyTo: ReplyRef? = nil, clientId: String? = nil, group: [String]? = nil, forwarded: Bool = false, viewOnce: Bool = false) async throws {
        let clientTs = Date().timeIntervalSince1970 * 1000   // captured BEFORE the upload
        var members = await freshGroupMembers(cid, group)   // 2026-09-24 fix-all #111
        if members == nil, !cid.contains("_") { members = try await groupDocMembers(cid) }
        let convRef = db.collection("conversations").document(cid)
        let cipher: Data, meta: EncMeta
        if let members {
            (cipher, meta) = try await Crypto.shared.sealBytesForGroup(data, members: members, cid: cid)
        } else {
            (cipher, meta) = try await Crypto.shared.encryptBytes(cid, data)
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            try await convRef.setData(["users": [uid, other]], merge: true)   // no `updatedAt` until the message lands (audit H4)
        }

        // One fixed address, as text (bug search 2026-11-01): an offline send and its auto-retry each
        // made a new id, so the other phone got the note twice.
        let msgRef = textMessageRef(convRef, clientId: clientId)
        // Persist the plaintext I just recorded so playing my OWN note NEVER downloads+decrypts (the
        // "loading" spin). Store under BOTH keys the bubble can be identified by: the FINAL message id
        // (== the server doc id the reconciled bubble carries) AND the clientId (the optimistic bubble,
        // and a belt in case reconcile timing differs). VoiceMessageView.load() checks both.
        // NOT for a one-time note: the sender's pill is inert (senders cannot replay, same rule as
        // the view-once photo), so caching our own plaintext would be a copy nobody can reach kept
        // for no one.
        if !viewOnce {
            AudioCache.store(data, for: msgRef.documentID)
            if let clientId { AudioCache.store(data, for: clientId) }
        }
        // ⛔ VOICE: THE SOUND GOES UP FIRST, THE MESSAGE AFTER (owner 2026-11-06, the long-standing
        // "voice note keeps loading"). Written first, the note reached the other phone before its
        // file and showed a loading spinner there until the upload landed (about a second on his
        // Pixel recording, longer on a slow network, forever if it failed). A note is small, so it
        // uploads in about a second; the sender's own bubble shows the clock meanwhile, and the other
        // phone only ever gets a note that plays. Photos and videos keep the message-first order
        // (the poster and progress matter there, see sendImage); this is for voice only, the same as
        // the Android app. The Storage rule checks membership from the path, not the message.
        let audioPath = "chat/\(cid)/\(msgRef.documentID).m4a.enc"
        let url: String
        do { url = try await uploadEncrypted(cipher, to: audioPath, progressId: clientId) }
        catch { url = try await retryUpload(cipher, to: audioPath, after: error) }

        // Encrypt the reply snippet the same way as the conversation (group vs 1:1).
        var replyEnc: [String: Any]?
        if let r = replyTo {
            let rc: Any
            if let members { rc = try await Crypto.shared.sealForGroup(r.text, members: members, cid: cid) }
            else { rc = try await Crypto.shared.encryptForConversation(cid, r.text) }
            var e: [String: Any] = ["id": r.id, "authorId": r.authorId, "text": rc]
            r.addRoot(to: &e)   // the reply chain's first message (group replies, 2026-12-01)
            replyEnc = e
        }

        let batch = db.batch()
        var msg: [String: Any] = [
            // A one-time note carries NO waveform, the same instinct as the view-once photo
            // skipping its blurhash: the preview machinery must not keep a shape of something
            // meant to exist for one listen.
            // Cleaned (audit C2 check): the rules now refuse a duration that is not a real length.
            "type": "audio", "duration": MediaDuration.clean(duration) ?? 0, "waveform": viewOnce ? [] : waveform,
            "enc": meta.asDict, "text": "", "authorId": uid, "createdAt": FieldValue.serverTimestamp(),
            "clientTs": clientTs, "audioUrl": url,
        ]
        if let clientId { msg["clientId"] = clientId }   // reconcile the optimistic bubble in place
        if let replyEnc { msg["replyTo"] = replyEnc }    // voice notes can be replies too (Bug 1)
        if let o = await sealedOrigin(forwardOriginNow, cid: cid, members: members) { msg["origin"] = o }   // sealed in a sealed chat (bug 3)
        if forwarded {
            msg["forwarded"] = true
            if let fwd = await sealedForwardSource(cid: cid, members: members) { msg["fwd"] = fwd }
        }
        if viewOnce { msg["viewOnce"] = true }           // one-time voice (same field the photo uses)
        batch.setData(ServerUnread.mark(msg, group: !cid.contains("_")), forDocument: msgRef)
        var convUpdate: [String: Any] = [
            // Length rides inside the marker ("🎤 Voice message · 0:53") so the chat list
            // can show it without a schema change; old plain markers still parse (prefix match).
            "lastMessage": (forwarded ? Conversation.forwardMark : "") + (viewOnce ? "🎤 One-time voice message"
                                    : "🎤 Voice message · " + voiceDurationLabel(duration)),
            "lastSender": uid,
            "updatedAt": FieldValue.serverTimestamp(),
        ]
        if let members {
            ServerUnread.bump(&convUpdate, members: members, me: uid)
        } else {
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            convUpdate["unreadCount.\(other)"] = FieldValue.increment(Int64(1))
        }
        batch.updateData(FirestorePayload.update(convUpdate, "conv"), forDocument: convRef)
        try await commitMediaMessage(batch, cid: cid, msgRef: msgRef, clientId: clientId, whole: true)
    }

    /// Encrypt + send a VIDEO message. Same E2EE pipeline as photos: the transcoded mp4
    /// AND its thumbnail are sealed separately; the server stores only ciphertext. The
    /// thumbnail rides on the message (and the chat-list preview) so bubbles render
    /// instantly without downloading the video.
    /// PHASE ONE OF A VIDEO SEND: the message, written before the clip it describes even exists.
    ///
    /// ⛔ WHY THIS IS SPLIT OFF FROM `sendVideo` (owner, 2026-08-25: "when someone sends something I
    /// see nothing until it downloads"). A video is TRANSCODED before it can be sent, and he timed
    /// that at 3.88 seconds on an eighteen second clip. `sendVideo` cannot be called until the
    /// transcode finishes, so for those seconds the RECIPIENT had nothing whatsoever — no bubble, no
    /// poster, no progress. The sender's own optimistic bubble hid that from the person sending.
    ///
    /// Everything the recipient needs to draw the real bubble exists BEFORE the transcode starts: the
    /// poster frame, the duration, the pixel size, the caption, the inline thumbnail. So it all goes
    /// out here, and `attachVideo` hangs the clip on it afterwards. That is the same two-phase shape
    /// `sendImage` has used since 2026-08-16, through the same rules branch.
    ///
    /// ⚠️ THE MESSAGE HAS NO `enc` UNTIL PHASE TWO. `enc` on a video message is the CLIP's seal, and
    /// there is no clip yet. `pendingMediaKind` keys on a missing `videoUrl`, not on `enc`, so the
    /// bubble is correct in the gap.
    ///
    /// Returns the message id, which `attachVideo` needs. A send that dies between the two phases
    /// must call `cancelAnnounced`, or the recipient is left with a bubble that never fills.
    static func announceVideo(cid: String, poster: Data, duration: Double, width: Double, height: Double,
                              caption: String = "", clientId: String? = nil, group: [String]? = nil,
                              forwarded: Bool = false, quote: String? = nil, replyTo: ReplyRef? = nil,
                              viewOnce: Bool = false) async throws -> String {
        let clientTs = Date().timeIntervalSince1970 * 1000   // when SEND was tapped, not when it landed
        var members = await freshGroupMembers(cid, group)   // 2026-09-24 fix-all #111
        if members == nil, !cid.contains("_") { members = try await groupDocMembers(cid) }
        var captionCipher = ""
        let trimmedCaption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCaption.isEmpty {
            if let m = members { captionCipher = (try? await Crypto.shared.sealForGroup(trimmedCaption, members: m, cid: cid)) ?? "" }
            else { captionCipher = (try? await Crypto.shared.encryptForConversation(cid, trimmedCaption)) ?? "" }
        }
        let convRef = db.collection("conversations").document(cid)
        let msgRef = convRef.collection("messages").document()
        var ensureConv: Task<Void, Error>?
        let thCipher: Data, thMeta: EncMeta
        if let members {
            (thCipher, thMeta) = try await Crypto.shared.sealBytesForGroup(poster, members: members, cid: cid)
        } else {
            (thCipher, thMeta) = try await Crypto.shared.encryptBytes(cid, poster)
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            ensureConv = Task {
                try await convRef.setData(["users": [uid, other]], merge: true)   // no `updatedAt` until the message lands (audit H4)
            }
        }
        // The poster is a few KB and it is the only upload standing between the tap and the bubble
        // appearing on the other phone. The clip, which is the slow one, has not even been compressed
        // yet — that runs while this is in flight.
        let thumbUrl = try await uploadEncrypted(thCipher, to: "chat/\(cid)/\(msgRef.documentID).thumb.enc")
        try await ensureConv?.value
        // Seed the cache so the sender's optimistic bubble reconciles with no shimmer (photo parity).
        if let ui = UIImage(data: poster) { DiskImageCache.shared.store(ui, for: thumbUrl, owned: true) }

        var msg: [String: Any] = [
            "type": "video",
            "thumbUrl": thumbUrl, "thumbEnc": thMeta.asDict,
            // Cleaned (audit C2 check): the rules now refuse a duration that is not a real length.
            "duration": MediaDuration.clean(duration) ?? 0, "width": width, "height": height,
            "text": captionCipher, "authorId": uid, "createdAt": FieldValue.serverTimestamp(),
            "clientTs": clientTs, "uploading": true,
        ]
        // The caption's Format spans (owner 2026-12-19, `CaptionFormat`), sealed like the caption.
        if let fmt = await captionFormat(trimmedCaption, members: members, cid: cid) { msg["fmt"] = fmt }
        // A VIEW-ONCE VIDEO (owner 2026-11-29) carries the photo's fields: `viewOnce: true`, no
        // caption, no blurred sketch and no inline thumbnail (nothing of it shows before the one
        // view), and no chat-list picture.
        if viewOnce { msg["viewOnce"] = true; msg["text"] = "" }
        if !viewOnce, let posterImage = UIImage(data: poster), let hash = BlurHash.encode(posterImage) {
            let sealed = members != nil
                ? (try? await Crypto.shared.sealForGroup(hash, members: members!, cid: cid))
                : (try? await Crypto.shared.encryptForConversation(cid, hash))
            if let sealed, !sealed.isEmpty { msg["blurhash"] = sealed }
        }
        // The picture that needs no download at all — see `inlineThumb`. It matters most here: even
        // the poster above has to be fetched before it can be drawn, and this does not.
        if !viewOnce, let tiny = inlineThumb(poster) {
            let sealed = members != nil
                ? (try? await Crypto.shared.sealForGroup(tiny, members: members!, cid: cid))
                : (try? await Crypto.shared.encryptForConversation(cid, tiny))
            if let sealed, !sealed.isEmpty { msg["thumb"] = sealed }
        }
        if let clientId { msg["clientId"] = clientId }
        if let replyTo { msg["replyTo"] = try await sealedReply(replyTo, cid: cid, members: members) }   // a reply rides any media (2026-11-22)
        if let o = await sealedOrigin(forwardOriginNow, cid: cid, members: members) { msg["origin"] = o }   // sealed in a sealed chat (bug 3)
        if forwarded {
            msg["forwarded"] = true
            if let fwd = await sealedForwardSource(cid: cid, members: members) { msg["fwd"] = fwd }
        }

        let batch = db.batch()
        if let quote, QuoteStore.isQid(quote) { msg["quote"] = await quoteWire(quote, cid: cid) }   // a quoted channel post (owner 2026-11-07) + its card's copy (2026-11-19)
        batch.setData(ServerUnread.mark(msg, group: !cid.contains("_")), forDocument: msgRef)
        var convUpdate: [String: Any] = [
            "lastMessage": (forwarded ? Conversation.forwardMark : "")
                + (viewOnce ? "View-once video" : "🎥 Video · " + voiceDurationLabel(duration)),
            "lastSender": uid,
            "updatedAt": FieldValue.serverTimestamp(),
        ]
        if !viewOnce { convUpdate["lastImageUrl"] = thumbUrl; convUpdate["lastImageEnc"] = thMeta.asDict }
        if let members {
            ServerUnread.bump(&convUpdate, members: members, me: uid)
        } else {
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            convUpdate["unreadCount.\(other)"] = FieldValue.increment(Int64(1))
        }
        batch.updateData(FirestorePayload.update(convUpdate, "conv"), forDocument: convRef)
        try await commitMediaMessage(batch, cid: cid, msgRef: msgRef, clientId: clientId, whole: false)
        return msgRef.documentID
    }

    /// PHASE TWO: the clip itself, sealed and uploaded, hung on the message `announceVideo` wrote.
    /// The recipient has been looking at that bubble, with its real picture in it, for the whole of
    /// the transcode and this upload.
    static func attachVideo(cid: String, messageId: String, video: Data,
                            clientId: String? = nil, group: [String]? = nil,
                            videoFile: URL? = nil) async throws {
        // VIDEO# timings (owner 2026-11-13: "uploading takes more time"). Telemetry showed a 3.1 MB
        // clip taking 5.7 s while a 68 MB one moved at ~6 MB/s, so a fixed cost hides in one step.
        // Times only, never content or keys.
        let t0 = Date(), trace = UploadTrace()
        func ms(_ d: Date?) -> String { d.map { String(Int($0.timeIntervalSince(t0) * 1000)) } ?? "-" }
        var members = await freshGroupMembers(cid, group)   // 2026-09-24 fix-all #111
        if members == nil, !cid.contains("_") { members = try await groupDocMembers(cid) }
        let tMembers = Date()
        let msgRef = db.collection("conversations").document(cid).collection("messages").document(messageId)
        // Mailman model: the SENDER's copy lives on their own device from day one — the server object
        // exists only to deliver, and the recipient deletes it on pickup. Stored before the upload so
        // it survives a send that never completes. If it did not land, stop here: delivering a clip
        // the recipient will delete on pickup, with no copy on this phone, loses it for good.
        guard storeOwnVideo(video, file: videoFile, for: messageId) else { throw VideoCache.NoRoomError() }
        let tStored = Date()
        // encV 2 (chunked, plays while downloading) behind the `chunkedVideo` switch; else v1 as before.
        let (cipher, meta) = try await Crypto.shared.encryptVideo(cid, video, members: members)
        let tSealed = Date()
        // Cancelled while it compressed: the clip never goes up (the message comes down).
        try await takeDownIfCancelled(cid: cid, messageId: messageId, clientId: clientId)
        let url = try await uploadEncrypted(cipher, to: "chat/\(cid)/\(messageId).mp4.enc",
                                            progressId: clientId,
                                            // ⚠️ `enc` RIDES ALONG HERE and nowhere else: a video's
                                            // clip is sealed separately from its poster, so phase
                                            // one had nothing to write. A resume must carry both or
                                            // the clip arrives undecryptable.
                                            attach: .init(cid: cid, messageId: messageId,
                                                          urlField: "videoUrl", enc: meta),
                                            trace: trace)
        // The clip has landed — the ring comes off here rather than when the message commits, the
        // same reasoning the photo path spells out.
        if let clientId { await MediaSend.shared.markItemDone(clientId) }
        // `enc` rides along because phase one had no clip to seal. The rules' finish-an-upload branch
        // names both fields.
        let tUploaded = Date()
        try await attachMedia(["videoUrl": url, "enc": meta.asDict], to: msgRef, cid: cid, clientId: clientId)
        let m = trace.snapshot
        let steps = ["members": ms(tMembers), "stored": ms(tStored), "sealed": ms(tSealed),
                     "bytes100": ms(m.bytes100), "putOK": ms(m.putOK), "url": ms(tUploaded),
                     "written": ms(Date()), "tries": String(m.attempts),
                     "mb": String(format: "%.1f", Double(video.count) / 1_048_576),
                     "group": members == nil ? "0" : "1"]
        DiagLog.add("VIDEO# " + steps.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        Telemetry.event(.info, component: "media", code: "video_steps", detail: steps)
    }

    /// The sender's own copy of a clip, for `attachVideo` (Speed 2026-12-02). When the send already
    /// holds the very same bytes in a file (its retry copy), the copy is a CLONE of that file: on
    /// APFS a copy inside the app's container writes no bytes, and `VideoCache.adopt` then renames
    /// it into place. It used to write the whole clip out again, tens of MB on a long video, while
    /// the upload waited. Same size or nothing: a file that does not match takes the old full write.
    private static func storeOwnVideo(_ video: Data, file: URL?, for messageId: String) -> Bool {
        if let file,
           let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size == video.count {
            let clone = FileManager.default.temporaryDirectory
                .appendingPathComponent("vclone-\(UUID().uuidString).mp4")
            if (try? FileManager.default.copyItem(at: file, to: clone)) != nil {
                if VideoCache.adopt(clone, for: messageId) != nil { return true }
                try? FileManager.default.removeItem(at: clone)
            }
        }
        return VideoCache.store(video, for: messageId)
    }

    /// A video announced but never delivered — the transcode failed, the clip was over the limit, the
    /// upload died. Without this the recipient keeps a bubble that spins for ever. Hard delete, which
    /// the rules allow the author of a message to do. The server takes it off the unread counts
    /// (`uncountRemovedMessage`); the row is put back here, or the other person keeps a dead "Video".
    /// Its files go first (owner 2026-11-22, cancel of an uploading playlist): the ones the message
    /// names, `landed`, and what this send (`clientId`) already put up. Before the message, because
    /// the Storage rule and `mediaSign` both read it to see that I wrote it. Best-effort.
    static func cancelAnnounced(cid: String, messageId: String, clientId: String? = nil,
                                landed: [String] = []) async {
        let ref = db.collection("conversations").document(cid).collection("messages").document(messageId)
        var files = landed
        if let snap = try? await ref.getDocument() { files += mediaStorageURLs(in: snap.data()) }
        if let clientId { files += SendCancel.landed(clientId) }
        await withTaskGroup(of: Void.self) { group in
            for u in Set(files) {
                group.addTask {
                    if R2Media.isRef(u) { try? await R2Media.delete(u) }
                    else { try? await Storage.storage().safeReference(forURL: u)?.delete() }
                }
            }
        }
        try? await ref.delete()
        await clearSummaryIfNewest(cid: cid, deletedId: messageId)
    }

    /// True when the person cancelled this send: nothing more of it may be written.
    static func stopIfCancelled(_ clientId: String?) throws {
        if SendCancel.isCancelled(clientId) { throw CancellationError() }
    }

    /// After a write or an upload: a send cancelled meanwhile takes its message down and stops.
    static func takeDownIfCancelled(cid: String, messageId: String, clientId: String?,
                                    landed: [String] = []) async throws {
        guard let clientId, SendCancel.isCancelled(clientId) else { return }
        await cancelAnnounced(cid: cid, messageId: messageId, clientId: clientId, landed: landed)
        SendCancel.takenDown(clientId)
        throw CancellationError()
    }

    /// Every media message is written through here (owner 2026-11-22). A cancelled send writes
    /// nothing. The id is filed BEFORE the write, so Cancel can take the message down at once and a
    /// relaunch still can; a Cancel that lands during the write takes it down right after.
    /// `whole`: the message already carries its media (photo, album, voice, GIF), so it is done.
    static func commitMediaMessage(_ batch: WriteBatch, cid: String, msgRef: DocumentReference,
                                   clientId: String?, whole: Bool) async throws {
        try stopIfCancelled(clientId)
        if let clientId {
            SendCancel.noteMessage(clientId, cid: cid, messageId: msgRef.documentID)
            await MediaSend.shared.noteAnnounced(clientId, messageId: msgRef.documentID)
        }
        try await batch.commit()
        try await takeDownIfCancelled(cid: cid, messageId: msgRef.documentID, clientId: clientId)
        if whole, let clientId { SendCancel.delivered(clientId) }
    }

    /// Launch: messages cancelled sends had written just before the app died (see `SendCancel`).
    /// The delete waits in Firestore's own queue behind the write it undoes, so order holds.
    static func takeDownCancelledSends() async {
        for s in SendCancel.writtenByCancelled() {
            await cancelAnnounced(cid: s.cid, messageId: s.mid)
            SendCancel.takenDown(s.clientId)
        }
    }

    static func sendVideo(cid: String, video: Data, thumbnail: Data, duration: Double,
                          width: Double, height: Double, caption: String = "", clientId: String? = nil, group: [String]? = nil, forwarded: Bool = false,
                          quote: String? = nil, replyTo: ReplyRef? = nil,
                          capture: ScheduleCapture? = nil, viewOnce: Bool = false) async throws {
        if !forwarded { RecentTags.recordSoon(caption) }   // composer tag suggestions (local)
        // owner 2026-11-28 (Scheduled Messages): with `capture` the WHOLE clip is uploaded first
        // and the finished message (with its videoUrl) goes to `capture`, not the chat.
        // A scheduled send (owner 2026-11-28) shows no "sending a video…": nothing is being sent now.
        let upTok = capture == nil ? UploadActivity.begin(cid, .video) : nil
        defer { if let upTok { UploadActivity.end(cid, upTok) } }   // "sending a video…"
        let clientTs = Date().timeIntervalSince1970 * 1000   // captured BEFORE the upload
        var members = await freshGroupMembers(cid, group)   // 2026-09-24 fix-all #111
        if members == nil, !cid.contains("_") { members = try await groupDocMembers(cid) }
        // Caption travels INSIDE the video message (sealed like a text message), same as images.
        var captionCipher = ""
        let trimmedCaption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCaption.isEmpty {
            if let m = members { captionCipher = (try? await Crypto.shared.sealForGroup(trimmedCaption, members: m, cid: cid)) ?? "" }
            else { captionCipher = (try? await Crypto.shared.encryptForConversation(cid, trimmedCaption)) ?? "" }
        }
        let convRef = db.collection("conversations").document(cid)
        let vidCipher: Data, vidMeta: EncMeta, thCipher: Data, thMeta: EncMeta
        // Same as sendImage: the conversation touch is a prerequisite of the MESSAGE write, not of
        // the uploads, so it no longer stands in front of them.
        var ensureConv: Task<Void, Error>?
        if let members {
            (vidCipher, vidMeta) = try await Crypto.shared.encryptVideo(cid, video, members: members)   // encV 2 when on
            (thCipher, thMeta) = try await Crypto.shared.sealBytesForGroup(thumbnail, members: members, cid: cid)
        } else {
            (vidCipher, vidMeta) = try await Crypto.shared.encryptVideo(cid, video, members: nil)   // encV 2 when on
            (thCipher, thMeta) = try await Crypto.shared.encryptBytes(cid, thumbnail)
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            ensureConv = Task {
                try await convRef.setData(["users": [uid, other]], merge: true)   // no `updatedAt` until the message lands (audit H4)
            }
        }
        let msgRef = convRef.collection("messages").document()
        // THE CLIP AND ITS POSTER GO TOGETHER NOW, and this reverses a deliberate decision, so the
        // reasoning is on the record. They were serial so that a failed clip would not have already
        // spent the user's data on a poster for a video that never arrives. But the poster is, by
        // that same comment's own admission, a few KB — while the round trip it costs is paid on
        // EVERY successful send. Trading a few wasted KB on the rare failure for a whole round trip
        // saved on every success is the right way round.
        //
        // Progress still reports the clip alone: the poster is too small to do anything but make the
        // ring jump, which was the other half of the original reasoning and still holds.
        async let videoUp = uploadEncrypted(vidCipher, to: "chat/\(cid)/\(msgRef.documentID).mp4.enc",
                                            progressId: clientId,
                                            // The same descriptor `attachVideo` carries. This path
                                            // is the one forwarding and retry take, and leaving it
                                            // out would mean a forwarded video is the only send that
                                            // cannot survive the app being killed. `enc` rides along
                                            // for the reason written there: a clip is sealed apart
                                            // from its poster.
                                            attach: capture == nil ? BackgroundUploader.Attach(cid: cid, messageId: msgRef.documentID,
                                                                                               urlField: "videoUrl", enc: vidMeta) : nil)
        async let thumbUp = uploadEncrypted(thCipher, to: "chat/\(cid)/\(msgRef.documentID).thumb.enc")
        // ⛔ ONLY THE POSTER IS AWAITED HERE. The video keeps uploading while the message goes out.
        //
        // This is the best case of the lot: the thumbnail is a fraction of the clip, so the
        // recipient gets the REAL first frame, the true duration and the right bubble size
        // immediately, and only pressing play has to wait. Before this they had nothing at all
        // until an entire video had uploaded.
        let thumbUrl = try await thumbUp
        try await ensureConv?.value
        // Seed the cache so the optimistic bubble reconciles with no shimmer (photo parity).
        if let ui = UIImage(data: thumbnail) { DiskImageCache.shared.store(ui, for: thumbUrl, owned: true) }

        let batch = db.batch()
        var msg: [String: Any] = [
            "type": "video", "enc": vidMeta.asDict,
            "thumbUrl": thumbUrl, "thumbEnc": thMeta.asDict,
            // Cleaned (audit C2 check): the rules now refuse a duration that is not a real length.
            "duration": MediaDuration.clean(duration) ?? 0, "width": width, "height": height,
            "text": captionCipher, "authorId": uid, "createdAt": FieldValue.serverTimestamp(),
            "clientTs": clientTs, "uploading": true,
        ]
        // The caption's Format spans (owner 2026-12-19, `CaptionFormat`), sealed like the caption.
        if let fmt = await captionFormat(trimmedCaption, members: members, cid: cid) { msg["fmt"] = fmt }
        // A BLURRED SKETCH OF THE POSTER, the same one a photo has carried since it was added.
        //
        // Only `sendImage` ever computed one, so a received VIDEO had nothing to draw and fell all
        // the way through to the grey shimmer — which is the placeholder the owner photographed and
        // asked to be rid of. It is ~28 characters, it is sealed like the caption, and the poster it
        // is made from is already in hand here, so it costs one encode and no extra bytes worth
        // counting.
        // View-once (owner 2026-11-29): the same fields `announceVideo` writes for it.
        if viewOnce { msg["viewOnce"] = true; msg["text"] = "" }
        if !viewOnce, let poster = UIImage(data: thumbnail), let hash = BlurHash.encode(poster) {
            let sealed = members != nil
                ? (try? await Crypto.shared.sealForGroup(hash, members: members!, cid: cid))
                : (try? await Crypto.shared.encryptForConversation(cid, hash))
            if let sealed, !sealed.isEmpty { msg["blurhash"] = sealed }
        }
        // And the inline thumbnail, from that same poster. The poster above is a real file with a
        // URL, so even the "instant" case still costs a download before anything is drawn. This one
        // costs none: it IS the message.
        if !viewOnce, let tiny = inlineThumb(thumbnail) {
            let sealed = members != nil
                ? (try? await Crypto.shared.sealForGroup(tiny, members: members!, cid: cid))
                : (try? await Crypto.shared.encryptForConversation(cid, tiny))
            if let sealed, !sealed.isEmpty { msg["thumb"] = sealed }
        }
        if let clientId { msg["clientId"] = clientId }
        if let replyTo { msg["replyTo"] = try await sealedReply(replyTo, cid: cid, members: members) }   // a reply rides any media (2026-11-22)
        if let o = await sealedOrigin(forwardOriginNow, cid: cid, members: members) { msg["origin"] = o }   // sealed in a sealed chat (bug 3)
        if forwarded {
            msg["forwarded"] = true
            if let fwd = await sealedForwardSource(cid: cid, members: members) { msg["fwd"] = fwd }
        }
        if let quote, QuoteStore.isQid(quote) { msg["quote"] = await quoteWire(quote, cid: cid) }   // a quoted channel post (owner 2026-11-07) + its card's copy (2026-11-19)
        if let capture {   // Schedule Message (owner 2026-11-28): the clip is all there before it is handed over
            let videoUrl = try await videoUp
            var whole = msg
            whole.removeValue(forKey: "uploading")
            whole["videoUrl"] = videoUrl
            capture.take(ServerUnread.mark(whole, group: !cid.contains("_")),
                         summary: (forwarded ? Conversation.forwardMark : "")
                            + (viewOnce ? "View-once video" : "🎥 Video · " + voiceDurationLabel(duration)),
                         files: ["chat/\(cid)/\(msgRef.documentID).mp4.enc", "chat/\(cid)/\(msgRef.documentID).thumb.enc"],
                         members: members, mid: msgRef.documentID,
                         conv: viewOnce ? nil : (["lastImageUrl": thumbUrl, "lastImageEnc": thMeta.asDict] as [String: Any]))
            return
        }
        batch.setData(ServerUnread.mark(msg, group: !cid.contains("_")), forDocument: msgRef)
        var convUpdate: [String: Any] = [
            "lastMessage": (forwarded ? Conversation.forwardMark : "")
                + (viewOnce ? "View-once video" : "🎥 Video · " + voiceDurationLabel(duration)),
            "lastSender": uid,
            "updatedAt": FieldValue.serverTimestamp(),
        ]
        // The chat list shows the real thumbnail (photo parity); never for a view-once clip.
        if !viewOnce { convUpdate["lastImageUrl"] = thumbUrl; convUpdate["lastImageEnc"] = thMeta.asDict }
        if let members {
            ServerUnread.bump(&convUpdate, members: members, me: uid)
        } else {
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            convUpdate["unreadCount.\(other)"] = FieldValue.increment(Int64(1))
        }
        batch.updateData(FirestorePayload.update(convUpdate, "conv"), forDocument: convRef)
        // Mailman model: the SENDER's copy lives on their own device from day one — the
        // server object exists only to deliver, and the recipient deletes it on pickup. Kept BEFORE
        // the message is announced, and the send stops if it did not land: a full disk used to let
        // the clip go out with no copy here, and the recipient's pickup then deleted the only other.
        guard VideoCache.store(video, for: msgRef.documentID) else { throw VideoCache.NoRoomError() }
        // From here Cancel has a document to delete, and only this side knows its id.
        try await commitMediaMessage(batch, cid: cid, msgRef: msgRef, clientId: clientId, whole: false)
        // And the clip itself, whenever it finishes.
        let videoUrl = try await videoUp
        // The clip has landed — the ring comes off here rather than when the message commits. Same
        // reasoning as the photo path above, written out there.
        if let clientId { await MediaSend.shared.markItemDone(clientId) }
        try await attachMedia(["videoUrl": videoUrl], to: msgRef, cid: cid, clientId: clientId)
    }

    /// Encrypt + send a document/file. Contents are E2EE (same pipeline as photos); the file
    /// NAME is metadata stored in the clear (like image dimensions) so the bubble can label it.
    /// `audioArt`: a song's cover as a small JPEG (`MusicFiles.artworkJPEG`), sent as the file's
    /// sealed preview tile, the same field a PDF's first page uses (owner 2026-11-21).
    /// `caption`, `songTitle`, `songArtist`: a song sent from the send sheet (owner 2026-11-21). The
    /// caption is the message text, sealed like a photo's. A renamed title or artist rides a one-item
    /// `album` of `kind: "audio"`, sealed the same way, so no new top-level key reaches the rules
    /// (every reader of photo albums drops an item with no `imageUrl`; a playlist needs two items).
    static func sendFile(cid: String, data rawData: Data, fileName: String, clientId: String? = nil, group: [String]? = nil, forwarded: Bool = false, audioArt: Data? = nil,
                         caption: String = "", songTitle: String? = nil, songArtist: String? = nil, replyTo: ReplyRef? = nil,
                         capture: ScheduleCapture? = nil) async throws {
        if AppFeature.refusedAnywhere(.files) { throw AppFeature.Off() }   // panel switch (owner 2026-12-04)
        if !forwarded { RecentTags.recordSoon(caption) }   // composer tag suggestions (local)
        // owner 2026-11-28 (Scheduled Messages): with `capture` the whole file is uploaded first and
        // the finished message (with its fileUrl) goes to `capture`, not the chat.
        // A scheduled send (owner 2026-11-28) shows no "sending a file…": nothing is being sent now.
        let upTok = capture == nil ? UploadActivity.begin(cid, .file) : nil
        defer { if let upTok { UploadActivity.end(cid, upTok) } }   // "sending a file…"
        let clientTs = Date().timeIntervalSince1970 * 1000   // captured BEFORE the upload
        let fT0 = Date()   // FILE# (Speed 2026-12-02): milliseconds and sizes only
        func fms(_ d: Date) -> Int { Int(d.timeIntervalSince(fT0) * 1000) }
        var members = await freshGroupMembers(cid, group)   // 2026-09-24 fix-all #111
        if members == nil, !cid.contains("_") { members = try await groupDocMembers(cid) }
        let convRef = db.collection("conversations").document(cid)
        let cipher: Data, meta: EncMeta
        // ⛔ A 1:1 DOCUMENT'S NAME IS SEALED LIKE ITS TEXT (audit M11): "passport_scan.pdf" was
        // readable on the server in an end-to-end encrypted chat. The real name rides in
        // `fileNameEnc`; `fileName` keeps only "Document" and the extension, for builds that do not
        // read the sealed one yet (they still open the file with the right type). Groups are not
        // end-to-end encrypted and keep the plain name. Sealed before any upload starts.
        // Held back behind `sealsFileNames` until the Android app reads the sealed name.
        var plainName = fileName
        var sealedName: String?
        // THE CONVERSATION TOUCH IS NOT A PREREQUISITE OF THE UPLOAD (Speed plan item 5, as in
        // sendImage). It only makes sure the 1:1 doc carries `users`, which the message write needs,
        // not the Storage put. It was awaited here, so a full round trip stood between the sealed
        // bytes and the first byte leaving the phone. Started here, awaited just before anything
        // that needs it (the scheduled hand-over and the message batch), so a failure still stops
        // the send before any message exists.
        var ensureConv: Task<Void, Error>?
        if let members {
            (cipher, meta) = try await Crypto.shared.sealBytesForGroup(rawData, members: members, cid: cid)
        } else {
            (cipher, meta) = try await Crypto.shared.encryptBytes(cid, rawData)
            if Self.sealsFileNames {
                sealedName = try await Crypto.shared.encryptForConversation(cid, fileName)
                plainName = Self.fileNameStandIn(fileName)
            }
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            ensureConv = Task {
                try await convRef.setData(["users": [uid, other]], merge: true)   // no `updatedAt` until the message lands (audit H4)
            }
        }
        let tSealed = Date()
        // The send sheet's words, sealed exactly like a text message (see the doc comment above).
        func sealWords(_ s: String) async throws -> String {
            if let members { return try await Crypto.shared.sealForGroup(s, members: members, cid: cid) }
            return try await Crypto.shared.encryptForConversation(cid, s)
        }
        let words = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        var sealedCaption = ""
        if !words.isEmpty { sealedCaption = try await sealWords(words) }
        var renamed: [String: Any] = [:]
        if let t = songTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            renamed["title"] = try await sealWords(t)
        }
        if let a = songArtist?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty {
            renamed["artist"] = try await sealWords(a)
        }
        let msgRef = convRef.collection("messages").document()
        // reference-style document preview (owner's reference): a PDF's first page — or an image
        // file's own pixels — rides along as an ENCRYPTED thumbnail, the video-poster pipeline
        // reused (thumbUrl/thumbEnc parse on every message type). Best-effort: a failed preview
        // never fails the send; other document types keep the plain icon.
        //
        // The file and its preview are INDEPENDENT blobs, and they used to upload in SEQUENCE —
        // two full network round trips one after the other, which is why even a 142 KB PDF sat
        // on the clock for seconds (owner screenshot). Now they fly together: the wall time is
        // the slower upload, and for small files that is one round trip, not two.
        async let thumbTask: [String: Any] = {
            guard let preview = audioArt ?? documentPreviewJPEG(fileName: fileName, data: rawData) else { return [:] }
            let tCipher: Data?, tMeta: EncMeta?
            if let members {
                (tCipher, tMeta) = (try? await Crypto.shared.sealBytesForGroup(preview, members: members, cid: cid)) ?? (nil, nil)
            } else {
                (tCipher, tMeta) = (try? await Crypto.shared.encryptBytes(cid, preview)) ?? (nil, nil)
            }
            guard let tCipher, let tMeta,
                  let tUrl = try? await uploadEncrypted(
                      tCipher, to: "chat/\(cid)/\(msgRef.documentID).filethumb.enc") else { return [:] }
            return ["thumbUrl": tUrl, "thumbEnc": tMeta.asDict]
        }()
        // ⛔ STARTED, NOT AWAITED — the message goes out first. See the note in sendImage.
        // A document is the easiest case of all: its name and its size are known before a single
        // byte moves, so the recipient gets the finished-looking file row immediately and only the
        // tap-to-open has to wait.
        async let uploadedURL = uploadEncrypted(cipher, to: "chat/\(cid)/\(msgRef.documentID).file.enc",
                                                progressId: clientId,
                                                attach: capture == nil ? BackgroundUploader.Attach(cid: cid, messageId: msgRef.documentID,
                                                                                                   urlField: "fileUrl", enc: nil) : nil)
        // The preview tile is small and is what makes the row look real, so it IS awaited here
        // rather than attached later — it costs a fraction of the document itself.
        let thumbFields: [String: Any] = await thumbTask
        let batch = db.batch()
        var msg: [String: Any] = [
            "type": "file", "fileName": plainName, "fileSize": rawData.count,
            "enc": meta.asDict, "text": sealedCaption, "authorId": uid, "createdAt": FieldValue.serverTimestamp(),
            "clientTs": clientTs, "uploading": true,
        ]
        if !renamed.isEmpty {
            renamed["kind"] = "audio"
            msg["album"] = [renamed]
        }
        if let sealedName { msg["fileNameEnc"] = sealedName }
        for (k, v) in thumbFields { msg[k] = v }
        if let clientId { msg["clientId"] = clientId }
        if let replyTo { msg["replyTo"] = try await sealedReply(replyTo, cid: cid, members: members) }   // a reply rides any media (2026-11-22)
        if let o = await sealedOrigin(forwardOriginNow, cid: cid, members: members) { msg["origin"] = o }   // sealed in a sealed chat (bug 3)
        if forwarded {
            msg["forwarded"] = true
            if let fwd = await sealedForwardSource(cid: cid, members: members) { msg["fwd"] = fwd }
        }
        try await ensureConv?.value
        let tConv = Date()
        if let capture {   // Schedule Message (owner 2026-11-28): the file is all there before it is handed over
            var whole = msg
            whole.removeValue(forKey: "uploading")
            whole["fileUrl"] = try await uploadedURL
            var files = ["chat/\(cid)/\(msgRef.documentID).file.enc"]
            if thumbFields["thumbUrl"] != nil { files.append("chat/\(cid)/\(msgRef.documentID).filethumb.enc") }
            capture.take(ServerUnread.mark(whole, group: !cid.contains("_")),
                         summary: (forwarded ? Conversation.forwardMark : "") + (MusicFiles.isAudio(fileName: fileName) ? "🎵 Song" : "📄 File"),
                         files: files, members: members, mid: msgRef.documentID)
            return
        }
        batch.setData(ServerUnread.mark(msg, group: !cid.contains("_")), forDocument: msgRef)
        var convUpdate: [String: Any] = [
            "lastMessage": (forwarded ? Conversation.forwardMark : "") + (MusicFiles.isAudio(fileName: fileName) ? "🎵 Song" : "📄 File"), "lastSender": uid, "updatedAt": FieldValue.serverTimestamp(),
        ]
        if let members {
            ServerUnread.bump(&convUpdate, members: members, me: uid)
        } else {
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            convUpdate["unreadCount.\(other)"] = FieldValue.increment(Int64(1))
        }
        batch.updateData(FirestorePayload.update(convUpdate, "conv"), forDocument: convRef)
        try await commitMediaMessage(batch, cid: cid, msgRef: msgRef, clientId: clientId, whole: false)
        let tCommitted = Date()

        let url: String
        do { url = try await uploadedURL }
        catch {
            try await takeDownIfCancelled(cid: cid, messageId: msgRef.documentID, clientId: clientId)
            url = try await retryUpload(cipher, to: "chat/\(cid)/\(msgRef.documentID).file.enc", after: error)
        }
        let tUploaded = Date()
        try await attachMedia(["fileUrl": url], to: msgRef, cid: cid, clientId: clientId)
        DiagLog.add("FILE# sealed=\(fms(tSealed)) conv=\(fms(tConv)) committed=\(fms(tCommitted)) "
                    + "uploaded=\(fms(tUploaded)) attached=\(fms(Date())) "
                    + "kb=\(rawData.count / 1024) group=\(members == nil ? 0 : 1)")
    }

    /// One song of a playlist send: its bytes and the name it was picked under.
    struct PlaylistSong {
        let data: Data
        let name: String
        /// Typed in the send sheet's Edit (owner 2026-11-21); nil = the song's own tags.
        var title: String? = nil
        var artist: String? = nil
    }

    /// ⛔ SEVERAL SONGS PICKED TOGETHER ARE ONE MESSAGE — owner 2026-11-21: a playlist, not N files.
    ///
    /// THE SHAPE IS A FILE MESSAGE WITH ITS SONGS IN `album`, and every part of that is on purpose:
    ///   • `type: "file"`, and the message's own `fileUrl` / `enc` / `fileName` / `fileSize` are the
    ///     FIRST song. An older build, ours or the other app's, shows exactly that: the first song
    ///     as an ordinary document it can open (with the cover as its preview tile).
    ///   • `album` holds every song (the first one again) as `{kind: "audio", fileUrl, enc,
    ///     fileName, fileNameEnc?, fileSize}`. NO `imageUrl`, so every photo-album reader drops the
    ///     items, older builds included, and nothing tries to draw a song as a picture.
    ///   • The database rules already take this, unchanged: the create rule does not look inside
    ///     `album`, finishing an upload may write `fileUrl` + `album` + `uploading`, and Delete for
    ///     Everyone removes `album` with the rest. The server's file sweep deletes by the message's
    ///     path prefix, which every song's path starts with.
    ///   • `text` is the CAPTION typed in the send sheet (owner 2026-11-21), sealed the way a
    ///     photo's is. The playlist's NAME rides the first item as `listName`, sealed the same way,
    ///     and is always written ("" = no name): its presence is how a reader knows `text` is a
    ///     caption. Playlists sent before the sheet have no `listName` and their `text` is the name.
    ///     An item may carry the typed `title` / `artist`, sealed the same way. Nothing else about
    ///     the songs is written in the clear beyond what a document already shows.
    ///
    /// SEALED EXACTLY LIKE `sendFile`: each song with its own key (the group's seal in a group or
    /// channel), each name sealed in a 1:1 under the same `sealsFileNames` switch. The message is
    /// written first, the songs upload one after another, and one update attaches them all.
    /// Returns the message id.
    @discardableResult
    static func sendPlaylist(cid: String, songs: [PlaylistSong], title: String, cover: Data?,
                             caption: String = "",
                             clientId: String? = nil, group: [String]? = nil,
                             forwarded: Bool = false) async throws -> String {
        guard songs.count >= 2 else {
            throw NSError(domain: "Playlist", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "A playlist needs two songs or more."])
        }
        let upTok = UploadActivity.begin(cid, .file); defer { UploadActivity.end(cid, upTok) }
        let clientTs = Date().timeIntervalSince1970 * 1000   // captured BEFORE the upload
        var members = await freshGroupMembers(cid, group)
        if members == nil, !cid.contains("_") { members = try await groupDocMembers(cid) }
        let convRef = db.collection("conversations").document(cid)

        struct Sealed { let cipher: Data; let meta: EncMeta; let plainName: String; let sealedName: String?; let size: Int }
        var sealed: [Sealed] = []
        for song in songs {
            let cipher: Data, meta: EncMeta
            var plainName = song.name
            var sealedName: String?
            if let members {
                (cipher, meta) = try await Crypto.shared.sealBytesForGroup(song.data, members: members, cid: cid)
            } else {
                (cipher, meta) = try await Crypto.shared.encryptBytes(cid, song.data)
                if Self.sealsFileNames {
                    sealedName = try await Crypto.shared.encryptForConversation(cid, song.name)
                    plainName = Self.fileNameStandIn(song.name)
                }
            }
            sealed.append(Sealed(cipher: cipher, meta: meta, plainName: plainName,
                                 sealedName: sealedName, size: song.data.count))
        }
        if members == nil {
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            try await convRef.setData(["users": [uid, other]], merge: true)   // no `updatedAt` until the message lands (audit H4)
        }
        func sealWords(_ s: String) async throws -> String {
            if let members { return try await Crypto.shared.sealForGroup(s, members: members, cid: cid) }
            return try await Crypto.shared.encryptForConversation(cid, s)
        }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var sealedListName = ""
        if !name.isEmpty { sealedListName = try await sealWords(name) }
        let words = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        var sealedCaption = ""
        if !words.isEmpty { sealedCaption = try await sealWords(words) }
        // Each song's typed title and artist, in the songs' order.
        var renamed: [[String: String]] = []
        for song in songs {
            var r: [String: String] = [:]
            if let t = song.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                r["title"] = try await sealWords(t)
            }
            if let a = song.artist?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty {
                r["artist"] = try await sealWords(a)
            }
            renamed.append(r)
        }

        let msgRef = convRef.collection("messages").document()
        let mid = msgRef.documentID
        // The first song's path is the one a single document uses, so it is the message's own file.
        func path(_ i: Int) -> String {
            i == 0 ? "chat/\(cid)/\(mid).file.enc" : "chat/\(cid)/\(mid).t\(i).file.enc"
        }
        let songsSealed = sealed
        let songsRenamed = renamed
        let listNameSealed = sealedListName
        func item(_ i: Int, url: String?) -> [String: Any] {
            let s = songsSealed[i]
            var d: [String: Any] = ["kind": "audio", "enc": s.meta.asDict,
                                    "fileName": s.plainName, "fileSize": s.size]
            if let n = s.sealedName { d["fileNameEnc"] = n }
            if let url { d["fileUrl"] = url }
            for (k, v) in songsRenamed[i] { d[k] = v }
            if i == 0 { d["listName"] = listNameSealed }
            return d
        }

        // The cover rides as the sealed preview tile, as a single song's does. Best-effort.
        var thumbFields: [String: Any] = [:]
        if let cover {
            let tCipher: Data?, tMeta: EncMeta?
            if let members {
                (tCipher, tMeta) = (try? await Crypto.shared.sealBytesForGroup(cover, members: members, cid: cid)) ?? (nil, nil)
            } else {
                (tCipher, tMeta) = (try? await Crypto.shared.encryptBytes(cid, cover)) ?? (nil, nil)
            }
            if let tCipher, let tMeta,
               let tUrl = try? await uploadEncrypted(tCipher, to: "chat/\(cid)/\(mid).filethumb.enc") {
                thumbFields = ["thumbUrl": tUrl, "thumbEnc": tMeta.asDict]
            }
        }

        let first = songsSealed[0]
        let batch = db.batch()
        var msg: [String: Any] = [
            "type": "file", "fileName": first.plainName, "fileSize": first.size,
            "enc": first.meta.asDict, "text": sealedCaption, "authorId": uid,
            "createdAt": FieldValue.serverTimestamp(), "clientTs": clientTs, "uploading": true,
            "album": songsSealed.indices.map { item($0, url: nil) },
        ]
        if let n = first.sealedName { msg["fileNameEnc"] = n }
        for (k, v) in thumbFields { msg[k] = v }
        if let clientId { msg["clientId"] = clientId }
        if forwarded {   // L-20: a forwarded playlist, as `sendFile` marks one
            msg["forwarded"] = true
            if let fwd = await sealedForwardSource(cid: cid, members: members) { msg["fwd"] = fwd }
        }
        batch.setData(ServerUnread.mark(msg, group: !cid.contains("_")), forDocument: msgRef)
        var convUpdate: [String: Any] = [
            "lastMessage": (forwarded ? Conversation.forwardMark : "") + "🎵 \(songsSealed.count) songs", "lastSender": uid,
            "updatedAt": FieldValue.serverTimestamp(),
        ]
        if let members {
            ServerUnread.bump(&convUpdate, members: members, me: uid)
        } else {
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            convUpdate["unreadCount.\(other)"] = FieldValue.increment(Int64(1))
        }
        batch.updateData(FirestorePayload.update(convUpdate, "conv"), forDocument: convRef)
        try await commitMediaMessage(batch, cid: cid, msgRef: msgRef, clientId: clientId, whole: false)

        // One after another, so a ten-song pick does not hold ten uploads open at once.
        // Each landed song is noted, so a Cancel takes it down with the message.
        var urls: [String] = []
        for (i, s) in songsSealed.enumerated() {
            try await takeDownIfCancelled(cid: cid, messageId: mid, clientId: clientId, landed: urls)
            let url: String
            do { url = try await uploadEncrypted(s.cipher, to: path(i)) }
            catch {
                try await takeDownIfCancelled(cid: cid, messageId: mid, clientId: clientId, landed: urls)
                url = try await retryUpload(s.cipher, to: path(i), after: error)
            }
            if let clientId { SendCancel.noteLanded(clientId, url) }
            urls.append(url)
        }
        try await attachMedia(["fileUrl": urls[0],
                               "album": songsSealed.indices.map { item($0, url: urls[$0]) }], to: msgRef,
                              cid: cid, clientId: clientId)
        return mid
    }

    /// First-page render for a PDF, the pixels for an image file — nil for anything else
    /// (those keep the plain document icon).
    /// Internal, not private: the optimistic file bubble calls this too, so the tile it shows while
    /// uploading is byte-for-byte the one the echo will carry and the bubble never changes size.
    static func documentPreviewJPEG(fileName: String, data: Data) -> Data? {
        if fileName.lowercased().hasSuffix(".pdf") {
            guard let doc = PDFDocument(data: data), let page = doc.page(at: 0) else { return nil }
            let bounds = page.bounds(for: .mediaBox)
            guard bounds.width > 0, bounds.height > 0 else { return nil }
            let scale = 300 / max(bounds.width, bounds.height)
            let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
            let img = UIGraphicsImageRenderer(size: size).image { ctx in
                UIColor.white.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                // PDF space is bottom-up; flip, scale, and honor a non-zero page origin.
                ctx.cgContext.translateBy(x: 0, y: size.height)
                ctx.cgContext.scaleBy(x: scale, y: -scale)
                ctx.cgContext.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
                page.draw(with: .mediaBox, to: ctx.cgContext)
            }
            return img.jpegData(compressionQuality: 0.8)
        }
        if UIImage(data: data) != nil {
            return downscaledJPEG(data, maxDimension: 300, quality: 0.8)
        }
        return nil
    }

    /// Send a GIF (a public Giphy URL — public content, so NOT E2EE; we store the url directly).
    /// `caption` (owner 2026-11-21, a GIF's "Add Caption"): the words ride in `text`, sealed exactly
    /// as `sendImage` seals a photo's caption. The GIF itself stays a public url.
    /// `quote` (2026-11-21): a quoted channel post rides the GIF the way it rides a photo
    /// (`quoteWire`, its card's copy where messages go in the clear, the hidden-text choice).
    static func sendGif(cid: String, url: String, width: Double, height: Double, replyTo: ReplyRef? = nil, clientId: String? = nil, group: [String]? = nil, forwarded: Bool = false,
                        caption: String = "", quote: String? = nil, capture: ScheduleCapture? = nil) async throws {
        if AppFeature.refusedAnywhere(.gifs) { throw AppFeature.Off() }   // panel switch (owner 2026-12-04)
        var members = await freshGroupMembers(cid, group)   // 2026-09-24 fix-all #111
        if members == nil, !cid.contains("_") { members = try await groupDocMembers(cid) }
        var captionCipher = ""
        let trimmedCaption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCaption.isEmpty {
            if let members {
                captionCipher = (try? await Crypto.shared.sealForGroup(trimmedCaption, members: members, cid: cid)) ?? ""
            } else {
                captionCipher = (try? await Crypto.shared.encryptForConversation(cid, trimmedCaption)) ?? ""
            }
        }
        // The quote, sealed exactly the way the photo path seals it — group key when this is a
        // group, conversation key otherwise. A GIF was the ONE message type that could not carry a
        // reply: the bubble has always known how to draw one (`replyQuote` in the isGif branch), but
        // nothing could ever produce a GIF that had one, so the composer's quote was built, dropped
        // on the floor, and left sitting in the bar (owner 2026-08-16).
        var replyEnc: [String: Any]?
        if let r = replyTo {
            let rc: Any
            if let members { rc = try await Crypto.shared.sealForGroup(r.text, members: members, cid: cid) }
            else { rc = try await Crypto.shared.encryptForConversation(cid, r.text) }
            var e: [String: Any] = ["id": r.id, "authorId": r.authorId, "text": rc]
            if r.isStatus { e["isStatus"] = true }
            if r.isReaction == true { e["isReaction"] = true }   // the story react bar (see ReplyRef)
            if let thumb = r.storyThumbUrl, !thumb.isEmpty { e["storyThumb"] = thumb }   // plaintext story URL (not E2EE)
            r.addRoot(to: &e)   // the reply chain's first message (group replies, 2026-12-01)
            replyEnc = e
        }
        let convRef = db.collection("conversations").document(cid)
        if members == nil {
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            try await convRef.setData(["users": [uid, other]], merge: true)   // no `updatedAt` until the message lands (audit H4)
        }
        let msgRef = convRef.collection("messages").document()
        let batch = db.batch()
        var msg: [String: Any] = [
            "type": "gif", "imageUrl": url, "width": width, "height": height,
            "text": captionCipher, "authorId": uid, "createdAt": FieldValue.serverTimestamp(),
            "clientTs": Date().timeIntervalSince1970 * 1000,
        ]
        // The caption's Format spans (owner 2026-12-19, `CaptionFormat`), sealed like the caption.
        if let fmt = await captionFormat(trimmedCaption, members: members, cid: cid) { msg["fmt"] = fmt }
        if let clientId { msg["clientId"] = clientId }   // reconcile the optimistic bubble in place
        if forwarded {
            msg["forwarded"] = true
            if let fwd = await sealedForwardSource(cid: cid, members: members) { msg["fwd"] = fwd }
        }
        if let replyEnc { msg["replyTo"] = replyEnc }
        if let quote, QuoteStore.isQid(quote) { msg["quote"] = await quoteWire(quote, cid: cid) }   // a quoted channel post, as on a photo (2026-11-21)
        if let capture {   // Schedule Message (owner 2026-11-29): the finished GIF message goes to the server's queue, not the chat
            capture.take(ServerUnread.mark(msg, group: !cid.contains("_")),
                         summary: (forwarded ? Conversation.forwardMark : "") + "GIF",
                         members: members, mid: msgRef.documentID)
            return
        }
        batch.setData(ServerUnread.mark(msg, group: !cid.contains("_")), forDocument: msgRef)
        var convUpdate: [String: Any] = [
            "lastMessage": (forwarded ? Conversation.forwardMark : "") + "GIF", "lastSender": uid, "updatedAt": FieldValue.serverTimestamp(),
        ]
        if let members {
            ServerUnread.bump(&convUpdate, members: members, me: uid)
        } else {
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            convUpdate["unreadCount.\(other)"] = FieldValue.increment(Int64(1))
        }
        batch.updateData(FirestorePayload.update(convUpdate, "conv"), forDocument: convRef)
        try await commitMediaMessage(batch, cid: cid, msgRef: msgRef, clientId: clientId, whole: true)
    }

    /// Forward an existing message into another conversation. Because every chat is
    /// E2EE with its own key, media is decrypted from the source chat and re-encrypted
    /// for the target by reusing the normal send pipeline (never re-uses source ciphertext).
    // Thrown when a forward's source media can't be retrieved/decrypted. It MUST throw (not
    // return) so ForwardPicker reports the failure instead of silently dismissing as "sent".
    enum ForwardError: Error { case sourceUnavailable }

    /// ⛔ WHETHER A FORWARDED COPY SAYS "FORWARDED" — owner, 2026-09-29, four cases: Salmo's message
    /// or mine, forwarded back into the chat with Salmo, is a plain new message from me; either one
    /// forwarded to anybody else says Forwarded.
    ///
    /// The rule underneath all four is the DESTINATION: the label tells the reader "this came from
    /// another conversation". Back into the very chat it came from, it did not, so there is nothing
    /// to tell (the reference apps treat that as a re-send). Anywhere else it did. And a message that
    /// already arrived forwarded stays forwarded wherever it goes, including back into its own chat:
    /// its words were never either side's, and a forward must not launder that away.
    ///
    /// ONE function, read by both the optimistic bubble (`ForwardPicker`) and the real send below,
    /// so the bubble can never say one thing and the delivered message another.
    static func isForward(_ m: Message, from sourceCid: String, to targetCid: String) -> Bool {
        m.forwarded || sourceCid != targetCid
    }

    /// The group or channel the forward in flight came from (owner 2026-11-10). Set for the length
    /// of one `forwardMessage`, so every send path below writes `fwd` beside `forwarded` without
    /// each of them growing a parameter. nil outside a forward, and for a forward from a person.
    @TaskLocal static var forwardSourceNow: ForwardSource?

    /// The `origin` of the file a forward in flight carries (owner 2026-11-15, `Message.origin`): set
    /// for one `forwardMessage` like `forwardSourceNow`, so the single-file send paths write it
    /// without a new parameter. The CLEAR form, "<key>.<size>" (`MediaOrigin.payload`): every writer
    /// seals it for the target chat through `sealedOrigin`, never writes it as it is.
    @TaskLocal static var forwardOriginNow: String?

    /// The `origin` field for a message going into `cid`, nil when there is none (bug 3, 2026-11-15).
    /// Sealed exactly like `fwd`: the conversation key in a 1:1, the group seal in an end-to-end
    /// group; a plain group or channel (whose seal hands the text back unchanged) stores it as is.
    /// The server knows every storage path, so a clear key in a sealed chat would tell it where a
    /// forwarded file came from. A seal that fails drops the field: the receiver downloads.
    static func sealedOrigin(_ payload: String?, cid: String, members: [String]?) async -> String? {
        guard let payload, MediaOrigin.parse(payload) != nil else { return nil }
        let sealed: String?
        if let members {
            sealed = try? await Crypto.shared.sealForGroup(payload, members: members, cid: cid)
        } else {
            sealed = try? await Crypto.shared.encryptForConversation(cid, payload)
        }
        guard let sealed, !sealed.isEmpty else { return nil }
        return sealed
    }

    /// The clear `origin` a forward of `m` carries (bug 4, 2026-11-15): the key of the file's first
    /// home and the byte count of the file this phone holds for `m` (its own copy, never an alias),
    /// else the count `m` itself was forwarded with. No count known = the key alone, which a
    /// receiver never serves from another file. nil for an album (its items carry their own).
    static func originPayload(for m: Message) -> String? {
        guard !m.isAlbum, let key = m.mediaOrigin else { return nil }
        var size: Int?
        switch m.type {
        case "video": size = VideoCache.diskBytes(for: m.id)
        case "image": size = m.imageUrl.flatMap { DiskImageCache.shared.ownBytes(for: $0) }
        case "file": size = m.fileSize
        default: size = nil
        }
        if (size ?? 0) <= 0 { size = m.originSize }
        return MediaOrigin.payload(key: key, size: size)
    }

    /// `originPayload` for album item `i` of `m`.
    static func originPayload(for it: Message.AlbumItem, at i: Int, of m: Message) -> String? {
        guard let key = it.mediaOrigin else { return nil }
        var size: Int? = it.isVideo ? VideoCache.diskBytes(for: "\(m.id)-\(i)")
                                    : DiskImageCache.shared.ownBytes(for: it.imageUrl)
        if (size ?? 0) <= 0 { size = it.originSize }
        return MediaOrigin.payload(key: key, size: size)
    }

    /// The `fwd` field for a forwarded message going into `cid`, nil when there is none. Sealed like
    /// the text: the conversation key in a 1:1, the group seal in an end-to-end group; a plain group
    /// or channel (whose seal hands the text back unchanged) stores the map itself. A seal that fails
    /// drops the field, never the message: it still arrives as "Forwarded".
    static func sealedForwardSource(cid: String, members: [String]?) async -> Any? {
        guard let src = forwardSourceNow, let json = src.json else { return nil }
        if let members {
            guard let sealed = try? await Crypto.shared.sealForGroup(json, members: members, cid: cid) else { return nil }
            return sealed == json ? src.map : sealed
        }
        return try? await Crypto.shared.encryptForConversation(cid, json)
    }

    struct ForwardGoneError: LocalizedError {
        var errorDescription: String? { "This message was deleted." }
    }

    /// The words to forward now, not when the sheet opened (bug search 2026-11-01): nil when the
    /// author has deleted it, their edited text when edited. Three seconds at most: no answer
    /// means forward the copy in hand, as before.
    private static func liveForwardText(_ m: Message, in cid: String) async -> String? {
        // The official chat's posts are not messages of a conversation, so there is nothing to ask.
        if OfficialChannel.isOfficial(cid) { return m.text }
        // One read per message however many chats it goes to: the answer holds for the whole forward.
        let key = cid + "/" + m.id
        if let held = forwardCheckLock.withLock({ forwardChecks[key] }),
           Date().timeIntervalSince(held.at) < 30 { return held.text }
        let text = await readForwardText(m, in: cid)
        forwardCheckLock.withLock {
            if forwardChecks.count > 200 { forwardChecks.removeAll() }
            forwardChecks[key] = (Date(), text)
        }
        return text
    }
    private static let forwardCheckLock = NSLock()
    private nonisolated(unsafe) static var forwardChecks: [String: (at: Date, text: String?)] = [:]

    private static func readForwardText(_ m: Message, in cid: String) async -> String? {
        let (answers, reply) = AsyncStream.makeStream(of: String?.self)
        Task {
            let d = try? await db.collection("conversations").document(cid).collection("messages")
                .document(m.id).getDocument(source: .server)
            if let d {
                if !d.exists || d.get("deleted") as? Bool == true { reply.yield(nil) }
                else if d.get("edited") as? Bool == true, let data = d.data() {
                    let text = Message(id: m.id, data: data, cid: cid, crypto: Crypto.shared).text
                    reply.yield(text == "🔒" || text == "…" ? m.text : text)
                } else { reply.yield(m.text) }
            } else { reply.yield(m.text) }
            reply.finish()
        }
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            reply.yield(m.text); reply.finish()
        }
        for await text in answers { return text }
        return m.text
    }

    /// `clientId` matches the optimistic bubble ForwardPicker parked in PendingOutbox, so the echo
    /// REPLACES that bubble rather than landing beside it as a duplicate.
    /// `source`: the group or channel it came from (`ForwardSource.of`), written as `fwd` when the
    /// copy is a forward at all.
    static func forwardMessage(_ m: Message, from sourceCid: String, to targetCid: String,
                               clientId: String? = nil, source: ForwardSource? = nil) async throws {
        let src = isForward(m, from: sourceCid, to: targetCid) ? source : nil
        // The file's first home goes along (owner 2026-11-15, `Message.origin`): the old way below
        // writes it from here; an album's items are not carried that way. Clear "<key>.<size>" here,
        // sealed for the target chat by each writer (bugs 3 and 4).
        let origin = originPayload(for: m)
        try await $forwardSourceNow.withValue(src) {
            try await $forwardOriginNow.withValue(origin) {
                try await forwardMessageBody(m, from: sourceCid, to: targetCid, clientId: clientId)
            }
        }
    }

    /// The cover a forwarded Scratch Card keeps, or nil to forward it as a plain photo. ONE rule for
    /// every forward path (2026-11-29 check): the cover goes along only while this account may send
    /// Scratch Cards (Plus `scratchCard` on) and never into a channel (nobody scratches a broadcast,
    /// as the composer's `scratchSendAllowed`). A view-once photo is never a Scratch Card.
    ///
    /// The stored cover id as it came (2026-11-30 audit A20), written with `ScratchCard.wire(id:)`:
    /// a cover this build does not know is forwarded as that cover, not flattened to Plain.
    static func forwardScratch(_ m: Message, to targetCid: String) async -> String? {
        guard !m.viewOnce, let id = m.scratch else { return nil }
        let allowed = await MainActor.run {
            ScratchCard.sendState == .on && !Conversation.Right.isChannel(targetCid)
        }
        return allowed ? id : nil
    }

    private static func forwardMessageBody(_ m: Message, from sourceCid: String, to targetCid: String,
                                           clientId: String?) async throws {
        guard let liveText = await liveForwardText(m, in: sourceCid) else { throw ForwardGoneError() }
        // ⛔ AN ARTICLE IS NEVER COPIED (owner 2026-12-01, SPEC 4.4.2 and 11.7 F1): it goes as its
        // post link with a quote of the post, so the chat draws the full card under "Forwarded from
        // <channel>" and the body stays in its channel, read by those who may read it.
        if m.article != nil, !sourceCid.contains("_") {
            try await forwardArticle(m, from: sourceCid, to: targetCid, clientId: clientId)
            return
        }
        // The bold goes along (owner 2026-11-11) while the words are the ones it was made for.
        let bold = liveText == m.text ? m.boldRanges : []
        let links = liveText == m.text ? m.textLinks : []
        var m = m
        m.text = liveText
        let forwarded = isForward(m, from: sourceCid, to: targetCid)
        let quoteKept = m.quoteId.flatMap { QuoteStore.isQid($0) ? $0 : nil }
        // A quote sent with its text hidden stays hidden when forwarded (2026-11-21 audit): the
        // message's own flag is written as this phone's choice for the id, so every send path below
        // (and a queued resend after a relaunch) carries it, whoever forwards.
        if let q = quoteKept {
            let hidden = m.quoteMediaOnly == true
            await MainActor.run { QuoteStore.shared.setMediaOnly(q, hidden) }
        }
        // The instant way first (owner 2026-11-13): the file already on the server, copied there and
        // its key re-wrapped. Anything it cannot do goes on to the old way below, unchanged.
        if !m.isSticker, !m.isGif,
           await instantForward(m, from: sourceCid, to: targetCid, clientId: clientId, forwarded: forwarded) {
            return
        }
        if m.isSticker {   // 2026-10-17 chat stickers
            try await StickerSend.forward(m, from: sourceCid, to: targetCid, clientId: clientId, forwarded: forwarded)
        } else if m.isImage {
            let bytes: Data
            // L-7: the photo already on this phone first, then the file (an "r2:" one through a
            // signed link: a raw r2 fetch always failed, so group and channel forwards never went).
            if let local = m.localImageData {
                bytes = local
            } else if let s = m.imageUrl, let own = await DiskImageCache.shared.ownRawData(for: s), !own.isEmpty {
                bytes = own
            } else if let s = m.imageUrl, let meta = m.enc,
                      let cipher = try? await MediaSession.fieldData(s, via: (cid: sourceCid, mid: m.id)),
                      let dec = await Crypto.shared.decryptBytes(sourceCid, cipher: cipher, meta: meta) {
                bytes = dec
            } else { throw ForwardError.sourceUnavailable }
            // .high: a forward keeps the size the photo was sent at (an HD photo stays HD); it is
            // only re-encoded, never shrunk to Standard.
            // A Scratch Card stays one when forwarded (2026-11-29): the next person scratches too,
            // unless `forwardScratch` says the cover may not go there.
            try await sendImage(cid: targetCid, data: bytes, clientId: clientId, caption: m.text, forwarded: forwarded,
                                quality: .high, quote: quoteKept, scratchId: await forwardScratch(m, to: targetCid))
        } else if m.isAlbum {
            // The album forwards as ONE album, grouped like the original — the owner rejected
            // the reference app's break-apart-into-singles ("is broke is send one by one"). Each item
            // decrypts from the source chat and re-seals for the target through the real album
            // pipeline. ANY missing item fails the whole forward — never deliver a smaller album
            // than the bubble showed.
            // EVERY ITEM AT ONCE. This was a plain `for` loop, so forwarding a ten-photo album made
            // ten round trips end to end before a single byte went back out — and a video item made
            // two of them, poster then clip. Nothing in the loop depended on the item before it.
            //
            // Indexed and re-sorted afterwards, because a task group finishes in whatever order the
            // network feels like and an album that arrives shuffled is worse than a slow one.
            // The all-or-nothing rule is unchanged: any item that cannot be rebuilt throws, and a
            // throw inside the group cancels the siblings and propagates, so a partial album still
            // cannot be delivered.
            //
            // ⛔ TWO AT A TIME, FROM THE PHONE FIRST, CLIPS ON DISK (audit M17). Every item fetched
            // together held each clip twice (ciphertext and clear) for the whole album at once: a few
            // long videos passed a gigabyte. Now two items are fetched at a time, a copy already on
            // this phone (VideoCache, DiskImageCache) is used before the network, and each clip is
            // handed on memory-mapped from a file, so its bytes are read from disk as they are sealed
            // instead of sitting in memory for the whole send.
            let sourceId = m.id
            let album = m.album
            let spill = FileManager.default.temporaryDirectory
                .appendingPathComponent("forward-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: spill) }
            var indexed: [(Int, AlbumSendItem)] = try await withThrowingTaskGroup(
                of: (Int, AlbumSendItem).self
            ) { group in
                var started = 0
                func startItem(_ idx: Int) {
                    let it = album[idx]
                    group.addTask {
                        let poster: Data
                        // Own bytes only: an alias copy of another message is never forward input.
                        if let local = await DiskImageCache.shared.ownRawData(for: it.imageUrl), !local.isEmpty {
                            poster = local
                        } else {
                            guard let pCipher = try? await MediaSession.fieldData(it.imageUrl, via: (cid: sourceCid, mid: sourceId)),
                                  let dec = await Crypto.shared.decryptBytes(sourceCid, cipher: pCipher, meta: it.enc)
                            else { throw ForwardError.sourceUnavailable }
                            poster = dec
                        }
                        guard it.isVideo else { return (idx, .image(poster)) }
                        let clipFile: URL
                        if let cached = VideoCache.ownURL(for: "\(sourceId)-\(idx)") {   // never an alias copy
                            clipFile = cached
                        } else {
                            guard let vs = it.videoUrl, let venc = it.videoEnc,
                                  let vCipher = try? await MediaSession.fieldData(vs, via: (cid: sourceCid, mid: sourceId)),
                                  let clip = await Crypto.shared.decryptBytes(sourceCid, cipher: vCipher, meta: venc)
                            else { throw ForwardError.sourceUnavailable }
                            try FileManager.default.createDirectory(at: spill, withIntermediateDirectories: true)
                            let f = spill.appendingPathComponent("\(idx).mp4")
                            try clip.write(to: f, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                            clipFile = f
                        }
                        let clip = try Data(contentsOf: clipFile, options: .alwaysMapped)
                        return (idx, .video(clip, thumbnail: poster, duration: MediaDuration.clean(it.duration) ?? 0,
                                            width: it.width, height: it.height))
                    }
                    started += 1
                }
                while started < album.count && started < 2 { startItem(started) }
                var out: [(Int, AlbumSendItem)] = []
                for try await pair in group {
                    out.append(pair)
                    if started < album.count { startItem(started) }
                }
                return out
            }
            indexed.sort { $0.0 < $1.0 }
            let items = indexed.map(\.1)
            guard !items.isEmpty else { throw ForwardError.sourceUnavailable }
            try await sendMixedAlbum(cid: targetCid, items: items, caption: m.text, clientId: clientId, forwarded: forwarded,
                                     quality: .high, quote: quoteKept)   // as the single photo above
        } else if m.isAudio {
            guard let s = m.audioUrl, let meta = m.enc,
                  let cipher = try? await MediaSession.fieldData(s, via: (cid: sourceCid, mid: m.id)),
                  let dec = await Crypto.shared.decryptBytes(sourceCid, cipher: cipher, meta: meta)
            else { throw ForwardError.sourceUnavailable }
            try await sendAudio(cid: targetCid, data: dec, duration: m.duration ?? 0, waveform: m.waveform, clientId: clientId, forwarded: forwarded)
        } else if m.isVideo {
            // The clip and its poster are two independent fetches and were done one after the other.
            // Started together now. The local copy is still preferred for the clip: the server object
            // may already be delivered-and-deleted by the mailman sweep, and a cache hit costs nothing
            // to try first.
            async let clipBytes: Data? = {
                if let cached = VideoCache.ownData(for: m.id) { return cached }   // never an alias copy
                guard let s = m.videoUrl, let meta = m.enc,
                      let cipher = try? await MediaSession.fieldData(s, via: (cid: sourceCid, mid: m.id))
                else { return nil }
                return await Crypto.shared.decryptBytes(sourceCid, cipher: cipher, meta: meta)
            }()
            async let thumbBytes: Data? = {
                guard let s = m.thumbUrl, let meta = m.thumbEnc,
                      let cipher = try? await MediaSession.fieldData(s, via: (cid: sourceCid, mid: m.id))
                else { return nil }
                return await Crypto.shared.decryptBytes(sourceCid, cipher: cipher, meta: meta)
            }()
            guard let bytes = await clipBytes, let thumb = await thumbBytes
            else { throw ForwardError.sourceUnavailable }
            try await sendVideo(cid: targetCid, video: bytes, thumbnail: thumb, duration: m.duration ?? 0,
                                width: m.width ?? 720, height: m.height ?? 720, caption: m.text, clientId: clientId, forwarded: forwarded,
                                quote: quoteKept)
        } else if m.isGif {
            guard let gifUrl = m.imageUrl, !gifUrl.isEmpty else { throw ForwardError.sourceUnavailable }
            // The caption goes along, as a photo's does.
            try await sendGif(cid: targetCid, url: gifUrl, width: m.width ?? 200, height: m.height ?? 200, clientId: clientId, forwarded: forwarded,
                              caption: m.text, quote: quoteKept)
        } else if m.isPlaylist, let tracks = m.tracks {
            // L-20: every song, its name, the caption and the cover, as one playlist again (the
            // message's own file is only the first song). Any song that will not open fails it all.
            // The copy on this phone first (the first song under the message id, the others under
            // "<id>-t<index>", as `MusicTrackRef` keeps them, or the sender's own copy); the server
            // only for a song that is not here.
            var songs: [PlaylistSong] = []
            for (i, t) in tracks.enumerated() {
                var local: URL? = DocumentPrefetch.cached(id: i == 0 ? m.id : "\(m.id)-t\(i)", fileName: t.fileName)
                if local == nil, i == 0 { local = DocumentPrefetch.cached(id: m.id, fileName: m.fileName) }
                var dec: Data? = local.flatMap { try? Data(contentsOf: $0) }
                if dec == nil, let c = m.clientId {
                    dec = try? Data(contentsOf: FileManager.default.temporaryDirectory
                        .appendingPathComponent("sent-file-\(c)-t\(i)"))
                }
                if dec == nil, !t.url.isEmpty, let meta = t.enc,
                   let cipher = try? await MediaSession.fieldData(t.url, via: (cid: sourceCid, mid: m.id)) {
                    dec = await Crypto.shared.decryptBytes(sourceCid, cipher: cipher, meta: meta)
                }
                guard let song = dec else { throw ForwardError.sourceUnavailable }
                songs.append(PlaylistSong(data: song, name: t.fileName, title: t.title, artist: t.artist))
            }
            // The cover: the picture already on this phone when it is there, else from the server.
            var cover: Data?
            if let s = m.thumbUrl, !s.isEmpty {
                cover = await DiskImageCache.shared.rawData(for: s)
            }
            if cover == nil, let s = m.thumbUrl, let meta = m.thumbEnc,
               let cipher = try? await MediaSession.fieldData(s, via: (cid: sourceCid, mid: m.id)) {
                cover = await Crypto.shared.decryptBytes(sourceCid, cipher: cipher, meta: meta)
            }
            // `listName` present = `text` is the caption; an older playlist's `text` is its name.
            try await sendPlaylist(cid: targetCid, songs: songs, title: m.listName ?? m.text, cover: cover,
                                   caption: m.listName == nil ? "" : m.text, clientId: clientId, forwarded: forwarded)
        } else if m.isFile {
            guard let s = m.fileUrl, let meta = m.enc,
                  let cipher = try? await MediaSession.fieldData(s, via: (cid: sourceCid, mid: m.id)),
                  let dec = await Crypto.shared.decryptBytes(sourceCid, cipher: cipher, meta: meta)
            else { throw ForwardError.sourceUnavailable }
            try await sendFile(cid: targetCid, data: dec, fileName: m.fileName ?? "File", clientId: clientId, forwarded: forwarded)
        } else {
            // The quoted post's card goes along (owner 2026-11-17: a forwarded quote arrived as bare
            // text). The same card id, so nothing is counted as a new quote.
            // L-37: a poll's option pictures are the source chat's files, which the new chat cannot
            // open (empty squares): they are left out of the forwarded copy.
            var text = m.text
            if let p = m.poll, !p.images.isEmpty {
                text = Message.pollMarkerText(id: p.id, question: p.question, options: p.options, multiple: p.multiple,
                                              hideVoters: p.hideVoters, correct: p.correct, endsAt: p.endsAt)
            }
            try await sendText(cid: targetCid, text: text, clientId: clientId, forwarded: forwarded,
                               quote: quoteKept, bold: bold, links: links)
        }
    }

    /// The post link of an article post, as its card post carries it (`ArticleCodec.fallbackText`).
    static func articleLink(cid: String, aid: String) -> String {
        "https://fariin.com/c/\(cid)/\(aid)"
    }

    /// A forwarded article (2026-12-01, F1): the link and a quote of its post, marked forwarded.
    /// A post that cannot be quoted (its channel turned Quotes off, no network) goes as the link
    /// alone, which a new app still opens on the article.
    private static func forwardArticle(_ m: Message, from sourceCid: String, to targetCid: String,
                                       clientId: String?) async throws {
        let mid = m.id
        let qid: String? = await Task { @MainActor in
            let token = QuoteStore.shared.start(cid: sourceCid, mid: mid) { nil }
            return (try? await QuoteStore.shared.made(token))?.qid
        }.value
        try await sendText(cid: targetCid, text: articleLink(cid: sourceCid, aid: mid), clientId: clientId,
                           forwarded: isForward(m, from: sourceCid, to: targetCid), quote: qid)
    }

    // MARK: - Instant forward (owner 2026-11-13: "Forwarding must be instant")

    /// The storage path inside one of our download addresses; nil for anything else (an R2
    /// address, a GIF service). The server checks the bucket.
    static func storagePath(ofDownloadURL s: String?) -> String? {
        guard let s, let c = URLComponents(string: s), c.scheme == "https",
              c.host == "firebasestorage.googleapis.com" else { return nil }
        let parts = c.percentEncodedPath.components(separatedBy: "/o/")
        guard parts.count == 2, !parts[1].isEmpty, !parts[1].contains("/") else { return nil }
        return parts[1].removingPercentEncoding
    }

    /// The path a media file's ORIGIN key is made from (shared contract with Android, 2026-11-21).
    /// Our storage addresses as above, and also R2 addresses: "r2:<path>" gives <path>, only under
    /// "chat/" and never with "..". Since group and channel media moved to R2, without this no group
    /// or channel file had an origin, so a channel video forwarded into a 1:1 was always downloaded
    /// again. Only for the origin key: the instant forward still takes `storagePath` and refuses R2.
    static func originPath(ofDownloadURL s: String?) -> String? {
        if let p = storagePath(ofDownloadURL: s) { return p }
        guard let s, s.hasPrefix("r2:") else { return nil }
        let path = String(s.dropFirst(3))
        guard path.hasPrefix("chat/"), !path.contains("..") else { return nil }
        return path
    }

    /// ⛔ FORWARD WITHOUT SENDING THE FILE AGAIN. The old way downloaded the file, decrypted it,
    /// sealed it again and uploaded it again: a 60 MB video was two full transfers (and a video went
    /// through the whole send pipeline again). The reference app forwards by pointing at what the
    /// server already holds; this is the same idea with end-to-end encryption kept:
    ///   1. every file's KEY is opened with the source chat's wrap and wrapped for the target
    ///      (`Crypto.rewrapFileKey`), on this phone, before the server is asked anything;
    ///   2. the `forwardMedia` callable copies the sealed bytes inside the bucket to
    ///      chat/{target}/{new message id}<same suffix> and hands back the new addresses;
    ///   3. the message is written the way the send functions write it, with the new addresses, the
    ///      new keys, the same size, length, waveform, blurhash and inline thumb (sealed for the
    ///      target), `forwarded`/`fwd`, and the same clientId so it replaces the optimistic bubble.
    /// The bytes are never re-encoded, so HD stays HD.
    ///
    /// true = the message is written. false = nothing is left behind and the caller forwards the old
    /// way: a file that is gone from the server (swept, expired), a refusal from the callable, a key
    /// that cannot be re-wrapped, a plain group's file the server did not seal (`seal`), a sealed file into a
    /// plain group whose key this phone cannot open or that the server did not open, an R2 address, a message still being sent, or any error at all. When the copy
    /// succeeded but the message write failed, the copy is removed (`undo`) before falling back.
    private static func instantForward(_ m: Message, from sourceCid: String, to targetCid: String,
                                       clientId: String?, forwarded: Bool) async -> Bool {
        guard m.isImage || m.isVideo || m.isAudio || m.isFile || m.isAlbum,
              !m.isPlaylist,   // L-20: a copy of the message's own file is only the first song
              !m.viewOnce, !m.uploading, m.localImageData == nil, m.localAlbum.isEmpty,
              m.localAudioData == nil, !m.localFile,
              !OfficialChannel.isOfficial(sourceCid), !OfficialChannel.isOfficial(targetCid) else { return false }
        let tap = Date()
        let clientTs = tap.timeIntervalSince1970 * 1000

        // Every file of the message, with the key that opens it.
        struct Part { let path: String; let meta: EncMeta }
        func part(_ url: String?, _ meta: EncMeta?) -> Part? {
            guard let meta, let path = storagePath(ofDownloadURL: url) else { return nil }
            return Part(path: path, meta: meta)
        }
        var parts: [Part] = []
        var fileThumb: Part?
        if m.isAlbum {
            for it in m.album {
                guard let p = part(it.imageUrl, it.enc) else { return false }
                parts.append(p)
                if it.isVideo {
                    guard let v = part(it.videoUrl, it.videoEnc) else { return false }
                    parts.append(v)
                }
            }
        } else if m.isImage {
            guard let p = part(m.imageUrl, m.enc) else { return false }
            parts.append(p)
        } else if m.isVideo {
            guard let clip = part(m.videoUrl, m.enc), let poster = part(m.thumbUrl, m.thumbEnc) else { return false }
            parts += [clip, poster]
        } else if m.isAudio {
            guard let p = part(m.audioUrl, m.enc) else { return false }
            parts.append(p)
        } else if m.isFile {
            guard let p = part(m.fileUrl, m.enc) else { return false }
            parts.append(p)
            // The preview tile is a nicety: one that cannot come along is left out, not a reason to
            // send the whole document again.
            if let t = part(m.thumbUrl, m.thumbEnc) { fileThumb = t; parts.append(t) }
        }
        guard !parts.isEmpty, Set(parts.map(\.path)).count == parts.count else { return false }

        let convRef = db.collection("conversations").document(targetCid)
        let msgRef = convRef.collection("messages").document()
        let newId = msgRef.documentID
        var copied = false
        do {
            var members = await freshGroupMembers(targetCid, nil)
            if members == nil, !targetCid.contains("_") { members = try await groupDocMembers(targetCid) }
            if members == nil, !targetCid.contains("_") { return false }
            let listedPlain = members != nil ? await groupIsPlain(targetCid) : false
            let targetPlain = listedPlain && !GroupCrypto.sealNewMessages

            // Keys first: a key this phone cannot re-wrap costs the server nothing.
            // A sealed part going into a plain group: the server opens it with its key and stores it
            // in the clear (forwardMedia `keys`), so the message carries `.plain` like the group's
            // own uploads and every reader opens it unchanged.
            var newMeta: [String: EncMeta] = [:]
            var clearKeys: [String: [String: String]] = [:]
            // A clear part (a plain group's file) going into a 1:1 or a sealed group: this phone makes
            // a fresh key, wraps it for the target, and the server seals the copy with it (forwardMedia
            // `seal`, owner 2026-11-15). Posters and preview tiles are parts like any other: same rule.
            var sealKeys: [String: [String: String]] = [:]
            // The opened and fresh file keys leave memory on every way out, a throw included.
            defer { clearKeys.removeAll(); sealKeys.removeAll() }
            for p in parts {
                if targetPlain, !p.meta.isPlain {
                    guard let fk = await Crypto.shared.fileKeyForClearCopy(p.meta, fromCid: sourceCid) else { return false }
                    clearKeys[p.path] = ["n": fk.n, "k": fk.k]
                    newMeta[p.path] = .plain
                    continue
                }
                if !targetPlain, p.meta.isPlain {
                    guard let sk = try await Crypto.shared.sealKeyForClearSource(p.meta, fromCid: sourceCid, toCid: targetCid,
                                                                                 members: members, targetPlain: targetPlain)
                    else { return false }
                    sealKeys[p.path] = ["n": sk.n, "k": sk.k]
                    newMeta[p.path] = sk.meta
                    continue
                }
                guard let nm = try await Crypto.shared.rewrapFileKey(p.meta, fromCid: sourceCid, toCid: targetCid,
                                                                     members: members, targetPlain: targetPlain)
                else { return false }
                newMeta[p.path] = nm
            }

            // The 1:1 conversation doc, which the message write needs, alongside the copy.
            var ensureConv: Task<Void, Error>?
            if members == nil {
                let other = targetCid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
                ensureConv = Task { try await convRef.setData(["users": [uid, other]], merge: true) }
            }
            // A seal or an open moves the whole file through the function: that one runs in us-east1,
            // beside the bucket (owner 2026-11-15, 9 s across continents). A plain copy moves no bytes.
            let movesBytes = !clearKeys.isEmpty || !sealKeys.isEmpty
            let callable = movesBytes
                ? Functions.functions(region: "us-east1").httpsCallable("forwardMediaUs")
                : Functions.functions(region: "me-central1").httpsCallable("forwardMedia")
            // Never shorter than the server's own 300 s: a client that gives up first would undo a copy
            // the server is still writing.
            // A plain copy moves no bytes: 30 s, so a stalled call falls back to the old way fast
            // (it is keyed on the new message id and undone on failure).
            callable.timeoutInterval = movesBytes ? 310 : 30
            // Marked before the call: an answer lost on the way back may still have copied.
            copied = true
            var payload: [String: Any] = [
                "srcCid": sourceCid, "msgId": m.id, "dstCid": targetCid, "dstMsgId": newId,
                "objects": parts.map(\.path),
            ]
            if !clearKeys.isEmpty { payload["keys"] = clearKeys }
            if !sealKeys.isEmpty { payload["seal"] = sealKeys }
            defer { payload.removeAll() }   // it holds the keys too
            let res = try await callable.call(payload)
            clearKeys.removeAll()
            sealKeys.removeAll()
            guard let d = res.data as? [String: Any], d["ok"] as? Bool == true,
                  let objs = d["objects"] as? [[String: Any]] else { throw ForwardError.sourceUnavailable }
            var newURL: [String: String] = [:]
            var opened: Set<String> = []
            var sealedByServer: Set<String> = []
            for o in objs {
                if let s = o["src"] as? String, let u = o["url"] as? String { newURL[s] = u }
                if let s = o["src"] as? String, o["opened"] as? Bool == true { opened.insert(s) }
                if let s = o["src"] as? String, o["sealed"] as? Bool == true { sealedByServer.insert(s) }
            }
            // ⛔ A server that ignored `seal` (an older one) copied the CLEAR bytes. A message whose key
            // says sealed over a clear object would be unreadable, and in a 1:1 a clear file is never
            // shown: fall back, the copy is undone below.
            guard parts.allSatisfy({ !$0.meta.isPlain || newMeta[$0.path]?.isPlain == true || sealedByServer.contains($0.path) })
            else { throw ForwardError.sourceUnavailable }
            // A server that ignored the keys copied the sealed bytes: `.plain` over them would be
            // unreadable for everyone, so that is a fall back (the copy is undone below).
            guard parts.allSatisfy({ newMeta[$0.path]?.isPlain != true || $0.meta.isPlain || opened.contains($0.path) })
            else { throw ForwardError.sourceUnavailable }
            guard parts.allSatisfy({ newURL[$0.path] != nil }) else { throw ForwardError.sourceUnavailable }
            /// The new address and key for one of the message's old addresses.
            func moved(_ old: String?) -> (url: String, meta: EncMeta)? {
                guard let path = storagePath(ofDownloadURL: old), let u = newURL[path], let k = newMeta[path] else { return nil }
                return (u, k)
            }

            let sealMembers = members
            func seal(_ s: String) async -> String? {
                if let sealMembers { return try? await Crypto.shared.sealForGroup(s, members: sealMembers, cid: targetCid) }
                return try? await Crypto.shared.encryptForConversation(targetCid, s)
            }

            var msg: [String: Any] = [
                "authorId": uid, "createdAt": FieldValue.serverTimestamp(), "clientTs": clientTs, "text": "",
            ]
            var convUpdate: [String: Any] = ["lastSender": uid, "updatedAt": FieldValue.serverTimestamp()]
            let caption = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let carriesCaption = m.isImage || m.isVideo || m.isAlbum
            if carriesCaption, !caption.isEmpty { msg["text"] = (await seal(caption)) ?? "" }
            if carriesCaption, let bh = m.blurhash, !bh.isEmpty, let s = await seal(bh), !s.isEmpty { msg["blurhash"] = s }
            if carriesCaption, let th = m.thumb, !th.isEmpty, let s = await seal(th), !s.isEmpty { msg["thumb"] = s }
            if let q = m.quoteId, QuoteStore.isQid(q) { msg["quote"] = await quoteWire(q, cid: targetCid, mediaOnly: m.quoteMediaOnly == true) }   // the quoted card goes along (+ its copy, 2026-11-19)

            if m.isAlbum {
                var out: [[String: Any]] = []
                for (i, it) in m.album.enumerated() {
                    guard let img = moved(it.imageUrl) else { throw ForwardError.sourceUnavailable }
                    var row: [String: Any] = ["kind": it.isVideo ? "video" : "image", "imageUrl": img.url,
                                              "enc": img.meta.asDict, "width": it.width, "height": it.height]
                    if it.isVideo {
                        guard let clip = moved(it.videoUrl) else { throw ForwardError.sourceUnavailable }
                        row["videoUrl"] = clip.url; row["videoEnc"] = clip.meta.asDict
                        row["duration"] = MediaDuration.clean(it.duration) ?? 0
                    }
                    // The item's first home (owner 2026-11-15), with its byte count, sealed (bugs 3, 4).
                    // A group seal carries one key wrap per member, so in a big end-to-end group ten
                    // items could push the document toward its size limit: over 4 KB an item goes
                    // without (it downloads, nothing else changes).
                    if let o = await sealedOrigin(originPayload(for: it, at: i, of: m), cid: targetCid,
                                                  members: sealMembers), o.utf8.count <= 4096 { row["origin"] = o }
                    out.append(row)
                }
                msg["type"] = "album"; msg["album"] = out
                let videos = m.album.filter(\.isVideo).count, photos = m.album.count - videos
                convUpdate["lastMessage"] = videos > 0 && photos > 0 ? "🎬 \(out.count) Media"
                    : videos > 0 ? "🎥 \(videos) Video\(videos > 1 ? "s" : "")" : "📷 \(photos) Photos"
                if let first = out.first(where: { ($0["kind"] as? String) == "image" }) ?? out.first,
                   let u = first["imageUrl"] as? String, let e = first["enc"] {
                    convUpdate["lastImageUrl"] = u; convUpdate["lastImageEnc"] = e
                    let rest = out.filter { ($0["imageUrl"] as? String) != u }
                    convUpdate["lastImages"] = ([first] + rest).prefix(3).compactMap { t -> [String: Any]? in
                        guard let tu = t["imageUrl"], let te = t["enc"] else { return nil }
                        return ["imageUrl": tu, "enc": te]
                    }
                }
            } else if m.isImage {
                guard let img = moved(m.imageUrl) else { throw ForwardError.sourceUnavailable }
                msg["type"] = "image"; msg["imageUrl"] = img.url; msg["enc"] = img.meta.asDict
                if let w = m.width, let h = m.height { msg["width"] = w; msg["height"] = h }
                convUpdate["lastMessage"] = "📷 Photo"
                // A Scratch Card stays one on this path too (2026-11-29 check: only the re-upload
                // path kept the cover), and like `sendImage` it puts no picture on the chat list:
                // the old one is cleared so it does not stand in for this photo.
                if let coverId = await forwardScratch(m, to: targetCid) {
                    msg["scratch"] = ScratchCard.wire(id: coverId)
                    convUpdate["lastImageUrl"] = FieldValue.delete()
                    convUpdate["lastImageEnc"] = FieldValue.delete()
                    convUpdate["lastImages"] = FieldValue.delete()
                } else {
                    convUpdate["lastImageUrl"] = img.url; convUpdate["lastImageEnc"] = img.meta.asDict
                }
            } else if m.isVideo {
                guard let clip = moved(m.videoUrl), let poster = moved(m.thumbUrl) else { throw ForwardError.sourceUnavailable }
                msg["type"] = "video"; msg["videoUrl"] = clip.url; msg["enc"] = clip.meta.asDict
                msg["thumbUrl"] = poster.url; msg["thumbEnc"] = poster.meta.asDict
                msg["duration"] = MediaDuration.clean(m.duration ?? 0) ?? 0
                msg["width"] = m.width ?? 720; msg["height"] = m.height ?? 720
                convUpdate["lastMessage"] = "🎥 Video · " + voiceDurationLabel(m.duration ?? 0)
                convUpdate["lastImageUrl"] = poster.url; convUpdate["lastImageEnc"] = poster.meta.asDict
            } else if m.isAudio {
                guard let a = moved(m.audioUrl) else { throw ForwardError.sourceUnavailable }
                msg["type"] = "audio"; msg["audioUrl"] = a.url; msg["enc"] = a.meta.asDict
                msg["duration"] = MediaDuration.clean(m.duration ?? 0) ?? 0; msg["waveform"] = m.waveform
                convUpdate["lastMessage"] = "🎤 Voice message · " + voiceDurationLabel(m.duration ?? 0)
            } else {
                guard let f = moved(m.fileUrl) else { throw ForwardError.sourceUnavailable }
                let name = m.fileName ?? "File"
                var plainName = name
                if sealMembers == nil, Self.sealsFileNames {   // as sendFile
                    msg["fileNameEnc"] = try await Crypto.shared.encryptForConversation(targetCid, name)
                    plainName = Self.fileNameStandIn(name)
                }
                msg["type"] = "file"; msg["fileUrl"] = f.url; msg["enc"] = f.meta.asDict
                msg["fileName"] = plainName; msg["fileSize"] = m.fileSize ?? 0
                if fileThumb != nil, let t = moved(m.thumbUrl) { msg["thumbUrl"] = t.url; msg["thumbEnc"] = t.meta.asDict }
                convUpdate["lastMessage"] = "📄 File"
            }
            if let clientId { msg["clientId"] = clientId }
            // The file's first home (owner 2026-11-15, `Message.origin`): a phone that already holds
            // it under the source message shows this one from that copy, with no download. Sealed
            // like `fwd` in a sealed chat (bug 3), bound to the file's byte count (bug 4).
            // Capped like an album item's: in a very large sealed group the per-member wraps could
            // push the document toward the 1 MB limit; without `origin` the forward just downloads.
            if let o = await sealedOrigin(originPayload(for: m), cid: targetCid, members: sealMembers),
               o.utf8.count <= 4096 {
                msg["origin"] = o
            }
            if forwarded {
                msg["forwarded"] = true
                if let fwd = await sealedForwardSource(cid: targetCid, members: sealMembers) { msg["fwd"] = fwd }
                // The media label is in the clear: the forward mark goes in front (owner 2026-11-14).
                if let line = convUpdate["lastMessage"] as? String { convUpdate["lastMessage"] = Conversation.forwardMark + line }
            }
            if let sealMembers {
                ServerUnread.bump(&convUpdate, members: sealMembers, me: uid)
            } else {
                let other = targetCid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
                convUpdate["unreadCount.\(other)"] = FieldValue.increment(Int64(1))
            }

            // This phone's own copies follow under the new id, so the sender's bubble opens at once.
            if m.isVideo || m.isAlbum {
                if m.isVideo { VideoCache.copy(from: m.id, to: newId) }
                for (i, it) in m.album.enumerated() where it.isVideo { VideoCache.copy(from: "\(m.id)-\(i)", to: "\(newId)-\(i)") }
            }
            if m.isAudio, let local = AudioCache.url(for: m.id), let bytes = try? Data(contentsOf: local) {
                AudioCache.store(bytes, for: newId)
                if let clientId { AudioCache.store(bytes, for: clientId) }
            }
            if m.isImage, let old = m.imageUrl, let img = moved(old),
               let raw = await DiskImageCache.shared.ownRawData(for: old), let ui = UIImage(data: raw) {
                DiskImageCache.shared.store(ui, data: raw, for: img.url, owned: true)
            }

            try await ensureConv?.value
            try Task.checkCancellation()
            let batch = db.batch()
            batch.setData(ServerUnread.mark(msg, group: !targetCid.contains("_")), forDocument: msgRef)
            batch.updateData(FirestorePayload.update(convUpdate, "conv"), forDocument: convRef)
            try await batch.commit()
            if let clientId, m.isImage || m.isVideo { await MediaSend.shared.markItemDone(clientId) }
            DiagLog.add("FWD# instant type=\(msg["type"] as? String ?? "?") files=\(parts.count) "
                        + "ms=\(Int(Date().timeIntervalSince(tap) * 1000))")
            return true
        } catch {
            DiagLog.add("FWD# instant fell back: \(error.localizedDescription.prefix(80))")
            if copied {
                VideoCache.remove(newId)
                _ = try? await Functions.functions(region: "me-central1").httpsCallable("forwardMedia")
                    .call(["undo": true, "dstCid": targetCid, "dstMsgId": newId])
            }
            return false
        }
    }

    /// Recent image messages in a conversation (for the Shared Media section).
    /// Filters client-side to avoid needing a composite index.
    // Warm cache so the profile's "All Media" strip renders INSTANTLY on re-entry instead of popping
    // in after a fresh Firestore round-trip each time ("coming late / not stable").
    @MainActor private static var sharedMediaCache: [String: [Message]] = [:]
    @MainActor static func cachedSharedMedia(_ cid: String) -> [Message]? { sharedMediaCache[cid] }
    /// Sign-out: decrypted messages must not outlive the account in memory (2026-09-24 audit).
    @MainActor static func clearSharedMediaCache() { sharedMediaCache = [:] }

    /// HOW MUCH MEDIA THIS CHAT HAD LAST TIME, remembered on disk per conversation.
    ///
    /// The profile's "All Media" section used to appear only once the network answered, so opening a
    /// profile showed the page WITHOUT it and then shifted everything down a moment later (user
    /// screenshots, one frame before and one after). The in-memory cache only helped on re-entry
    /// within the same app run; a fresh launch always jumped.
    ///
    /// A count survives a relaunch and is enough to settle the layout on the FIRST frame: >0 means
    /// reserve the section and show placeholder tiles while the real thumbnails load; 0 means this
    /// chat has never had media, so nothing is drawn at all and there is nothing to shift. Exactly the
    /// two rules the user stated.
    enum SharedMediaPresence {
        private static let key = "sharedMediaCount.v1"
        static func count(_ cid: String) -> Int {
            (UserDefaults.standard.dictionary(forKey: key) as? [String: Int])?[cid] ?? 0
        }
        static func note(_ cid: String, _ count: Int) {
            var d = (UserDefaults.standard.dictionary(forKey: key) as? [String: Int]) ?? [:]
            guard d[cid] != count else { return }
            d[cid] = count
            UserDefaults.standard.set(d, forKey: key)
        }
    }

    /// Returns nil when the LOAD FAILED, which is a different thing from a chat that has no media —
    /// that is an empty array. The two were indistinguishable before, and the profile treated both as
    /// "no media": a failed load (offline, or a permission hiccup) emptied `mediaHint` and the All
    /// Media section vanished from a chat full of photos (user report + screenshots, build 400).
    static func sharedMedia(_ cid: String) async -> [Message]? {
        // ⚠️ AN EMPTY id IS NOT A DOCUMENT. `documentWithPath:` THROWS `invalid argument` for one —
        // an NSException, which `try?` cannot catch and which aborts the process. Guarded here rather
        // than only at the call sites so no future caller can crash the app by asking about a chat
        // that does not exist.
        guard !cid.isEmpty else { return nil }
        do {
            // 200 MESSAGES, not 60. This is a window over MESSAGES that is then filtered down to media,
            // so the number that matters is how much conversation can sit on top of the last photo
            // before it falls out of view. Sixty is one busy evening of texting: a chat with plenty of
            // photos showed an empty All Media section simply because they had been pushed out of the
            // window. (The proper form is a query on a media flag, which needs a composite index; this
            // is the honest interim, and the local pass in the profile covers the common case for free.)
            let snap = try await HistoryCut.bound(db.collection("conversations").document(cid).collection("messages")
                .order(by: "createdAt", descending: true), cid: cid)
                .limit(to: 200).getDocuments()
            let clearedMs = await clearedAtMillis(cid)
            // Albums COUNT as media (user report: a single photo showed here, a multi-photo album never
            // did — this filter dropped album messages before any view could see them) and are expanded
            // into their individual photos/videos.
            let out = snap.documents
                .map { Message(id: $0.documentID, data: $0.data(), cid: cid, crypto: Crypto.shared) }
                // Never a view-once item (bug search 2026-11-01): the gallery has always left them out,
                // this strip did not, and a tap here opened one without spending it.
                .filter { ($0.isImage || $0.isVideo || $0.isAlbum) && !$0.viewOnce }
                .filter { !$0.predatesThisDevice }   // sealed before this phone's keys (owner 2026-11-10)
                .filter { $0.createdAt.timeIntervalSince1970 * 1000 > clearedMs }   // Clear Chat
                .flatMap { $0.expandedGalleryItems(cid: cid) }
            await MainActor.run {
                sharedMediaCache[cid] = out
                SharedMediaPresence.note(cid, out.count)   // settles the NEXT open's first frame
            }
            return out
        } catch {
            // The warm cache is a real answer; nothing at all is a failure, and says so.
            return await MainActor.run { sharedMediaCache[cid] }
        }
    }

    /// A larger recent window of decrypted messages for the Media Gallery to categorize into
    /// media / audio / links tabs (newest first). Client-side filtering avoids a composite index.
    /// Arrival prefetch, the list's half of "a voice note never spins": the newest voice notes of
    /// a chat, downloaded and decrypted into the AudioCache before the chat is opened. The last 8
    /// messages are fetched and filtered client-side — a `type ==` + `createdAt` query would need
    /// a composite index and fail silently without one. Idempotent: cached ids are skipped, and
    /// one-time notes are never cached anywhere, this path included.
    static func prefetchNewestVoice(cid: String, tries: Int = 4) async {
        guard let snap = try? await HistoryCut.bound(db.collection("conversations").document(cid).collection("messages")
            .order(by: "createdAt", descending: true), cid: cid)
            .limit(to: 8).getDocuments(source: .server) else { return }
        // The bubble comes before its file (`sendAudio`). A note still uploading has nothing to fetch
        // yet, so look again shortly (owner 2026-11-01): a note that arrived while I was on the
        // chat list must be on the phone by the time I open the chat.
        if tries > 1, snap.documents.contains(where: { $0.get("uploading") as? Bool == true && $0.get("type") as? String == "audio" }) {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await prefetchNewestVoice(cid: cid, tries: tries - 1)
            return
        }
        // 2026-10-23: through `MediaFetch.requestVoice`, so the same rules as inside a chat apply
        // here (the Audio row and the network, Low Data Mode, the size ceiling, one-time notes and
        // files sealed before I joined left alone), and the download is the shared job a tap would
        // join. It fetched on its own before, ignoring the Audio row altogether, with no retry, and
        // a tap during it downloaded the same note a second time.
        let notes = snap.documents
            .map { Message(id: $0.documentID, data: $0.data(), cid: cid, crypto: Crypto.shared) }
            .filter { $0.isAudio }
        guard !notes.isEmpty else { return }
        await MainActor.run {
            for m in notes { MediaFetch.requestVoice(m, cid: cid, priority: .auto) }
        }
    }

    /// Returns nil when the LOAD FAILED (2026-09-24 audit). It returned [] before, and the gallery
    /// wrote that empty answer over its cached copy, so one offline open wiped a full gallery.
    static func galleryContent(_ cid: String, limit: Int = 400) async -> [Message]? {
        guard !cid.isEmpty else { return nil }   // an empty id throws an NSException — see `sharedMedia`
        do {
            let snap = try await HistoryCut.bound(db.collection("conversations").document(cid).collection("messages")
                .order(by: "createdAt", descending: true), cid: cid)
                .limit(to: limit).getDocuments()
            let clearedMs = await clearedAtMillis(cid)
            return snap.documents
                .map { Message(id: $0.documentID, data: $0.data(), cid: cid, crypto: Crypto.shared) }
                .filter { $0.createdAt.timeIntervalSince1970 * 1000 > clearedMs }   // Clear Chat
        } catch {
            return nil
        }
    }

    /// My Clear Chat watermark for `cid` (server ms, 0 when never cleared). Media lists read the
    /// messages straight from the server, so they leave out what the chat no longer shows.
    static func clearedAtMillis(_ cid: String) async -> Double {
        let me = uid
        return await MainActor.run {
            ConversationsRepository.shared.conversations.first { $0.id == cid }?.clearedAt[me] ?? 0
        }
    }

    /// Delete all of MY messages in this conversation ("Clear chat" for me).
    static func clearMyMessages(_ cid: String) async {
        guard !cid.isEmpty else { return }   // an empty id throws, it does not return nil — see `sharedMedia`
        do {
            let snap = try await db.collection("conversations").document(cid).collection("messages")
                .whereField("authorId", isEqualTo: uid).getDocuments()
            // Firestore batches cap at 500 writes — chunk so a chat with >500 of my messages
            // doesn't throw and silently delete NOTHING (the old single-batch + swallowed catch).
            let docs = snap.documents
            var i = 0
            while i < docs.count {
                let batch = db.batch()
                for d in docs[i..<min(i + 450, docs.count)] { batch.deleteDocument(d.reference) }
                try await batch.commit()
                i += 450
            }
        } catch { /* ignore */ }
    }

    /// Set or clear my emoji reaction on a message. The emoji is E2E-encrypted
    /// (same as text) so the server never sees the reaction.
    /// False when the reaction did not land (2026-09-24 audit): the callers had no way to tell, so a
    /// refused reaction simply never appeared with nothing said. Offline is not false: the write
    /// waits and lands on reconnect.
    @discardableResult
    static func setReaction(cid: String, messageId: String, emoji: String?, toAuthor: String,
                            group: [String]? = nil, targetText: String? = nil,
                            targetImages: [(url: String, enc: EncMeta?)] = []) async -> Bool {
        let ref = db.collection("conversations").document(cid)
            .collection("messages").document(messageId)
        let convRef = db.collection("conversations").document(cid)
        let started = Date()   // SENDT# react timing (speed plan, ids and ms only)
        guard let emoji else {
            // Speed (plan item 11): the chat doc is read WHILE the reaction is removed, not after,
            // so the retraction no longer waits one round trip for the other. Its answer is still
            // only used once the removal landed, exactly as before.
            let me = uid
            async let previewIsMine: Bool = ((try? await convRef.getDocument())?.data()?["lastReactionBy"] as? String) == me
            guard (try? await ref.updateData(FirestorePayload.update(["reactions.\(me)": FieldValue.delete()], "react"))) != nil else { return false }
            // If MY reaction was the one being previewed in the chat list, retract it.
            if await previewIsMine {
                try? await convRef.updateData([
                    "lastReactionEnc": FieldValue.delete(), "lastReactionBy": FieldValue.delete(),
                    "lastReactionToAuthor": FieldValue.delete(), "lastReactionAt": FieldValue.delete(),
                    "lastReactionToEnc": FieldValue.delete(),
                    "lastReactionToImages": FieldValue.delete(),
                ])
            }
            DiagLog.add("SENDT# react off cid=\(cid.suffix(5)) mid=\(messageId.suffix(5)) ms=\(Int(Date().timeIntervalSince(started) * 1000))")
            return true
        }
        // Group reactions are sealed for ALL members (so everyone sees the emoji); 1:1 to the other.
        var members = await freshGroupMembers(cid, group)   // 2026-09-24 fix-all #111
        if members == nil, !cid.contains("_") { members = (try? await groupDocMembers(cid)) ?? nil }
        let enc: String?
        if let members { enc = try? await Crypto.shared.sealForGroup(emoji, members: members, cid: cid) }
        else { enc = try? await Crypto.shared.encryptForConversation(cid, emoji) }
        // Dotted field update — only touches my own key, so concurrent reactions never clobber.
        guard let enc else { return false }
        do {
            // Surface it in the chat list ("Reacted 🙏"). Deliberately does NOT bump updatedAt: a
            // reaction shouldn't reorder chats or re-arm unread; the list preview just changes in
            // place while the reaction is the newest event.
            // ⛔ AND WHAT IT WAS ON, SEALED THE SAME WAY — owner, 2026-09-26: 'You reacted 😎 to
            // "Voice message"', as the reference app's list says it. Sealed like the emoji, so the
            // server never has the words. Deleted when absent so a stale one never outlives it.
            var targetEnc: String?
            if let t = targetText?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                let snippet = String(t.prefix(60))
                if let members { targetEnc = try? await Crypto.shared.sealForGroup(snippet, members: members, cid: cid) }
                else { targetEnc = try? await Crypto.shared.encryptForConversation(cid, snippet) }
            }
            // ⛔ THE PICTURES IT WAS ON — owner, 2026-10-03: the list shows the real photo, an album
            // as up to three overlapping. The same url + wrapped-key pair a photo message already
            // leaves on this document as `lastImageUrl`/`lastImageEnc`, so nothing new is exposed.
            // 1:1 only: the group rule is an allow-list without this key, and groups are off.
            let images: [[String: Any]] = (members == nil ? targetImages : []).prefix(3).map { t in
                var row: [String: Any] = ["url": t.url]
                if let e = t.enc { row["enc"] = e.asDict }
                return row
            }
            let preview: [String: Any] = [
                "lastReactionEnc": enc, "lastReactionBy": uid,
                "lastReactionToAuthor": toAuthor,
                "lastReactionAt": FieldValue.serverTimestamp(),
                "lastReactionToEnc": targetEnc.map { $0 as Any } ?? FieldValue.delete(),
                "lastReactionToImages": images.isEmpty ? FieldValue.delete() : images,
            ]
            let reaction = FirestorePayload.update(["reactions.\(uid)": enc], "react")
            // Speed (plan item 11): the reaction and the chat-list preview go in ONE batch, so the
            // preview no longer waits a server round trip behind the reaction. A batch is all or
            // nothing, which keeps the 2026-09-24 audit rule (preview only when the reaction itself
            // landed: a message deleted meanwhile fails both, and the list never says "Reacted 🙏"
            // about nothing).
            // Speed review (regression): only where the rules accept the preview. A channel
            // follower may not write the chat doc, and a group's non-admin member may not write
            // `lastReactionToImages` (not in the member list of firestore.rules). There the preview
            // was always refused on its own; inside a batch it would take the reaction down with
            // it (a local add, a rollback, then the fallback re-adding it: a flicker and an extra
            // round trip). Those keep the old two-step order below.
            let isChannel = await MainActor.run { Conversation.Right.isChannel(cid) }
            let previewAccepted = cid.contains("_") || (!isChannel && images.isEmpty)
            if previewAccepted {
                let batch = db.batch()
                batch.updateData(reaction, forDocument: ref)
                batch.updateData(preview, forDocument: convRef)
                if (try? await batch.commit()) != nil {
                    DiagLog.add("SENDT# react on cid=\(cid.suffix(5)) mid=\(messageId.suffix(5)) ms=\(Int(Date().timeIntervalSince(started) * 1000)) batch=1")
                    return true
                }
            }
            // Refused, or not batched (see above). The old two-step order, so the result is exactly what it always was: the
            // reaction alone (false when it cannot land, e.g. the message is gone), then the preview
            // as a best-effort write, so a refused preview never costs the reaction itself.
            guard (try? await ref.updateData(reaction)) != nil else { return false }
            try? await convRef.updateData(preview)
            DiagLog.add("SENDT# react on cid=\(cid.suffix(5)) mid=\(messageId.suffix(5)) ms=\(Int(Date().timeIntervalSince(started) * 1000)) batch=0")
        }
        return true
    }

    /// Write ONE call record into the shared chat, keyed by callId so the two ends converge on a single
    /// row rather than creating duplicates.
    ///
    /// The old doc comment claimed "whoever writes first wins; the other's create is a no-op". That was
    /// FALSE for a non-merging setData: BOTH ends reach here and the second write clobbered the first, so
    /// authorId and callDuration were whichever device happened to land last (the two sides compute
    /// duration from their own connectedDate, so they never agree). Now merged, and only the CALLER
    /// writes the duration — one authoritative source instead of a race. The callee's row still creates
    /// the record on its own if the caller never manages to write, so nothing is lost.
    /// Stores who the caller was, so each client renders outgoing/incoming for itself.
    /// The LIVE call row (owner's 2026-08-12 reference, both sides): written the moment the call doc
    /// exists, so the chat shows a "Ringing" bubble while the phone is still ringing. recordCall
    /// later merges the final outcome onto the SAME doc, so the row transforms in place. Only the
    /// CALLER writes it — one creator; the callee sees it arrive through the normal listener.
    static func recordCallRinging(cid: String, callId: String, callerUid: String, video: Bool) async {
        try? await db.collection("conversations").document(cid)
            .collection("messages").document("call_\(callId)").setData([
                "type": "call",
                "authorId": callerUid,
                "callerUid": callerUid,
                "callOutcome": "ringing",
                "callVideo": video,
                "text": "",
                "createdAt": FieldValue.serverTimestamp(),
            ], merge: true)
    }

    /// Flip the live row to "ongoing" once the call connects. updateData so a row that was never
    /// created (old-build caller) is a silent no-op rather than a half-made record.
    static func markCallOngoing(cid: String, callId: String) async {
        try? await db.collection("conversations").document(cid)
            .collection("messages").document("call_\(callId)")
            .updateData(["callOutcome": "ongoing"])
    }

    static func recordCall(cid: String, callId: String, callerUid: String, outcome: String, video: Bool, durationSec: Int) async {
        let convRef = db.collection("conversations").document(cid)
        let msgRef = convRef.collection("messages").document("call_\(callId)")
        var fields: [String: Any] = [
            "type": "call",
            "authorId": callerUid,             // deterministic: the caller, not whoever wrote last
            "callerUid": callerUid,            // viewer compares to itself for direction
            "callOutcome": outcome,            // answered | missed (live rows: ringing | ongoing)
            "callVideo": video,                // video call (log/preview label)
            "text": "",
        ]
        if uid == callerUid { fields["callDuration"] = durationSec }
        // The row's time is when the call STARTED RINGING (the live row wrote it — the standard apps stamp
        // it that way too). Re-stamping on the final merge shoved the row past messages sent DURING
        // the call once re-sorted from the server. Stamp only when this write is the creator (the
        // other side never wrote the live row, e.g. an old build placed the call).
        let existing = try? await msgRef.getDocument()
        // audit M-036, 2026-10-07: a late or repeated ring (a push APNs held until after the call,
        // or the callee's other device that lost the answered-elsewhere race) finished as "missed"
        // on THIS phone and merged that over the shared row, so a call somebody answered turned
        // into a red "Missed call" in the chat, the preview and the Calls tab. An answered call
        // stays answered: a "missed" from any device does not overwrite it, nor the preview.
        if outcome == "missed", existing?.data()?["callOutcome"] as? String == "answered" { return }
        if existing?.exists != true {
            fields["createdAt"] = FieldValue.serverTimestamp()
        }
        do {
            try await msgRef.setData(fields, merge: true)
        } catch _ where fields["createdAt"] != nil {
            // audit M-149, 2026-10-07: the read said "no row", and the other side's live row landed
            // before this write. The write was then an UPDATE that also changed `createdAt`, which
            // the rules refuse (only the outcome, duration and video keys may change), so this
            // side's outcome was lost silently. Write the outcome again without the stamp: the row
            // keeps the time the other side gave it.
            fields.removeValue(forKey: "createdAt")
            try? await msgRef.setData(fields, merge: true)
        } catch {}
        // Declines write NO marker of their own (owner's 2026-08-12 order): a rejected
        // call records as missed everywhere, so callers can never tell a decline from a ring-out.
        let marker: String = {
            if outcome == "missed" { return video ? "📹 Missed video call" : "📞 Missed call" }
            return video ? "📹 Video call" : "📞 Call"
        }()
        try? await convRef.setData([
            "lastMessage": marker,
            // ⛔ THE CALLER'S UID, AND THE CHAT LIST NEEDS IT TO TELL THE STORY STRAIGHT. His report,
            // 2026-08-29: he placed a call nobody answered and his own chat list said red "Missed
            // call", as though he had missed it.
            //
            // The marker above cannot carry the answer, because ONE conversation document is read by
            // BOTH phones and each of them has to draw the opposite thing. So the direction has to
            // travel as a uid the reader compares to itself, exactly as the call MESSAGE already
            // does with `callerUid`.
            //
            // ⚠️ THIS FIELD USED TO BE CLEARED ON PURPOSE and the reason was real: it named whoever
            // sent the previous message, so the row drew MY delivery ticks beside a call record,
            // which is not my message and has no sent/read state. The ticks are suppressed by the
            // row itself now (a call marker never draws them), so the field is free to mean what its
            // name says.
            //
            // ⚠️ OLD ROWS STAY AMBIGUOUS. Conversations whose last event is a call recorded before
            // today hold an empty `lastSender` and there is nothing anywhere that remembers who
            // called; those keep rendering as they did.
            "lastSender": callerUid,
            "updatedAt": FieldValue.serverTimestamp(),
        ], merge: true)
        // Keep the Calls tab (list + missed badge) live — the history repo has no listener.
        // audit M-150, 2026-10-07: only this chat's rows changed, so only this chat is re-read.
        await CallsRepository.shared.refreshAfterCall(cid: cid)
    }

    /// "0:53" — voice-note length for markers and previews.
    static func voiceDurationLabel(_ seconds: Double) -> String {
        let d = MediaDuration.whole(seconds, rounded: true)
        return String(format: "%d:%02d", d / 60, d % 60)
    }

    /// Remote limit (flags 2026-11-13, deleteForEveryoneHours, default 0 = no window): whether MY OWN message
    /// `m` in `cid` may still go for everyone. Inside the window always; past it only in a channel
    /// (no window there, as with Edit) or as a group admin who may remove messages. The same answer
    /// ThreadView.canDeleteForEveryone gives the bubble, for the photo viewer, video screen and gallery.
    /// A group chat, the way the bubble's delete menu decides it (ThreadView: `conversation?.isGroup
    /// ?? !cid.contains("_")`). ⛔ A group has no Delete for Me (owner 2026-10-26).
    static func deletesOnlyForEveryone(cid: String) -> Bool {
        ConversationsRepository.shared.conversations.first(where: { $0.id == cid })?.isGroup ?? !cid.contains("_")
    }

    static func ownDeleteForEveryoneOpen(_ m: Message, cid: String) -> Bool {
        // 0 (the default, owner 2026-11-13) = no window: always open, as before the limit existed.
        let window = Limits.deleteForEveryoneSeconds
        // Server clock (audit 2026-11-26): the rules judge this window by `request.time`.
        if window <= 0 || ServerClock.now.timeIntervalSince(m.createdAt) < window { return true }
        guard let c = ConversationsRepository.shared.conversations.first(where: { $0.id == cid }) else { return false }
        return c.isChannel || (c.isGroup && c.adminCan(uid, .deleteMessages))
    }

    /// Delete for Everyone. Returns false when the server refused, so the caller can say so.
    ///
    /// THIS WAS `try?`, AND THAT WAS THE BUG. A swallowed error on a user-initiated destructive action
    /// is indistinguishable from a dead button: the message stayed, no alert appeared, and there was
    /// nothing anywhere to say why. The tell was that "Delete for Me" worked from the SAME alert — same
    /// wiring, same dismissal, different one line — which rules out the UI and points at this call.
    ///
    /// The refusal itself is almost certainly the Firestore rules (the rules are not in this repo; fetch
    /// them with the Rules REST API before assuming otherwise). Surfacing the error is what makes that
    /// diagnosable at all, and a destructive action must never fail silently either way.
    ///
    /// `albumItemURL` (2026-11-26, audit A25): for an album page, the page's own stored file link
    /// (`imageUrl`, or `videoUrl` for a clip), so the album item is found by WHAT it is rather than
    /// by a place that a delete already in flight may have moved. Ignored for any other message.
    @discardableResult
    static func deleteMessage(cid: String, messageId: String, albumItemURL: String? = nil) async -> Bool {
        // The chat list's remembered line may be this message's words (LastGoodPreview).
        LastGoodPreview.forget(cid)
        // A "<parentId>-<index>" id is a synthetic ALBUM CHILD (the viewer's album pages, the gallery's
        // expanded items). There is no such doc on the server — the whole album is ONE message — and
        // the delete rule's resource.data lookup on a nonexistent doc reads as a refusal, which is the
        // user's "couldn't delete for everyone" on an album photo. Deleting an album item means EDITING
        // the album: rewrite the parent's raw album array without that item; deleting the LAST item
        // deletes the message itself. Firestore auto-ids never contain "-". A pending message's id is a
        // UUID (which does contain dashes) — the Int() parse of everything after the FIRST dash rejects
        // those, since a UUID tail is never pure digits.
        if let dash = messageId.firstIndex(of: "-"),
           let index = Int(messageId[messageId.index(after: dash)...]) {
            return await deleteAlbumItem(cid: cid, parentId: String(messageId[..<dash]), index: index, itemURL: albumItemURL)
        }
        do {
            // Read the doc BEFORE deleting it: once it's gone there is no way to know which Storage
            // objects belonged to it, and nothing else in the app ever deletes chat media (audit).
            // "Delete for everyone" and the disappearing timer both promise the content is gone, so
            // the ciphertext should not outlive the message it belonged to.
            let ref = db.collection("conversations").document(cid).collection("messages").document(messageId)
            // `try`, NOT `try?`. With `try?` a failed READ came back nil, and the "already gone"
            // branch below treats nil exactly like a missing document: it returned SUCCESS, deleted
            // nothing, and showed no error. The owner deleted a forwarded gif and it simply stayed,
            // with no alert, because the app believed it had already been removed. A read we could
            // not perform is not proof of anything, so it now throws to the catch and is reported.
            let snap = try await ref.getDocument()
            // ALREADY GONE = SUCCESS. Deleting twice is not an error, the end state the caller asked
            // for is already true. The rule reads `resource.data` to decide who may delete, and on a
            // missing document that lookup is null, so a second delete comes back as a REFUSAL. The
            // user deletes a message, it vanishes, they are not sure it worked, they try again, and
            // the app tells them "the server refused, the message is still there for both of you"
            // about a message that is gone (owner screenshot). Still clean up below, in case the doc
            // went while its pin or summary did not.
            if !snap.exists {
                await removePinnedMessage(cid, messageId)
                await clearSummaryIfNewest(cid: cid, deletedId: messageId)
                return true
            }
            let blobs = mediaStorageURLs(in: snap.data())
            // 2026-09-24 feature-audit: read before the strip below removes them.
            let reactionsBefore = snap.data()?["reactions"] as? [String: Any]

            // TOMBSTONE, not a hole. The document survives carrying `deleted`, with every content
            // field stripped, so both sides see that something was here and was removed instead of a
            // message silently vanishing and leaving the other person wondering what they missed.
            // This is what the standard messengers do.
            //
            // Costs nothing to keep: the MEDIA is still deleted from Storage below, and Storage is
            // where the money is. What remains is a few bytes of marker in a document that already
            // existed.
            //
            // Falls back to the hard delete if the server refuses the update, so a rules setup that
            // only permits deletes still behaves exactly as it does today rather than failing.
            // SECOND delete on a tombstone removes it outright. The first leaves the marker so the
            // other person knows something was here; deleting that marker is the owner saying they
            // want the trace gone too, and there is no content left to protect by then.
            let alreadyTombstone = snap.data()?["deleted"] as? Bool == true

            var markedDeleted = false
            if !alreadyTombstone {
                do {
                    // TYPE GOES BACK TO TEXT, and that one field is what keeps the rest of the app
                    // honest. A tombstone that stayed type "image" still answered isImage, so it
                    // turned up in All Media as a broken tile with no photo behind it, and in the
                    // profile's media grid, and in the gallery expansion. Fixing those filters one
                    // by one would have missed the next one; a deleted message simply is not media.
                    var strip: [String: Any] = [
                        "deleted": true, "text": "", "type": "text", "enc": FieldValue.delete(),
                    ]
                    for k in ["imageUrl", "videoUrl", "thumbUrl", "audioUrl", "fileUrl", "album",
                              "fileName", "fileSize", "waveform", "duration", "blurhash", "linkPreview",
                              "poll", "locationCard", "contactCard", "replyTo", "reactions",
                              "videoEnc", "thumbEnc", "viewOnce", "mentions",
                              // The Forwarded tag sits ABOVE the bubble, so it survived the content
                              // being stripped and read "Forwarded / This message was deleted".
                              "forwarded", "fwd",   // and where it was forwarded from (2026-11-10)
                              // 2026-09-24 feature-audit: `thumb` (the sealed preview every photo,
                              // video and file send writes) and `edits` (the edit history) were
                              // missing here while the rule refuses a tombstone that keeps either.
                              // So every media or edited message had its tombstone REFUSED and fell
                              // to the hard delete below, losing the placeholder.
                              "thumb", "edits", "editedAt",
                              // 2026-11-06 check: a quote, and the bubble style, go with the content
                              // (the rule refuses a tombstone that keeps `quote`, and a deleted bubble
                              // must not keep its style).
                              "quote", "bs", "bsd",
                              // 2026-11-17 (live rule 8ff71e23 allows them): bold spans, the file's
                              // first home and its sealed name are content too.
                              "fmt", "origin", "fileNameEnc", "fwdChannel"] {
                        strip[k] = FieldValue.delete()
                    }
                    // Bold spans go too; only when present, so rules without `fmt` still pass.
                    if snap.data()?["fmt"] != nil { strip["fmt"] = FieldValue.delete() }
                    // A 1:1 document's sealed real name (audit M11) goes with the file. Only when
                    // present, so rules from before `fileNameEnc` was on the tombstone list still pass.
                    if snap.data()?["fileNameEnc"] != nil { strip["fileNameEnc"] = FieldValue.delete() }
                    // A Scratch Card's cover marker goes with the photo (2026-11-30, A22). Only when
                    // present, so plain deletes still pass rules from before `scratch` was listed.
                    if snap.data()?["scratch"] != nil { strip["scratch"] = FieldValue.delete() }
                    // 2026-09-24 feature-audit: a group admin (the "Delete messages" right) deleting
                    // someone else's message signs it, so the author's bubble does not claim "You
                    // deleted this message". Never written on my own message, so an own delete stays
                    // accepted by rules that predate this field.
                    if (snap.data()?["authorId"] as? String) != uid { strip["deletedBy"] = uid }
                    try await ref.updateData(strip)
                    markedDeleted = true
                } catch {
                    #if DEBUG
                    debugLog("[deleteMessage] tombstone refused, falling back to hard delete: \(error)")
                    #endif
                }
            }
            // Nothing marked means either this WAS already a marker, or the server refused the flag.
            // Either way the document goes.
            // 2026-09-24 feature-audit: THE FILES GO WHILE THE DOC STILL EXISTS. The Storage delete
            // rule reads this message doc to see who wrote it; after a hard delete there is nothing
            // to read, so every file of a hard-deleted message was refused and stayed in the bucket.
            // Tombstone path: the marker is there now. Hard-delete path: sweep first, then delete.
            // Best-effort either way: a file that will not go never fails the delete.
            for u in blobs {
                if R2Media.isRef(u) { try? await R2Media.delete(u); continue }
                try? await Storage.storage().safeReference(forURL: u)?.delete()
            }
            if !markedDeleted { try await ref.delete() }
            // ⛔ AND THE DECRYPTED COPIES ON THIS PHONE. The comment at the top of this method says
            // the ciphertext must not outlive the message — and until now that promise was kept on
            // the SERVER and broken on the DEVICE.
            //
            // The plaintext lives in three local stores, and `AudioCache.remove` / `VideoCache.remove`
            // had no callers anywhere in the app: the only removals were the wholesale `removeAll()`
            // at sign-out and in Settings. So a voice note, video or photo that was deleted for
            // everyone — or that expired on the disappearing timer, which routes here too — stayed
            // on both phones as a readable file, indefinitely. The one thing "delete for everyone"
            // exists to guarantee was the one thing it did not do.
            //
            // Best-effort and after the doc is gone, for the same reason the Storage loop above is:
            // a local file we cannot remove must not turn a successful delete into a reported one.
            await purgeLocalCopies(messageId: messageId, blobs: blobs, cid: cid)
            // Clean up what a bare doc delete leaves behind (audit):
            // • a PIN pointing at it — pinnedMessageIds is shared state and nothing else ever
            //   removes the id, so both people kept a dead "Tap to view" pin forever;
            // • the conversation SUMMARY, if this was the newest message — the deleted text (and a
            //   photo's thumbnail) stayed readable in BOTH chat lists indefinitely, which is exactly
            //   what "delete for everyone" promises it won't.
            await removePinnedMessage(cid, messageId)
            await clearSummaryIfNewest(cid: cid, deletedId: messageId)
            await clearReactionPreviewIfFrom(cid: cid, reactions: reactionsBefore)
            // A collab post's copy (owner 2026-12-19): the original stops naming this channel.
            // Best-effort; the delete already happened.
            if snap.data()?["collabOf"] != nil {
                Task.detached { await CollabService.leave(cid: cid, mid: messageId) }
            }
            return true
        } catch {
            #if DEBUG
            debugLog("[deleteMessage] refused for \(cid)/\(messageId): \(error)")
            #endif
            return false
        }
    }

    /// Every Storage object a message doc owns: photo, video + its poster, voice note, file, each
    /// album item (and each album video's own poster), and a sealed link-preview image. Reads the RAW
    /// doc so it covers types the client model may not expose.
    /// ⛔ THE OTHER HALF OF A DELETE: the decrypted copies this phone kept.
    ///
    /// `deleteMessage` removes the document and every Storage object it named. Until this existed
    /// that was the whole story, and it left the plaintext behind in three places:
    ///
    ///   · `AudioCache` — the decrypted voice note, keyed by message id.
    ///   · `VideoCache` — the decrypted video, keyed by message id.
    ///   · `DiskImageCache` — photos and thumbnails, keyed by their Storage URL, and written with
    ///     `owned: true`, which every other removal path in that file deliberately spares.
    ///
    /// Both per-message removals had no callers at all before this; the only thing that ever emptied
    /// those stores was the wholesale wipe at sign-out. So "delete for everyone" and the
    /// disappearing timer both destroyed the server's ciphertext and left a readable file on both
    /// devices for good.
    ///
    /// ⚠️ Also drops the chat's search corpus, which is a THIRD copy of the same content — decrypted
    /// message text in a process-lifetime static with a two-minute TTL. Without this the deleted
    /// words stayed findable, in the clear, after the app had reported them destroyed.
    ///
    /// Every step is best-effort and none of them can fail the delete: the message is already gone
    /// by the time this runs, and a file we could not remove is not a reason to tell the user the
    /// delete failed.
    @MainActor
    private static func purgeLocalCopies(messageId: String, blobs: [String], cid: String) {
        AudioCache.remove(messageId)
        VideoCache.remove(messageId)
        for u in blobs { DiskImageCache.shared.remove(url: u) }
        MessageSearch.invalidateChat(cid)
    }

    /// The same, for a message that went without this phone deleting it: its timer ran out or the
    /// sender deleted it for everyone (bug search 2026-11-01). The server cannot reach these files.
    /// `cid` nil only from the closed-chat sweep, which has no search corpus to drop.
    @MainActor
    static func forgetLocalCopies(of m: Message, cid: String?) {
        AudioCache.remove(m.id)
        VideoCache.remove(m.id)
        var urls = [m.imageUrl, m.thumbUrl].compactMap { $0 }
        for item in m.album { urls.append(item.imageUrl) }
        for u in urls where !u.isEmpty { DiskImageCache.shared.remove(url: u) }
        // The opened copy of a document, kept for the next tap (bug hunt J-31).
        if m.fileUrl != nil {
            try? FileManager.default.removeItem(at: DocumentPrefetch.localURL(id: m.id, fileName: m.fileName)
                .deletingLastPathComponent())
        }
        if let cid { MessageSearch.invalidateChat(cid) }
    }

    private static func mediaStorageURLs(in data: [String: Any]?) -> [String] {
        guard let d = data else { return [] }
        // An article's cover and pictures belong to the server's article cleanup (articleDelete,
        // articleCleanup), which also keeps the copies a report pins. The phone never removes them.
        if d["article"] is [String: Any] || (d["wasArticle"] as? Bool) == true { return [] }
        var out: [String] = []
        for key in ["imageUrl", "videoUrl", "thumbUrl", "audioUrl", "fileUrl"] {
            if let s = d[key] as? String, s.hasPrefix("http") || R2Media.isRef(s) { out.append(s) }
        }
        if let album = d["album"] as? [[String: Any]] {
            for it in album {
                for key in ["imageUrl", "videoUrl", "fileUrl"] {   // fileUrl: a playlist's songs
                    if let s = it[key] as? String, s.hasPrefix("http") || R2Media.isRef(s) { out.append(s) }
                }
            }
        }
        if let lp = d["linkPreview"] as? [String: Any], let s = lp["imageUrl"] as? String,
           s.hasPrefix("http") { out.append(s) }
        // A GIF is a public Giphy url we never uploaded — deleting it is not ours to do.
        if (d["type"] as? String) == "gif" { return [] }
        // A video sticker's MP4 rides in `stkVideoUrl`: a per-message one (`chat/{cid}/{mid}.v.enc`,
        // the upload fallback) is this message's own file and goes with it (deep check L1).
        if (d["type"] as? String) == "sticker", let v = d["stkVideoUrl"] as? String,
           v.hasPrefix("http") || R2Media.isRef(v) { out.append(v) }
        // A library sticker file is shared by every message that sends it (SPEC R3): never ours to
        // delete with one message.
        return out.filter { !StickerURLs.isLibraryStickerUrl($0) }
    }

    /// 2026-09-24 feature-audit: the chat list's "Reacted …" preview came from a message that has
    /// just been deleted for everyone, so clear it; it outlived the message indefinitely. The
    /// conversation doc does not name the message, but `setReaction` writes the SAME ciphertext
    /// to the message's `reactions[uid]` and to `lastReactionEnc`, and each seal is unique, so an
    /// equal pair identifies the message. The server's expiry sweep does the same check.
    private static func clearReactionPreviewIfFrom(cid: String, reactions: [String: Any]?) async {
        guard let reactions, !reactions.isEmpty else { return }
        let convRef = db.collection("conversations").document(cid)
        guard let d = try? await convRef.getDocument().data(),
              let by = d["lastReactionBy"] as? String, let enc = d["lastReactionEnc"] as? String,
              (reactions[by] as? String) == enc else { return }
        try? await convRef.updateData([
            "lastReactionEnc": FieldValue.delete(), "lastReactionBy": FieldValue.delete(),
            "lastReactionToAuthor": FieldValue.delete(), "lastReactionAt": FieldValue.delete(),
            "lastReactionToEnc": FieldValue.delete(),
            // Deleting a key that is not there changes nothing, so a group's allow-list rule
            // never sees this one.
            "lastReactionToImages": FieldValue.delete(),
        ])
    }

    /// After the newest message is deleted, re-point the conversation summary at whatever is now
    /// newest (or clear it when nothing is left). Best-effort: a failure here never fails the delete.
    /// A group whose chat-list preview still says "This message was deleted" (written before groups
    /// stopped showing that line, owner 2026-10-26): the same guarded rewrite a delete does, which
    /// now skips deleted messages in a group. Best effort.
    static func repairGroupDeletedPreview(cid: String) async {
        guard !cid.contains("_") else { return }
        if serverOwnsPreview(cid) || serverOwnsDeletePreview(cid) { return }
        let convRef = db.collection("conversations").document(cid)
        await rewriteSummaryGuarded(convRef) { await summaryOfNewest(convRef) }
    }

    /// ⛔ A CHANNEL'S PREVIEW IS THE SERVER'S (CHANNEL-SYNC-SPEC.md 3-4, owner 2026-11-09): it is
    /// recomputed there from the newest post that is not deleted, scanning as far as needed. The
    /// app no longer rewrites it after a delete; groups and 1:1 chats are unchanged.
    private static func serverOwnsPreview(_ cid: String) -> Bool {
        !cid.contains("_") && Conversation.Right.isChannel(cid)
    }

    /// H-74: a plain member could rewrite a group's preview in anyone's name through this rewrite.
    /// With `serverGroupSummary` on, the server redoes a group's preview on every delete instead.
    private static func serverOwnsDeletePreview(_ cid: String) -> Bool {
        !cid.contains("_") && ConfigClient.bool(ConfigClient.K.serverGroupSummary)
    }

    private static func clearSummaryIfNewest(cid: String, deletedId: String) async {
        if serverOwnsPreview(cid) || serverOwnsDeletePreview(cid) { return }
        let convRef = db.collection("conversations").document(cid)
        // 2026-09-24 audit: through `rewriteSummaryGuarded`, so a message sent while this was
        // reading is not overwritten by the summary of the one before it.
        await rewriteSummaryGuarded(convRef) { await summaryOfNewest(convRef) }
    }

    /// The summary fields for whatever message is newest right now. Split out of
    /// `clearSummaryIfNewest` on 2026-09-24 (audit) so the guarded writer can recompute it.
    /// nil = the newest message could not be read, so nothing may be written.
    private static func summaryOfNewest(_ convRef: DocumentReference) async -> [String: Any]? {
        // ⛔ A GROUP SKIPS ITS DELETED ONES (owner 2026-10-26): a group shows no "deleted" line in
        // the chat, so the chat list must not either; its preview is the newest message still there.
        // A 1:1 keeps the tombstone line, as before.
        let group = !convRef.documentID.contains("_")
        // ⛔ FROM THE SERVER, AND A FAILED READ WRITES NOTHING (owner 2026-11-13: the chat list row
        // of a chat whose last message is a call was empty; the chat doc held lastMessage ""). The
        // read was `try?` with the default source, so an error, or an offline answer from a cache
        // holding none of this chat's messages, looked exactly like "nothing left at all" and the
        // summary was wiped. Only the server's answer may say the chat is empty.
        guard let newest = try? await HistoryCut.bound(convRef.collection("messages")
            .order(by: "createdAt", descending: true), cid: convRef.documentID).limit(to: group ? 25 : 1)
            .getDocuments(source: .server) else { return nil }
        // A channel also skips an admin's wallpaper line (owner 2026-11-07: deleting the newest post
        // left that hidden line as the preview, so the chat list showed a blank row).
        let channel = group && Conversation.Right.isChannel(convRef.documentID)
        let pick = group
            ? newest.documents.first(where: {
                let d = $0.data()
                if (d["deleted"] as? Bool) == true { return false }
                if channel, (d["type"] as? String) == "system",
                   ThreadRepository.isWallpaperNotice(d["text"] as? String ?? "") { return false }
                return true
            })
            : newest.documents.first
        guard let doc = pick else {
            // A group whose 25 newest are all deleted is not proof the chat is empty: keep the line.
            if group, !newest.documents.isEmpty { return nil }
            // Nothing left at all.
            return [
                "lastMessage": "", "lastSender": "",
                "lastImageUrl": FieldValue.delete(), "lastImageEnc": FieldValue.delete(),
            ]
        }
        let d = doc.data()
        // The tombstone is still the newest message now that deleting keeps the document, and its
        // text is empty, which would leave the chat list showing a blank line. A plaintext marker
        // instead, the same way "GIF" and "📷 Photo" already ride this field un-encrypted.
        let deletedNewest = d["deleted"] as? Bool == true
        var update: [String: Any] = [
            "lastMessage": deletedNewest ? "This message was deleted" : summaryText(d),
            "lastSender": d["authorId"] as? String ?? "",
        ]
        // A forward's clear line gets its mark back (owner 2026-11-14); sealed words cannot be re-marked.
        if !deletedNewest, d["forwarded"] as? Bool == true, let l = update["lastMessage"] as? String,
           !l.isEmpty, !l.hasPrefix("enc") {
            update["lastMessage"] = Conversation.forwardMark + l
        }
        // 2026-10-19 groups v2: a member's words in the clear keep their name in the list
        // (Conversation.lastPlainTag); a notice or a call row does not get one.
        let line = update["lastMessage"] as? String ?? ""
        let kind = d["type"] as? String ?? ""
        if !convRef.documentID.contains("_"), !deletedNewest, kind != "system", kind != "call",
           !line.isEmpty, !line.hasPrefix("enc") {
            update["lastPlainTag"] = Conversation.plainTag(line)
        }
        // Carry the new newest message's thumbnail, or drop the stale one.
        // ⛔ AN ALBUM KEEPS ITS PICTURES (owner 2026-11-10: "2 Photos" with no picture in the list).
        // Its tiles live in `album`, not on the message itself, so this rebuild (a delete, a
        // disappearing message running out) dropped the thumbnail and the stack. Same fields the
        // album send writes: the first tile, and up to 3 for the overlapped stack.
        let tiles = (d["album"] as? [[String: Any]] ?? []).filter {
            ($0["imageUrl"] as? String)?.isEmpty == false && $0["enc"] is [String: Any]
        }
        if let u = d["imageUrl"] as? String, let e = d["enc"] as? [String: Any],
           (d["viewOnce"] as? Bool) != true, d["scratch"] == nil {   // a Scratch Card shows no picture (2026-11-29)
            update["lastImageUrl"] = u; update["lastImageEnc"] = e
            update["lastImages"] = FieldValue.delete()
        } else if !deletedNewest, (d["type"] as? String) == "video", (d["viewOnce"] as? Bool) != true,
                  let u = d["thumbUrl"] as? String, !u.isEmpty, let e = d["thumbEnc"] as? [String: Any] {
            // A video's poster, the same fields its send writes (owner 2026-11-15: a channel's video
            // row showed a camera icon after an edit, where the send had shown the picture).
            update["lastImageUrl"] = u; update["lastImageEnc"] = e
            update["lastImages"] = FieldValue.delete()
        } else if !deletedNewest, let first = tiles.first(where: { ($0["kind"] as? String) == "image" }) ?? tiles.first {
            update["lastImageUrl"] = first["imageUrl"]; update["lastImageEnc"] = first["enc"]
            let rest = tiles.filter { ($0["imageUrl"] as? String) != (first["imageUrl"] as? String) }
            update["lastImages"] = ([first] + rest).prefix(3).map { ["imageUrl": $0["imageUrl"] as Any, "enc": $0["enc"] as Any] }
        } else {
            update["lastImageUrl"] = FieldValue.delete()
            update["lastImageEnc"] = FieldValue.delete()
            update["lastImages"] = FieldValue.delete()
        }
        return update
    }

    /// ⛔ A MEDIA MESSAGE IS NEVER A BLANK SUMMARY — owner, 2026-10-04, a chat with an unread
    /// message reading "Say hello". A photo's `text` is its caption, usually empty, and the
    /// recompute copied that empty text, which the list reads as a brand-new chat. Media without a
    /// caption gets the same plaintext label its send path writes.
    private static func summaryText(_ d: [String: Any]) -> String {
        let text = d["text"] as? String ?? ""
        let type = d["type"] as? String ?? ""
        let viewOnce = d["viewOnce"] as? Bool == true
        // 2026-10-17 (owner, chat stickers): a sticker's `text` is only the old-build fallback
        // (StickerSend), never a caption, so the label wins.
        if type == "sticker" { return StickerSend.label(emoji: d["emoji"] as? String) }
        // A quote with no words of its own says what the send wrote (owner 2026-11-07: a delete
        // re-pointed the list at one and the row went blank).
        // A photo or video carrying a quote keeps its media label below.
        if text.isEmpty, d["quote"] != nil, type == "text" || type.isEmpty { return "Quoted post" }
        // A view-once caption is never shown, and a caption otherwise wins, as at send.
        if !text.isEmpty, !viewOnce || type == "text" || type.isEmpty { return text }
        switch type {
        case "image": return viewOnce ? "View-once photo" : "📷 Photo"
        case "album":
            // The same words the album sends write, so a mixed album keeps "Media" after one of
            // its items is deleted (audit M12).
            let items = d["album"] as? [[String: Any]] ?? []
            let videos = items.filter { ($0["kind"] as? String) == "video" }.count
            let photos = items.count - videos
            if videos > 0 && photos > 0 { return "🎬 \(items.count) Media" }
            if videos > 0 { return "🎥 \(videos) Video\(videos > 1 ? "s" : "")" }
            return photos > 1 ? "📷 \(photos) Photos" : "📷 Photo"
        case "video":
            // The same words the video send writes ("🎥 Video · 0:35"), so a rebuilt line (an edit,
            // a delete) keeps the length (owner 2026-11-15: a channel's video row lost it).
            if viewOnce { return "View-once video" }
            let secs = (d["duration"] as? NSNumber)?.doubleValue ?? 0
            return secs > 0 ? "🎥 Video · " + voiceDurationLabel(secs) : "🎥 Video"
        case "audio": return viewOnce ? "🎤 One-time voice message" : "🎤 Voice message"
        case "file": return "📄 File"
        case "gif": return "GIF"
        case "call":
            let video = d["callVideo"] as? Bool == true
            if d["callOutcome"] as? String == "missed" { return video ? "📹 Missed video call" : "📞 Missed call" }
            return video ? "📹 Video call" : "📞 Call"
        default: return text
        }
    }

    /// ⛔ REPAIR A SUMMARY THAT WAS ALREADY BLANKED — owner, 2026-10-04: "where is this Say hello
    /// coming from, it's not a message I sent or received". Chats whose summary an older build
    /// recomputed to "" (a captionless photo, a call) still read "Say hello" although they have
    /// messages; `summaryText` only stops new ones. The chat list calls this once per chat per
    /// launch for a blank summary that has a sender (a truly new chat has none), and it rewrites
    /// the summary from the newest message, guarded like every other summary rewrite.
    /// When each chat's repair last ran. ⛔ NOT ONCE PER LAUNCH ANY MORE (owner 2026-11-13): a repair
    /// that failed (offline, a timeout) left the row empty until the app was restarted. Again after 30 s.
    private static var repairedSummaries: [String: Date] = [:]
    @MainActor static func repairBlankSummary(_ cid: String) {
        if let last = repairedSummaries[cid], Date().timeIntervalSince(last) < 30 { return }
        repairedSummaries[cid] = Date()
        if serverOwnsPreview(cid) { return }
        let convRef = db.collection("conversations").document(cid)
        Task {
            await rewriteSummaryGuarded(convRef) {
                let d = (try? await convRef.getDocument())?.data()
                guard (d?["lastMessage"] as? String ?? "").isEmpty else { return nil }
                return await summaryOfNewest(convRef)
            }
        }
    }

    /// Write a recomputed chat-list summary only if nothing newer landed while it was computed.
    ///
    /// 2026-09-24 audit: a delete or an edit read "the newest message" and then wrote its summary
    /// with a plain update. A message sent in between had already set the summary correctly, and
    /// this write then put the older text back, on both phones, until the next message. Now the
    /// conversation's `updatedAt` (every send stamps it) is read before the recompute and checked
    /// again inside a transaction; if it moved, the summary is recomputed against the new newest
    /// message instead of written. `compute` returning nil means there is nothing to write.
    ///
    /// Offline, or if the transaction itself fails, it falls back to the plain write it replaces,
    /// which still queues until the connection returns.
    private static func rewriteSummaryGuarded(_ convRef: DocumentReference,
                                              _ compute: () async -> [String: Any]?) async {
        func version(_ d: [String: Any]?) -> String {
            switch d?["updatedAt"] {
            case let t as Timestamp: return "\(t.seconds).\(t.nanoseconds)"
            case let n as NSNumber:  return n.stringValue
            default:                 return ""
            }
        }
        for _ in 0..<3 {
            guard let before = try? await convRef.getDocument(source: .server) else {
                if let update = await compute() { try? await convRef.updateData(update) }
                return
            }
            let seen = version(before.data())
            guard let update = await compute() else { return }
            let wrote: Bool? = await withCheckedContinuation { (cont: CheckedContinuation<Bool?, Never>) in
                convRef.firestore.runTransaction({ txn, errPtr -> Any? in
                    do {
                        let now = try txn.getDocument(convRef)
                        guard version(now.data()) == seen else { return false }
                    } catch {
                        errPtr?.pointee = error as NSError
                        return nil
                    }
                    txn.updateData(update, forDocument: convRef)
                    return true
                }, completion: { result, error in
                    cont.resume(returning: error == nil ? (result as? Bool) : nil)
                })
            }
            switch wrote {
            case true?:  return
            case false?: continue   // a newer message landed: recompute against it
            case nil:
                try? await convRef.updateData(update)
                return
            }
        }
        // Lost three times in a row: messages are still arriving, and each one set its own summary.
    }

    /// Remove ONE item from an album message, for everyone. Reads the RAW stored album array and
    /// writes it back minus the item — never re-serialized through the client model, so the per-item
    /// encryption dicts survive byte-for-byte. An album emptied by its last deletion deletes the whole
    /// message (the author may; same rule as any own-message delete).
    ///
    /// ⛔ FOUND BY WHAT IT IS, INSIDE A TRANSACTION (2026-11-26, audit A25). This was a plain read,
    /// `album.remove(at: index)` and a whole-array write. Two deletes close together (a second page
    /// deleted while the first was still on its way, or two of my devices) each wrote back their own
    /// stale copy: the first photo came back for everyone with its files already gone, or the second
    /// removed whichever photo had moved into that place and destroyed its files. Now the item is
    /// matched by its stored file link (`itemURL`; the place is only a fallback for a caller without
    /// one) against the server copy read inside the transaction, and the files, the cached copy and
    /// the clip slot shifts below all use the place found there, only after the write committed.
    private static func deleteAlbumItem(cid: String, parentId: String, index hint: Int, itemURL: String?) async -> Bool {
        let ref = db.collection("conversations").document(cid).collection("messages").document(parentId)
        let url = itemURL ?? ""
        enum Outcome: Sendable { case removed(image: String, video: String, at: Int, remaining: Int), gone, last }
        // The outcome is the transaction's own result value, so it is the run that committed that
        // answers (the block may run more than once). nil with an error = refused.
        let outcome: Outcome? = await withCheckedContinuation { (cont: CheckedContinuation<Outcome?, Never>) in
            db.runTransaction({ txn, errPtr -> Any? in
                let snap: DocumentSnapshot
                do { snap = try txn.getDocument(ref) } catch {
                    errPtr?.pointee = error as NSError
                    return nil
                }
                guard var album = snap.data()?["album"] as? [[String: Any]] else { return Outcome.gone }
                let at: Int?
                if !url.isEmpty {
                    at = album.firstIndex { ($0["imageUrl"] as? String) == url || ($0["videoUrl"] as? String) == url }
                } else {
                    at = album.indices.contains(hint) ? hint : nil
                }
                // Not there any more: an earlier delete (mine, or my other device's) already took it.
                guard let at else { return Outcome.gone }
                // Last item: the whole message goes, outside this transaction (see below).
                guard album.count > 1 else { return Outcome.last }
                let removed = album.remove(at: at)
                txn.updateData(["album": album], forDocument: ref)
                return Outcome.removed(image: removed["imageUrl"] as? String ?? "",
                                       video: removed["videoUrl"] as? String ?? "",
                                       at: at, remaining: album.count)
            }, completion: { result, error in
                #if DEBUG
                if let error { debugLog("[deleteAlbumItem] refused for \(cid)/\(parentId)[\(hint)]: \(error)") }
                #endif
                cont.resume(returning: error == nil ? (result as? Outcome) : nil)
            })
        }
        let removedImage: String, removedVideo: String, index: Int, remaining: Int
        switch outcome {
        case nil:
            return false
        case .gone?:
            return true   // already deleted for everyone: what was asked for is true
        case .last?:
            // Last item: the whole message goes, and with it the pin/summary cleanup and the
            // Storage sweep that deleteMessage owns.
            return await deleteMessage(cid: cid, messageId: parentId)
        case .removed(let image, let video, let at, let n)?:
            removedImage = image; removedVideo = video; index = at; remaining = n
        }
        // The removed item's own objects (photo, or a video plus its poster) are now orphaned —
        // nothing else would ever delete them. Best effort, after the write committed.
        for s in [removedImage, removedVideo] {
            if R2Media.isRef(s) {
                try? await R2Media.delete(s)
            } else if s.hasPrefix("http") {
                try? await Storage.storage().safeReference(forURL: s)?.delete()
            }
        }
        // This phone's decrypted copy of the removed item goes too (audit M12).
        await MainActor.run {
            if !removedImage.isEmpty { DiskImageCache.shared.remove(url: removedImage) }
            VideoCache.remove("\(parentId)-\(index)")
            MessageSearch.invalidateChat(cid)
        }
        // A clip's local copy is keyed by its PLACE in the album ("<id>-<i>"), and every item
        // after the removed one has just moved up a place: their copies move with them, or the
        // viewer and a forward would take the wrong clip.
        for j in (index + 1)..<(remaining + 1) {
            // Own copies only: moving an alias copy into a slot would make it look like this clip's own.
            guard let src = VideoCache.ownURL(for: "\(parentId)-\(j)") else { continue }
            let dst = src.deletingLastPathComponent().appendingPathComponent("\(parentId)-\(j - 1).mp4")
            try? FileManager.default.removeItem(at: dst)
            try? FileManager.default.moveItem(at: src, to: dst)
        }
        // The chat list draws the newest album's first tiles and its count ("3 Photos"), so it
        // is rebuilt from the album as it is now, the way a whole-message delete rebuilds it.
        await clearSummaryIfNewest(cid: cid, deletedId: parentId)
        return true
    }

    /// ⛔ OFF UNTIL THE ANDROID APP READS `fileNameEnc` (audit M11 check). Android reads only the
    /// plain `fileName`, so with this on every document sent from here showed there as
    /// "Document.pdf", and an Android forward passed that stand-in on as the name. The reader in
    /// Message.init and the tombstone strip are already in; switch this on once Android seals and
    /// reads the name too, and the firestore.rules tombstone lists naming `fileNameEnc` are live.
    static let sealsFileNames = false

    /// The plain name a sealed 1:1 document shows on builds that cannot read `fileNameEnc`:
    /// "Document" plus the real extension, so the file still opens in the right app.
    static func fileNameStandIn(_ name: String) -> String {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, ext.count <= 10, ext.allSatisfy({ $0.isLetter || $0.isNumber }) else { return "Document" }
        return "Document." + ext
    }

    /// 2026-09-24 feature-audit: an edit refused before it is written (the message was deleted).
    enum EditRefused: Error { case deleted, scratchCard }

    /// 2026-09-24 feature-audit: a message's earlier versions, oldest first, opened on this phone.
    /// Each entry is the text that version said and when it was written. A version sealed for a
    /// group roster this phone cannot open reads as the crypto layer's own "🔒" / "…" sentinels,
    /// which the sheet shows as unavailable rather than as garbage.
    static func editHistory(cid: String, messageId: String) async throws -> [(text: String, at: Date)] {
        let snap = try await db.collection("conversations").document(cid)
            .collection("messages").document(messageId).getDocument()
        let data = snap.data() ?? [:]
        guard data["deleted"] as? Bool != true else { return [] }
        let author = data["authorId"] as? String ?? ""
        // A channel's history is on the server, for its owner and admins only (owner 2026-11-06).
        if ConversationsRepository.shared.conversations.first(where: { $0.id == cid })?.isChannel == true {
            let r = try await Functions.functions(region: "me-central1").httpsCallable("getChannelEdits")
                .call(["cid": cid, "mid": messageId])
            let versions = ((r.data as? [String: Any])?["versions"] as? [[String: Any]]) ?? []
            return versions.map { v in
                let clear = Crypto.shared.decrypt(v["t"] as? String ?? "", cid: cid, authorId: author)
                let ms = (v["at"] as? NSNumber)?.doubleValue ?? 0
                return (clear, ms > 0 ? Date(timeIntervalSince1970: ms / 1000) : Date.distantPast)
            }
        }
        return ((data["edits"] as? [[String: Any]]) ?? []).map { e in
            let clear = Crypto.shared.decrypt(e["t"] as? String ?? "", cid: cid, authorId: author)
            return (clear, (e["at"] as? Timestamp)?.dateValue() ?? Date.distantPast)
        }
    }

    /// Edit a text message in place: re-encrypt the new text and flag it edited.
    /// Server still never sees plaintext (same E2EE path as sendText).
    static func editMessage(cid: String, messageId: String, newText: String, group: [String]? = nil,
                            bold: [NSRange] = [], links: [TextLink] = [], allowEmpty: Bool = false) async throws {
        let t = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        // allowEmpty: a photo/video/album/file losing its caption (owner 2026-11-15). The empty
        // text is stored as "" exactly as a caption-less send stores it; nothing to seal.
        guard !t.isEmpty || allowEmpty else { return }
        RecentTags.recordSoon(t)   // composer tag suggestions (local): a tag added in an edit too
        var members = await freshGroupMembers(cid, group)   // 2026-09-24 fix-all #111
        if members == nil, !cid.contains("_") { members = try await groupDocMembers(cid) }
        // Re-seal for the group (author = me, since only the author may edit) or the 1:1 pair.
        let cipher = t.isEmpty ? ""
            : members != nil
            ? try await Crypto.shared.sealForGroup(t, members: members!, cid: cid)
            : try await Crypto.shared.encryptForConversation(cid, t)
        let convRef = db.collection("conversations").document(cid)
        let msgRef = convRef.collection("messages").document(messageId)
        // 2026-09-24 feature-audit: EDIT HISTORY, like the reference app. The sealed text being
        // replaced is appended to `edits` (oldest first, at most 10, each {t, at}); the rules accept
        // only an append of the CURRENT stored text, so it is read from the document itself (the
        // local cache answers when offline). A tombstone is refused here as well as by the server.
        let snap = try await msgRef.getDocument()
        let data = snap.data() ?? [:]
        if data["deleted"] as? Bool == true { throw EditRefused.deleted }
        var edits = (data["edits"] as? [[String: Any]]) ?? []
        if let current = data["text"] as? String {
            let at = (data["editedAt"] as? Timestamp) ?? (data["createdAt"] as? Timestamp) ?? Timestamp(date: Date())
            edits.append(["t": current, "at": at])
        }
        // Oldest go first: the cap, then the document's 1 MiB ceiling (a long text edited often).
        func size(_ e: [[String: Any]]) -> Int { e.reduce(cipher.utf8.count) { $0 + (($1["t"] as? String)?.utf8.count ?? 0) } }
        while edits.count > 10 || (edits.count > 1 && size(edits) > 700_000) { edits.removeFirst() }
        var update: [String: Any] = ["text": cipher, "edited": true, "editedAt": FieldValue.serverTimestamp()]
        // ⛔ NOT IN A CHANNEL POST (owner 2026-11-06): every follower reads the post, so the old
        // versions stay off it; the server keeps them for the owner and admins (onChannelPostEdited).
        let isChannel = ConversationsRepository.shared.conversations.first { $0.id == cid }?.isChannel == true
        if size(edits) <= 700_000 && !isChannel { update["edits"] = edits }
        // Bold spans go with the new text; written only when there are some now or were before.
        let fmt = members != nil
            ? try await sealedFormat(bold, links: links, text: t, members: members!, cid: cid)
            : try await sealedPairFormat(bold, links: links, text: t, cid: cid)
        if let fmt {
            update["fmt"] = fmt
        } else if data["fmt"] != nil {
            update["fmt"] = FieldValue.delete()
        }
        try await msgRef.updateData(update)
        // A photo/video/album/file's chat-list line is its label ("📷 Photo", "🎥 Video · 0:34"),
        // never its caption, so a caption edit leaves the list alone (an empty caption would have
        // blanked the row).
        if allowEmpty { return }
        // If this WAS the newest message, the chat list still shows the pre-edit text on both
        // phones until something else arrives (audit) — re-point the summary at the new wording.
        // 2026-09-24 audit: guarded, so a message that arrives mid-edit keeps its own summary.
        await rewriteSummaryGuarded(convRef) {
            let newest = try? await HistoryCut.bound(convRef.collection("messages")
                .order(by: "createdAt", descending: true), cid: convRef.documentID).limit(to: 1).getDocuments()
            guard newest?.documents.first?.documentID == messageId else { return nil }
            // 2026-10-19 groups v2: an edit in the clear keeps its sender's name in the list.
            if !cid.contains("_"), !cipher.hasPrefix("enc") {
                return ["lastMessage": cipher, "lastPlainTag": Conversation.plainTag(cipher)]
            }
            return ["lastMessage": cipher]
        }
    }

    /// What a media edit puts on a message: one photo (already the send-size JPEG) or one video
    /// (already transcoded) with its poster frame.
    enum EditMedia {
        case photo(Data)
        case video(Data, poster: Data, duration: Double, width: Double, height: Double)
    }

    /// ⛔ A PHOTO OR VIDEO PICKED WHILE EDITING BECOMES THAT MESSAGE'S MEDIA (owner 2026-11-20, as the
    /// reference app does). The edited message (text, photo, video or album) takes the new media and
    /// the composer's words as its caption; any media it had is replaced. It stays the SAME message:
    /// one update of its document, flagged edited like a text edit, never a new message.
    ///
    /// Sealed exactly as a send of the same kind in this chat: a 1:1 chat's bytes are encrypted for
    /// the pair, a sealed group's for its members (the same `enc` / `thumbEnc` fields the sends
    /// write). The files get NEW names (`<id>-e<random>…enc`): Storage is create-only, and the
    /// Storage delete rule still reads the message id before the first '-'. The old files go once
    /// the edit has landed; a refused edit removes the new ones and leaves the message untouched.
    /// Returns the new media address (the photo, or the clip).
    @discardableResult
    static func editMessageMedia(cid: String, messageId: String, media: EditMedia, caption: String,
                                 group: [String]? = nil, bold: [NSRange] = [], links: [TextLink] = [],
                                 progressId: String? = nil) async throws -> String {
        let t = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        RecentTags.recordSoon(t)   // composer tag suggestions (local): a tag added in an edit too
        var resolved = await freshGroupMembers(cid, group)
        if resolved == nil, !cid.contains("_") { resolved = try await groupDocMembers(cid) }
        let members = resolved
        let convRef = db.collection("conversations").document(cid)
        let msgRef = convRef.collection("messages").document(messageId)
        let snap = try await msgRef.getDocument()
        let data = snap.data() ?? [:]
        if data["deleted"] as? Bool == true { throw EditRefused.deleted }
        // A Scratch Card keeps its photo (2026-11-29 check): the reveal is kept per message, so a
        // swapped photo would open already scratched on a phone that revealed the old one, and the
        // rules let an edit neither drop nor change `scratch`. The composer never offers it
        // (`ThreadView.takesMediaEdit`); this holds for any other caller.
        if data["scratch"] != nil { throw EditRefused.scratchCard }

        func sealBytes(_ bytes: Data) async throws -> (Data, EncMeta) {
            if let members {
                let r = try await Crypto.shared.sealBytesForGroup(bytes, members: members, cid: cid)
                return (r.cipher, r.meta)
            }
            let r = try await Crypto.shared.encryptBytes(cid, bytes)
            return (r.cipher, r.meta)
        }
        func sealText(_ s: String) async -> String? {
            let out: String?
            if let members { out = try? await Crypto.shared.sealForGroup(s, members: members, cid: cid) }
            else { out = try? await Crypto.shared.encryptForConversation(cid, s) }
            guard let out, !out.isEmpty else { return nil }
            return out
        }

        // The caption, its history entry and its bold/links: the text edit's own rules (editMessage).
        let cipher: String
        if t.isEmpty { cipher = "" }
        else if let members { cipher = try await Crypto.shared.sealForGroup(t, members: members, cid: cid) }
        else { cipher = try await Crypto.shared.encryptForConversation(cid, t) }
        var update: [String: Any] = ["text": cipher, "edited": true, "editedAt": FieldValue.serverTimestamp()]
        var edits = (data["edits"] as? [[String: Any]]) ?? []
        if let current = data["text"] as? String {
            let at = (data["editedAt"] as? Timestamp) ?? (data["createdAt"] as? Timestamp) ?? Timestamp(date: Date())
            edits.append(["t": current, "at": at])
        }
        func size(_ e: [[String: Any]]) -> Int { e.reduce(cipher.utf8.count) { $0 + (($1["t"] as? String)?.utf8.count ?? 0) } }
        while edits.count > 10 || (edits.count > 1 && size(edits) > 700_000) { edits.removeFirst() }
        let isChannel = ConversationsRepository.shared.conversations.first { $0.id == cid }?.isChannel == true
        if size(edits) <= 700_000 && !isChannel { update["edits"] = edits }
        let fmt: String?
        if let members { fmt = try await sealedFormat(bold, links: links, text: t, members: members, cid: cid) }
        else { fmt = try await sealedPairFormat(bold, links: links, text: t, cid: cid) }
        if let fmt { update["fmt"] = fmt } else if data["fmt"] != nil { update["fmt"] = FieldValue.delete() }

        // The files the message points at now, removed once the edit has landed.
        var oldUrls: [String] = ["imageUrl", "videoUrl", "thumbUrl"].compactMap { data[$0] as? String }
        for item in (data["album"] as? [[String: Any]]) ?? [] {
            oldUrls += ["imageUrl", "videoUrl"].compactMap { item[$0] as? String }
        }
        let tag = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10)).lowercased()
        let base = "chat/\(cid)/\(messageId)-e\(tag)"
        var uploaded: [String] = []
        var clipToKeep: Data?
        let newUrl: String
        // An album's tiles and a forward's media key go with the old media. (`albumSizes` and a text's
        // `linkPreview` stay: nothing reads either on a photo or video, and the rules allow only these.)
        var stale = ["album", "origin"]
        do {
            switch media {
            case .photo(let jpeg):
                let (sealed, meta) = try await sealBytes(jpeg)
                uploaded.append(base + ".enc")
                let url = try await uploadEncrypted(sealed, to: base + ".enc", progressId: progressId)
                update["type"] = "image"; update["imageUrl"] = url; update["enc"] = meta.asDict
                if let ui = UIImage(data: jpeg) {
                    DiskImageCache.shared.store(ui.preparingForDisplay() ?? ui, data: jpeg, for: url, owned: true)
                    update["width"] = Double(ui.size.width); update["height"] = Double(ui.size.height)
                    if let hash = BlurHash.encode(ui), let s = await sealText(hash) { update["blurhash"] = s }
                }
                if let tiny = inlineThumb(jpeg), let s = await sealText(tiny) { update["thumb"] = s }
                stale += ["videoUrl", "thumbUrl", "thumbEnc", "duration"]
                newUrl = url
            case .video(let clip, let poster, let duration, let width, let height):
                let (thSealed, thMeta) = try await sealBytes(poster)
                uploaded.append(base + ".thumb.enc")
                let thumbUrl = try await uploadEncrypted(thSealed, to: base + ".thumb.enc")
                if let ui = UIImage(data: poster) { DiskImageCache.shared.store(ui, for: thumbUrl, owned: true) }
                let (sealed, meta) = try await sealBytes(clip)
                uploaded.append(base + ".mp4.enc")
                let url = try await uploadEncrypted(sealed, to: base + ".mp4.enc", progressId: progressId)
                update["type"] = "video"; update["thumbUrl"] = thumbUrl; update["thumbEnc"] = thMeta.asDict
                update["videoUrl"] = url; update["enc"] = meta.asDict
                update["duration"] = MediaDuration.clean(duration) ?? 0
                update["width"] = width; update["height"] = height
                if let ui = UIImage(data: poster), let hash = BlurHash.encode(ui), let s = await sealText(hash) {
                    update["blurhash"] = s
                }
                if let tiny = inlineThumb(poster), let s = await sealText(tiny) { update["thumb"] = s }
                stale.append("imageUrl")
                clipToKeep = clip
                newUrl = url
            }
            if update["blurhash"] == nil { stale.append("blurhash") }
            if update["thumb"] == nil { stale.append("thumb") }
            for k in stale where data[k] != nil { update[k] = FieldValue.delete() }
            try await msgRef.updateData(update)
        } catch {
            for p in uploaded { try? await Storage.storage().reference(withPath: p).delete() }
            throw error
        }

        // The sender's copy of the clip lives on this phone (the mailman model, see attachVideo).
        if let clipToKeep { VideoCache.remove(messageId); VideoCache.store(clipToKeep, for: messageId) }
        for u in oldUrls where u != newUrl {
            guard let path = storagePath(ofDownloadURL: u), path.hasPrefix("chat/\(cid)/") else { continue }
            try? await Storage.storage().reference(withPath: path).delete()
        }
        // The chat list: rebuilt from the message when it is the newest (a channel's is the server's).
        if serverOwnsPreview(cid) { return newUrl }
        await rewriteSummaryGuarded(convRef) {
            let newest = try? await HistoryCut.bound(convRef.collection("messages")
                .order(by: "createdAt", descending: true), cid: convRef.documentID).limit(to: 1).getDocuments()
            guard newest?.documents.first?.documentID == messageId else { return nil }
            return await summaryOfNewest(convRef)
        }
        return newUrl
    }

    /// A privacy pref (defaults ON when never set).
    static func pref(_ key: String) -> Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    /// A channel I follow and am not an admin of (2026-10-28): its post count, else nil. A follower
    /// may not write the channel's document, so read state goes to my own entry instead.
    static func followedChannelPosts(_ cid: String) -> Int? {
        guard let c = ConversationsRepository.shared.conversations.first(where: { $0.id == cid }),
              c.isFollower(uid) else { return nil }
        return c.postCount
    }

    static func setTyping(_ cid: String, _ typing: Bool) async {
        if followedChannelPosts(cid) != nil { return }
        guard pref("typingIndicators") else { return }   // privacy: don't broadcast typing
        // ⛔ CRASH, BUILD 1114 (owner's .ips 2026-11-07): an empty uid (signed out / account switch
        // with the chat still open) made the key "" and Firestore ABORTS on an invalid field name
        // rather than failing the write. Same for an empty chat id.
        guard !uid.isEmpty, !cid.isEmpty, !cid.contains("/") else { return }
        // ON is a CHANGING string ("text-<seconds>") like recording's, not `true`: receivers
        // self-clear after 15s and only a value that changes the doc produces a snapshot, so a
        // >15s composing burst went silent on the other side (audit). Receivers accept Bool true
        // (older builds' writes) OR the "text" prefix.
        let v: Any = typing ? ("text-\(Int(Date().timeIntervalSince1970))" as Any) : (false as Any)
        try? await db.collection("conversations").document(cid)
            .setData(["typing": [uid: v]], merge: true)
    }

    /// Voice-note recording indicator — SAME field and privacy pref as typing, so the rules and
    /// reciprocity carry over unchanged. The ON value is a CHANGING string ("audio-<seconds>"):
    /// receivers self-clear after 15s and a voice note outlives that, so the sender refreshes
    /// every 10s — and only a value that actually changes the doc produces a snapshot.
    static func setRecording(_ cid: String, _ on: Bool) async {
        guard pref("typingIndicators") else { return }
        guard !uid.isEmpty, !cid.isEmpty, !cid.contains("/") else { return }   // see setTyping (crash 1114)
        let v: Any = on ? ("audio-\(Int(Date().timeIntervalSince1970))" as Any) : (false as Any)
        try? await db.collection("conversations").document(cid)
            .setData(["typing": [uid: v]], merge: true)
    }

    /// The words after "sending": one kind = "a photo" / "a video" / "a file", mixed kinds = "files".
    static func sendingWhat(_ kinds: Set<String>) -> String {
        guard kinds.count == 1, let k = kinds.first else { return "files" }
        return "a \(k)"
    }

    /// "sending a photo…" (owner 2026-11-14, shared contract with Android): the same typing field,
    /// "photo-<s>" / "video-<s>" / "file-<s>" while an upload runs, false when the last one ends.
    /// Only `UploadActivity` calls this, one write at a time. Never in a channel; an "off" always goes.
    static func writeSending(_ cid: String, _ kind: UploadActivity.Kind?) async {
        guard !uid.isEmpty, !cid.isEmpty, !cid.contains("/") else { return }   // see setTyping (crash 1114)
        if let kind {
            guard pref("typingIndicators"), followedChannelPosts(cid) == nil else { return }
            if ConversationsRepository.shared.conversations.first(where: { $0.id == cid })?.isChannel == true { return }
            try? await db.collection("conversations").document(cid)
                .setData(["typing": [uid: "\(kind.word)-\(Int(Date().timeIntervalSince1970))"]], merge: true)
        } else {
            try? await db.collection("conversations").document(cid)
                .setData(["typing": [uid: false]], merge: true)
        }
    }

    /// My unread count for this conversation — read once on open (before reset) to
    /// anchor the "Unread Messages" divider.
    static func myUnread(_ cid: String) async -> Int {
        let snap = try? await db.collection("conversations").document(cid).getDocument()
        let m = snap?.data()?["unreadCount"] as? [String: Any]
        return (m?[uid] as? NSNumber)?.intValue ?? 0
    }

    static func resetUnread(_ cid: String) async {
        if OfficialChannel.isOfficial(cid) { OfficialChannelStore.shared.markRead(); return }
        if let posts = followedChannelPosts(cid) { ChannelService.markRead(cid: cid, count: posts); return }
        let me = uid
        var update: [String: Any] = ["unreadCount.\(me)": 0]
        // 2026-09-24 decision D13: opening the chat also clears my Mark as Unread flag. Only when the
        // list shows it set, so the many resets a chat does while open stay the one-field write
        // they were. Writing the count to 0 also retires an old -1 flag.
        let (marked, serverAt) = await MainActor.run { () -> (Bool, Double) in
            let c = ConversationsRepository.shared.conversations.first { $0.id == cid }
            return (c?.markedUnread[me] ?? false, c?.updatedAtMillis ?? 0)
        }
        // D5 (owner 2026-11-12): my read mark on this phone, up to everything the server had.
        LocalMessageDB.shared.markRead(cid: cid, uid: me, upTo: serverAt)
        if marked { update["markedUnread.\(me)"] = FieldValue.delete() }
        try? await db.collection("conversations").document(cid).updateData(FirestorePayload.update(update, "resetUnread"))
    }

    /// Manually flag a chat as unread — shows a plain DOT until reopened, never a number.
    ///
    /// It used to write `1`, and a `1` is a count: the chat list drew "1 unread message" for a
    /// conversation you had just read to the end. Marking something unread is a reminder to yourself,
    /// not a claim that somebody sent you something.
    ///
    /// 2026-09-24 decision D13: ITS OWN FLAG NOW, `markedUnread.<me> = true`. Minus one on
    /// `unreadCount` was the flag before this, and it shared arithmetic with the real counter: the
    /// other person's next message did -1 + 1 = 0 and wiped both the reminder and the new message.
    /// The count stays a real number; the rules let a member write only their own key of this map
    /// (needs the rules deploy first). An old -1 still reads as marked (see
    /// `Conversation.manuallyUnread`) until the chat is next opened.
    static func markUnread(_ cid: String) async {
        if OfficialChannel.isOfficial(cid) { OfficialChannelStore.shared.markUnread(); return }
        // A channel I follow: the newest post counts as unread again, on my own entry (2026-10-28).
        if let posts = followedChannelPosts(cid) { ChannelService.markUnread(cid: cid, posts: posts); return }
        try? await db.collection("conversations").document(cid)
            .updateData(FirestorePayload.update(["markedUnread.\(uid)": true], "markUnread"))
    }

    /// Mark this conversation read up to now (drives the other person's read receipts).
    static func markRead(_ cid: String) async {
        // Nobody to send a receipt to. The channel's own read state is the watermark in the person's
        // private state document, which `resetUnread` already moved.
        if OfficialChannel.isOfficial(cid) { return }
        if followedChannelPosts(cid) != nil { return }   // a follower sends no receipts (resetUnread marks)
        guard pref("readReceipts") else { return }   // privacy: don't send read receipts
        try? await db.collection("conversations").document(cid)
            .setData(["lastRead": [uid: FieldValue.serverTimestamp()]], merge: true)
    }

    // Read receipts on the reference model, read from its source 2026-08-12 (owner's "our ticks
    // feel slow" report — the old shape here was a 2s cooldown TIMER, and fast two-phone chatting
    // lives entirely inside a 2s window, so the sender's ✓✓ ran seconds behind):
    //
    // NO TIMER. The first receipt is written IMMEDIATELY; while one write is IN FLIGHT, newer
    // reads collapse into a single trailing write sent the moment it completes. Read state is
    // monotonic — the newest write covers every earlier message — so a 20-message burst is still
    // only a couple of writes, but the FIRST tick-flip has zero added latency and a burst's last
    // is at most one round trip behind. Coalesce on flight, never on a clock.
    private static var readInFlight: Set<String> = []
    private static var readTrailing: Set<String> = []

    /// 2026-10-20 (owner): called by `SendQueue` on `FirestoreHub.swapped`. A read receipt or a send
    /// turn waiting on the stuck client never finishes, and `readInFlight` would hold that chat's
    /// receipts back for the rest of the process. Both start over on the fresh client.
    @MainActor
    static func releaseAfterSwap() {
        let owed = readInFlight.union(readTrailing)
        readInFlight.removeAll()
        readTrailing.removeAll()
        SendTurn.releaseAll()
        owed.forEach { markReadThrottled($0) }
    }
    @MainActor
    static func markReadThrottled(_ cid: String) {
        if readInFlight.contains(cid) { readTrailing.insert(cid); return }
        readInFlight.insert(cid)
        Task {
            await markRead(cid)
            await MainActor.run {
                readInFlight.remove(cid)
                if readTrailing.remove(cid) != nil { markReadThrottled(cid) }
            }
        }
    }

    // MARK: - Voice-note played receipts

    /// Tell the sender their voice note was actually heard. Another mainstream messenger turns the mic
    /// icon blue for this, and it was the one voice signal we sent nothing for.
    ///
    /// ⚠️ GATED ON `readReceipts`, WHICH IS DELIBERATELY *UNLIKE* THAT APP. Theirs fires even with read
    /// receipts switched off — there is no setting that hides a voice-note play receipt over there. Ours
    /// is a receipt like any other, and somebody who has told us not to send receipts has told us not to
    /// send this one. Privacy lives on the WRITE here, exactly as it does in `markRead`.
    ///
    /// A WATERMARK, not a per-message flag: one small field on the conversation document the chat is
    /// already listening to, instead of a write against every note. Same shape as `lastRead`.
    ///
    /// Throttled on the same 2s shape as `markReadThrottled` and for the same reason — a run of four
    /// notes played back to back would otherwise be four billed writes, and the value is monotonic so
    /// the newest one covers them all.
    private static var playedCooldownUntil: [String: Date] = [:]
    private static var playedPending: [String: Double] = [:]
    @MainActor
    static func markVoicePlayedThrottled(_ cid: String, createdAtMillis: Double) {
        guard pref("readReceipts") else { return }
        if OfficialChannel.isOfficial(cid) { return }   // no conversation document to write to
        // Never move the mark backwards: playing an OLD note after a new one must not un-hear the new one.
        playedPending[cid] = max(playedPending[cid] ?? 0, createdAtMillis)
        let now = Date()
        if let until = playedCooldownUntil[cid], until > now { return }
        playedCooldownUntil[cid] = now.addingTimeInterval(2)
        flushVoicePlayed(cid)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.05) {
            if playedPending[cid] != nil { markVoicePlayedThrottled(cid, createdAtMillis: 0) }
        }
    }

    /// The highest mark this phone sent per account and chat this session.
    private static var playedSent: [String: Double] = [:]

    @MainActor
    private static func flushVoicePlayed(_ cid: String) {
        guard let ms = playedPending.removeValue(forKey: cid), ms > 0 else { return }
        let me = uid
        // Never lower the mark (bug hunt K-79): an older note played more than 2 s after a newer
        // one wrote a smaller value, so the newer note read as unheard again. Checks what this
        // phone sent and what the chat already holds (another device of mine).
        let stored = ConversationsRepository.shared.conversations.first { $0.id == cid }?.lastPlayedVoice[me] ?? 0
        let key = me + "|" + cid   // per account: the next one on this phone starts fresh
        guard ms > max(playedSent[key] ?? 0, stored) else { return }
        playedSent[key] = ms
        Task {
            try? await db.collection("conversations").document(cid)
                .setData(["lastPlayedVoice": [me: ms]], merge: true)
        }
    }

    // THE OFFICIAL CHANNEL HAS NO CONVERSATION DOCUMENT. Its per-person state (muted, pinned,
    // archived, cleared) lives in one small document the person owns, so these five actions are
    // routed here rather than at every call site. Doing it at the call sites would have meant an
    // `if official` in the chat list, the archive screen, the context menu, the swipe actions and the
    // mute sheet — five chances to miss one and leave a button that looks alive and does nothing.
    /// Owner, 2026-10-08: archive / mute / pin used `try?`, so a refused write snapped back with no
    /// word and never woke the recovery. Now the error is logged, handed to SessionRecovery, and the
    /// caller gets false. Callers that ignore the result behave as before.
    private static func settingWrite(_ what: String, _ cid: String, _ data: [String: Any]) async -> Bool {
        do {
            try await db.collection("conversations").document(cid).setData(data, merge: true)
            return true
        } catch {
            debugLog("[Recovery] \(what) write failed: \(error)")
            await MainActor.run { SessionRecovery.noteRefusal(error, what) }
            return false
        }
    }

    /// Chats unpinned on this phone this session, so the limit sees the unpin before the server
    /// echo does (`setPinned`). A later pin of the same chat takes it out again.
    @MainActor static var justUnpinned = Set<String>()

    @discardableResult
    static func setPinned(_ cid: String, _ value: Bool) async -> Bool {
        // ⛔ AT MOST `pinned_chats_max` PINNED CHATS (owner 2026-10-19: 3, set from the admin panel).
        // Counted on this phone: the pins are per-chat fields, which no rule can count across chats.
        if value {
            let full: Bool = await MainActor.run {
                let me = uid
                // Fariin Plus morePins (2026-11-19): only an account allowed to see Plus, with the
                // feature on, gets the Plus number (never below the panel's). Everyone else as before.
                // The server (functions-admin pinLimitGuard) takes back a pin past the same limit.
                let plus = PlusStore.shared
                let plusPins = plus.visible && plus.state("morePins") == .on ? (plus.pinnedChats ?? 0) : 0
                let max = Swift.max(AppLimits.shared.pinnedChatsMax, plusPins)
                // ⛔ ONLY THE PINS HE CAN SEE, AND AN UNPIN COUNTS AT ONCE — owner 2026-10-21: "I
                // unpinned one, it still says up to 3". Archived, cleared and request chats keep their
                // pin flag but are not in the Pinned section, and an unpin only reached this list when
                // the server echoed it; both were counted against him.
                let all = ConversationsRepository.shared.conversations
                // An unpin the server has now echoed no longer needs remembering.
                Self.justUnpinned = Self.justUnpinned.filter { id in all.first { $0.id == id }?.isPinned(me) == true }
                let pinned = all
                    .filter { c in
                        !OfficialChannel.isOfficial(c.id) && c.id != cid && c.isPinned(me)
                            && !c.isArchived(me) && !c.isCleared(me)
                            && !Self.justUnpinned.contains(c.id)
                            && MessageRequests.stance(c, myUid: me) != .incoming
                    }.count
                    // The Fariin channel only when it is actually in the list.
                    + (OfficialChannelStore.shared.state.pinned && OfficialChannelStore.shared.listEntry != nil
                       && !OfficialChannel.isOfficial(cid) ? 1 : 0)
                guard pinned >= max else { return false }
                // Plus visible with a Plus number above the free one (owner 2026-11-20, gate spec):
                // the limit sheet with the Free N / Plus M bar instead of the alert. Locked: its
                // button opens the Plus page; a Plus member at the Plus limit gets "Got It".
                // The Plus number is the server's pinnedChatsPlus (a locked account's pinnedChats is
                // the FREE number, so it was never the Plus one). Feature 'free' (state on without
                // Plus): he already has the higher limit, so the plain alert, no upsell. An older
                // server without the two numbers: the plain alert too.
                let freeMax = AppLimits.shared.pinnedChatsMax
                let morePins = plus.state("morePins")
                if plus.visible, plus.pinnedChatsFree != nil, let plusMax = plus.plusPinLimit, plusMax > freeMax,
                   morePins == .locked || (morePins == .on && plus.isPlus) {
                    PlusGate.presentLimit(.pins, count: pinned, free: freeMax, plus: plusMax)
                    return true
                }
                // Only someone who may see Plus and lacks it is told Plus pins more; nobody else.
                let locked = plus.visible && plus.state("morePins") == .locked
                let more = locked ? " Fariin Plus lets you pin more." : ""
                let alert = UIAlertController(title: nil,
                                              message: "You can pin up to \(max) chats. Unpin one to pin this chat.\(more)",
                                              preferredStyle: .alert)
                // Locked (owner 2026-11-20): the way to Plus is in the alert itself, not only a sentence.
                if locked {
                    alert.addAction(UIAlertAction(title: "Learn More", style: .default) { _ in
                        PlusStore.presentLocked(feature: "morePins", after: 0.35)
                    })
                }
                alert.addAction(UIAlertAction(title: "OK", style: .cancel))
                WebLink.topViewController()?.present(alert, animated: true)
                return true
            }
            if full { return false }
        }
        if OfficialChannel.isOfficial(cid) { OfficialChannelStore.shared.setPinned(value); return true }
        // A channel I follow keeps its pin on my own entry (2026-10-28): not mine to write on it.
        if followedChannelPosts(cid) != nil { ChannelService.setFlag(cid: cid, "pinned", value); return true }
        await MainActor.run {
            if value { Self.justUnpinned.remove(cid) } else { Self.justUnpinned.insert(cid) }
        }
        guard value else { return await settingWrite("pin", cid, ["pinnedBy": [uid: value]]) }
        // ⛔ A NEW PIN GOES TO THE TOP (owner 2026-10-19: it landed 4th). Without a `pinOrder` the
        // rank was the chat's last-message time, so an older chat sank below the pins already there.
        // It now takes a rank above every other pin's (`Conversation.pinRank`, higher = higher up).
        let rank: Double = await MainActor.run {
            let me = uid
            let top = ConversationsRepository.shared.conversations
                .filter { $0.id != cid && $0.isPinned(me) }
                .map { $0.pinRank(me) }.max() ?? 0
            return max(top + 1, Date().timeIntervalSince1970 * 1000)
        }
        return await settingWrite("pin", cid, ["pinnedBy": [uid: true], "pinOrder": [uid: rank]])
    }

    /// Per-user manual order value for a pinned chat (fractional indexing).
    static func setPinOrder(_ cid: String, _ value: Double) async {
        try? await db.collection("conversations").document(cid)
            .setData(["pinOrder": [uid: value]], merge: true)
    }

    /// Pin (or clear, with nil) a message in a conversation — shared by both members.
    static func setPinnedMessage(_ cid: String, _ messageId: String?) async {
        if messageId != nil, AppFeature.refusedAnywhere(.pinMessages) { return }   // panel switch (owner 2026-12-04)
        try? await db.collection("conversations").document(cid)
            .setData(["pinnedMessageId": messageId ?? ""], merge: true)
    }
    /// Up to 5 pinned messages (array). Add/remove individually.
    static func addPinnedMessage(_ cid: String, _ messageId: String) async {
        if AppFeature.refusedAnywhere(.pinMessages) { return }   // panel switch (owner 2026-12-04)
        try? await db.collection("conversations").document(cid)
            .setData(["pinnedMessageIds": FieldValue.arrayUnion([messageId])], merge: true)
    }
    static func removePinnedMessage(_ cid: String, _ messageId: String) async {
        try? await unpin(cid, messageId)
    }
    /// The same write, with its error: the pinned bar's Unpin says why a refused unpin came back
    /// (owner 2026-10-13: "unpin is not working", and the `try?` above had been throwing the reason away).
    static func unpin(_ cid: String, _ messageId: String) async throws {
        try await db.collection("conversations").document(cid)
            .setData(["pinnedMessageIds": FieldValue.arrayRemove([messageId])], merge: true)
    }

    @discardableResult
    static func setArchived(_ cid: String, _ value: Bool) async -> Bool {
        if OfficialChannel.isOfficial(cid) { OfficialChannelStore.shared.setArchived(value); return true }
        if followedChannelPosts(cid) != nil { ChannelService.setFlag(cid: cid, "archived", value); return true }
        return await settingWrite("archive", cid, ["archivedBy": [uid: value]])
    }

    @discardableResult
    static func setMuted(_ cid: String, _ value: Bool) async -> Bool {
        if OfficialChannel.isOfficial(cid) { OfficialChannelStore.shared.setMuted(value); return true }
        let until: Double = value ? 9_999_999_999_999 : 0
        return await settingWrite("mute", cid, ["mutedBy": [uid: until]])
    }

    /// Mute until a specific epoch-ms time (0 = unmute, far-future = always).
    @discardableResult
    static func setMute(_ cid: String, until: Double) async -> Bool {
        // A channel I follow (2026-10-28): my own entry; the server skips muted followers. Timed
        // since 2026-10-29 (`mutedUntil`); "Always" (far future) is kept as 0 = no end.
        if followedChannelPosts(cid) != nil {
            let now = Date().timeIntervalSince1970 * 1000
            let always = until > now + 3600 * 24 * 365 * 5 * 1000
            ChannelService.setMuted(cid: cid, until > now, until: always ? 0 : until)
            return true
        }
        if OfficialChannel.isOfficial(cid) {
            // ⛔ TIMED NOW — owner, 2026-09-29: the channel's Mute offers the same 1 hour … Always as
            // any chat. It used to be a plain on/off. The channel still STARTS muted (Always); only
            // a mute its reader chose with an end runs out.
            let on = until > Date().timeIntervalSince1970 * 1000
            await MainActor.run { OfficialChannelStore.shared.setMuted(on, until: on ? until : nil) }
            return true
        }
        return await settingWrite("mute", cid, ["mutedBy": [uid: until]])
    }

    /// Shared mute-duration options. Pass nil for "Always".
    static func muteUntil(_ hours: Double?) -> Double {
        guard let hours else { return 9_999_999_999_999 }
        return Date().timeIntervalSince1970 * 1000 + hours * 3_600_000
    }

    /// Human label for a disappearing timer (shared by the info screens + system notice).
    // Compact form for tight rows: 30s · 5m · 8h · 1d · 4w.
    static func disappearShortLabel(_ seconds: Int) -> String {
        guard seconds > 0 else { return "Off" }
        let units: [(Int, String)] = [(604_800, "w"), (86_400, "d"), (3_600, "h"), (60, "m"), (1, "s")]
        for (size, suffix) in units where seconds % size == 0 { return "\(seconds / size)\(suffix)" }
        for (size, suffix) in units where seconds >= size { return "\(seconds / size)\(suffix)" }
        return "\(seconds)s"
    }

    static func disappearLabel(_ seconds: Int) -> String {
        guard seconds > 0 else { return "Off" }
        let units: [(Int, String)] = [(604_800, "week"), (86_400, "day"),
                                      (3_600, "hour"), (60, "minute"), (1, "second")]
        // Prefer a unit the value divides into evenly (clean label like "8 hours"); otherwise fall back
        // to the largest unit that fits. Handles every preset AND any custom value.
        for (size, name) in units where seconds % size == 0 {
            let n = seconds / size
            return "\(n) \(name)\(n == 1 ? "" : "s")"
        }
        for (size, name) in units where seconds >= size {
            let n = seconds / size
            return "\(n) \(name)\(n == 1 ? "" : "s")"
        }
        return "\(seconds) seconds"
    }

    /// Set the per-chat disappearing-message timer (seconds; 0 = off). Shared by both.
    /// NEVER silent (the standard rule): both sides get a centered system notice in the chat
    /// saying who changed it — one member must not be able to flip it secretly.
    /// 2026-10-19: answers whether the timer is now `seconds`. A refused write (a member without
    /// the right, no connection) returns false and posts NO notice, so the chat never claims a
    /// change that did not happen; the caller shows the alert.
    @discardableResult
    static func setDisappear(_ cid: String, seconds: Int) async -> Bool {
        let ref = db.collection("conversations").document(cid)
        let current = ((try? await ref.getDocument())?.data()?["disappearSeconds"] as? NSNumber)?.intValue ?? 0
        guard current != seconds else { return true }   // no change → no write, no duplicate notice
        do {
            try await ref.setData(["disappearSeconds": seconds], merge: true)
        } catch {
            return false
        }
        let name = await MainActor.run { ProfileStore.shared.me?.name ?? "Someone" }
        // ⛔ "<name> set disappearing message time to 1 week." — owner, 2026-08-25, replacing
        // "turned on disappearing messages (8 hours)". This string is what the chat LIST shows and
        // what an older build renders; the chat itself re-words it per reader from
        // `disappearSeconds` (see `ThreadView.systemRow`), which is why the value travels too.
        let text = seconds > 0
            ? "\(name) set disappearing message time to \(disappearLabel(seconds))."
            : "\(name) turned off disappearing messages."
        try? await writeSystemMessage(cid: cid, text: text, extra: ["disappearSeconds": seconds])
        return true
    }

    /// Restricted chat (owner, 2026-10-03): ONE switch for BOTH members that sets every restriction
    /// together (his second ruling the same day: one switch, not three). Never silent, for the
    /// timer's reason above: both sides get a notice naming who changed it.
    ///
    /// ⛔ EACH PERSON'S OWN SWITCH — owner, 2026-10-03, the reference app's private-chat rule, read
    /// from its API and client: `restrictedBy[me]` is mine alone (the rules refuse a write to the
    /// other key), and the chat is restricted while either is on. Turning MINE off is immediate;
    /// theirs can only be asked for (`requestUnrestrict`). The three older shared fields are cleared
    /// on the way, so an older build's switch does not outlive this one.
    static func setMyRestriction(_ cid: String, on: Bool) async {
        let ref = db.collection("conversations").document(cid)
        let data = (try? await ref.getDocument())?.data() ?? [:]
        let mine = ((data["restrictedBy"] as? [String: Any])?[uid] as? Bool) ?? false
        guard mine != on else { return }
        var fields: [String: Any] = ["restrictedBy.\(uid)": on ? true : FieldValue.delete()]
        for r in ChatRestriction.allCases where data[r.rawValue] != nil { fields[r.rawValue] = false }
        // Turning mine on answers any request I had made of them: it is moot now.
        if on, (data["restrictRequest"] as? [String: Any])?["by"] as? String == uid {
            fields["restrictRequest"] = FieldValue.delete()
        }
        guard (try? await ref.updateData(fields)) != nil else { return }
        let name = await MainActor.run { ProfileStore.shared.me?.name ?? "Someone" }
        try? await writeSystemMessage(cid: cid, text: "\(name) turned \(on ? "on" : "off") Restricted chat.")
    }

    /// ⛔ ROLE — owner 2026-10-18: an admin gives a member a short tag in the group ("🎨 Designer").
    /// Replaces the self-set Member Label of the same day: members never set their own. The owner
    /// may set anyone's; an admin needs Change group info and never touches the owner's
    /// (`Conversation.canSetRole`, firestore.rules `roleWriteOK`). nil or empty text removes it.
    /// `roleEdit` names the one person the write is about, as `adminEdit` does for the admin team:
    /// the rules cannot pick the changed key out of the map on their own.
    static func setRole(cid: String, uid member: String, text: String, emoji: String?,
                        color: String? = nil) async throws {
        let clean = GroupRole.clean(text)
        let mark = emoji.map { GroupRole.fit($0, max: GroupRole.maxEmoji) } ?? ""
        var role: [String: Any] = ["text": clean]
        if !mark.isEmpty { role["emoji"] = mark }
        if let color, GroupRole.rgb(color) != nil { role["color"] = color }
        try await db.collection("conversations").document(cid).updateData([
            "roles.\(member)": clean.isEmpty ? FieldValue.delete() : role,
            "roleEdit": ["uid": member, "by": uid],
        ])
    }

    /// ⛔ RESTRICTED GROUP — owner 2026-10-18, Group Settings. The same restriction a 1:1 has (no
    /// forwarding, copying, saving or screenshots), but a GROUP rule: an admin with the change-info
    /// right switches it for everyone (firestore.rules), there is no per-person switch and no request
    /// step. On writes the admin's own key; off clears every key, so it is off whoever turned it on.
    /// Never silent, as the 1:1 switch is not.
    static func setGroupRestricted(_ cid: String, on: Bool) async throws {
        let ref = db.collection("conversations").document(cid)
        var fields: [String: Any] = [
            "restrictedBy": on ? [uid: true] : FieldValue.delete(),
            "restrictRequest": FieldValue.delete(),
            "updatedAt": FieldValue.serverTimestamp(),
        ]
        for r in ChatRestriction.allCases { fields[r.rawValue] = false }
        try await ref.updateData(fields)
        try? await writeSystemMessage(cid: cid, text: "\(myName()) turned \(on ? "on" : "off") Restricted group.")
    }

    /// The reference app's consent step: they switched it on, so I can only ASK them to turn it off.
    /// One pending request per chat, which they accept or decline (`answerUnrestrict`); it lapses
    /// after `ChatRestrictions.requestLifetime` if they do neither.
    static func requestUnrestrict(_ cid: String) async {
        let ref = db.collection("conversations").document(cid)
        let request: [String: Any] = ["by": uid, "at": FieldValue.serverTimestamp()]
        guard (try? await ref.updateData(["restrictRequest": request])) != nil else { return }
        let name = await MainActor.run { ProfileStore.shared.me?.name ?? "Someone" }
        try? await writeSystemMessage(cid: cid, text: "\(name) asked to turn off Restricted chat.",
                                      extra: ["restrictRequest": true])
    }

    /// Their request, answered by me. Accepting turns MY switch off (theirs, if any, stays theirs);
    /// declining keeps it on. Either way the request is closed and the chat says what happened.
    static func answerUnrestrict(_ cid: String, accept: Bool) async {
        let ref = db.collection("conversations").document(cid)
        var fields: [String: Any] = ["restrictRequest": FieldValue.delete()]
        if accept { fields["restrictedBy.\(uid)"] = FieldValue.delete() }
        guard (try? await ref.updateData(fields)) != nil else { return }
        let name = await MainActor.run { ProfileStore.shared.me?.name ?? "Someone" }
        try? await writeSystemMessage(cid: cid, text: accept ? "\(name) turned off Restricted chat."
                                                             : "\(name) kept Restricted chat on.")
    }

    /// Returns false when the write was refused, so a caller can say so (2026-09-24 audit).
    /// ⚠️ Blocking someone you never chatted with was a silent no-op: there is no conversation doc,
    /// this merge write would CREATE one without `users`, the create rule refuses it, and `try?`
    /// hid that. Creating the chat here is not the fix — every new 1:1 is born a request to the
    /// other person. Where a block should live when no chat exists is a backend decision.
    ///
    /// 2026-09-24 decision D8: THAT DECISION. A block lives on my ACCOUNT, `users/{me}/blocked/{them}`,
    /// so anyone can be blocked, chat or no chat; the rules read it to refuse their calls. Their new
    /// chat and messages still land (silent block): `ConversationsRepository` hides them and
    /// `onNewMessage` skips the push. When a chat exists its `blockedBy`/`blockedAt` are written too, as
    /// before (the chat list, the thread and the push all read those). `cid` is still the pair id,
    /// `convId(me, them)`, whether or not that chat exists. The conversation write is an UPDATE now,
    /// so a missing chat is "not found" (fine) instead of a create the rules refuse.
    ///
    /// 2026-09-26 block rebuild: ONE write, to my private list, done by `BlockList.setBlocked`
    /// (serialised per person, history recorded on unblock, stories revoked on block). The chat's
    /// copy of the block is gone: the other person could read it.
    @discardableResult
    static func setBlocked(_ cid: String, _ value: Bool) async -> Bool {
        let me = uid
        let other = cid.contains("_") ? (cid.split(separator: "_").map(String.init).first { $0 != me } ?? "") : ""
        guard !other.isEmpty else { return false }
        let done = await BlockList.shared.setBlocked(other, value)
        // A block takes their banners, words and all, off this phone (bug hunt K-31).
        if done && value { await MainActor.run { NotificationCleaner.clear(cid: cid) } }
        return done
    }

    /// The chat list's multi-select Delete. A group I am in is LEFT, as the single Delete does
    /// (LeaveGroupAlert); hiding it would keep me a member of a group I can no longer see. Every
    /// other chat is deleted for me as before.
    /// A channel I OWN is skipped: leaving it would empty it and the server would remove it from every
    /// follower. Only the channel's own Delete Channel (or the single swipe's) deletes it, after its
    /// own warning; here the toast says where.
    static func deleteChats(_ ids: Set<String>) async {
        let me = uid
        let convs = await MainActor.run { ConversationsRepository.shared.conversations }
        let owned = Set(convs.filter { ids.contains($0.id) && $0.isChannel && $0.isOwner(me) }.map(\.id))
        if !owned.isEmpty {
            await MainActor.run {
                ToastNotice.show(owned.count == 1
                                 ? "A channel you own was kept. Delete it from the channel's page."
                                 : "Channels you own were kept. Delete them from each channel's page.")
            }
        }
        await withTaskGroup(of: Void.self) { g in
            for id in ids where !owned.contains(id) {
                let leaves = convs.first(where: { $0.id == id }).map { $0.isGroup && $0.users.contains(me) } ?? false
                g.addTask {
                    if leaves {
                        do { try await leaveGroup(cid: id) }
                        catch { await MainActor.run { ToastNotice.show("Couldn't leave a group. Try again.") } }
                    } else {
                        await deleteForMe(id)
                    }
                }
            }
        }
    }

    /// How many of these chats are groups I would leave, for the multi-select Delete's question.
    @MainActor static func groupsLeftBy(_ ids: Set<String>) -> Int {
        let me = uid
        return ConversationsRepository.shared.conversations
            .filter { ids.contains($0.id) && $0.isGroup && $0.users.contains(me) && !($0.isChannel && $0.isOwner(me)) }.count
    }

    /// "Delete for me" — hides the thread until a newer message arrives (clearedAt).
    static func deleteForMe(_ cid: String) async {
        if OfficialChannel.isOfficial(cid) { OfficialChannelStore.shared.clearHistory(); return }
        // Deleting a channel I follow from my chats is leaving it (2026-10-28).
        if followedChannelPosts(cid) != nil {
            do {
                try await ChannelService.unfollow(cid: cid)
                await MainActor.run { NotificationCleaner.clear(cid: cid) }   // bug hunt K-31
            } catch { await MainActor.run { ToastNotice.show("Couldn't leave the channel. Try again.") } }
            return
        }
        // SERVER time, not the phone's: the watermark is compared with server stamps (`updatedAt`,
        // each message's `createdAt`). A phone running fast hid the next incoming message too.
        let clearedMs = ServerClock.now.timeIntervalSince1970 * 1000
        // The open chat and this phone's copies go now; the write below reaches my other devices.
        await MainActor.run { forgetClearedLocally(cid, atMillis: clearedMs) }
        try? await db.collection("conversations").document(cid).setData([
            "clearedAt": [uid: clearedMs],
            "unreadCount": [uid: 0],
        ], merge: true)
    }

    /// Clear Chat on this phone: the open chat hides everything up to `ms`, and the cached and
    /// decrypted copies of those messages are dropped, as Clear Messages does for a whole chat.
    @MainActor
    private static func forgetClearedLocally(_ cid: String, atMillis ms: Double) {
        // ⛔ The phone's own database too (owner 2026-11-12, phase 1). First, so the open chat
        // files whatever it still shows again after it.
        let me = uid
        if !me.isEmpty {
            // Bug hunt K-34: the decrypted media of every cleared message, not only those in memory.
            // Read on the database's own queue before the delete below, so the rows are still there.
            LocalMessageDB.shared.newest(cid: cid, uid: me, limit: 5000) { rows in
                for m in rows where m.createdAt.timeIntervalSince1970 * 1000 <= ms {
                    ChatService.forgetLocalCopies(of: m, cid: cid)
                }
            }
            LocalMessageDB.shared.removeChat(cid: cid, uid: me)
        }
        ThreadRepository.clearedForMe(cid, atMillis: ms)
        // The disk copy too when the chat is not in memory (K-34), so its file is rewritten.
        let all = ThreadMessageCache.shared.messages(for: cid) ?? []
        let gone = all.filter { $0.sendState == nil && $0.hasServerTime && $0.createdAt.timeIntervalSince1970 * 1000 <= ms }
        for m in gone { forgetLocalCopies(of: m, cid: cid) }
        if !gone.isEmpty {
            let goneIds = Set(gone.map(\.id))
            ThreadMessageCache.shared.store(cid, all.filter { !goneIds.contains($0.id) })
        }
        // The media pages' decrypted copies, memory and disk: the next open reads them again,
        // leaving out the cleared range (`clearedAtMillis`).
        sharedMediaCache[cid] = nil
        GalleryCache.store[cid] = nil
        GalleryDiskCache.shared.store(cid, [])
        MessageSearch.invalidateChat(cid)
        // The cleared messages' banners, with their words, go too (bug hunt K-31).
        NotificationCleaner.clear(cid: cid)
    }

    // MARK: - Discovery

    /// THE EXACT NAME, OR NOTHING. There is no directory to browse behind this.
    ///
    /// It used to QUERY the users collection for `handleLower == h`, which needed `list` permission
    /// on every profile in Fariin — and `list` in Firestore is not "read a few", it is "run any query
    /// you like", so granting it for this one lookup published the whole user base to anybody with an
    /// account. `searchUsers` below then used exactly that to return twenty people for two typed
    /// letters, which is a directory you can walk alphabetically.
    ///
    /// Now it reads ONE document, `usernames/{name}`, whose rule allows `get` and never `list`. You
    /// must already know the whole name; there is no way to ask what names exist. That is another
    /// mainstream messenger's model, in their words: "strangers must type your exact, full username."
    ///
    /// Two reads instead of one query, and the second one is a plain document fetch the app makes
    /// everywhere else, so it is cached like any other profile.
    /// `allowSelf` is for the PROFILE LINK PREVIEW and nothing else. Sharing your own link has to
    /// draw your own card; every other caller is trying to start a chat, where finding yourself is
    /// the bug this guard exists to stop.
    /// The last `findByHandle` could not ask, so its nil does not mean "nobody has this name".
    nonisolated(unsafe) static var handleLookupFailed = false
    /// `cacheOnly`: only the copies already on the phone, no server read (global search's fallback
    /// after its server call timed out: the network just proved slow, so no second wait on it).
    static func findByHandle(_ handle: String, allowSelf: Bool = false, cacheOnly: Bool = false) async -> UserProfile? {
        handleLookupFailed = false
        var h = handle.trimmingCharacters(in: .whitespaces).lowercased()
        if h.hasPrefix("@") { h.removeFirst() }   // users type "@ayaan"
        guard !h.isEmpty else { return nil }
        // Typed text goes straight into `document(_:)`, which RAISES an ObjC exception `try?` cannot
        // catch for an id with "/", ".", "..", "__x__" or over the length limit: typing one in
        // @search crashed the app (2026-09-24 audit). None of those can be a handle.
        guard !h.contains("/"), h != ".", h != "..", !(h.hasPrefix("__") && h.hasSuffix("__")),
              h.utf8.count <= 128 else { return nil }
        // ⛔ BOUNDED (search fix #25, 2026-12-02): both reads were plain `getDocument()` with no
        // deadline, so on a weak network global search's skeleton waited 10 s and more on them, past
        // the 8 s cap the server call has. 5 s each, then the copy on the phone; neither = failed.
        do {
            guard let nameDoc = await readWithin(5, db.collection("usernames").document(h), cacheOnly: cacheOnly) else {
                debugLog("findByHandle: no answer for the name")
                handleLookupFailed = true
                return nil
            }
            guard let nd = nameDoc.data(), let owner = nd["uid"] as? String, !owner.isEmpty else { return nil }
            // A RELEASED NAME STILL NAMES ITS OLD OWNER. `claimUsername` keeps the record with a
            // `releasedAt` stamp so nobody can snatch the name during the grace period — it is a
            // hold, not a pointer. Following it would let somebody reach you by a name you gave up.
            if let released = nd["releasedAt"], !(released is NSNull) { return nil }
            // A name staff blocked (or any state but a plain hold) keeps its uid on the record, and
            // must not lead to that account (bug hunt J-84). The server reads it the same way.
            if let state = nd["state"] as? String, state != "held" { return nil }
            guard let d = await readWithin(5, db.collection("users").document(owner), cacheOnly: cacheOnly) else {
                debugLog("findByHandle: no answer for the profile")
                handleLookupFailed = true
                return nil
            }
            guard let data = d.data() else { return nil }
            let u = UserProfile(id: d.documentID, data: data)
            // An account scheduled for deletion is invisible: it must not be findable or startable a
            // chat with while it sits in its grace period. Filtered HERE rather than in a security
            // rule because Firestore rules are not filters - a data-dependent read rule would make
            // this whole read fail instead of skipping the row.
            if u.isAwaitingDeletion { return nil }
            // Banned from the admin panel: not findable by strangers (the server's search agrees).
            if u.banned, u.id != uid { return nil }
            if !allowSelf { guard u.id != uid else { return nil } }   // never "find" yourself
            return ProfileStore.indexed(u, fresh: !d.metadata.isFromCache)   // warms photo / call-privacy / verification
        }
    }

    /// One document, `seconds` at most on the server read; when that read fails or is late, the copy
    /// on the phone. nil = neither answered (the caller cannot tell "no such document" from that).
    private static func readWithin(_ seconds: Double, _ ref: DocumentReference, cacheOnly: Bool = false) async -> DocumentSnapshot? {
        if !cacheOnly, let fresh = await firstOf(seconds, { try? await ref.getDocument() }) as? DocumentSnapshot {
            return fresh
        }
        return try? await ref.getDocument(source: .cache)
    }

    /// ⛔ PREFIX SEARCH IS BACK, ON THE SERVER — owner, 2026-10-04: "global search like the reference
    /// app". The reference sends every query to its server's people search (20 results) and shows
    /// them under the local ones.
    ///
    /// ⚠️ WHY IT WAS REMOVED STILL HOLDS, AND THIS IS HOW IT IS ANSWERED. The old version was a
    /// CLIENT prefix query over profiles: two letters, twenty accounts, walk the alphabet at Firestore
    /// speed, and it needed `list` on every profile. Now `usernames` stays `list: false`, and the
    /// server's `searchUsernames` answers one prefix at a time: 3 characters at least, 20 names at
    /// most, 30 searches a minute per account, uids and handles only. Each profile is then read
    /// through the normal `users/{uid}` get, with the same deletion filter `findByHandle` applies.
    /// Do not move the query back onto the client.
    ///
    /// Server unreachable or refusing (old functions, rate limit): falls back to the exact lookup.
    /// First of `op` and a `seconds` timer; nil when the timer wins (the slow read is cancelled).
    ///
    /// ⚠️ A CONTINUATION, NOT A TASK GROUP (search fix #25, 2026-12-02). It was a task group, and a
    /// group waits for every child on exit: a Firestore read ignores cancellation, so a hung read held
    /// the caller for as long as it hung and the deadline did nothing. Now the timer resumes the
    /// caller and the slow read finishes on its own, unwatched.
    private static func firstOf(_ seconds: Double, _ op: @escaping () async -> Any?) async -> Any? {
        await withCheckedContinuation { (c: CheckedContinuation<Any?, Never>) in
            let gate = FirstOfGate()
            let work = Task {
                let v = await op()
                if gate.claim() { c.resume(returning: v) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if gate.claim() {
                    work.cancel()
                    c.resume(returning: nil)
                }
            }
        }
    }

    /// Lets exactly one of `firstOf`'s two racers resume its continuation.
    private final class FirstOfGate: @unchecked Sendable {
        private let lock = NSLock()
        private var used = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if used { return false }
            used = true
            return true
        }
    }

    /// What the chat list's global search got back for one query: people and public groups from
    /// ONE call (2026-12-01; it was two callables racing each other, each with its own wait).
    /// `failed`: the server did not answer (timeout, offline, rate limit). A failed answer is
    /// shown but never cached, so the same query is asked again next time.
    struct GlobalAnswer {
        var people: [UserProfile] = []
        /// People I already have a 1:1 chat with, found by the server (its `my` list, 2026-12-01).
        /// They belong in Chats and Contacts, never in Global Search. Always empty from an older
        /// server, which has no `my` list.
        var myPeople: [UserProfile] = []
        var groups: [PublicGroupHit] = []
        /// The server's own ranking of `people` and `groups` together, as "u:<uid>" and
        /// "g:<cid>" in the order it answered (the reference app keeps the server's order and mixes
        /// both kinds). Empty when unknown: the page then lists people, then groups.
        var order: [String] = []
        var failed = false
    }

    /// The server's rows as "u:<uid>" / "g:<cid>", in its order, each once.
    private static func rowOrder(_ rows: [[String: Any]]) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for row in rows {
            let key: String
            if (row["kind"] as? String) == "group" {
                guard let cid = row["cid"] as? String, !cid.isEmpty else { continue }
                key = "g:" + cid
            } else {
                guard let owner = row["uid"] as? String, !owner.isEmpty else { continue }
                key = "u:" + owner
            }
            if seen.insert(key).inserted { out.append(key) }
        }
        return out
    }

    /// What one `searchUsernames` call answered.
    /// `rich`: a server that knows `names: true` (its answer has a `my` key).
    /// `old`: an older server, its `results` rows as they came (uid + handle, groups).
    private enum SearchReply {
        case rich(GlobalAnswer)
        case old([[String: Any]])
        case failed
    }

    /// People AND public groups for the chat list's search, one `searchUsernames` call with
    /// `groups: true` (the server mixes both kinds in name order; split here by `kind`). Same
    /// limits as `searchUsers`: under 3 characters the exact handle, 8 s on the call, 5 s on each
    /// profile read.
    ///
    /// ⛔ FIND PEOPLE BY NAME (2026-12-01, the reference app's global search). The call now sends
    /// `names: true`. A server that knows it answers `{results, my}` with each person's name, photo
    /// and badge in the row, so no profile is read per row; `my` is who I already chat with. An
    /// older server ignores the flag and answers as before, and the old path below runs unchanged.
    static func searchGlobal(prefix: String, groups: Bool) async -> GlobalAnswer {
        var q = prefix.trimmingCharacters(in: .whitespaces).lowercased()
        let typedAt = q.hasPrefix("@")
        // "@ abdi": the keyboard often puts a space after "@". Drop it (and any extra "@") too, or
        // the server gets "@ abdi", which no handle matches (search fix #27).
        if typedAt { q = String(q.drop(while: { $0 == "@" || $0.isWhitespace })) }
        guard !q.isEmpty else { return GlobalAnswer() }
        // An "@" asks for a username only: the server does name search only without it.
        let sent = typedAt ? "@" + q : q
        guard q.count >= 3 else {
            // Two letters can start a name. Asked at the same time as the exact handle; an older
            // server has no answer for two letters, so then the exact handle stands alone, as before.
            let named: Task<SearchReply, Never>? = (q.count == 2 && !typedAt)
                ? Task { await askSearch(sent, groups: groups) } : nil
            // Somebody I blocked is not a search result (search fix #28). The server's search drops
            // them from 3 letters on; this exact lookup reads the profile directly and never checked.
            let u = await findByHandle(q).flatMap { BlockList.snapshot.contains($0.id) ? nil : $0 }
            var out = GlobalAnswer()
            if let u, u.id != uid { out.people = [u] }
            out.failed = u == nil && handleLookupFailed
            let reply = await named?.value
            // The name half did not answer (timeout, offline, rate limit): not an empty answer, so
            // the page must not keep it for this query and show no names for the rest of the search.
            if case .failed? = reply { out.failed = true }
            if case .rich(let a)? = reply {
                var people = a.people
                if let u, u.id != uid, !a.myPeople.contains(where: { $0.id == u.id }) {
                    people.removeAll { $0.id == u.id }
                    people.insert(u, at: 0)
                }
                out.people = people
                out.myPeople = a.myPeople
                out.groups = a.groups
                var order = a.order
                if let u, u.id != uid {
                    order.removeAll { $0 == "u:" + u.id }
                    order.insert("u:" + u.id, at: 0)
                }
                out.order = order
            }
            return out
        }
        let asked = Date()
        switch await askSearch(sent, groups: groups) {
        case .rich(let a):
            return a
        case .old(let rows):
            let groupHits = groups ? rows.compactMap(PublicGroupHit.init) : []
            let uids = rows.filter { ($0["kind"] as? String) != "group" }
                .compactMap { $0["uid"] as? String }.filter { $0 != uid }
            return GlobalAnswer(people: await profiles(uids), groups: groupHits, order: rowOrder(rows), failed: false)
        case .failed:
            // A quick refusal (rate limit, old functions) leaves time for the exact lookup on the
            // server. A slow one means the network is bad: the copies on the phone only, so the
            // skeleton does not wait the 8 s and then the lookup's own reads on top (fix #25).
            let slow = Date().timeIntervalSince(asked) >= 3
            var out = GlobalAnswer(failed: true)
            if let u = await findByHandle(q, cacheOnly: slow), u.id != uid,
               !BlockList.snapshot.contains(u.id) { out.people = [u] }   // fix #28
            return out
        }
    }

    /// One `searchUsernames` call with `names: true`, 8 s at most.
    private static func askSearch(_ query: String, groups: Bool) async -> SearchReply {
        let callable = Functions.functions(region: "me-central1").httpsCallable("searchUsernames")
        callable.timeoutInterval = 8
        var payload: [String: Any] = ["query": query, "names": true]
        if groups { payload["groups"] = true }
        guard let res = try? await callable.call(payload),
              let dict = res.data as? [String: Any],
              let rows = dict["results"] as? [[String: Any]] else { return .failed }
        guard let mine = dict["my"] as? [[String: Any]] else { return .old(rows) }
        let groupHits = groups ? (mine + rows).compactMap(PublicGroupHit.init) : []
        let myPeople = await rowPeople(mine)
        let myIds = Set(myPeople.map(\.id))
        let people = await rowPeople(rows).filter { !myIds.contains($0.id) }
        return .rich(GlobalAnswer(people: people, myPeople: myPeople, groups: groupHits,
                                  order: rowOrder(rows), failed: false))
    }

    /// The people in a new server's rows, in its order. A row that carries what the search row
    /// draws is used as it is; the rest (a restricted photo, a badge this phone has no record of)
    /// are read the old way, together.
    private static func rowPeople(_ rows: [[String: Any]]) async -> [UserProfile] {
        var slots: [(owner: String, profile: UserProfile?)] = []
        for row in rows where (row["kind"] as? String) != "group" {
            guard let owner = row["uid"] as? String, !owner.isEmpty, owner != uid,
                  !slots.contains(where: { $0.owner == owner }) else { continue }
            slots.append((owner, rowProfile(row, owner: owner)))
        }
        let toRead = slots.filter { $0.profile == nil }.map(\.owner)
        var read: [String: UserProfile] = [:]
        if !toRead.isEmpty {
            for p in await profiles(toRead) { read[p.id] = p }
        }
        return slots.compactMap { $0.profile ?? read[$0.owner] }
    }

    /// A person row as a profile, with no read. nil = read this one (an older row with no name,
    /// a photo only the rules may hand out, or a badge this phone cannot draw yet).
    ///
    /// ⚠️ NOT PASSED THROUGH `ProfileStore.indexed`. This is part of a profile; indexing it would
    /// overwrite the photo, privacy and badge records a full read left there.
    private static func rowProfile(_ row: [String: Any], owner: String) -> UserProfile? {
        guard let name = row["name"] as? String else { return nil }
        if (row["photoChecked"] as? Bool) == true { return nil }
        if (row["verified"] as? Bool) == true, VerificationIndex.of(owner)?.showsBadge != true { return nil }
        let handle = row["handle"] as? String ?? ""
        let photo = row["photoUrl"] as? String ?? ""
        // A copy this run already read keeps everything else it knows; the row's fields are newer.
        if var known = ProfileStore.shared.known(owner) {
            if !name.isEmpty { known.name = name }
            if !handle.isEmpty { known.handle = handle }
            if !photo.isEmpty { known.photoUrl = photo }
            return known
        }
        var data: [String: Any] = ["name": name, "handle": handle]
        // The server sends a photo only when it is for Everyone, so the row may draw it.
        if !photo.isEmpty {
            data["photoUrl"] = photo
            data["privacy"] = ["photo": "everyone"]
        }
        return UserProfile(id: owner, data: data)
    }

    /// The profiles behind a search's uids, read together and kept in the server's order.
    private static func profiles(_ uids: [String]) async -> [UserProfile] {
        let found = await withTaskGroup(of: (Int, UserProfile?, Bool).self) { group in
            for (i, owner) in uids.enumerated() {
                group.addTask {
                    let ref = db.collection("users").document(owner)
                    let read = await Self.firstOf(5) { try? await ref.getDocument() } as? DocumentSnapshot
                    let snap: DocumentSnapshot?
                    if let read { snap = read } else { snap = try? await ref.getDocument(source: .cache) }
                    guard let d = snap, let data = d.data() else { return (i, nil, false) }
                    let u = UserProfile(id: d.documentID, data: data)
                    return (i, u.isAwaitingDeletion || u.banned ? nil : u, !d.metadata.isFromCache)
                }
            }
            var out = [(Int, UserProfile, Bool)]()
            for await (i, u, fresh) in group { if let u { out.append((i, u, fresh)) } }
            return out.sorted { $0.0 < $1.0 }.map { ($0.1, $0.2) }
        }
        return found.map { ProfileStore.indexed($0.0, fresh: $0.1) }
    }

    static func searchUsers(prefix: String) async -> [UserProfile] {
        var q = prefix.trimmingCharacters(in: .whitespaces).lowercased()
        if q.hasPrefix("@") { q.removeFirst() }
        guard !q.isEmpty else { return [] }
        // ⛔ A SHORT USERNAME IS STILL FINDABLE — owner, 2026-10-11: typing "V" never found @V,
        // because under the server's 3-character prefix minimum this returned nothing at all. Below
        // it the answer is the EXACT handle only (one `usernames/{q}` get, the lookup that already
        // exists), so a short name is reachable without opening prefix browsing of short strings.
        guard q.count >= 3 else {
            guard let u = await findByHandle(q), u.id != uid else { return [] }
            return [u]
        }
        // ⛔ BOUNDED — owner 2026-10-15: "search user loading takes a long time". The callable had
        // Firebase's 70s default, so a slow or stuck connection held the skeleton for over a minute.
        // 8s, then the exact-handle fallback below; the profile reads after it get 5s each, and a
        // read that misses its deadline uses the copy already on the phone.
        let callable = Functions.functions(region: "me-central1").httpsCallable("searchUsernames")
        callable.timeoutInterval = 8
        guard let res = try? await callable.call(["query": q]),
              let rows = (res.data as? [String: Any])?["results"] as? [[String: Any]] else {
            return (await findByHandle(q)).map { [$0] } ?? []
        }
        let uids = rows.compactMap { $0["uid"] as? String }.filter { $0 != uid }
        // In the server's order (exact handle first), fetched together.
        let found = await withTaskGroup(of: (Int, UserProfile?, Bool).self) { group in
            for (i, owner) in uids.enumerated() {
                group.addTask {
                    let ref = db.collection("users").document(owner)
                    let read = await Self.firstOf(5) { try? await ref.getDocument() } as? DocumentSnapshot
                    let snap: DocumentSnapshot?
                    if let read { snap = read } else { snap = try? await ref.getDocument(source: .cache) }
                    guard let d = snap, let data = d.data() else { return (i, nil, false) }
                    let u = UserProfile(id: d.documentID, data: data)
                    return (i, u.isAwaitingDeletion || u.banned ? nil : u, !d.metadata.isFromCache)
                }
            }
            var out = [(Int, UserProfile, Bool)]()
            for await (i, u, fresh) in group { if let u { out.append((i, u, fresh)) } }
            return out.sorted { $0.0 < $1.0 }.map { ($0.1, $0.2) }
        }
        // warms photo / privacy / verification, as findByHandle does; a cached copy never overrules
        return found.map { ProfileStore.indexed($0.0, fresh: $0.1) }
    }
}

extension Array {
    /// Bounds-checked read. Used where a DISPLAY slot is mapped back to a real album index and the
    /// two lists can differ in length (an item hidden by "Delete for Me").
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// An album is ONE message holding N media items. Anywhere media is listed ITEM BY ITEM (the All Media
/// grid, the profile strip) an album must be EXPANDED into per-item synthetic Messages - with the SAME
/// "<messageId>-<index>" ids the chat's album tiles register in MediaOpenRects, so tapping an item
/// flies from its tile and a drag-close lands back on it. Mirrors ThreadView.openAlbumItem's synthetic
/// construction exactly; do not let the two drift. Non-album messages pass through unchanged, so
/// callers can flatMap unconditionally.
extension Message {
    func expandedGalleryItems(cid: String) -> [Message] {
        // A Scratch Card photo I have not revealed (2026-11-29) is in no gallery: All Media, the
        // profile strip and the group media page all come through here, and any of them would open
        // the photo without the scratching.
        guard isAlbum else { return ScratchCard.hidesPhoto(self, cid: cid) ? [] : [self] }
        return album.enumerated().compactMap { i, it -> Message? in
            // "Delete for Me" on ONE album photo stores this synthetic id, but nothing consulted
            // HiddenMessages per item, so the photo stayed everywhere and came back on relaunch —
            // a destructive button that silently did nothing (audit). Honored here covers the All
            // Media grid, the profile strip and the group media page in one place; the chat's own
            // album grid applies the same test where it builds its tiles.
            if HiddenMessages.isHidden("\(id)-\(i)") { return nil }
            if it.isVideo {
                guard let vurl = it.videoUrl, let venc = it.videoEnc else { return nil }
                let d: [String: Any] = ["type": "video", "videoUrl": vurl, "enc": venc.asDict,
                                        "thumbUrl": it.imageUrl, "thumbEnc": it.enc.asDict,
                                        "authorId": authorId, "width": it.width, "height": it.height,
                                        "duration": it.duration]
                return dated(Message(id: "\(id)-\(i)", data: d, cid: cid, crypto: Crypto.shared))
            }
            let d: [String: Any] = ["type": "image", "imageUrl": it.imageUrl, "enc": it.enc.asDict,
                                    "authorId": authorId, "width": it.width, "height": it.height]
            return dated(Message(id: "\(id)-\(i)", data: d, cid: cid, crypto: Crypto.shared))
        }
    }

    /// ⛔ AN ALBUM'S PHOTOS CARRY THE ALBUM'S DATE (owner 2026-11-21, All Media said "This Month",
    /// "Today", "This Month", "October"). The dictionaries above have no `createdAt`, and a message
    /// built without one is dated NOW (the in-flight rule in `Message.init`), so every album photo
    /// landed in "Today" wherever it sat in the list, splitting the month around it.
    private func dated(_ item: Message) -> Message {
        var m = item
        m.createdAt = createdAt
        m.hasServerTime = hasServerTime
        return m
    }
}

// ⛔ BUILD 965 CRASH (owner's .ips, 2026-10-17 22:00): deleting a message ran `reference(forURL:)` on
// one of its links, and that call does not throw on a link it cannot parse, it ASSERTS and kills the
// app. A message can carry links that are not ours (a GIF from the GIF service, a sticker, a link
// preview). Every Storage lookup by URL goes through this: our bucket's https link or gs://, else nil.
extension Storage {
    func safeReference(forURL url: String) -> StorageReference? {
        guard let u = URL(string: url), let scheme = u.scheme?.lowercased() else { return nil }
        // A library sticker file is shared by many messages: never deleted with one (SPEC R3).
        if StickerURLs.isLibraryStickerUrl(url) { return nil }
        if scheme == "gs" { return u.host?.isEmpty == false ? reference(forURL: url) : nil }
        guard scheme == "https", u.host?.lowercased() == "firebasestorage.googleapis.com",
              u.path.hasPrefix("/v0/b/"), u.path.contains("/o/") else { return nil }
        return reference(forURL: url)
    }
}

/// Which of my uploads are running in which chat, for "sending a photo…" (owner 2026-11-14).
/// `begin` when an upload starts, `end` (in a defer) when it finishes, fails or is cancelled.
/// The flag goes on at the first, is refreshed every 10 s (receivers drop it after 15 s), and goes
/// off with the last. Video wins over photo, photo over file. The writes are CHAINED, each waits
/// for the one before, so an "on" that was slow can never land after the "off" and stick.
final class UploadActivity: @unchecked Sendable {
    enum Kind: Int {
        case file = 0, photo = 1, video = 2
        var word: String { self == .video ? "video" : self == .photo ? "photo" : "file" }
    }
    private static let shared = UploadActivity()
    private let lock = NSLock()
    private var live: [String: [UUID: Kind]] = [:]
    private var refresh: [String: Task<Void, Never>] = [:]
    private var tail: Task<Void, Never>?

    static func begin(_ cid: String, _ kind: Kind) -> UUID { shared.start(cid, kind) }
    static func end(_ cid: String, _ token: UUID) { shared.stop(cid, token) }

    private func top(_ cid: String) -> Kind? { live[cid]?.values.max { $0.rawValue < $1.rawValue } }

    private func start(_ cid: String, _ kind: Kind) -> UUID {
        let id = UUID()
        lock.lock(); defer { lock.unlock() }
        let before = top(cid)
        live[cid, default: [:]][id] = kind
        if let now = top(cid), now != before { write(cid, now) }
        if refresh[cid] == nil {
            refresh[cid] = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                    guard !Task.isCancelled, let self else { return }
                    self.lock.lock()
                    if let k = self.top(cid) { self.write(cid, k) }
                    self.lock.unlock()
                }
            }
        }
        return id
    }

    private func stop(_ cid: String, _ token: UUID) {
        lock.lock(); defer { lock.unlock() }
        let before = top(cid)
        guard live[cid]?.removeValue(forKey: token) != nil else { return }
        if live[cid]?.isEmpty ?? true {
            live[cid] = nil
            refresh.removeValue(forKey: cid)?.cancel()
            write(cid, nil)
        } else if let now = top(cid), now != before {
            write(cid, now)
        }
    }

    /// Called with the lock held: queue one write behind the last.
    private func write(_ cid: String, _ kind: Kind?) {
        let prev = tail
        tail = Task { await prev?.value; await ChatService.writeSending(cid, kind) }
    }
}
