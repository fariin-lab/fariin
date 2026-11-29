import CryptoKit
import Foundation
import Intents
import Sodium
import UIKit
import UserNotifications

/// Runs on this phone for every message notification (the push carries `mutable-content`), even
/// when Fariin is closed. Two jobs:
/// 1. Tell the server "this phone has it", which turns the sender's single tick into two (owner,
///    2026-09-25, delivered ticks). 1:1 pushes only: they carry the signed token.
/// 2. ⛔ READABLE BANNERS — owner 2026-10-18: "look like the big messengers". The push carries the
///    message's CIPHERTEXT (`ct`, never plaintext; functions `pushPayload.js`). This extension opens
///    it with this account's key copy from the App Group (Shared/NotifShared.swift) and the sender's
///    cached public key, puts the real text in the body, and turns the banner into an Apple
///    Communication Notification (INSendMessageIntent): the sender's photo on the left with the
///    small app badge, the group's name and photo for a group. The reference apps do the same.
///
/// ⚠️ THE NOTIFICATION IS NEVER HELD HOSTAGE. Any miss (no key copy yet, sender key not cached,
/// phone not unlocked since boot, avatar download slow, intent refused) shows the banner as it
/// arrived from the server ("New message", "📷 Photo"). It is handed to iOS once both jobs end, or
/// when iOS says time is up, whichever comes first.
///
/// No Firebase here on purpose: the ack token is signed by the server (`deliveryToken`), and
/// everything else is read from the App Group the app keeps current (Kulan/Services/NotifShare.swift).
final class NotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var handler: ((UNNotificationContent) -> Void)?
    private var content: UNNotificationContent?
    /// Jobs still running (ack, enrich). The banner goes when this reaches zero.
    private var pending = 0

    private static let endpoint = URL(string: "https://me-central1-kulan-2ef85.cloudfunctions.net/ackDelivered")!
    private static let work = DispatchQueue(label: "fariin.nse.enrich", qos: .userInitiated)

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        let sharing = Self.screenShareLive()
        // F-8: this phone signed out. A push still sent to the old account shows no name, no words,
        // no thread, and no ack is sent for it.
        let signedOut = NotifShared.defaults?.bool(forKey: NotifShared.signedOutKey) == true
        lock.lock()
        handler = contentHandler
        content = signedOut ? Self.signedOutText(request.content)
            : sharing ? Self.hidingText(request.content) : request.content
        pending = 2
        lock.unlock()
        if signedOut { finish(); return }

        sendAck(request.content.userInfo)

        // While the screen is shared nothing personal is added: the banner stays hidden as above.
        if sharing { jobDone(); return }
        let original = request.content
        Self.work.async { [weak self] in
            Self.enrich(original) { updated in
                guard let self else { return }
                if let updated {
                    self.lock.lock()
                    if self.handler != nil { self.content = updated }
                    self.lock.unlock()
                }
                self.jobDone()
            }
        }
    }

    override func serviceExtensionTimeWillExpire() { finish() }

    private func sendAck(_ info: [AnyHashable: Any]) {
        guard let cid = info["cid"] as? String,
              let uid = info["ackUid"] as? String,
              let ack = info["ack"] as? String,
              let body = try? JSONSerialization.data(withJSONObject: ["cid": cid, "uid": uid, "ack": ack])
        else { jobDone(); return }

        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        req.timeoutInterval = 8
        URLSession.shared.dataTask(with: req) { [weak self] _, _, _ in self?.jobDone() }.resume()
    }

    private func jobDone() {
        lock.lock()
        pending -= 1
        let last = pending <= 0
        lock.unlock()
        if last { finish() }
    }

    /// Hands the notification to iOS exactly once.
    private func finish() {
        lock.lock()
        let h = handler, c = content
        handler = nil
        lock.unlock()
        if let h, let c { h(c) }
    }

    // MARK: Readable banners (owner 2026-10-18)

    /// Data keys the server sends (functions/pushPayload.js): `cid`, `aid` (sender uid), `sn` (sender
    /// name, only when the recipient's Message Preview is on), `g` ("1" for a group), `kind` (the
    /// message type) and `ct` (the ciphertext, when it fits in the push), or `tx` (the text itself, for
    /// a group that is no longer end-to-end encrypted, 2026-10-19). No `sn` = preview is off,
    /// and the banner is left exactly as the server sent it: no name, no text, no photo.
    private static func enrich(_ original: UNNotificationContent,
                               completion: @escaping (UNNotificationContent?) -> Void) {
        let info = original.userInfo
        // ⛔ A REPLY OR REACTION ON A PHOTO POST SHOWS THE POST (owner 2026-11-09, Activity): the
        // server sends the post's picture as `thumb` (and mutable-content) only then. These pushes
        // carry no sender keys (`aid` there is the answer's id), so nothing else here applies.
        if let kind = info["kind"] as? String, ["replyAnswer", "replyReact", "postReplies", "postQuote", "postMention"].contains(kind) {
            guard let raw = info["thumb"] as? String, let url = URL(string: raw), mediaHostAllowed(url),
                  let out = original.mutableCopy() as? UNMutableNotificationContent else { completion(nil); return }
            attachPreview(url, to: out) { completion($0) }
            return
        }
        guard let aid = info["aid"] as? String, !aid.isEmpty,
              let senderName = info["sn"] as? String, !senderName.isEmpty,
              let copy = original.mutableCopy() as? UNMutableNotificationContent
        else { completion(nil); return }
        let kind = (info["kind"] as? String) ?? "text"
        // ⛔ A STORY PUSH HAS NO CHAT (owner 2026-11-02: the banner showed the bare app icon where a
        // message shows the sender's face). It must never carry a `cid`: the app would route its tap
        // and its foreground banner to a chat. The conversation id here only groups the banner.
        let isStory = kind == "story"
        let pushedCid = (info["cid"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard let cid = pushedCid ?? (isStory ? "story-\(aid)" : nil) else { completion(nil); return }

        let isGroup = (info["g"] as? String) == "1"
        let defaults = NotifShared.defaults
        let me = defaults?.string(forKey: NotifShared.uidKey) ?? ""
        let chats = defaults?.dictionary(forKey: NotifShared.chatsKey) as? [String: [String: Any]] ?? [:]
        let chat: [String: Any] = chats[cid] ?? [:]
        // The sender's 1:1 chat with me, if there is one: a saved contact name and their photo.
        let direct: [String: Any] = me.isEmpty ? [:] : (chats["\(me)_\(aid)"] ?? chats["\(aid)_\(me)"] ?? [:])

        // A 1:1 push names its recipient (`ackUid`); one for another account is not opened.
        let forMe = !me.isEmpty && ((info["ackUid"] as? String).map { $0 == me } ?? true)

        // 1. The text.
        // A disappearing message never puts its words on the lock screen (bug hunt J-28): the banner
        // outlives the timer until the app is opened, so it keeps the server's plain line.
        let disappearing = info["expiresAt"] != nil
        var text: String?
        if forMe, !disappearing, let ct = info["ct"] as? String, !ct.isEmpty {
            text = Opener.open(ct, me: me, sender: aid)
        }
        // 2026-10-19 groups v2: a group that is no longer end-to-end encrypted sends its words as
        // they are (`tx`, only with Message Preview on), so there is nothing to open.
        var plainText = false
        if text == nil, isGroup, !disappearing, let tx = info["tx"] as? String, !tx.isEmpty { text = tx; plainText = true }
        // ⛔ CUSTOM EMOJI (owner 2026-11-29, Shared/NotifEmoji.swift): `cf` is the message's `fmt`,
        // sealed like `ct` (or as it is, for a group that no longer seals). It says which ⭐ are
        // custom emoji. A 1:1 only takes a sealed one, as the app does (Models.swift, fmt).
        var emoji: [NotifEmoji.Span] = []
        if let t = text, !t.hasPrefix("fariin-"), t.contains("\u{2B50}"), let cf = info["cf"] as? String, !cf.isEmpty {
            let clearFmt: String?
            if cf.hasPrefix("enc1:") || cf.hasPrefix("encg1:") { clearFmt = Opener.open(cf, me: me, sender: aid) }
            else { clearFmt = isGroup && plainText ? cf : nil }
            if let clearFmt { emoji = NotifEmoji.spans(fmt: clearFmt, text: t) }
        }
        // The chat list's copy for a row whose newest message is not on this phone yet. Every
        // readable message of the chat writes it, so an older one's emoji never sit on newer words.
        if let t = text, !isStory { NotifEmoji.rememberLast(cid: cid, text: t, spans: emoji) }
        // 1:1: the name this phone shows (a saved contact name wins). Group: the server's sender name,
        // unless I have them saved under another.
        let shownSender = (direct[NotifShared.Chat.name] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? senderName
        // A card message carries a marker, never words to show (owner 2026-11-13: a live location
        // read "fariin-live:47.93|-97.02|…" on the lock screen). The app's own names for them.
        if let t = text, t.hasPrefix("fariin-") { text = Self.cardWord(t) }
        else if let t = text, !emoji.isEmpty { text = NotifEmoji.replacing(t, spans: emoji) }
        if let text, !text.isEmpty {
            let line = prefix(for: kind) + text
            copy.body = isGroup ? "\(shownSender): \(line)" : line
        }
        let groupName = (chat[NotifShared.Chat.name] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? original.title
        copy.title = isGroup ? groupName : shownSender

        // 2. The photos, downloaded with a short limit or taken from the App Group cache.
        // `sp`: the chat's own photo of the sender, from the push (owner 2026-11-01: a grey face when
        // this phone's saved chat list had no photo yet). What the phone saved wins: it knows my
        // saved name and hidden photos; the push covers a chat it has not saved.
        let pushedPhoto = info["sp"] as? String
        let senderPhoto = isGroup
            ? ((chat[NotifShared.Chat.members] as? [String: String])?[aid] ?? direct[NotifShared.Chat.photo] as? String ?? pushedPhoto)
            : (chat[NotifShared.Chat.photo] as? String
               ?? (isStory ? direct[NotifShared.Chat.photo] as? String : nil) ?? pushedPhoto)
        let groupPhoto = isGroup ? chat[NotifShared.Chat.photo] as? String : nil
        let photos = Avatars.load([senderPhoto, groupPhoto], timeout: 4)

        // 3. The Communication Notification. If iOS refuses, the readable text above still shows.
        // ⛔ A GROUP'S BANNER IS THE GROUP (owner 2026-11-09, screenshot: the sender's face and name
        // on top, the group's name under them). In a group the GROUP is drawn as the one speaking: its
        // photo and its name on top, "adnan abdi: ..." as the words (the body above already says who).
        // iOS draws a group conversation with the sender's face, so a group is sent as a one-to-one
        // conversation whose other side is the group itself.
        let sender = isGroup
            ? INPerson(personHandle: INPersonHandle(value: cid, type: .unknown),
                       nameComponents: nil, displayName: groupName,
                       image: INImage(imageData: photos[1] ?? Avatars.placeholder(group: true)),
                       contactIdentifier: nil, customIdentifier: cid)
            : INPerson(personHandle: INPersonHandle(value: aid, type: .unknown),
                       nameComponents: nil, displayName: shownSender,
                       // No photo: a grey person circle, so the banner still has a face with
                       // the small app badge (owner 2026-10-31, as the reference app does).
                       image: INImage(imageData: photos[0] ?? Avatars.placeholder(group: false)),
                       contactIdentifier: nil, customIdentifier: aid)
        let mePerson = INPerson(personHandle: INPersonHandle(value: me.isEmpty ? "me" : me, type: .unknown),
                                nameComponents: nil, displayName: nil, image: nil,
                                contactIdentifier: nil, customIdentifier: me.isEmpty ? nil : me,
                                isMe: true, suggestionType: .none)
        // One recipient (me) in every case: the group itself is the sender above, so iOS draws its
        // photo and name rather than a member's.
        let recipients: [INPerson] = [mePerson]
        let intent = INSendMessageIntent(recipients: recipients,
                                         outgoingMessageType: .outgoingMessageText,
                                         content: copy.body,
                                         speakableGroupName: nil,
                                         conversationIdentifier: cid,
                                         serviceName: nil,
                                         sender: sender,
                                         attachments: nil)
        let shownEmoji = emoji   // fixed before the donate callback reads it
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        interaction.donate { _ in
            let updated = try? copy.updating(from: intent)
            let done = updated ?? copy
            // The story's own picture at the banner's right edge (owner 2026-11-02). The server sends
            // `pv` only with Message Preview on, and a failed download leaves the plain banner.
            // Never for a one-time or screenshot-protected story (bug hunt J-11): the banner would
            // show it with nothing used up. The server should leave `pv` out for those; this holds too.
            let guarded = ["oneTime", "captureProtected"].contains { k in
                (info[k] as? String) == "1" || (info[k] as? String) == "true" || (info[k] as? Bool) == true
            }
            // The first custom emoji's picture at the banner's right edge (owner 2026-11-29). The app
            // left a still of it in the App Group; none yet = the stand-in words only.
            if !isStory {
                guard !shownEmoji.isEmpty, let out = done.mutableCopy() as? UNMutableNotificationContent,
                      let attachment = emojiAttachment(shownEmoji) else { completion(done); return }
                out.attachments = [attachment]
                completion(out)
                return
            }
            guard !guarded, let raw = info["pv"] as? String, let url = URL(string: raw), mediaHostAllowed(url),
                  let out = done.mutableCopy() as? UNMutableNotificationContent else { completion(done); return }
            attachPreview(url, to: out) { completion($0) }
        }
    }

    /// F-9: the only place this extension downloads from is our own Firebase Storage bucket (as
    /// Android's photoHostAllowed). A member can set their photo to any https link; fetching it
    /// would give that server this phone's IP and the time of every message. r2: links never get here.
    private static let ownBuckets = ["kulan-2ef85.firebasestorage.app", "kulan-2ef85.appspot.com"]
    static func mediaHostAllowed(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.port == nil || url.port == 443,
              let host = url.host?.lowercased() else { return false }
        if ownBuckets.contains(host) { return true }
        let path = url.path
        if host == "firebasestorage.googleapis.com" { return ownBuckets.contains { path.hasPrefix("/v0/b/\($0)/") } }
        if host == "storage.googleapis.com" { return ownBuckets.contains { path.hasPrefix("/\($0)/") } }
        return false
    }

    static func cardWord(_ t: String) -> String {
        if t.hasPrefix("fariin-live:") { return "📍 Live location" }
        if t.hasPrefix("fariin-location:") { return "📍 Location" }
        if t.hasPrefix("fariin-contact:") { return "👤 Contact" }
        if t.hasPrefix("fariin-poll:") { return "📊 Poll" }
        if t.hasPrefix("fariin-pinned:") { return "📌 Pinned a message" }
        return "Message"
    }

    /// Downloads the story's picture with a short limit and hangs it on the banner as an attachment.
    /// iOS moves the file into its own store, so nothing is left behind here.
    private static func attachPreview(_ url: URL, to content: UNMutableNotificationContent,
                                      completion: @escaping (UNNotificationContent) -> Void) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        URLSession.shared.dataTask(with: request) { data, response, _ in
            guard let data, !data.isEmpty, data.count <= 10_000_000,
                  (response as? HTTPURLResponse)?.statusCode == 200 else { completion(content); return }
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathExtension("jpg")
            guard (try? data.write(to: file)) != nil,
                  let attachment = try? UNNotificationAttachment(identifier: "story", url: file, options: nil)
            else { completion(content); return }
            content.attachments = [attachment]
            completion(content)
        }.resume()
    }

    /// The still of the first custom emoji that has one (`NotifEmoji.stillFile`), as an attachment.
    /// iOS MOVES an attachment's file into its own store, so a copy in this extension's temporary
    /// folder goes, never the App Group's file. Only a small PNG is accepted.
    private static func emojiAttachment(_ emoji: [NotifEmoji.Span]) -> UNNotificationAttachment? {
        let fm = FileManager.default
        var keys: [String] = []
        for s in emoji where !keys.contains(s.key) { keys.append(s.key) }
        for key in keys.prefix(3) {
            guard let src = NotifEmoji.stillFile(key),
                  let size = (try? fm.attributesOfItem(atPath: src.path))?[.size] as? NSNumber,
                  size.intValue > 0, size.intValue <= 1_000_000 else { continue }
            let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("png")
            guard (try? fm.copyItem(at: src, to: tmp)) != nil else { continue }
            if let a = try? UNNotificationAttachment(identifier: "emoji", url: tmp, options: nil) { return a }
            try? fm.removeItem(at: tmp)
        }
        return nil
    }

    /// Captions travel in the message's text; the kind keeps its sign in front of them.
    private static func prefix(for kind: String) -> String {
        switch kind {
        case "image", "album": return "📷 "
        case "video": return "📹 "
        case "file": return "📎 "
        default: return ""
        }
    }

    /// Opens "enc1:" (1:1) and "encg1:" (group) the way Kulan/Services/Crypto.swift does, with the
    /// shared key copy and the sender's cached public keys (current first, then the earlier ring).
    /// nil on any miss, never a lock glyph or a placeholder: the caller then keeps the server's hint.
    private enum Opener {
        static func open(_ raw: String, me: String, sender: String) -> String? {
            let sodium = Sodium()
            guard let skB64 = NotifShared.readSecretKey(uid: me),
                  let skData = Data(base64Encoded: skB64),
                  skData.count == sodium.box.SecretKeyBytes else { return nil }
            let sk = Bytes(skData)
            let keys = senderKeys(sender)
            guard !keys.isEmpty else { return nil }

            func openBox(_ box: Bytes, _ nonce: Bytes) -> Bytes? {
                for k in keys {
                    if let o = sodium.box.open(authenticatedCipherText: box, senderPublicKey: k,
                                               recipientSecretKey: sk, nonce: nonce) { return o }
                }
                return nil
            }

            if raw.hasPrefix("enc1:") {
                let parts = raw.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 3,
                      let nonce = Data(base64Encoded: parts[1]),
                      let box = Data(base64Encoded: parts[2]),
                      let opened = openBox(Bytes(box), Bytes(nonce)) else { return nil }
                return String(bytes: opened, encoding: .utf8)
            }
            if raw.hasPrefix("encg1:") {
                guard let json = Data(base64Encoded: String(raw.dropFirst("encg1:".count))),
                      let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
                      let nB64 = obj["n"] as? String, let cB64 = obj["c"] as? String,
                      let wraps = obj["w"] as? [String: String], let mine = wraps[me],
                      let dataNonce = Data(base64Encoded: nB64), let ct = Data(base64Encoded: cB64)
                else { return nil }
                let wp = mine.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
                guard wp.count == 2,
                      let wrapped = Data(base64Encoded: wp[0]), let keyNonce = Data(base64Encoded: wp[1]),
                      let msgKey = openBox(Bytes(wrapped), Bytes(keyNonce)),
                      let opened = sodium.secretBox.open(authenticatedCipherText: Bytes(ct),
                                                         secretKey: msgKey, nonce: Bytes(dataNonce))
                else { return nil }
                return String(bytes: opened, encoding: .utf8)
            }
            return nil
        }

        private static func senderKeys(_ uid: String) -> [Bytes] {
            let d = NotifShared.defaults
            var out: [Bytes] = []
            if let cur = (d?.dictionary(forKey: NotifShared.pubKeysKey) as? [String: String])?[uid],
               let k = Data(base64Encoded: cur) { out.append(Bytes(k)) }
            for b in (d?.dictionary(forKey: NotifShared.pubRingKey) as? [String: [String]])?[uid] ?? [] {
                if let k = Data(base64Encoded: b), !out.contains(Bytes(k)) { out.append(Bytes(k)) }
            }
            return out
        }
    }

    /// Avatar files in the App Group container (`NotifShared.avatarFolder`), named by a hash of the
    /// URL. A changed photo has a new URL, so a cached file is never stale; the app deletes the
    /// folder on sign-out. Downloads run together and give up after `timeout`.
    private enum Avatars {
        static let maxBytes = 2_000_000

        /// The face for someone (or a group) with no photo: a soft grey circle with the person or
        /// people glyph, the way the app's own avatar draws it. PNG, drawn once per banner.
        static func placeholder(group: Bool) -> Data {
            let size = CGSize(width: 180, height: 180)
            let img = UIGraphicsImageRenderer(size: size).image { _ in
                UIColor(red: 0.86, green: 0.86, blue: 0.88, alpha: 1).setFill()
                UIBezierPath(ovalIn: CGRect(origin: .zero, size: size)).fill()
                let cfg = UIImage.SymbolConfiguration(pointSize: group ? 70 : 84, weight: .regular)
                if let glyph = UIImage(systemName: group ? "person.2.fill" : "person.fill", withConfiguration: cfg)?
                    .withTintColor(UIColor(red: 0.62, green: 0.62, blue: 0.65, alpha: 1), renderingMode: .alwaysOriginal) {
                    let g = glyph.size
                    glyph.draw(in: CGRect(x: (size.width - g.width) / 2, y: (size.height - g.height) / 2 + 6,
                                          width: g.width, height: g.height))
                }
            }
            return img.pngData() ?? Data()
        }

        /// Results land here from the download callbacks (a class, so a late callback after the
        /// wait gave up writes into it harmlessly instead of into a captured local).
        private final class Slots: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [Data?]
            init(_ n: Int) { items = [Data?](repeating: nil, count: n) }
            func set(_ i: Int, _ d: Data) { lock.lock(); items[i] = d; lock.unlock() }
            var all: [Data?] { lock.lock(); defer { lock.unlock() }; return items }
        }

        static func load(_ urls: [String?], timeout: TimeInterval) -> [Data?] {
            let slots = Slots(urls.count)
            let group = DispatchGroup()
            for (i, s) in urls.enumerated() {
                guard let s else { continue }
                let file = cacheFile(s)
                // First the copy the app left (the only way to a `fariin-photo://` face, which this
                // extension cannot open itself; see `NotifShared.saveAvatar`), then a plain download.
                if let file, let d = try? Data(contentsOf: file), !d.isEmpty { slots.set(i, d); continue }
                guard s.hasPrefix("https://"), let url = URL(string: s),
                      NotificationService.mediaHostAllowed(url) else { continue }
                group.enter()
                var req = URLRequest(url: url)
                req.timeoutInterval = timeout
                URLSession.shared.dataTask(with: req) { data, resp, _ in
                    defer { group.leave() }
                    guard let data, !data.isEmpty, data.count <= Avatars.maxBytes,
                          (resp as? HTTPURLResponse)?.statusCode == 200 else { return }
                    slots.set(i, data)
                    if let file {
                        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                                 withIntermediateDirectories: true)
                        try? data.write(to: file, options: .atomic)
                    }
                }.resume()
            }
            _ = group.wait(timeout: .now() + timeout + 0.5)
            return slots.all
        }

        private static func cacheFile(_ url: String) -> URL? { NotifShared.avatarFile(url) }
    }

    // MARK: Screen share privacy (1:1 audit #16, owner, 2026-10-08)
    //
    // While this phone shares its screen, a system banner with the message text would be in the
    // shared video. The broadcast extension stamps a keepalive in the App Group's `ss_video.bin`
    // every 0.5 s while it runs and zeroes it when it ends (Shared/ScreenShareIPC.swift, `Video`).
    // Fresh stamp = a share is live: show the banner without its text. The values below mirror
    // ScreenShareIPC (this target does not compile that file); keep them in step.
    // Needs the App Group on this extension (NotificationService.entitlements + the App ID). Without
    // it the container is nil and the banner is shown as it arrived, as before.
    private static let videoFileName = "ss_video.bin"
    private static let keepaliveOffset: off_t = 48             // ScreenShareIPC.Video.oKeepaliveNs
    private static let keepaliveTimeoutNs: UInt64 = 2_000_000_000 // ScreenShareIPC.keepaliveTimeoutNs

    private static func screenShareLive() -> Bool {
        guard let dir = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: NotifShared.appGroup) else {
            return false
        }
        let fd = open(dir.appendingPathComponent(videoFileName).path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var stamp: UInt64 = 0
        guard pread(fd, &stamp, MemoryLayout<UInt64>.size, keepaliveOffset) == MemoryLayout<UInt64>.size,
              stamp != 0 else { return false }
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)   // the same clock the extension stamps with
        // 1:1 audit check, 2026-10-08: a stamp from before a reboot (clock restarted below it) is stale.
        return now >= stamp && now - stamp <= keepaliveTimeoutNs
    }

    /// F-8: the banner for a push that reached this phone after its account signed out.
    private static func signedOutText(_ content: UNNotificationContent) -> UNNotificationContent {
        guard let copy = content.mutableCopy() as? UNMutableNotificationContent else { return content }
        copy.title = "Fariin"
        copy.subtitle = ""
        copy.body = "New message"
        copy.threadIdentifier = ""
        copy.categoryIdentifier = ""
        copy.attachments = []
        copy.userInfo = [:]
        return copy
    }

    private static func hidingText(_ content: UNNotificationContent) -> UNNotificationContent {
        guard let copy = content.mutableCopy() as? UNMutableNotificationContent else { return content }
        copy.title = "Kulan"   // 1:1 audit check, 2026-10-08: the sender's name is hidden too
        copy.subtitle = ""
        copy.body = "New message"
        return copy
    }
}
