import UIKit
import ImageIO
import FirebaseFirestore

// ⛔ SENDING A CHAT STICKER — owner 2026-10-17 ("go build"). The keyboard calls `send`; this file
// owns the message shape, the optimistic bubble, the send gates and the old-build fallback.
//
// THE MESSAGE (`type: "sticker"`):
//   • built-in: `stickerPack` + `stickerId` + `emoji` + `animated`, 512 × 512. Every phone draws its
//     own copy of the pack, so nothing is uploaded. `imageUrl` is the public copy of the same art on
//     fariin.com, read only by a phone whose pack lacks the file. Public art, so not sealed.
//   • mine: the transparent PNG, sealed and uploaded on the photo path (`uploadEncrypted`) but never
//     re-encoded to JPEG, which would drop the alpha. `imageUrl` + `enc` as a photo carries them.
//     The file is already final when it is saved (StickerCreator: 512 px max side, scale 1), so a
//     send never decodes, resizes or re-encodes it: read, seal, put. Since 2026-10-23 the message
//     is written first (`uploading: true`) and the file attached when the put lands.
//
// ⚠️ WHY EACH SEND OF ONE OF MINE UPLOADS AGAIN (owner 2026-10-18, speed pass). Reusing one sealed
// file for every send is what the reference app does, and the crypto would allow it (the file key
// is random and wrapped per message). Storage does not: every chat file is named after ITS message
// (`chat/{cid}/{messageId}.enc`), and delete-for-everyone, disappearing messages and the server's
// `purgeMessages` delete by that name. A second message pointing at the first one's file would go
// blank the moment the first is deleted or expires. Doing it properly needs a sticker path of its
// own in storage.rules plus a server clean-up that knows when the last message using it is gone,
// which is a deploy, so it waits for the owner. Until then: one put of a 512 px PNG.
//
// ⛔ SEAL ONCE, SEND WITHOUT UPLOAD — video stickers + the sticker library, owner 2026-12-01 (vsticker
// SPEC D6, 1.4, R3, R12, R42). The note above is answered now: every sticker I make is kept ONCE in my
// server library (StickerLibrary / StickerOutbox), on its own host, outside `chat/`, and no message
// delete path ever touches it (StickerURLs.isLibraryStickerUrl). So a send of a library sticker
// uploads NOTHING: it wraps that sticker's one key for this chat (`enc`, the poster's nonce) and names
// the shared files (`imageUrl` = the still, `stkVideoUrl` + `stkVideoEnc.n` = the MP4 of a video one).
// A public sticker (pack "pub") is sent by its sha with its plain host links. If the library upload
// failed, the quota is full, the chat is a group that keeps files in the clear, or no host is named,
// the send falls back to the per-message upload (an image sticker exactly as before; a video sticker
// seals its poster and MP4 under one fresh key and uploads both, then writes the message).
// `imageUrl` is ALWAYS a still picture (old builds draw it); a video sticker is `animated: false`.
//
// ⛔ ANDROID RELEASE GATE (SPEC 17, android session 2026-12-01): every shipped Android build reads a
// sticker's `imageUrl` only as an `r2:chat/...` key or a Firebase Storage link; a private still on the
// sticker host draws as a blank box there. So a PRIVATE sticker's still is never named on the sticker
// host: each send seals the still with the sticker's own key and puts it as this message's own chat
// file (`chat/{cid}/{mid}.enc`, which goes to R2 or Storage exactly like a photo), and `enc` wraps that
// same key. Only the MP4 (`stkVideoUrl`) stays the shared library file. Public stickers keep their
// plain host still, which old builds draw fine.
//
// OLDER BUILDS do not know the type. They fall through to drawing `text`, so `text` carries what
// they should show: the sealed emoji for a built-in sticker (they draw it big, which is the same
// picture), and for one I made the reserved "fariin-sticker:" marker, which they turn into the
// "sent with a newer version" notice. This build drops that `text` on read (Message init).
enum StickerSend {
    /// "😂 Sticker", or "Sticker". Chat list, reply quote, forward label, push text.
    static func label(emoji: String?) -> String {
        if let e = emoji?.trimmingCharacters(in: .whitespaces), !e.isEmpty { return "\(e) Sticker" }
        return "Sticker"
    }

    /// The public copy of a built-in sticker, published with the art (owner 2026-10-17).
    static func publicURL(_ s: Sticker) -> String {
        // A pack from the admin panel (2026-10-18): its own download link, which every build can draw.
        if let link = StickerCatalogLinks.url("\(s.packId)/\(s.stickerId)") { return link }
        return "https://fariin.com/stickers/\(s.packId)/\(s.stickerId).webp"
    }

    /// What an older build reads instead of the sticker (see the note at the top).
    static let oldBuildMarker = "fariin-sticker:1"

    /// `retryOf`: the failed bubble's clientId when this is its Resend (ThreadView.resend), so the
    /// new send takes its place under the same id, as every other media retry does.
    /// Returns false when nothing was sent (a gate or a missing file): a Resend then puts its failed
    /// bubble back instead of losing it.
    @discardableResult
    @MainActor static func send(_ sticker: Sticker, cid: String, replyTo: String?, retryOf: String? = nil) -> Bool {
        if DemoMode.isDemoConversation(cid) { return false }
        let me = ChatService.uid
        guard !me.isEmpty else { return false }

        // THE SAME GATES THE COMPOSER HONOURS, asked again here because the keyboard can be open
        // when a restriction lands. The rules refuse each of these anyway; this is the honest message.
        let conv = ConversationsRepository.shared.conversations.first { $0.id == cid }
        let now = Date().timeIntervalSince1970 * 1000
        if cid.contains("_") {
            let other = cid.split(separator: "_").map(String.init).first { $0 != me } ?? ""
            if BlockList.snapshot.contains(other) {
                alert("You blocked this person. Unblock them to send stickers."); return false
            }
        }
        if let conv {
            if !conv.canSend(me, now: now) {
                alert("You can't send messages in this group right now."); return false
            }
            if conv.isRestricted(me, .sendStickers, now: now) {
                alert("An admin has turned off stickers for you in this group."); return false
            }
        }

        // A sticker I made has to be on this phone to be sent at all. For a video one `png` is its
        // still poster (the pending bubble draws it) and `video` the MP4 (2026-12-01).
        var mineBytes: Data?
        var videoBytes: Data?
        if sticker.source == .mine {
            guard let u = StickerStore.shared.fileURL(for: sticker), let d = try? Data(contentsOf: u) else {
                alert("This sticker is no longer on this phone."); return false
            }
            mineBytes = d
            if sticker.isVideo {
                guard let v = StickerStore.shared.videoFileURL(for: sticker), let vd = try? Data(contentsOf: v) else {
                    alert("This sticker is no longer on this phone."); return false
                }
                videoBytes = vd
            }
        }
        // A public sticker needs the sticker host to be named (it always is once Popular is on).
        if sticker.isPublic, StickerURLs.publicPoster(sha: sticker.stickerId, kind: sticker.isVideo ? .video : .image) == nil {
            alert(StickerService.words(for: "unavailable")); return false
        }
        let png = mineBytes   // a constant: the send Task below may not capture a var
        let video = videoBytes
        let size = png.flatMap(pixelSize) ?? CGSize(width: 512, height: 512)
        let clientId = retryOf ?? UUID().uuidString
        let group: [String]? = (conv?.isGroup == true) ? conv?.users : nil
        // STICKER# (owner 2026-10-18, "custom stickers take too long"): ms since the tap for each
        // step, so a slow send can be read off the phone. Sizes and times only, never content.
        let trace = Trace()
        let kind = sticker.source == .mine ? "mine" : "pack"
        DiagLog.add("STICKER# start kind=\(kind) bytes=\(png?.count ?? 0) "
                    + "px=\(Int(size.width))x\(Int(size.height)) group=\(group != nil)")

        Task { @MainActor in
            let reply = await replyRef(replyTo, cid: cid)
            var pending = Message(localSticker: sticker, png: png,
                                  width: Double(size.width), height: Double(size.height),
                                  authorId: me, clientId: clientId, sendState: .sending)
            pending.replyTo = reply
            // The open chat claims it at once (`PendingOutbox.didAdd`), which is also what glides
            // the list to the newest message, as every other send does.
            PendingOutbox.add(pending, to: cid)
            trace.mark("bubble")
            do {
                // 2026-12-01: a sticker of my library goes without an upload once it is on the server.
                // Still uploading: the bubble waits (with its clock) for it, then goes; failed / quota
                // full / no host: the per-message path (R42). Marked sent at queue time (R12).
                var file: SendFile = .legacy
                if sticker.source == .mine {
                    let rec = await StickerLibrary.shared.settled(sticker)
                    if let rec, rec.upload == .done, rec.lib != nil {
                        StickerLibrary.shared.noteQueuedSend(sticker)
                        file = .library(rec)
                    }
                    if case .legacy = file, sticker.isVideo, let png, let video { file = .videoUpload(poster: png, mp4: video) }
                } else if sticker.isPublic {
                    file = .publicSticker
                }
                try await write(sticker, png: png, size: size, cid: cid, reply: reply,
                                clientId: clientId, group: group, file: file, trace: trace,
                                onLanded: { PendingOutbox.markLanded(clientId: clientId) })
                StickerStore.shared.noteUsed(sticker)
                DiagLog.add("STICKER# done kind=\(kind) \(trace.line) ok=1")
            } catch {
                // The red (!) on the bubble is the failure; the retry path is the resend from the keyboard.
                PendingOutbox.markFailed(clientId: clientId)
                DiagLog.add("STICKER# done kind=\(kind) \(trace.line) ok=0 err=\((error as NSError).domain)/\((error as NSError).code)")
            }
        }
        return true
    }

    /// Timestamps for the STICKER# line. Times only.
    final class Trace: @unchecked Sendable {
        private let tap = Date()
        private let lock = NSLock()
        private var marks: [String: Int] = [:]
        private var sentBytes = 0
        func mark(_ step: String) {
            let ms = Int(Date().timeIntervalSince(tap) * 1000)
            lock.lock(); marks[step] = ms; lock.unlock()
        }
        func sent(_ n: Int) { lock.lock(); sentBytes = n; lock.unlock() }
        /// -1 = the step did not happen (a pack sticker never uploads).
        var line: String {
            lock.lock(); defer { lock.unlock() }
            let order = ["bubble", "members", "sealed", "commit", "upload"]   // 2026-10-23: the write no longer waits on the upload
            return order.map { "\($0)=\(marks[$0] ?? -1)" }.joined(separator: " ") + " sent=\(sentBytes)"
        }
    }

    // MARK: - The write

    /// Where a send's file comes from (2026-12-01). `.legacy` = exactly the path before: nothing for a
    /// built-in sticker, the per-message sealed PNG for one of mine.
    enum SendFile {
        case legacy
        /// In my server library: wrap its key for this chat, upload nothing.
        case library(StickerLibRecord)
        /// A public sticker: its sha and plain host links.
        case publicSticker
        /// A forward that keeps the same key and MP4: the key re-wrapped for the target, the still's
        /// ciphertext copied into the target chat as its own file (the release gate above).
        case rewrap(imageUrl: String, enc: EncMeta, wire: StickerWire?, sourceCid: String, sourceMid: String)
        /// A forward of a public sticker message: its fields as they are.
        case copy(imageUrl: String, wire: StickerWire?)
        /// The per-message fallback of a video sticker: poster + MP4 under one fresh key, both uploaded.
        case videoUpload(poster: Data, mp4: Data)
    }

    private static func write(_ s: Sticker, png: Data?, size: CGSize, cid: String, reply: ReplyRef?,
                              clientId: String, group: [String]?, forwarded: Bool = false,
                              file: SendFile = .legacy,
                              trace: Trace? = nil, onLanded: (@Sendable () -> Void)? = nil) async throws {
        let clientTs = Date().timeIntervalSince1970 * 1000   // the tap, before any upload
        let db = ChatService.db, uid = ChatService.uid
        var found = await ChatService.freshGroupMembers(cid, group)
        if found == nil, !cid.contains("_") {
            let snap = try? await db.collection("conversations").document(cid).getDocument()
            found = (snap?.data()?["users"] as? [String]).map(SafeId.members)   // H-44
        }
        let members = found
        trace?.mark("members")
        func seal(_ t: String) async throws -> String {
            if let members { return try await Crypto.shared.sealForGroup(t, members: members, cid: cid) }
            return try await Crypto.shared.encryptForConversation(cid, t)
        }

        let convRef = db.collection("conversations").document(cid)
        let msgRef = convRef.collection("messages").document()

        // 2026-12-01: the files of a library / public / re-wrapped / video sticker, decided before the
        // old per-message seal below (which then runs only for `.legacy`). nil = no ready files: the
        // send goes the per-message way.
        var ready: (imageUrl: String, enc: EncMeta?, wire: StickerWire?, stickerId: String)?
        var plan = file
        switch file {
        case .legacy, .videoUpload:
            break
        case .library(let rec):
            // The still, sealed again under the sticker's key (a fresh nonce), as this message's own
            // chat file; `enc` wraps the same key with that nonce (the release gate at the top).
            if let files = rec.lib, let png, let key = StickerSeal.key(sid: rec.sid),
               let sealedStill = StickerSeal.seal(png, key: key),
               let enc = try await StickerSeal.encMeta(sid: rec.sid, posterNonce: sealedStill.nonce,
                                                       cid: cid, members: members) {
                let still = try await ChatService.uploadEncrypted(sealedStill.cipher,
                                                                 to: "chat/\(cid)/\(msgRef.documentID).enc",
                                                                 progressId: clientId)
                if let ui = UIImage(data: png) { DiskImageCache.shared.store(ui, data: png, for: still, owned: true) }
                var wire: StickerWire?
                if s.isVideo, let main = StickerURLs.url(forKey: files.main) {
                    wire = StickerWire(kind: StickerKind.video.rawValue, videoUrl: main, videoNonce: files.n,
                                       durMs: s.durMs,
                                       metaEnc: StickerSeal.key(sid: rec.sid).flatMap { StickerSeal.messageMeta(mini: s.mini, key: $0) })
                } else if let key = StickerSeal.key(sid: rec.sid) {
                    wire = StickerSeal.messageMeta(mini: s.mini, key: key).map { StickerWire(metaEnc: $0) }
                }
                ready = (still, enc, wire, rec.sid)
            } else if s.isVideo, let png {
                // No key here or a clear group: the per-message upload of both files.
                let mp4 = await MainActor.run { StickerStore.shared.videoFileURL(for: s) }.flatMap { try? Data(contentsOf: $0) }
                plan = mp4.map { SendFile.videoUpload(poster: png, mp4: $0) } ?? SendFile.legacy
            } else {
                plan = .legacy
            }
        case .publicSticker:
            let kind: StickerKind = s.isVideo ? .video : .image
            guard let poster = StickerURLs.publicPoster(sha: s.stickerId, kind: kind) else {
                throw ChatService.ForwardError.sourceUnavailable
            }
            var wire = StickerWire(mini: s.mini)
            if kind == .video {
                wire.kind = StickerKind.video.rawValue
                wire.videoUrl = StickerURLs.publicMain(sha: s.stickerId, kind: .video)
                wire.durMs = s.durMs
            }
            ready = (poster, nil, wire.isEmpty ? nil : wire, s.stickerId)
        case .rewrap(let imageUrl, let enc, let wire, let sourceCid, let sourceMid):
            var targetPlain = false
            if members != nil, !GroupCrypto.sealNewMessages { targetPlain = await ChatService.groupIsPlain(cid) }
            if let newEnc = try await Crypto.shared.rewrapFileKey(enc, fromCid: sourceCid, toCid: cid,
                                                                  members: members, targetPlain: targetPlain) {
                // The same sealed still (same key, same nonce) as the target message's own chat file.
                guard let cipher = try? await MediaSession.fieldData(imageUrl, via: (cid: sourceCid, mid: sourceMid)) else {
                    throw ChatService.ForwardError.sourceUnavailable
                }
                let still = try await ChatService.uploadEncrypted(cipher, to: "chat/\(cid)/\(msgRef.documentID).enc",
                                                                 progressId: clientId)
                ready = (still, newEnc, wire, s.stickerId)
            } else {
                throw ChatService.ForwardError.sourceUnavailable   // the caller sends it the old way
            }
        case .copy(let imageUrl, let wire):
            ready = (imageUrl, nil, wire, s.stickerId)
        }
        if case .library = plan, ready == nil { plan = .legacy }

        // A video sticker the per-message way: one fresh key, poster + MP4 sealed and uploaded, then
        // the message (in two writes, see "READY FILES GO IN THE SECOND WRITE" below). A group that
        // keeps its files in the clear gets them in the clear.
        if case .videoUpload(let poster, let mp4) = plan {
            ready = try await uploadVideoPerMessage(poster: poster, mp4: mp4, sticker: s, cid: cid,
                                                    mid: msgRef.documentID, members: members, clientId: clientId)
        }

        // ⛔ NOTHING WAITS IN LINE BEHIND ANYTHING ELSE (owner 2026-10-18, "custom stickers take too
        // long"). The old order was: the 1:1 conversation write, a full server round trip, THEN the
        // seal, THEN the upload, THEN the two text seals, THEN the message. Now the file is sealed
        // and its upload starts first; the conversation write and the text seals run underneath
        // it, and (2026-10-23) the message no longer waits for the upload at all; see below. Same order the photo path uses
        // (ChatService `ensureConv`). A built-in sticker has no file, so nothing is uploaded at all.
        var sealedFile: (cipher: Data, meta: EncMeta)?
        if s.source == .mine, ready == nil {
            guard let png else { throw ChatService.ForwardError.sourceUnavailable }
            if let members { sealedFile = try await Crypto.shared.sealBytesForGroup(png, members: members, cid: cid) }
            else { sealedFile = try await Crypto.shared.encryptBytes(cid, png) }
            trace?.sent(sealedFile?.cipher.count ?? 0)
        }
        trace?.mark("sealed")
        let fileCipher = sealedFile?.cipher, fileMeta = sealedFile?.meta   // constants: the child tasks below
        let filePath = "chat/\(cid)/\(msgRef.documentID).enc"
        async let uploaded = uploadIfAny(fileCipher, to: filePath, progressId: clientId)
        // The 1:1 conversation doc carries `users`, which the message write needs; the Storage put
        // does not (its rule reads the members from the 1:1 id itself).
        async let convReady: Void = ensureOneToOne(convRef, cid: cid, uid: uid, isGroup: members != nil)

        var msg: [String: Any] = [
            "type": "sticker", "stickerPack": s.packId, "stickerId": ready?.stickerId ?? s.stickerId,
            "animated": s.isVideo ? false : s.animated,
            "width": Double(size.width), "height": Double(size.height),
            "authorId": uid, "createdAt": FieldValue.serverTimestamp(), "clientTs": clientTs,
            "clientId": clientId,
        ]
        if !s.emoji.isEmpty { msg["emoji"] = s.emoji }
        if forwarded {
            msg["forwarded"] = true
            if let fwd = await ChatService.sealedForwardSource(cid: cid, members: members) { msg["fwd"] = fwd }
        }

        // The text seals, under the upload.
        switch s.source {
        case .bundled:
            msg["imageUrl"] = ready?.imageUrl ?? publicURL(s)
            msg["text"] = try await seal(s.emoji.isEmpty ? oldBuildMarker : s.emoji)
        case .mine:
            msg["text"] = try await seal(oldBuildMarker)
        }
        // ⛔ READY FILES GO IN THE SECOND WRITE (owner 2026-12-03: video stickers into a group with
        // member send switches failed with a red (!)). Ready files (library, public, re-wrapped,
        // uploaded video) used to ride the first write. A plain member's send into a group with
        // `memberSend` set then ran past Firestore's 1,000-expression cap on the create (the file
        // links plus the video checks plus the send switches) and was refused. So the message is
        // created as a photo sticker's is: `uploading: true` and no file fields, and the files are
        // attached by the one-way "finishing an upload" write right after (the rules' sticker
        // finishing branch checks the same video shapes the create does). Older builds still write
        // the whole message at once; the create rule is unchanged for them.
        var finish: [String: Any]?
        if let ready {
            var f: [String: Any] = ["imageUrl": ready.imageUrl, "uploading": false]
            if let enc = ready.enc { f["enc"] = enc.asDict }
            if let wire = ready.wire { for (k, v) in wire.wire { f[k] = v } }
            msg.removeValue(forKey: "imageUrl")
            finish = f
        }

        if let r = reply {
            let quote = try await seal(r.text)
            var e: [String: Any] = ["id": r.id, "authorId": r.authorId, "text": quote]
            if r.isStatus { e["isStatus"] = true }
            r.addRoot(to: &e)   // the reply chain's first message (group replies, 2026-12-01)
            msg["replyTo"] = e
        }

        // ⛔ THE MESSAGE DOES NOT WAIT FOR THE FILE — owner 2026-10-23 (build 1014, group Juni): a
        // sticker I made sat on the clock while its PNG went up to Storage, because the message was
        // written only after the put. A built-in one has no file, so it went at once. Now one of
        // mine is written at once too, as a photo is: `uploading: true` and no file yet, and the
        // file is attached by the one-way "finishing an upload" write when the put lands (the rules
        // already take it). My bubble already holds the PNG, so it stops showing a send in
        // progress the moment the message is on the server (`onLanded`).
        if (s.source == .mine && ready == nil) || finish != nil { msg["uploading"] = true }

        try await convReady
        try Task.checkCancellation()
        // Deleting the sending bubble cancels it (owner 2026-11-22, `SendCancel`).
        try ChatService.stopIfCancelled(clientId)
        let batch = db.batch()
        batch.setData(ServerUnread.mark(msg, group: !cid.contains("_")), forDocument: msgRef)
        var convUpdate: [String: Any] = [
            "lastMessage": label(emoji: s.emoji), "lastSender": uid, "updatedAt": FieldValue.serverTimestamp(),
        ]
        if let members {
            ServerUnread.bump(&convUpdate, members: members, me: uid)
        } else {
            let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
            convUpdate["unreadCount.\(other)"] = FieldValue.increment(Int64(1))
        }
        batch.updateData(FirestorePayload.update(convUpdate, "sticker"), forDocument: convRef)
        try await ChatService.commitMediaMessage(batch, cid: cid, msgRef: msgRef, clientId: clientId,
                                                 whole: s.source != .mine && finish == nil)
        trace?.mark("commit")
        if let finish {
            // The files are already up: attach them now. This message's own chat files (named after
            // it) go with a cancel; a library or public file is shared and never does.
            let mid = msgRef.documentID
            let own = [ready?.imageUrl, ready?.wire?.videoUrl].compactMap { $0 }.filter { $0.contains(mid) }
            do {
                try await ChatService.takeDownIfCancelled(cid: cid, messageId: mid, clientId: clientId, landed: own)
                try await msgRef.updateData(finish)
                SendCancel.delivered(clientId)
                onLanded?()
            } catch {
                // Without its files the message would stay an empty sticker on every phone (as above).
                try? await msgRef.delete()
                throw error
            }
            return
        }
        guard s.source == .mine else { return }
        onLanded?()
        do {
            guard let url = try await uploaded, let fileMeta, let png else {
                throw ChatService.ForwardError.sourceUnavailable
            }
            trace?.mark("upload")
            // The plaintext PNG under its url, so the attached copy draws at once, alpha intact.
            if let ui = UIImage(data: png) { DiskImageCache.shared.store(ui, data: png, for: url, owned: true) }
            try await ChatService.takeDownIfCancelled(cid: cid, messageId: msgRef.documentID,
                                                      clientId: clientId, landed: [url])
            try await msgRef.updateData(["imageUrl": url, "enc": fileMeta.asDict, "uploading": false])
            SendCancel.delivered(clientId)
        } catch {
            // No file: the message would stay an empty sticker on every phone. It goes; my bubble
            // turns failed (the caller), and a resend from the keyboard starts over.
            try? await msgRef.delete()
            throw error
        }
    }

    /// The per-message fallback of a video sticker (R42): poster and MP4 sealed under ONE fresh key
    /// (each its own nonce, R36), uploaded as `chat/{cid}/{mid}.enc` and `chat/{cid}/{mid}.v.enc`, the
    /// key wrapped for this chat. A group that keeps its files in the clear stores both in the clear.
    private static func uploadVideoPerMessage(poster: Data, mp4: Data, sticker s: Sticker, cid: String, mid: String,
                                              members: [String]?, clientId: String) async throws
        -> (imageUrl: String, enc: EncMeta?, wire: StickerWire?, stickerId: String) {
        var plainGroup = false
        if members != nil, !GroupCrypto.sealNewMessages { plainGroup = await ChatService.groupIsPlain(cid) }
        var posterBody = poster, mp4Body = mp4
        var enc = EncMeta.plain
        var videoNonce: String?
        var metaEnc: String?
        if !plainGroup {
            let key = StickerSeal.newKey()
            guard let p = StickerSeal.seal(poster, key: key), let v = StickerSeal.seal(mp4, key: key),
                  let wrapped = try await Crypto.shared.wrapStickerKey(key, nonce: p.nonce, toCid: cid, members: members) else {
                throw ChatService.ForwardError.sourceUnavailable
            }
            posterBody = p.cipher; mp4Body = v.cipher
            enc = wrapped
            videoNonce = v.nonce
            metaEnc = StickerSeal.messageMeta(mini: s.mini, key: key)
        }
        let posterPath = "chat/\(cid)/\(mid).enc", mp4Path = "chat/\(cid)/\(mid).v.enc"
        let posterFinal = posterBody, mp4Final = mp4Body   // constants for the child tasks
        async let posterUp = ChatService.uploadEncrypted(posterFinal, to: posterPath, progressId: clientId)
        async let mp4Up = ChatService.uploadEncrypted(mp4Final, to: mp4Path)
        // ⛔ WITHOUT THE SDK's ":443" (owner 2026-12-03, every video sticker failed with a red (!)).
        // When the put's reply has no token the link comes from `downloadURL()`, which writes
        // "firebasestorage.googleapis.com:443/", and the rules' stkVideoOk takes the plain host only,
        // so the whole message was refused (permission denied). Same fix as the wallpaper and story links.
        let (posterUp2, mp4Up2) = try await (posterUp, mp4Up)
        let posterURL = plainStorageHost(posterUp2), mp4URL = plainStorageHost(mp4Up2)
        if let ui = UIImage(data: poster) { DiskImageCache.shared.store(ui, data: poster, for: posterURL, owned: true) }
        let wire = StickerWire(kind: StickerKind.video.rawValue, videoUrl: mp4URL, videoNonce: videoNonce,
                               durMs: s.durMs, metaEnc: metaEnc)
        return (posterURL, enc, wire, s.stickerId)
    }

    /// A Storage download link with the plain host the rules check (no ":443").
    static func plainStorageHost(_ s: String) -> String {
        s.replacingOccurrences(of: "https://firebasestorage.googleapis.com:443/", with: "https://firebasestorage.googleapis.com/")
    }

    /// The sealed file's upload, or nil with no network at all (a built-in sticker has no file).
    private static func uploadIfAny(_ cipher: Data?, to path: String, progressId: String) async throws -> String? {
        guard let cipher else { return nil }
        return try await ChatService.uploadEncrypted(cipher, to: path, progressId: progressId)
    }

    /// A 1:1 chat's conversation doc (`users`), which the message write needs. A group's
    /// doc exists from the moment the group is made, so there is nothing to write.
    private static func ensureOneToOne(_ convRef: DocumentReference, cid: String, uid: String,
                                       isGroup: Bool) async throws {
        guard !isGroup else { return }
        let other = cid.split(separator: "_").map(String.init).first { $0 != uid } ?? ""
        try await convRef.setData(["users": [uid, other]], merge: true)   // no `updatedAt` until the message lands (audit H4)
    }

    /// Forward (ChatService.forwardMessage). A built-in sticker is re-sent by name; one I made is
    /// decrypted from the source chat and sealed again for the target, like a forwarded photo.
    static func forward(_ m: Message, from sourceCid: String, to targetCid: String,
                        clientId: String?, forwarded: Bool) async throws {
        guard let s = m.sticker else { throw ChatService.ForwardError.sourceUnavailable }
        // 2026-12-01: a public sticker goes with its fields as they are; a sealed one with a wire
        // (library or video) keeps its files, only the key is wrapped again for the target (no upload).
        // If that cannot be done, a video sticker is opened here and uploaded again for the target.
        if s.isPublic, let u = m.imageUrl, !u.isEmpty {
            let size = CGSize(width: m.width ?? 512, height: m.height ?? 512)
            try await write(s, png: nil, size: size, cid: targetCid, reply: nil,
                            clientId: clientId ?? UUID().uuidString, group: nil, forwarded: forwarded,
                            file: .copy(imageUrl: u, wire: m.stickerWire))
            return
        }
        if s.source == .mine, let u = m.imageUrl, !u.isEmpty {
            let wire = m.stickerWire
            let size = CGSize(width: m.width ?? 512, height: m.height ?? 512)
            let fwdClientId = clientId ?? UUID().uuidString
            // Only the MP4 on the sticker host is shared between chats. The still always becomes the
            // target message's own chat file (the release gate at the top); a per-message MP4 belongs to
            // its own chat (its readers and its delete), so that one is opened and sent again.
            let shared = wire?.videoUrl == nil || StickerURLs.isLibraryStickerUrl(wire?.videoUrl)
            if shared, let enc = m.enc, !enc.isPlain {
                do {
                    try await write(s, png: nil, size: size, cid: targetCid, reply: nil, clientId: fwdClientId,
                                    group: nil, forwarded: forwarded,
                                    file: .rewrap(imageUrl: u, enc: enc, wire: wire, sourceCid: sourceCid,
                                                  sourceMid: m.id))
                    return
                } catch ChatService.ForwardError.sourceUnavailable {
                    // The key cannot go there as it is (a clear group, or not openable here): below.
                }
            }
            if wire?.isVideo == true {
                guard let poster = await minePNG(m, cid: sourceCid),
                      let file = await StickerMediaCache.shared.videoFile(for: m, cid: sourceCid),
                      let mp4 = try? Data(contentsOf: file) else { throw ChatService.ForwardError.sourceUnavailable }
                try await write(s, png: poster, size: size, cid: targetCid, reply: nil, clientId: fwdClientId,
                                group: nil, forwarded: forwarded, file: .videoUpload(poster: poster, mp4: mp4))
                return
            }
            // An image sticker: the old way below (open the PNG, seal it again).
        }
        var png: Data?
        if s.source == .mine {
            png = await minePNG(m, cid: sourceCid)
            guard png != nil else { throw ChatService.ForwardError.sourceUnavailable }
        }
        let size = CGSize(width: m.width ?? 512, height: m.height ?? 512)
        try await write(s, png: png, size: size, cid: targetCid, reply: nil,
                        clientId: clientId ?? UUID().uuidString, group: nil, forwarded: forwarded)
    }

    /// The plaintext PNG of a sticker somebody made: the pending bytes, the row's decrypted copy in
    /// `DiskImageCache`, or (last) the sealed file fetched and opened like a photo.
    static func minePNG(_ m: Message, cid: String) async -> Data? {
        if let local = m.localImageData { return local }
        guard let u = m.imageUrl, !u.isEmpty else { return nil }
        if let cached = await DiskImageCache.shared.rawData(for: u) { return cached }
        // L-21: an "r2:" sticker goes through a signed link first.
        guard let meta = m.enc,
              let cipher = try? await MediaSession.fieldData(u, via: (cid: cid, mid: m.id)) else { return nil }
        return await Crypto.shared.decryptBytes(cid, cipher: cipher, meta: meta)
    }

    // MARK: - Save to Favorites (owner 2026-10-17)

    /// The menu row's title for this message, or nil when it is not a sticker that can be saved
    /// yet (one of mine still sending has no server copy to keep, but its file is already mine).
    @MainActor static func favoriteTitle(_ m: Message) -> String? {
        guard let s = m.sticker, !m.deleted else { return nil }
        // 2026-12-01: Favorites is shown as "Saved" for stickers (sticker sets manager decision).
        return StickerStore.shared.isFavorite(s) ? "Remove from Saved" : "Save"
    }

    /// Saves or removes, and returns the confirmation to show. A built-in sticker is kept by name;
    /// one somebody else made is kept as its own PNG copy (`addMine`), so it lands in Favorites
    /// whatever happens to the message.
    @MainActor static func toggleFavorite(_ m: Message, cid: String) async -> String {
        guard let s = m.sticker else { return "Couldn't save this sticker. Your phone may be low on storage; free some space and try again." }
        let store = StickerStore.shared
        if store.isFavorite(s) {
            store.removeFavorites([s.id])
            return "Removed from Saved"
        }
        // 2026-12-01: Saved holds 200 new saves at most; a longer list from before is never trimmed.
        if store.savedFull { return "Saved is full. Remove some to save more." }
        switch s.source {
        case .bundled:
            store.addFavorite(s)
            // A public sticker (2026-12-01): the server counts the save for Popular. Best effort; the
            // sticker is already in Favorites either way.
            if s.isPublic {
                let sha = s.stickerId
                Task { _ = try? await StickerService.save(sha: sha) }
            }
            return "Saved"
        case .mine:
            // A VIDEO sticker (2026-12-01, SPEC R10): kept as a sticker of my own, never as its poster.
            if m.stickerWire?.isVideo == true { return await keepVideoCopy(m, sticker: s, cid: cid) }
            guard let png = await minePNG(m, cid: cid), UIImage(data: png) != nil else {
                return "Couldn't save this sticker. Your phone may be low on storage; free some space and try again."
            }
            do {
                // Under the message's own id, so this menu then reads "Remove" (owner 2026-10-19).
                _ = try store.addMine(png: png, emoji: s.emoji.isEmpty ? "🙂" : s.emoji, keepingId: s.stickerId)
                return "Saved"
            } catch {
                return "Couldn't save this sticker. Your phone may be low on storage; free some space and try again."
            }
        }
    }

    /// ⛔ 2026-12-01 STICKER SETS (SETS-SPEC 1.5): "Add to Set" on a sticker in a chat. A pack or public
    /// sticker is its own reference. Somebody's custom sticker is copied the way Save copies it, but
    /// NOT put in Saved: a PNG through `importMine`, a video one through the same copy as Save with
    /// `intoSaved` false. Already kept here: that copy. nil when it cannot be kept.
    @MainActor static func stickerForSet(_ m: Message, cid: String) async -> Sticker? {
        guard let s = m.sticker else { return nil }
        let store = StickerStore.shared
        switch s.source {
        case .bundled:
            return s
        case .mine:
            if let kept = store.favorites.first(where: { $0.source == .mine && $0.stickerId == s.stickerId }) { return kept }
            if m.stickerWire?.isVideo == true { return await keptVideoSticker(m, sticker: s, cid: cid, intoSaved: false) }
            if StickerStore.hasMineFile(s.stickerId) {
                return Sticker(source: .mine, packId: StickerPackIds.mine, stickerId: s.stickerId,
                               emoji: s.emoji, animated: false).with(kind: .image)
            }
            guard let png = await minePNG(m, cid: cid), UIImage(data: png) != nil else { return nil }
            return try? store.importMine(png: png, emoji: s.emoji.isEmpty ? "🙂" : s.emoji, keepingId: s.stickerId)
        }
    }

    /// "Add to my stickers" on a video sticker somebody sent (SPEC R10): its poster and MP4 are opened
    /// here and become a NEW sticker of mine (new id, new key, origin "saved", my own upload and quota).
    /// Nothing points at the sender's files or key. The same MP4 kept before is moved to the front
    /// instead of copied twice (compared only against my video stickers of the same byte size).
    @MainActor private static func keepVideoCopy(_ m: Message, sticker s: Sticker, cid: String) async -> String {
        let fail = "Couldn't save this sticker. Your phone may be low on storage; free some space and try again."
        guard let poster = await minePNG(m, cid: cid), UIImage(data: poster) != nil,
              let file = await StickerMediaCache.shared.videoFile(for: m, cid: cid),
              let mp4 = try? Data(contentsOf: file), mp4.count > 0, mp4.count <= VideoStickerSpec.maxBytes
        else { return "This sticker is not available." }
        let store = StickerStore.shared
        let same = store.favorites.first { f in
            guard f.source == .mine, f.isVideo, f.bytes == mp4.count,
                  let u = store.videoFileURL(for: f), let d = try? Data(contentsOf: u) else { return false }
            return d == mp4
        }
        if let same {
            store.addFavorite(same)
            return "Saved"
        }
        let thumb = scaledJPEG(poster, side: 160, quality: 0.8)
        var mini = scaledJPEG(poster, side: 24, quality: 0.6)?.base64EncodedString()
        if let b64 = mini, b64.count > VideoStickerSpec.maxMiniChars { mini = nil }
        do {
            _ = try store.addMade(kind: .video, main: mp4, poster: poster,
                                  thumb: thumb.flatMap { $0.count <= VideoStickerSpec.maxThumbBytes ? $0 : nil },
                                  mini: mini, durMs: m.stickerWire?.durMs ?? s.durMs,
                                  emojis: [s.emoji.isEmpty ? "🙂" : s.emoji], keywords: [], origin: .saved)
            return "Saved"
        } catch {
            return fail
        }
    }

    /// 2026-12-01 sticker sets: the same copy as `keepVideoCopy`, for a set only (`intoSaved`
    /// false), so it does not show in Saved. The same MP4 already kept in Saved is used as it is.
    @MainActor private static func keptVideoSticker(_ m: Message, sticker s: Sticker, cid: String,
                                                    intoSaved: Bool) async -> Sticker? {
        guard let poster = await minePNG(m, cid: cid), UIImage(data: poster) != nil,
              let file = await StickerMediaCache.shared.videoFile(for: m, cid: cid),
              let mp4 = try? Data(contentsOf: file), mp4.count > 0, mp4.count <= VideoStickerSpec.maxBytes
        else { return nil }
        let store = StickerStore.shared
        if let same = store.favorites.first(where: { f in
            guard f.source == .mine, f.isVideo, f.bytes == mp4.count,
                  let u = store.videoFileURL(for: f), let d = try? Data(contentsOf: u) else { return false }
            return d == mp4
        }) { return same }
        let thumb = scaledJPEG(poster, side: 160, quality: 0.8)
        var mini = scaledJPEG(poster, side: 24, quality: 0.6)?.base64EncodedString()
        if let b64 = mini, b64.count > VideoStickerSpec.maxMiniChars { mini = nil }
        return try? store.addMade(kind: .video, main: mp4, poster: poster,
                                  thumb: thumb.flatMap { $0.count <= VideoStickerSpec.maxThumbBytes ? $0 : nil },
                                  mini: mini, durMs: m.stickerWire?.durMs ?? s.durMs,
                                  emojis: [s.emoji.isEmpty ? "🙂" : s.emoji], keywords: [], origin: .saved,
                                  intoSaved: intoSaved)
    }

    /// A square picture scaled down to `side` px and saved as JPEG (thumb and mini of a kept sticker).
    private static func scaledJPEG(_ data: Data, side: CGFloat, quality: CGFloat) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg).jpegData(compressionQuality: quality)
    }

    // MARK: - Helpers

    /// The quote for a reply, read from the message itself (the local cache first, so it costs no
    /// round trip in the usual case). Nil when it cannot be read: the sticker then goes without it.
    @MainActor private static func replyRef(_ id: String?, cid: String) async -> ReplyRef? {
        guard let id, !id.isEmpty else { return nil }
        let ref = ChatService.db.collection("conversations").document(cid).collection("messages").document(id)
        var snap = try? await ref.getDocument(source: .cache)
        if snap?.exists != true { snap = try? await ref.getDocument() }
        guard let snap, snap.exists, let data = snap.data() else { return nil }
        let m = Message(id: snap.documentID, data: data, cid: cid, crypto: Crypto.shared)
        return ReplyRef.quoting(m, text: replyQuoteText(m))
    }

    /// Pixel size from the header only, no decode.
    private static func pixelSize(_ data: Data) -> CGSize? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, w > 0, h > 0
        else { return nil }
        return CGSize(width: w, height: h)
    }

    @MainActor private static func alert(_ text: String) {
        guard let top = WebLink.topViewController() else { return }
        let a = UIAlertController(title: nil, message: text, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "OK", style: .default))
        top.present(a, animated: true)
    }
}
