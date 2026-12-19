import Foundation
import Observation
import CryptoKit   // drafts are sealed at rest — see the note on `Drafts`
import FirebaseFirestore
import UIKit   // the inline thumbnail is decoded here, next to the field that carries it
import ImageIO   // the inline thumbnail is downsampled, never decoded at the size its header claims

// Domain models. Field names match the existing Firestore schema EXACTLY so the
// native client reads the same data the RN app writes (see MIGRATION.md).

// Compile-time feature gates. Groups ship OFF for the App Store v1: the code stays
// in the project but every user-reachable door (create, join link, filter tab,
// contact-screen section, group header tap) is closed until this flips to true.
enum Flags {
    /// Channel Schedule Post (Hold Post > Schedule Post, Channel Settings > Scheduled Posts).
    /// HIDDEN, owner 2026-10-29: "remove or hide, I don't need it now". The code stays; true brings
    /// both doors back.
    static let schedulePosts = false
    /// "Repost to Story" on a channel post's Share sheet (owner 2026-11-15, his approved mockups):
    /// the post drawn as a card on a story, with a "View post" link back. False hides the circle,
    /// and the story viewer's in-app opening of post links with it. See `PostToStory`.
    static let postToStory = true
    /// Unfinished: the admin panel can only switch it OFF (RemoteFeatures, next open).
    /// ON for testing — owner 2026-10-18: "turn on all group doors, will turn off later". Off again
    /// from the panel (config/features groups=false, next open) or by flipping this back.
    static var groupsEnabled: Bool { RemoteFeatures.offOnly("groups", default: true) }
    /// "Create new groups" (owner 2026-10-18, admin panel): OFF hides every way to MAKE a group and
    /// the rules refuse one; groups that exist keep working. Live (`LiveFeatures`), on unless set.
    static var groupCreateEnabled: Bool { groupsEnabled && LiveFeatures.shared.bool("groupCreate") != false }
    /// Group Statistics page (owner 2026-10-26, admin panel Features switch). Live; on unless set.
    static var groupStatsEnabled: Bool { LiveFeatures.shared.bool("groupStats") != false }
    /// The "All Members" bubble cloud on a group's page (owner 2026-10-19): off, every group, or
    /// the groups the admin panel picks (config/features memberCloud). Live; off unless set.
    static func memberCloud(for cid: String) -> Bool { LiveFeatures.shared.memberCloud.isOn(for: cid) }
    /// Two-step verification's door in Settings. OFF (owner, 2026-09-25: "turn off 2FA as groups,
    /// we are not ready to finalize"). Only the door closes. An account that ALREADY turned it on
    /// still sees the row, so it can turn it off, and still gets the sign-in password prompt,
    /// because the database rules keep enforcing the claim for that account; hiding the prompt
    /// would lock it out of its own data.
    static var twoStepEnabled: Bool { RemoteFeatures.offOnly("twoStep", default: false) }
    /// Profile links (the capsules under the bio, and Edit Profile › Links). OFF (owner,
    /// 2026-09-27: "link feature hide, don't delete, hide by flag"). Only what people SEE goes:
    /// saved links stay on the profile and in `ProfileLinksView`, and come back when this flips.
    /// Finished: on or off from the admin panel (RemoteFeatures, next open).
    static var profileLinksEnabled: Bool { RemoteFeatures.value("profileLinks", default: false) }
    /// Two panes for Chats on a wide window (iPad, the unfolded iPhone Duo): the list on the left,
    /// the open chat on the right (`ChatsView.wide`). ON from 2026-11-16 (owner: "use iPad design"
    /// on a sideways iPhone, like the reference app): an iPad, and a Plus / Pro Max iPhone held
    /// sideways (the only iPhones iOS calls wide). Remote switch `splitView` (false = one column).
    static var splitViewEnabled: Bool { RemoteFeatures.value("splitView", default: true) }
    /// The Official Announcements admin screen in Settings. OFF (owner, 2026-09-25): the admin panel
    /// will live on a fariin.com subdomain instead of inside the app. Only the door closes; the
    /// channel everyone reads, the admin rules and the sending functions are untouched, so the web
    /// panel can use the same backend.
    static let inAppAnnouncementAdmin = false
    /// Puts the Verification console in Settings. OFF (owner, 2026-08-05): the whole system is built,
    /// wired and enforced — this only decides whether the door to it is on the wall. Turning it on is
    /// this one word; nothing else has to change, and badges granted while it was off keep showing.
    ///
    /// Hiding it here does NOT weaken anything. The Firestore rules gate every write on the `verify`
    /// capability independently, so the console being absent from the screen and the console being
    /// unusable by a stranger are two separate defences and only the second one ever mattered.
    static let verificationConsole = false
    /// Lets a person choose between the modern poster header and the classic circle in Settings.
    /// OFF (owner, 2026-08-02): everyone gets the modern header and nobody is offered the choice.
    /// The setting page and the classic header are both kept, wired and working — this only decides
    /// whether the door to them is on the wall. See ProfileLayoutStyle.resolved.
    static let profileLayoutChoice = false
    /// Shows the Avatar / Poster switch while you are framing a profile photo, so you can preview the
    /// same crop as both shapes. OFF (owner, 2026-08-02): "why user Chose Type of picture juts Hide
    /// this… only Show new design No tabs." Nothing about the crop changes — it was always ONE square
    /// and the circle is inscribed in it — so this only decides whether the preview is offered.
    static let profileCropShapePreview = false
}

struct UserProfile: Identifiable, Equatable {
    let id: String            // uid
    /// The admin panel opened group stories for this person in any group they run, whatever its size
    /// (owner 2026-10-23). Server-only field (`serverOnlyUserFields`).
    var groupStoryOpen = false
    var name: String
    var handle: String
    var about: String
    var photoUrl: String?
    /// The TALL header framing. A separate crop of the same picture, chosen separately, because a
    /// face centred for a full-width header is not centred for a 40pt circle. nil = never set one.
    var posterUrl: String?
    /// ⛔ THE PICTURE THAT CANNOT BE LATE. A base64 JPEG about 30px on its long edge — the same
    /// thing a story carries in `blurThumb`, for the same reason. It travels IN the user document,
    /// so it is already in hand the moment the profile opens and there is no state where we know
    /// somebody has a photograph and have nothing of it to draw. The header blurs it and the real
    /// picture fades in on top. Nil for accounts whose photo was set before this existed; those
    /// still fall back to the letter.
    var photoThumb: String?
    var publicKeyB64: String?
    /// The account's verification record, or nil for the overwhelming majority who have none. Granted
    /// only by us, never requested, never bought — see Verification.swift.
    var verification: Verification?
    var privacy: [String: String]   // per-field audience: "everyone" | "contacts" | "nobody"
    /// ⛔ THE GLOW COUNTS, AND THEY ARE THE SERVER'S — his Glow feature, 2026-09-02. Public numbers
    /// on a document any signed-in account may read, which is the half of his privacy ruling that
    /// is meant to travel: counts are public, the NAME LISTS are the owner's alone and the rules
    /// enforce that separately.
    ///
    /// ⚠️ Both names are in `serverOnlyUserFields()` in `firestore.rules`, so no phone can inflate
    /// its own — the same protection the verification badge has. They are written by `onGlowWrite`
    /// off the /glows collection. **Zero until that function is deployed**, which is why the profile
    /// card reads them straight and never counts rows itself: counting would need the very list the
    /// rules refuse to hand over for anybody but yourself.
    var glowerCount: Int = 0
    var glowingCount: Int = 0
    /// ⛔ WHEN THIS ACCOUNT WAS MADE — his concept, 2026-09-09: a "Joined May 2026" pill under the
    /// bio. Optional, and the pill is simply absent when it is nil, because it genuinely is unknown
    /// for anyone whose account document was written before the field existed. A profile page must
    /// not invent a date; a wrong joining date is worse than no line at all.
    var joinedAt: Date?
    /// ⛔ THE PROFILE'S LINKS — see `ProfileLink`. Up to two, in the order the owner put them.
    var links: [ProfileLink] = []
    /// Set when the owner asks for deletion. The account is HIDDEN from everyone else from that moment
    /// but nothing is destroyed until this date passes, so signing back in can restore it. nil = live.
    var deletionScheduledFor: Date?
    /// Banned from the admin panel. Only the server writes it (readable like the rest of the profile);
    /// the rules refuse a banned account's stories,
    /// and the app reads it only to say so before the picker opens (2026-10-13).
    var banned: Bool = false
    /// The phone's language, 2-letter ISO (owner 2026-10-26, Group Statistics' Languages chart).
    /// Written by my own phone at launch (`ProfileStore.syncMyLanguage`).
    var lang: String?
    /// Fariin Plus animatedAvatar: their video profile picture, { v, on }, written only by the server
    /// (see AvatarVideo.swift). Played only in big views and only while it is on; the photo stays the still.
    var avatarVideo: AvatarVideo?

    /// True while this account is inside its deletion grace period: hidden from search, contacts and
    /// stories, but not yet destroyed.
    var isAwaitingDeletion: Bool {
        guard let d = deletionScheduledFor else { return false }
        return d > Date()
    }

    init(id: String, data: [String: Any]) {
        self.id = id
        self.name = data["name"] as? String ?? ""
        self.handle = data["handle"] as? String ?? ""
        self.about = data["about"] as? String ?? ""
        if let ts = data["deletionScheduledFor"] as? Timestamp { self.deletionScheduledFor = ts.dateValue() }
        self.photoUrl = data["photoUrl"] as? String
        self.groupStoryOpen = data["groupStoryOpen"] as? Bool ?? false
        self.lang = data["lang"] as? String
        self.posterUrl = data["posterUrl"] as? String
        self.photoThumb = data["photoThumb"] as? String
        self.publicKeyB64 = data["publicKey"] as? String
        // Verification rides along with the profile rather than being fetched. See Verification.swift
        // for why that single decision is what makes the badge appear everywhere without a request.
        self.verification = Verification(data["verification"] as? [String: Any])
        self.privacy = (data["privacy"] as? [String: String]) ?? [:]
        // Absent on every account until the function has run for it once, and absent means zero —
        // which is the truth for somebody nobody has glowed.
        self.glowerCount = data["glowerCount"] as? Int ?? 0
        self.glowingCount = data["glowingCount"] as? Int ?? 0
        // `createdAt` is the account document's own creation stamp. Nil for accounts written before
        // anything recorded it — see `joinedAt`.
        self.joinedAt = (data["createdAt"] as? Timestamp)?.dateValue()
        self.links = ProfileLink.list(from: data["links"])
        self.banned = data["banned"] as? Bool ?? false
        self.avatarVideo = AvatarVideo(data["avatarVideo"])
    }
}

/// ⛔ A LINK SOMEBODY PUTS ON THEIR PROFILE — owner, 2026-09-11: an "Add link" card under the bio in
/// Edit Profile, opening a page like the username one, where each account may keep up to two. They
/// appear on the profile as small pills under the bio, on other people's and on your own.
///
/// ⚠️ A TITLE AND A URL, AND THE TITLE IS WHAT PEOPLE READ. The pill shows the title alone, so a
/// link with no title would be a blank pill — the editor requires both, and the parser below drops
/// anything missing either rather than drawing a hole.
///
/// ⚠️ NO `UUID` FOR THE IDENTITY. These round-trip through Firestore as plain maps, so a generated
/// id would be a different value every time the document is read and every list animation would
/// treat an unchanged link as a new one. The pair itself is the identity.
struct ProfileLink: Identifiable, Equatable, Hashable {
    var title: String
    var url: String

    var id: String { "\(url)\u{1}\(title)" }

    /// How many an account may keep. His number.
    static let maxPerUser = 2
    static let maxTitleChars = 30
    static let maxUrlChars = 250

    /// What the pill and the list row show under the title: the address without its scheme or its
    /// "www.", because "https://" is four fifths of a short link and says nothing.
    var displayUrl: String {
        var s = url
        for prefix in ["https://", "http://"] where s.hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count))
        }
        if s.hasPrefix("www.") { s = String(s.dropFirst(4)) }
        if s.hasSuffix("/") { s = String(s.dropLast()) }
        return s
    }

    /// ⚠️ THE SCHEME IS ADDED BACK FOR OPENING, because somebody typing a link types
    /// "example.com/name" and `URL(string:)` will happily build a relative URL out of that which
    /// opens nothing. `https` rather than `http`: this is 2026, and the worst case is one redirect.
    var openURL: URL? {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let absolute = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let u = URL(string: absolute), let host = u.host, host.contains(".") else { return nil }
        // ⛔ ONLY THE WEB. A profile field that could carry any scheme is a profile field that can
        // carry `javascript:` or a deep link into another app's private surface, and this value
        // comes from a stranger. Two schemes, both harmless, both what anybody actually means.
        guard let scheme = u.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        return u
    }

    /// What goes into the user document: plain maps, in order, capped.
    static func encode(_ links: [ProfileLink]) -> [[String: String]] {
        links.prefix(maxPerUser).map { ["title": $0.title, "url": $0.url] }
    }

    static func list(from raw: Any?) -> [ProfileLink] {
        guard let items = raw as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            let title = (item["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let url = (item["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !url.isEmpty else { return nil }
            return ProfileLink(title: String(title.prefix(maxTitleChars)),
                               url: String(url.prefix(maxUrlChars)))
        }
        // Trimmed on the way IN as well as on the way out: an older build, or a hand-edited
        // document, can hold more than the ceiling and the profile must not grow a third pill.
        .prefix(maxPerUser)
        .map { $0 }
    }
}

/// One side of a collab post (owner 2026-12-19). `state` is only set on the original's `collab`.
struct CollabLink: Equatable, Codable {
    var cid: String
    var mid: String?
    var title: String
    var photo: String
    var username: String
    var state: String
    var invite: String?
    /// When the invite was sent (ms), on a pending mark. An invite lapses after 7 days.
    var at: Double?
    init?(_ raw: Any?) {
        guard let d = raw as? [String: Any], let cid = d["cid"] as? String, !cid.isEmpty else { return nil }
        self.cid = cid
        mid = (d["mid"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        title = (d["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Channel"
        photo = d["photo"] as? String ?? ""
        username = d["username"] as? String ?? ""
        state = d["state"] as? String ?? ""
        invite = d["invite"] as? String
        at = (d["at"] as? NSNumber)?.doubleValue
    }
    var accepted: Bool { state == "accepted" }
    /// Waiting for the other channel, and not yet lapsed (the server's INVITE_TTL_MS, 7 days).
    var pending: Bool {
        guard state == "pending" else { return false }
        guard let at, at > 0 else { return true }
        return Date().timeIntervalSince1970 * 1000 - at <= 7 * 24 * 3600 * 1000
    }
}

struct ReplyRef: Equatable, Codable {
    var id: String
    var authorId: String
    var text: String          // decrypted snippet
    var isStatus: Bool = false       // true = this quote points at a story/status, not a chat message
    var storyThumbUrl: String? = nil // plain (non-E2EE) story image URL, baked so it shows in-window
    /// Sent from the story's REACT BAR (owner 2026-10-13): drawn on the card's corner, not as a
    /// message under it. Optional so cached messages from older builds still decode.
    var isReaction: Bool? = nil
    /// The first message of the reply chain this quote belongs to (group replies, owner 2026-12-01):
    /// set only when the quoted message was itself a reply, so a reply to a reply is counted once,
    /// under the message that started it. Plain id, never sealed. Optional so older caches decode.
    var rootId: String? = nil

    /// The quote for a reply to `m`, with the chain's first message carried along when `m` was
    /// itself a reply (never for a story reply).
    static func quoting(_ m: Message, text: String) -> ReplyRef {
        var r = ReplyRef(id: m.id, authorId: m.authorId, text: text)
        if let q = m.replyTo, !q.isStatus, !q.id.isEmpty {
            let root = q.rootId ?? q.id
            if root != m.id { r.rootId = root }
        }
        return r
    }

    /// Adds `rootId` to the map a send writes as `replyTo`, when there is one.
    func addRoot(to e: inout [String: Any]) {
        if let rootId, !rootId.isEmpty, !isStatus { e["rootId"] = rootId }
    }
}

/// Where a forwarded message first came from, when that was a group or a channel (owner
/// 2026-11-10): the bubble says "Forwarded from <title>" and a tap opens the source at the post.
/// A forward from a person carries none and stays a plain "Forwarded".
///
/// Travels as the message's `fwd` field: {cid, mid, t, p, pub, ch}. In a 1:1 and in an end-to-end
/// group it is the JSON of that map, sealed exactly like the text; in a plain group or channel it
/// is the map itself.
struct ForwardSource: Equatable, Hashable, Codable, Sendable {
    var cid: String
    var mid: String
    var title: String
    var photo: String?
    var isPublic: Bool
    var isChannel: Bool

    init?(cid: String, mid: String, title: String, photo: String?, isPublic: Bool, isChannel: Bool) {
        let bad: (String) -> Bool = { $0.isEmpty || $0.contains("/") || $0.count > 128 }
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bad(cid), !bad(mid), !t.isEmpty else { return nil }
        self.cid = cid
        self.mid = mid
        self.title = String(t.prefix(128))
        self.photo = (photo?.isEmpty ?? true) ? nil : photo
        self.isPublic = isPublic
        self.isChannel = isChannel
    }

    init?(map d: [String: Any]) {
        self.init(cid: d["cid"] as? String ?? "", mid: d["mid"] as? String ?? "",
                  title: d["t"] as? String ?? "", photo: d["p"] as? String,
                  isPublic: d["pub"] as? Bool ?? false, isChannel: d["ch"] as? Bool ?? false)
    }

    init?(json: String) {
        guard let data = json.data(using: .utf8),
              let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        self.init(map: d)
    }

    var map: [String: Any] {
        var d: [String: Any] = ["cid": cid, "mid": mid, "t": title, "pub": isPublic, "ch": isChannel]
        if let photo { d["p"] = photo }
        return d
    }

    var json: String? {
        guard let data = try? JSONSerialization.data(withJSONObject: map, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The source a copy of `m` carries when it is forwarded out of `conv`. A message that already
    /// came forwarded keeps the source it came with (nil when that was a person), so the line always
    /// names where the words first appeared. nil for a 1:1 source.
    static func of(_ m: Message, in conv: Conversation?, me: String) -> ForwardSource? {
        if m.forwarded { return m.forwardSource }
        guard let conv, conv.isGroup else { return nil }
        return ForwardSource(cid: conv.id, mid: m.id, title: conv.displayName(me),
                             photo: conv.displayPhoto(me), isPublic: conv.isPublic,
                             isChannel: conv.isChannel)
    }
}

/// A channel post's server-counted numbers, cached with the message (see `Message.countsStore`).
struct PostCounts: Codable, Equatable {
    var views = 0
    var quoteCount = 0
    var quoteFaces: [String] = []
    var reactionCounts: [String: Int] = [:]
    /// Replies under the post and whether the post has them off (owner 2026-11-06). Optional, so a
    /// cache written before them still decodes.
    var replyCount: Int? = nil
    var repliesOff: Bool? = nil
    /// Photos of the last three people who replied, newest first ("" = no photo); the Reply bar
    /// shows them in place of its icon (owner 2026-11-07). Optional for older caches.
    var replyFaces: [String]? = nil
    /// Replies to this group message, the whole reply chain counted once at its first message
    /// (server `threadReplies`, owner 2026-12-01). Not the channel's `replyCount`. Optional for
    /// older caches.
    var threadReplies: Int? = nil
}

extension Message {
    /// ⛔ A STORY REACTION (an emoji sent from a story's react bar) is a mark on the story, not a
    /// message to answer: owner 2026-10-13, "when somebody reacts to my story I can reply to it or
    /// react to that emoji; stop that — only for the react bar, not for typed replies". Nobody can
    /// reply to it or react to it, by swipe, double tap or menu, and reactions already on one are hidden.
    var isStoryReaction: Bool { replyTo?.isStatus == true && replyTo?.isReaction == true }
}

/// A media length (seconds) that is safe to show. `duration` arrives from other phones and any of
/// them can write Infinity, NaN, a negative or 1e300, and `Int(d)` traps on anything that does not
/// fit, which would stop the app for everyone who opens that chat (audit C2). Every duration is
/// cleaned once where a message is read, and again wherever one turns into a whole number, because
/// a chat cached on disk by an older build can still carry the raw value.
enum MediaDuration {
    /// 99:59:59. Nothing real is longer, and `Int` holds it on every device.
    static let maxSeconds: Double = 359_999

    /// nil for a value that is not a real length; otherwise clamped to `maxSeconds`.
    static func clean(_ raw: Double?) -> Double? {
        guard let d = raw, d.isFinite, d >= 0 else { return nil }
        return min(d, maxSeconds)
    }

    /// Whole seconds, 0 for anything that is not a real length. Never traps.
    static func whole(_ raw: Double?, rounded: Bool = false) -> Int {
        guard let d = clean(raw) else { return 0 }
        return Int(rounded ? d.rounded() : d)
    }
}

// Local delivery state for a message I'm sending. nil = a confirmed server message
// (its receipt is derived from the other person's lastRead instead).
enum MessageSendState: Equatable { case sending, failed }

/// Decoded inline thumbnails, held OUTSIDE the model.
///
/// `Message` is a struct that is copied constantly and re-parsed on every snapshot, and the bubble
/// asks for its preview on every body evaluation. Decoding a base64 JPEG each of those times is
/// pointless work on the main thread, and a stored `UIImage` would make every copy of the struct
/// heavier. Keyed by `rowId` because that is the id a bubble keeps across the optimistic-to-real
/// handover. NSCache, so memory pressure empties it and the next draw simply decodes again.
enum InlineThumbCache {
    private static let cache = NSCache<NSString, UIImage>()

    static func image(id: String, base64: String?) -> UIImage? {
        guard let base64, !base64.isEmpty else { return nil }
        // The thumbnail is part of the key: a media edit gives the same row a new picture.
        let key = "\(id)|\(base64.hashValue)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let data = Data(base64Encoded: base64), let raw = boundedDecode(data) else { return nil }
        // ⛔ FORCE THE BITMAP DECODE. `UIImage(data:)` is lazy: it parses the header and defers the
        // actual pixels until something draws it — which is the main thread, mid-scroll, in the
        // frame the row appears. `DiskImageCache.image(for:)` has done this for its own path for
        // months and its comment says exactly why; this path was the one that never learned.
        //
        // Measured from his own log, 2026-08-30: media rows averaged 2.0ms and peaked at 8.3ms,
        // which is a whole frame at 120Hz. Text averaged 0.5ms. The picture rows were the only
        // thing in the chat that could drop a frame on its own.
        let img = raw.preparingForDisplay() ?? raw
        cache.setObject(img, forKey: key)
        return img
    }

    /// The thumb is written by the sender, so its header can claim any size: a tiny PNG that says
    /// 15000x15000 would decode to ~900 MB. Refuse silly sizes, then let ImageIO decode straight to
    /// a small box. A real inline thumb is a few dozen pixels, so nothing honest is lost.
    private static let maxThumbPixels = 320
    private static func boundedDecode(_ data: Data) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
            let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
            guard w > 0, h > 0, w <= 4096, h <= 4096 else { return nil }
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxThumbPixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// ⛔ WARM IT OFF THE MAIN THREAD, BEFORE THE ROW IS ASKED FOR. Both this cache and
    /// `BlurHash.decode`'s are filled on demand, inside the cell, while the finger is moving — so
    /// the FIRST appearance of every picture pays for its own placeholder in the frame it lands.
    /// The cache made the second appearance free and left the first one exactly as expensive.
    ///
    /// `NSCache` is thread-safe and `UIImage` decoding off the main thread is the ordinary way to do
    /// this, so warming is just calling the same function early, somewhere that is not a frame.
    static func warm(id: String, base64: String?) {
        guard let base64, !base64.isEmpty else { return }
        _ = image(id: id, base64: base64)
    }
}

/// See `Message.storyMention`.
struct StoryMentionRef: Equatable, Codable, Hashable {
    let id: String
    let thumbUrl: String
}

struct Message: Identifiable, Equatable, Codable {
    let id: String
    var authorId: String
    var text: String          // DECRYPTED for display
    var type: String?         // "image" photos, "audio" voice notes, "file" documents, "video" videos
    var imageUrl: String?
    var audioUrl: String?
    var videoUrl: String?     // encrypted mp4 (deleted from storage after delivery — mailman model)
    var thumbUrl: String?     // encrypted video thumbnail (kept, so old bubbles still render)
    var thumbEnc: EncMeta?
    var fileUrl: String?      // encrypted document (type == "file")
    var fileName: String?     // original document name
    var fileSize: Int?        // bytes (for the "1.2 MB" label)
    var duration: Double?     // voice note length (seconds)
    var waveform: [Int] = []  // tiny amplitude bars (0…100) for the voice-note UI
    var enc: EncMeta?
    var clientId: String?
    var replyTo: ReplyRef?
    /// ⛔ A STORY MENTION — owner 2026-10-16: posting a story whose caption @mentions somebody puts
    /// this message in the 1:1 chat with them, drawn as a centred card (`MessageRowModelBuilder`).
    /// The poster is `authorId`; the person mentioned is the chat's other member. Plain story id and
    /// thumbnail url, like a story reply's (`ReplyRef.storyThumbUrl`), which are not secrets.
    var storyMention: StoryMentionRef?
    /// ⛔ A CHAT STICKER — owner 2026-10-17. `type == "sticker"`. A built-in one names its pack and
    /// file and every phone draws its own copy; one I made (`stickerPack == "mine"`) is a transparent
    /// PNG in `imageUrl` + `enc`, sealed like a photo. Plain fields: which art, not what was said.
    var stickerPack: String? = nil
    var stickerId: String? = nil
    var stickerEmoji: String? = nil
    var stickerAnimated: Bool? = nil   // optional so an older chat cache (without it) still decodes
    /// 2026-12-01 video stickers + the sticker library (SPEC 1.4): `stickerKind`, `stkVideoUrl`,
    /// `stkVideoEnc`, `stkDurMs`, `stkMini`, `stkMetaEnc`. nil on every older sticker message.
    var stickerWire: StickerWire? = nil
    var reactions: [String: String]   // uid -> decrypted emoji
    var mentions: [String] = []       // uids @-mentioned in this message (groups)
    var viewOnce: Bool = false        // view-once photo (standard): recipient can open it exactly once
    /// A view-once photo or voice note the recipient has opened. Written by the server's
    /// consumeOnceImage / consumeOnceVoice with the burn (1:1 only); it is how the SENDER's bubble
    /// learns to say "Opened". Not cached (like `held`): the live snapshot brings it back.
    var consumed: Bool = false
    /// Sent while the recipient had the author blocked (written by the server's onNewMessage). It was
    /// never delivered, so it keeps ONE tick for good, even after an unblock moves the watermarks.
    var held: Bool = false
    var album: [AlbumItem] = []       // 2+ photos sent together = ONE album message (grid + one caption)
    /// PER-TILE ASPECTS, WRITTEN BEFORE THE TILES EXIST.
    ///
    /// An album message is written the instant Send is tapped, like every other media type, but its
    /// grid is SOLVED from each tile's aspect ratio — so a placeholder without them would lay out
    /// differently from the album that replaces it and the whole bubble would jump. These are read
    /// off the source images before anything is uploaded and cost no bytes worth counting.
    ///
    /// ⚠️ Deliberately NOT fake `album` entries. `AlbumItem` requires a url and real encryption
    /// metadata, and inventing those to hold a shape would put meaningless crypto fields in the
    /// database and make `isAlbum` true for a message with nothing behind it.
    var albumSizes: [[Double]] = []
    /// ⛔ A PLAYLIST — owner 2026-11-21: several songs picked together go out as ONE file message.
    /// On the wire they ride the `album` array as `kind: "audio"` items that carry `fileUrl`, never
    /// `imageUrl`, so every reader of photo albums (this app's older builds included) drops them, and
    /// the message stays an ordinary `type: "file"` whose own file is the first song. Kept apart
    /// from `album` in memory for the same reason: everything that walks `album` means pictures.
    /// nil (not empty) when there is no playlist, so a chat cached before this field decodes as is.
    var tracks: [Track]? = nil
    /// A playlist's name, sent on the first song's album item as `listName` (owner 2026-11-21, the
    /// send sheet). Present (even "") = `text` is the CAPTION, as on a photo. nil = a playlist sent
    /// before the caption existed, whose `text` IS its name.
    var listName: String? = nil
    /// A single song renamed in the Edit sheet (owner 2026-11-21): on the wire a one-item `album`
    /// of `kind: "audio"` carrying the sealed `title` / `artist`. nil = its own tags.
    var songTitle: String? = nil
    var songArtist: String? = nil
    var localAlbum: [Data] = []       // optimistic album previews shown before upload
    var localAlbumIsVideo: [Bool] = [] // per optimistic item: is it a video? (→ play badge before upload)
    var createdAt: Date
    var sendState: MessageSendState? = nil  // set only on local optimistic messages
    var localImageData: Data? = nil         // optimistic local photo shown before upload
    var localAudioData: Data? = nil         // optimistic local voice note shown before upload
    var localFile: Bool = false             // optimistic file bubble shown before upload (no fileUrl yet)
    var width: Double? = nil                // image pixel size -> natural aspect ratio bubble
    var blurhash: String? = nil             // sealed BlurHash of the photo → instant blurred placeholder
    /// THE PICTURE THAT NEEDS NO DOWNLOAD. A ~40px JPEG of the photo (or of a video's poster frame),
    /// base64'd and sealed like the caption, riding INSIDE the message document. Under a kilobyte on
    /// the wire, and it is on screen the instant the bubble is, with no URL, no fetch and no policy
    /// to satisfy — owner, 2026-08-25: "when someone sends something I see nothing until it
    /// downloads, only loading". See `ChatService.inlineThumb`.
    var thumb: String? = nil
    var localMediaURL: String? = nil        // pending video/file payload persisted to tmp → retry can re-send the REAL bytes
    var height: Double? = nil
    var callerUid: String? = nil            // call record: who placed the call (viewer derives direction)
    var callOutcome: String? = nil          // answered | missed | ringing/ongoing (live row) | declined (legacy, renders missed)
    var callVideo: Bool = false             // placed as a video call (older records default to voice)
    /// A notice that exists only on this phone (`init(localNotice:)`): the pill's leading symbol.
    var localNoticeSymbol: String? = nil
    var callDuration: Int? = nil            // seconds (0 if not answered)
    /// A group chat's call record (server, at close; group call audit 2026-10-23): who was in it, and
    /// who it rang. Each viewer's own outcome comes from these (`GroupCallOutcome`). nil elsewhere.
    var callJoinedUids: [String]? = nil
    var callRungUids: [String]? = nil
    /// A disappearing-timer system notice carries the value it set (0 = turned off), so each phone
    /// can word the line for its own reader ("You set…" / "<name> set…") instead of showing the
    /// writer's baked-in sentence. nil on every other message, including older notices.
    var disappearSeconds: Int? = nil
    /// A "<name> asked to turn off Restricted chat" notice (2026-10-03). Tapping it lets the person
    /// it was asked of accept or decline, while the request on the chat is still pending.
    var isRestrictRequest = false
    /// A channel post's number in its channel (server `postSeq`, 1, 2, 3...: onNewMessage counts every
    /// post since 2026-10-28). Its share link uses it (`ChannelPostLink`). Nil on older posts.
    var postSeq: Int? = nil
    /// Collab posts (owner 2026-12-19): on the ORIGINAL post, the channel invited to share it
    /// (state pending / accepted); on the other channel's COPY, `collabOf` names the original's
    /// channel. Both written by the server only (functions-groups collabInvite / collabRespond).
    var collab: CollabLink? = nil
    var collabOf: CollabLink? = nil
    /// ⛔ A CHANNEL POST'S NUMBERS TRAVEL WITH THE CACHED MESSAGE (owner 2026-11-06: after a restart a
    /// channel opened with no reactions and views of 1, and they popped in once the server answered).
    /// Kept in ONE optional, so every cache written before this still decodes (synthesized Codable
    /// reads an optional with decodeIfPresent) and a message with no numbers stores nothing.
    private var countsStore: PostCounts?
    private var counts: PostCounts {
        get { countsStore ?? PostCounts() }
        set { countsStore = newValue == PostCounts() ? nil : newValue }
    }
    /// A channel post's views (2026-10-28), counted by the server (functions-groups channelViews).
    var views: Int { get { counts.views } set { counts.views = newValue } }
    /// How many times a channel post was quoted and sent (owner 2026-11-06), counted by the server
    /// (noteQuoteSent), and up to three photos of public channels that quoted it ("" = no photo).
    var quoteCount: Int { get { counts.quoteCount } set { counts.quoteCount = newValue } }
    var quoteFaces: [String] { get { counts.quoteFaces } set { counts.quoteFaces = newValue } }
    /// A channel post's reactions as counts only (2026-10-29): who picked what is never on the post.
    var reactionCounts: [String: Int] { get { counts.reactionCounts } set { counts.reactionCounts = newValue } }
    /// Replies under a channel post (server `addReply`), and the post's own "replies off".
    var replyCount: Int { get { counts.replyCount ?? 0 } set { counts.replyCount = newValue > 0 ? newValue : nil } }
    var repliesOff: Bool { get { counts.repliesOff ?? false } set { counts.repliesOff = newValue ? true : nil } }
    /// Replies off for this post as it stands: the post's own switch when it has one, else the
    /// channel's default (owner 2026-11-07; the server's replyCtx decides the same way).
    func repliesOff(channelDefault: Bool) -> Bool { counts.repliesOff ?? channelDefault }
    /// The post's own switch as the server just set it (true or false, never "unset").
    mutating func setPostRepliesSwitch(_ off: Bool) { counts.repliesOff = off }
    var replyFaces: [String] { get { counts.replyFaces ?? [] } set { counts.replyFaces = newValue.isEmpty ? nil : newValue } }
    /// Replies to a group message as the server counts them (0 = none counted, or an older server).
    var threadReplies: Int { get { counts.threadReplies ?? 0 } set { counts.threadReplies = newValue > 0 ? newValue : nil } }
    var edited: Bool = false               // text was edited after sending
    /// Deleted for everyone. The document SURVIVES as a tombstone so both sides see that something
    /// was here and removed, the way the standard messengers do it, instead of a message silently
    /// vanishing and leaving the other person wondering what they missed. The content is stripped
    /// server-side and the media is deleted from Storage, so what remains is a few bytes of marker.
    var deleted: Bool = false
    /// ⛔ SENT BEFORE I WAS IN THE GROUP (owner 2026-10-20: a row of locks after joining an old
    /// end-to-end group). It was sealed only for the members of that moment, so it can never be read
    /// here; the chat leaves it out, as the big apps do with history from before you joined.
    var notForMe: Bool = false
    /// ⛔ A SEAL THE KEYS ON THIS PHONE CANNOT OPEN (owner 2026-11-10): the text, or for media with no
    /// caption the file key, came back as the lock outcome with every key present. nil = readable
    /// (Optional so chat caches written before this still decode). Whether it is hidden as "from
    /// before this device" is decided by date when the list is drawn: `predatesThisDevice`.
    var sealUnreadable: Bool? = nil
    /// Sealed for another phone's keys, before this phone's own keys existed: never readable here,
    /// so the chat leaves it out behind one notice (ThreadRepository.refreshItems) instead of a lock.
    var predatesThisDevice: Bool {
        sealUnreadable == true && sendState == nil && Crypto.shared.predatesThisDevice(createdAt)
    }
    /// L-3: a copy this phone cannot open (a lock). Not a deleted one. Decided by `sealUnreadable`
    /// alone (L-36): a message whose words are "🔒" is a normal message.
    var lockedHere: Bool { !deleted && sealUnreadable == true }
    /// L-3: a copy this phone cannot read: a lock, or keys not here yet ("…"). Never a deleted one.
    var mayNotReplaceStored: Bool { lockedHere || (!deleted && text == "…") }

    /// L-3, L-4: what stands for this message once the server sends `new` for it while `old` is held
    /// (in the chat, or in the local database).
    /// - The new copy reads here, is a delete, or the old one did not read either: the new copy, with
    ///   the old copy's open file keys carried onto its files, so a restored backup row keeps opening
    ///   while edits, reactions, timers and album deletes show.
    /// - The new copy cannot be read here and the old one could (a restored row): the old words and
    ///   files stay, with the new copy's state (reactions, timer, view-once, poll, album deletes).
    ///   An edit made after the old copy (new `edited`, old not) is not drawn with the stale words:
    ///   the new copy shows, a lock marked edited.
    static func merged(old: Message?, new: Message) -> Message {
        guard let old else { return new }
        // An edit wins over a readable row only as a real lock: "…" (keys not loaded yet) never
        // overwrites words this phone can read.
        if new.deleted || old.mayNotReplaceStored || !new.mayNotReplaceStored
            || (new.edited && !old.edited && new.lockedHere) {
            var out = new
            out.carryFileKeys(from: old)
            return out
        }
        var out = old
        out.reactions = new.reactions
        out.expiresAt = new.expiresAt
        out.consumed = new.consumed
        out.pollClosed = new.pollClosed
        out.edited = old.edited || new.edited
        out.threadReplies = new.threadReplies   // the server's reply count (group replies)
        if !new.album.isEmpty, new.album.count < old.album.count {
            let left = Set(new.album.map(\.imageUrl))
            out.album = old.album.filter { left.contains($0.imageUrl) }
        } else if new.album.isEmpty, !old.album.isEmpty {
            // The album shrank to one item: keep only the old item that is that one file (its
            // photo or its clip), never the whole old album. Its own open file key rides with it.
            let leftImage = new.imageUrl ?? ""
            let leftVideo = new.videoUrl ?? ""
            out.album = old.album.filter { it in
                (!leftImage.isEmpty && it.imageUrl == leftImage)
                    || (!leftVideo.isEmpty && (it.videoUrl ?? "") == leftVideo)
            }
        }
        return out
    }

    /// L-4: the open file keys this message carries (a restored backup row), keyed by "n|k" of
    /// each file's EncMeta.
    var fileKeyMap: [String: String] {
        var keys: [String: String] = [:]
        func note(_ e: EncMeta?) { if let e, let fk = e.fk { keys[e.n + "|" + e.k] = fk } }
        note(enc)
        note(thumbEnc)
        note(linkPreview?.imageEnc)
        for it in album {
            note(it.enc)
            note(it.videoEnc)
        }
        return keys
    }

    /// L-4: puts open file keys (`fileKeyMap` of another copy) onto this copy's files with the same
    /// nonce and wrap. A key already there is kept.
    mutating func applyFileKeys(_ keys: [String: String]) {
        guard !keys.isEmpty else { return }
        func put(_ e: EncMeta?) -> EncMeta? {
            guard var m = e, m.fk == nil, let fk = keys[m.n + "|" + m.k] else { return e }
            m.fk = fk
            return m
        }
        enc = put(enc)
        thumbEnc = put(thumbEnc)
        if var lp = linkPreview, lp.imageEnc != nil {
            lp.imageEnc = put(lp.imageEnc)
            linkPreview = lp
        }
        album = album.map { item in
            var it = item
            if let e = put(it.enc) { it.enc = e }
            it.videoEnc = put(it.videoEnc)
            return it
        }
    }

    /// L-4: the old copy's open file keys, carried onto this copy (see `merged`).
    mutating func carryFileKeys(from old: Message) { applyFileKeys(old.fileKeyMap) }

    /// L-4: this copy with every open file key taken off (what the local database body holds; the
    /// keys sit in its own `file_keys` table).
    var withoutFileKeys: Message {
        var m = self
        func strip(_ e: EncMeta?) -> EncMeta? {
            guard var x = e, x.fk != nil else { return e }
            x.fk = nil
            return x
        }
        m.enc = strip(m.enc)
        m.thumbEnc = strip(m.thumbEnc)
        if var lp = m.linkPreview, lp.imageEnc?.fk != nil {
            lp.imageEnc = strip(lp.imageEnc)
            m.linkPreview = lp
        }
        m.album = m.album.map { item in
            var it = item
            if let e = strip(it.enc) { it.enc = e }
            it.videoEnc = strip(it.videoEnc)
            return it
        }
        return m
    }
    /// 2026-09-24 feature-audit (delete-message): set only when a group admin deleted someone else's
    /// message, so its author is not told "You deleted this message". Nil = the author did it.
    var deletedBy: String? = nil
    var forwarded: Bool = false             // passed along from another chat (bubble shows the tag)
    /// ⛔ THE FILE'S FIRST HOME (owner 2026-11-15): a one-way key of the storage path of the original
    /// upload of this message's file (`MediaOrigin.key(forPath:)`), written by a forward. Never the
    /// path itself (it names the source chat), never an address to fetch: only a key for this
    /// phone's media cache. nil = this message is the original; `mediaOrigin` then uses the key of
    /// its own path. Albums carry one per item (`AlbumItem.origin`).
    /// Stored sealed in a 1:1 and an end-to-end group (bug 3), as "<key>.<size>" (`MediaOrigin.open`).
    var origin: String? = nil
    /// The plaintext byte count of the file `origin` names, as the forwarder measured it (bug 4).
    /// nil = not known: this message is then never shown from another message's file.
    var originSize: Int? = nil
    /// The group or channel it was forwarded from (`fwd`, owner 2026-11-10). nil from a person.
    var forwardSource: ForwardSource? = nil
    /// A quoted channel post (owner 2026-11-06): only the id of the server's snapshot travels in the
    /// message, `quote: { qid }`. What the card shows is asked from the server (`QuoteStore`), which
    /// checks every time that the reader may see the source channel.
    var quoteId: String? = nil
    /// The copy of the quoted card the message itself carries (2026-11-19, `QuoteCard.wire`): drawn
    /// until this phone has the server's own answer for `quoteId`, which always wins. nil from older
    /// builds and from phones that write `{ qid }` alone.
    var quoteSnap: QuoteCard? = nil
    /// The sender hid the quoted post's text (2026-11-21, `quote.mediaOnly`): the post's picture or
    /// video is drawn as this message's own media, with the channel's name on a small chip. Older
    /// apps ignore the key and draw the normal quote card. nil = a normal quote.
    var quoteMediaOnly: Bool? = nil
    /// A channel ARTICLE's card (owner 2026-12-01, `article: {v, rev, title, sum, mins, ...}`, written
    /// only by the server). nil = not an article. Never set on a deleted post: the tombstone comes
    /// first (an old app's tombstone may still carry the key until the server strips it).
    var article: ArticleCard? = nil
    var isArticle: Bool { article != nil }
    /// A deleted post that was a channel ARTICLE (server `wasArticle`, owner mockup 2026-12-01 S2):
    /// its tombstone reads "This article was removed.". nil on everything else.
    var wasArticle: Bool? = nil
    /// The sender's bubble style (owner 2026-11-06, `BubbleStyles`): a plain id, nil = the normal bubble.
    var bubbleStyle: String? = nil
    /// The sender chose the style's decorations too (`bsd`, owner 2026-11-06, `BubbleDecorSets`).
    var bubbleDecor: Bool = false
    /// The send effect the author picked (`fx`, Fariin Plus sendEffects, owner 2026-11-19): one of
    /// `SendEffect`'s ids, nil = none. Played only after the server confirms it (`SendEffects`).
    var fx: String? = nil
    /// A Scratch Card photo (owner 2026-11-29, `scratch: {v: 1, cover: "<id>"}`): the cover's id, one
    /// of `ScratchCover`'s (an unknown one reads as "plain", still covered). nil = a normal photo. The
    /// photo itself is sealed exactly as any other; the cover is drawn on the phone.
    var scratch: String? = nil
    /// Bold spans in the text, [location, length] in UTF-16 units (`fmt`, channel posts owner
    /// 2026-11-07, every chat 2026-11-11). Nil = plain.
    var boldSpans: [[Int]]? = nil
    var boldRanges: [NSRange] { TextFormat.ranges(boldSpans) }
    /// Words the author turned into a link (Format > Link, owner 2026-11-16): `fmt` entries
    /// `[location, length, "l", url]`. Nil = none.
    var linkSpans: [TextLink]? = nil
    var textLinks: [TextLink] { linkSpans ?? [] }
    var pollClosed: Bool = false            // 2026-10-19: the poll's creator tapped Stop Poll
    /// THE MESSAGE EXISTS, THE PICTURE DOES NOT YET.
    ///
    /// A photo message is written the instant Send is tapped, carrying its blurhash and its size but
    /// no media, and the author attaches the media when the upload finishes. Before this, the
    /// message was not written at all until the upload had completely finished — so the person being
    /// sent a photo saw nothing whatsoever, no bubble and no progress, and then a picture.
    ///
    /// ⚠️ `isImage` deliberately stays FALSE while this is true. That property gates the media
    /// gallery, the profile grid and All Media, and a message with no URL answering yes there is the
    /// broken-tile bug the tombstone comment already warns about. The chat bubble asks
    /// `isPendingImage` instead; nothing else needs to know.
    var uploading: Bool = false
    /// My media edit is still going up (owner 2026-11-20): the bubble wears the upload ring. Set only
    /// by `ThreadRepository`'s edit overlay, never stored (not in `CodingKeys`).
    var mediaEditUploading: Bool = false
    /// L-36: when this copy was decoded on this phone (set in `init(id:data:cid:crypto:)`; a copy read
    /// back from disk gets its read time). Never stored (not in `CodingKeys`) and never part of `==`
    /// (`DecodeStamp` always compares equal), so caches and change checks behave as before.
    var decodeStamp = DecodeStamp()
    var decodedAt: Date {
        get { decodeStamp.at }
        set { decodeStamp.at = newValue }
    }
    struct DecodeStamp: Equatable {
        var at = Date()
        static func == (lhs: DecodeStamp, rhs: DecodeStamp) -> Bool { true }
    }
    var clientTs: Date? = nil              // sender's tap time (ms epoch on the wire) — display order is send order
    /// WHEN THE DISAPPEARING TIMER TAKES THIS MESSAGE, or nil for a chat with no timer and for every
    /// message sent before the timer was made real (2026-08-21).
    ///
    /// ⛔ IT IS THE SERVER'S FIELD AND ONLY THE SERVER'S. `onNewMessage` writes it from the
    /// conversation's `disappearSeconds` the moment the message lands, `cleanupExpiringMessages`
    /// deletes on it, and the rules refuse it from any client at create and from every update
    /// branch. So it is fixed at send time: changing the chat's timer afterwards does not move a
    /// message that is already here, in either direction.
    ///
    /// The app reads it to hide a message the instant it is due rather than waiting up to five
    /// minutes for the sweep. The DELETING is the server's; this is only the drawing.
    var expiresAt: Date? = nil

    /// A sending file keeps its preview tile in `localImageData` too (a PDF's page, a song's or a
    /// playlist's cover), and is never a photo: it drew as a big photo bubble with an upload ring
    /// until the server copy came back (owner 2026-11-22, a playlist with a cover).
    var isImage: Bool { (type == "image" && (imageUrl?.isEmpty == false)) || (localImageData != nil && type != "video" && type != "sticker" && type != "file") }
    /// A sticker (see `stickerPack`). A pending one I made carries its PNG in `localImageData`,
    /// which is why `isImage` above leaves "sticker" out: it is never a photo for the gallery.
    var isSticker: Bool { type == "sticker" && stickerPack?.isEmpty == false && stickerId?.isEmpty == false }
    /// The shared model the sticker store and keyboard use.
    var sticker: Sticker? {
        guard isSticker, let pack = stickerPack, let sid = stickerId else { return nil }
        var s = Sticker(source: pack == "mine" ? .mine : .bundled, packId: pack, stickerId: sid,
                        emoji: stickerEmoji ?? "", animated: stickerAnimated ?? false)
        // 2026-12-01: a video sticker says so, a public one carries its sha (its id) and mini.
        if let w = stickerWire {
            if w.isVideo { s.kind = StickerKind.video.rawValue; s.durMs = w.durMs }
            if pack == StickerPackIds.pub { s.sha = sid; s.mini = w.mini }
        }
        return s
    }
    /// ⚠️ THE THIRD CLAUSE IS FOR A FAILED NOTE THAT OUTLIVED THE APP. A pending voice message keeps
    /// `type == "audio"` across a restart but has no `audioUrl` (it never uploaded) and no
    /// `localAudioData` (bytes are not written to the cache) — so both of the first two clauses were
    /// false and the bubble stopped identifying as audio at all. Its retry branch never matched and
    /// the button did nothing. The parked file is the surviving proof that this is a voice note.
    var isAudio: Bool {
        (type == "audio" && (audioUrl?.isEmpty == false))
            || localAudioData != nil
            || (type == "audio" && localMediaURL != nil)
    }
    // Optimistic videos carry their thumbnail in localImageData (hence the isImage carve-out).
    var isVideo: Bool { type == "video" && (videoUrl?.isEmpty == false || localImageData != nil) }
    var isFile: Bool { type == "file" && (fileUrl?.isEmpty == false || localFile) }
    var isGif: Bool { type == "gif" && (imageUrl?.isEmpty == false) }   // public Giphy url (not E2EE)
    var isAlbum: Bool { type == "album" && (!album.isEmpty || !localAlbum.isEmpty) }
    /// What this message's file is called for the media cache (`MediaOrigin`): `origin`, else the
    /// storage path of its own main file (the clip of a video). nil for an album (per item) and for
    /// anything not in our bucket.
    var mediaOrigin: String? {
        if let o = MediaOrigin.valid(origin) { return o }
        let own: String?
        switch type {
        case "video": own = videoUrl
        case "image": own = imageUrl
        case "audio": own = audioUrl
        case "file": own = fileUrl
        default: own = nil
        }
        return ChatService.originPath(ofDownloadURL: own).map(MediaOrigin.key(forPath:))
    }
    /// WHAT TO DRAW BEFORE THE REAL BYTES EXIST, and every media bubble asks this one question
    /// rather than each deciding for itself.
    ///
    /// The inline thumbnail wins when there is one: it is a real picture of the actual photo, and it
    /// is already in this message. The blurhash is the fallback for everything sent before the
    /// thumbnail existed, and for anything whose thumbnail did not unseal. Nil means neither, and a
    /// plain fill is then the honest placeholder (a view-once photo publishes no preview at all, on
    /// purpose).
    var previewImage: UIImage? {
        InlineThumbCache.image(id: rowId, base64: thumb) ?? blurhash.flatMap { BlurHash.decode($0) }
    }

    /// A photo whose bytes have not landed yet: draw the preview at the real aspect ratio, with a
    /// spinner. Only ever true on the RECEIVING side — the sender keeps showing their own local copy
    /// until the upload completes (see ThreadRepository.refreshItems).
    var isPendingImage: Bool { pendingMediaKind == "image" }

    /// THE MESSAGE EXISTS, THE BYTES DO NOT — which kind of placeholder to draw, or nil.
    ///
    /// Every media send writes its message the instant Send is tapped and attaches the media when
    /// the upload finishes, so there is a window where a real message has no URL. The bubble needs
    /// to know which shape to hold during it.
    ///
    /// ⚠️ Nil whenever local bytes are present, which is what keeps the SENDER out of here: their
    /// optimistic bubble is the better picture and stays until the upload lands.
    ///
    /// ⚠️ And nil once the URL arrives, so this cannot outlive the upload even if the flag somehow
    /// did. The URL is the fact; `uploading` is only the hint.
    /// `uploading`, but not forever (2026-10-04 audit). A sender whose app was killed or lost the
    /// network between the first write and the media write leaves `uploading: true` with nothing
    /// to finish it, and every reader drew a spinning ring over the blur for good. Past 30 minutes
    /// (room for a big album on a slow line) the ring stops; the blur stays, which is the truth.
    var uploadingLive: Bool {
        uploading && Date().timeIntervalSince(createdAt) < 30 * 60
    }

    var pendingMediaKind: String? {
        guard uploading, localImageData == nil, localAudioData == nil, !localFile else { return nil }
        switch type {
        case "image": return (imageUrl?.isEmpty ?? true) ? "image" : nil
        case "audio": return (audioUrl?.isEmpty ?? true) ? "audio" : nil
        case "video": return (videoUrl?.isEmpty ?? true) ? "video" : nil
        case "file":  return (fileUrl?.isEmpty  ?? true) ? "file"  : nil
        case "album": return album.isEmpty ? "album" : nil
        default:      return nil
        }
    }
    var isCall: Bool { type == "call" }
    var isSystem: Bool { type == "system" }   // group event ("X added Y"), shown centered

    /// Stable list identity: an optimistic message and its server echo share the
    /// same clientId, so the row updates in place (no delete+insert blink) on confirm.
    var rowId: String { clientId ?? id }

    /// The local half of "Delete for Everyone": the same strip the server applies, applied here the
    /// moment the user taps, so the bubble becomes a tombstone immediately instead of after a doc
    /// read, a write and the listener echo (about a second on wifi, far worse on a weak connection,
    /// which read as a dead button). The repository reverts to the original if the server refuses.
    ///
    /// Kept next to `deleted` on purpose: if the server-side strip in `ChatService.deleteMessage`
    /// ever gains a field, it has to gain one here too, or the optimistic bubble and the confirmed
    /// one stop matching. contactCard / locationCard / poll need no line of their own, they are
    /// computed from `text` and `type`, which both go here.
    func tombstoned() -> Message {
        var m = self
        m.deleted = true
        m.text = ""
        m.type = "text"
        m.enc = nil
        m.imageUrl = nil; m.audioUrl = nil; m.videoUrl = nil; m.fileUrl = nil
        m.thumbUrl = nil; m.thumbEnc = nil
        m.fileName = nil; m.fileSize = nil
        m.duration = nil; m.waveform = []
        m.width = nil; m.height = nil; m.blurhash = nil; m.thumb = nil
        m.album = []; m.localAlbum = []; m.localAlbumIsVideo = []; m.tracks = nil
        m.listName = nil; m.songTitle = nil; m.songArtist = nil
        m.linkPreview = nil
        m.stickerPack = nil; m.stickerId = nil; m.stickerEmoji = nil; m.stickerAnimated = nil
        m.stickerWire = nil
        m.replyTo = nil
        m.reactions = [:]
        m.mentions = []
        m.viewOnce = false
        m.forwarded = false
        m.forwardSource = nil
        m.quoteId = nil
        m.quoteSnap = nil
        m.quoteMediaOnly = nil
        m.bubbleStyle = nil
        m.bubbleDecor = false
        m.fx = nil
        m.scratch = nil
        m.boldSpans = nil
        m.linkSpans = nil
        // An article's local tombstone reads "This article was removed." at once, the same words the
        // server's tombstone (wasArticle) brings a moment later, so the row never flips wording.
        if m.article != nil { m.wasArticle = true; m.article = nil }
        m.localImageData = nil; m.localAudioData = nil; m.localFile = false; m.localMediaURL = nil
        return m
    }

    /// A link preview that TRAVELLED WITH THE MESSAGE (the reference app's model): the sender fetched it, sealed
    /// it, and the recipient renders it without ever contacting the site. All text fields arrive
    /// decrypted here; the image is an encrypted storage blob exactly like a photo's.
    struct LinkPreviewData: Equatable, Codable {
        let url: String
        let title: String
        let desc: String
        let imageUrl: String?
        var imageEnc: EncMeta?   // var: L-4 carries a restored open file key onto it
        var host: String {
            URL(string: url)?.host?.replacingOccurrences(of: "www.", with: "") ?? url
        }
    }
    var linkPreview: LinkPreviewData? = nil

    /// Did the SERVER actually stamp this, or is `createdAt` the local stand-in?
    ///
    /// Firestore hands back an unresolved `serverTimestamp()` as nil while a write is still in flight,
    /// and the initialiser below falls back to `Date()` so nothing is ever undated. Which means
    /// `createdAt` is sometimes the server's clock and sometimes this phone's, with nothing to tell them
    /// apart — and the clock-offset measurement in `ThreadRepository.assignOrderKeys` would be poisoned by rows
    /// whose "server time" is really local. This flag is that difference, and it is why the measurement
    /// can be trusted.
    var hasServerTime = false

    /// ⚠️ `sortAt` USED TO LIVE HERE AND IT IS DELIBERATELY GONE. It returned the sender's tap time
    /// whenever that was within an hour of the server's, which meant the conversation was ordered by
    /// comparing one phone's clock against another's — his report of his own bubble drawing above a
    /// friend's message that was genuinely sent first. Two phones a few seconds apart is all it takes,
    /// and the hour-wide guard only ever caught clocks that were wildly wrong.
    ///
    /// Ordering now belongs to `ThreadRepository`, because it cannot be decided by one message on its
    /// own: it needs every message by that author to work out that author's clock error first. Read the
    /// note above `ThreadRepository.assignOrderKeys`.

    /// Local optimistic IMAGE message — shows the picked photo instantly before upload.
    init(localImageData: Data, width: Double, height: Double, authorId: String, clientId: String, sendState: MessageSendState) {
        self.id = clientId
        self.authorId = authorId
        self.text = ""
        self.type = "image"
        self.clientId = clientId
        self.reactions = [:]
        self.createdAt = Date()
        self.sendState = sendState
        self.localImageData = localImageData
        self.width = width
        self.height = height
    }

    /// Local optimistic VIDEO — shows the thumbnail bubble instantly while the
    /// transcode + encrypt + upload run (play enables once the server echo lands).
    init(localVideoThumb: Data, duration: Double, width: Double, height: Double,
         authorId: String, clientId: String, sendState: MessageSendState) {
        self.id = clientId
        self.authorId = authorId
        self.text = ""
        self.type = "video"
        self.clientId = clientId
        self.reactions = [:]
        self.createdAt = Date()
        self.sendState = sendState
        self.localImageData = localVideoThumb
        self.duration = duration
        self.width = width
        self.height = height
    }

    /// Local optimistic VOICE note — shows the bubble (waveform + duration, playable from
    /// the just-recorded bytes) instantly, before the encrypt + upload finishes.
    init(localAudioData: Data, duration: Double, waveform: [Int], authorId: String, clientId: String, sendState: MessageSendState) {
        self.id = clientId
        self.authorId = authorId
        self.text = ""
        self.type = "audio"
        self.clientId = clientId
        self.reactions = [:]
        self.createdAt = Date()
        self.sendState = sendState
        self.localAudioData = localAudioData
        self.duration = duration
        self.waveform = waveform
    }

    /// Local optimistic FILE — shows the document bubble (name + size + spinner) instantly, before the
    /// encrypt + upload finishes; reconciled by clientId when the server echo lands.
    init(localFileName: String, fileSize: Int, authorId: String, clientId: String, sendState: MessageSendState) {
        self.id = clientId
        self.authorId = authorId
        self.text = ""
        self.type = "file"
        self.clientId = clientId
        self.reactions = [:]
        self.createdAt = Date()
        self.sendState = sendState
        self.localFile = true
        self.fileName = localFileName
        self.fileSize = fileSize
    }

    /// Local optimistic GIF — renders instantly from its public CDN url (nothing to upload), so
    /// sending a GIF glides the chat to the newest message exactly like a text send. GIF was the one
    /// send type with no optimistic bubble: it only appeared on the server echo, which is why it never
    /// scrolled (user report).
    /// `text` is the GIF's caption (2026-11-21, "Add Caption"), drawn under it like a photo's.
    init(localGifUrl: String, width: Double, height: Double, authorId: String, clientId: String, sendState: MessageSendState,
         text: String = "") {
        self.id = clientId
        self.authorId = authorId
        self.text = text
        self.type = "gif"
        self.clientId = clientId
        self.reactions = [:]
        self.createdAt = Date()
        self.sendState = sendState
        self.imageUrl = localGifUrl
        self.width = width
        self.height = height
    }

    /// Local optimistic STICKER (2026-10-17). A built-in one draws from the pack at once; one I made
    /// carries its PNG in `localImageData` until the encrypted upload lands.
    init(localSticker s: Sticker, png: Data?, width: Double, height: Double,
         authorId: String, clientId: String, sendState: MessageSendState) {
        self.id = clientId
        self.authorId = authorId
        self.text = ""
        self.type = "sticker"
        self.clientId = clientId
        self.reactions = [:]
        self.createdAt = Date()
        self.sendState = sendState
        self.stickerPack = s.packId
        self.stickerId = s.stickerId
        self.stickerEmoji = s.emoji
        self.stickerAnimated = s.animated
        if s.isVideo { self.stickerWire = StickerWire(kind: StickerKind.video.rawValue, durMs: s.durMs) }
        self.localImageData = png
        self.width = width
        self.height = height
    }

    /// Local optimistic message shown instantly before the server confirms it.
    /// `id` = clientId until the server echo (matched by clientId) replaces it.
    /// A centred notice that is never written anywhere and never leaves this phone — "You blocked
    /// this person." and its unblock twin (owner, 2026-09-28: "show only me, don't show the user I
    /// blocked"). A system row with no author, so every rule that skips system rows (menus, reply,
    /// forward, search counts, voice queue) skips it too.
    init(localNotice text: String, symbol: String, id: String, at: Date) {
        self.id = id
        self.authorId = ""
        self.text = text
        self.type = "system"
        self.reactions = [:]
        self.createdAt = at
        self.localNoticeSymbol = symbol
    }

    init(localText: String, authorId: String, clientId: String, replyTo: ReplyRef?, sendState: MessageSendState,
         linkPreview: LinkPreviewData? = nil) {
        self.id = clientId
        self.authorId = authorId
        self.text = localText
        self.clientId = clientId
        self.replyTo = replyTo
        self.reactions = [:]
        self.createdAt = Date()
        self.sendState = sendState
        self.linkPreview = linkPreview   // plaintext draft — the card shows on the pending bubble too
    }

    /// Local optimistic ALBUM — shows the picked photos as a grid instantly before upload.
    init(localAlbum: [Data], caption: String, authorId: String, clientId: String, sendState: MessageSendState,
         localAlbumIsVideo: [Bool] = []) {
        self.id = clientId
        self.authorId = authorId
        self.text = caption
        self.type = "album"
        self.clientId = clientId
        self.reactions = [:]
        self.createdAt = Date()
        self.sendState = sendState
        self.localAlbum = localAlbum
        self.localAlbumIsVideo = localAlbumIsVideo
    }

    /// One song of a playlist message (see `tracks`). `url` is empty while it is still uploading.
    struct Track: Equatable, Codable {
        var url: String
        var enc: EncMeta?
        var fileName: String
        var fileSize: Int
        /// The title and artist the sender typed in the Edit sheet (owner 2026-11-21), sealed on the
        /// wire like the caption. nil = not renamed: the song's own tags, else its file name.
        var title: String? = nil
        var artist: String? = nil
    }

    /// A playlist: two songs or more, in a file message.
    var isPlaylist: Bool { type == "file" && (tracks?.count ?? 0) >= 2 }

    // One item inside an album message — a photo OR a video (mixed media grouping, as standard messengers do).
    // For a video, `imageUrl`/`enc` are its POSTER thumbnail; `videoUrl`/`videoEnc`/`duration` are the clip.
    struct AlbumItem: Equatable, Codable {
        let imageUrl: String
        var enc: EncMeta   // var: L-4 carries a restored open file key onto it
        let width: Double
        let height: Double
        var kind: String = "image"          // "image" | "video"
        var videoUrl: String? = nil
        var videoEnc: EncMeta? = nil
        var duration: Double = 0
        /// The key of the item's first upload (its clip for a video item), see `Message.origin`.
        var origin: String? = nil
        /// That file's plaintext byte count, see `Message.originSize`.
        var originSize: Int? = nil
        var isVideo: Bool { kind == "video" }
        /// What this item's file is called for the media cache: `origin`, else its own storage path.
        var mediaOrigin: String? {
            MediaOrigin.valid(origin)
                ?? ChatService.originPath(ofDownloadURL: isVideo ? videoUrl : imageUrl).map(MediaOrigin.key(forPath:))
        }
    }

    /// WHAT SURVIVES BEING WRITTEN DOWN, and what deliberately does not.
    ///
    /// `Codable` exists here for one reason: `ThreadMessageCache` keeps the last screen of a chat on
    /// disk so opening it after the app was killed paints the conversation instead of an empty
    /// wallpaper. Everything listed below is part of that picture.
    ///
    /// ⚠️ THE SEVEN THAT ARE MISSING ARE MISSING ON PURPOSE:
    ///
    /// `localImageData`, `localAudioData`, `localAlbum`, `localAlbumIsVideo`, `localFile` and
    /// `localMediaURL` are the RAW BYTES of something still being sent — a photo held in memory
    /// until the upload finishes. Writing those would put whole images into a cache meant to hold a
    /// screen of text, for messages that are by definition not finished.
    ///
    /// `sendState` is left out for a different reason: it is `.sending` or `.failed`, both of which
    /// describe a moment, not a message. Restored from disk it would draw a spinner on a message
    /// that was delivered hours ago and has nothing left to wait for. In-flight messages have their
    /// own home (`storePending`), which is where that state belongs.
    ///
    /// All seven carry defaults, so decoding without them is not a special case.
    enum CodingKeys: String, CodingKey {
        case id, authorId, text, type
        case imageUrl, audioUrl, videoUrl, thumbUrl, thumbEnc
        case fileUrl, fileName, fileSize, duration, waveform, enc
        case tracks   // 2026-11-21 playlists (optional, older caches decode)
        case listName, songTitle, songArtist   // 2026-11-21 song send sheet (optional, older caches decode)
        case clientId, replyTo, storyMention, reactions, mentions, viewOnce, album
        case createdAt, width, blurhash, thumb, height
        case callerUid, callOutcome, callVideo, callDuration, callJoinedUids, callRungUids
        case quoteId, bubbleStyle, bubbleDecor, boldSpans, linkSpans
        case fx   // 2026-11-19 send effects (optional, older caches decode)
        case scratch   // 2026-11-29 Scratch Card photos (optional, older caches decode)
        case quoteSnap   // 2026-11-19: the quoted card's copy from the message (optional, older caches decode)
        case quoteMediaOnly   // 2026-11-21: the quote's text hidden (optional, older caches decode)
        case article   // 2026-12-01 channel articles: the card (optional, older caches decode)
        case wasArticle   // 2026-12-01: a deleted article's tombstone (optional, older caches decode)
        case origin   // owner 2026-11-15: the media cache key by file (`MediaOrigin`)
        case originSize   // bug 4 2026-11-15: that file's byte count, the reuse check
        case countsStore   // a channel post's views, reactions and quotes (owner 2026-11-06)
        case postSeq   // a channel post's number, for its link (owner 2026-11-12)
        case sealUnreadable   // owner 2026-11-10: a cold open must hide old locks on its first frame too
        case edited, deleted, deletedBy, forwarded, forwardSource, clientTs, linkPreview, hasServerTime, uploading, albumSizes
        case expiresAt   // owner audit 2026-10-06 chat #21: a cold open must know what has already expired
        case stickerPack, stickerId, stickerEmoji, stickerAnimated   // 2026-10-17 chat stickers, all optional
        case stickerWire   // 2026-12-01 video stickers (optional, older caches decode)
        // ⚠️ THE PATH TO A PENDING SEND'S OWN BYTES, and it has to persist or a failed voice note
        // comes back after a restart as a bubble with nothing in it and a retry button that quietly
        // does nothing. The BYTES are not encoded (localAudioData/localImageData stay out on
        // purpose — a cache file is no place for megabytes); the path is, and the file it points at
        // lives in Application Support. See AudioRecorder.parkInFlight.
        case localMediaURL
    }

    init(id: String, data: [String: Any], cid: String, crypto: Crypto) {
        self.id = id
        self.decodeStamp = DecodeStamp(at: Date())   // L-36: decoded on this phone now
        self.authorId = data["authorId"] as? String ?? ""
        // Keys a member released to this group for its old sealed items (owner 2026-10-23, server-
        // written `rk`). Taken FIRST, so every decrypt below can use them. Groups only (Crypto).
        let freshKeys = crypto.noteReleased(cid: cid, rk: data["rk"])
        let rawText = data["text"] as? String ?? ""
        let decrypted = crypto.decrypt(rawText, cid: cid, authorId: data["authorId"] as? String ?? "")
        // 1:1 hardening (owner 2026-10-23): a person's message in a 1:1 is always sealed ("enc1:").
        // One stored in the clear was shown as if it were end-to-end encrypted; it is not shown as
        // such any more. System and call lines are plain on purpose and keep their text.
        let personTypes: Set<String> = ["text", "image", "video", "audio", "file", "album", "gif"]
        if cid.contains("_"), !rawText.isEmpty, !rawText.hasPrefix("enc1:"), !rawText.hasPrefix("enc:"),
           personTypes.contains(data["type"] as? String ?? "text") {
            self.text = "This message wasn't encrypted and can't be shown."
        } else {
            self.text = decrypted
        }
        self.notForMe = crypto.groupEnvelopeSkipsMe(data["text"] as? String ?? "", cid: cid)
        self.type = data["type"] as? String
        self.imageUrl = data["imageUrl"] as? String
        self.audioUrl = data["audioUrl"] as? String
        self.videoUrl = data["videoUrl"] as? String
        self.thumbUrl = data["thumbUrl"] as? String
        self.thumbEnc = (data["thumbEnc"] as? [String: Any]).flatMap(EncMeta.init(map:))
        self.fileUrl = data["fileUrl"] as? String
        self.fileName = data["fileName"] as? String
        // A 1:1 document's real name, sealed like the text (audit M11). Older messages, and the
        // other app until it seals too, carry only the plain `fileName` above, which stays. An
        // unreadable seal (key not here yet, "…"; wrong key, "🔒") keeps the plain stand-in.
        if let sealedName = data["fileNameEnc"] as? String, !sealedName.isEmpty {
            let clear = crypto.decrypt(sealedName, cid: cid, authorId: data["authorId"] as? String ?? "")
            if !clear.isEmpty, clear != "…", clear != "🔒" { self.fileName = clear }
        }
        self.fileSize = (data["fileSize"] as? NSNumber)?.intValue
        self.duration = MediaDuration.clean((data["duration"] as? NSNumber)?.doubleValue)
        self.waveform = (data["waveform"] as? [Int])
            ?? (data["waveform"] as? [NSNumber])?.map { $0.intValue } ?? []
        // H-45: the sender's numbers, so only a real size (0...100000) is kept.
        self.width = SafeNum.double(data["width"], in: 0...100_000)
        self.height = SafeNum.double(data["height"], in: 0...100_000)
        // Sealed exactly like the caption; sentinels (key not warm / tampered) render as no placeholder.
        if let bh = data["blurhash"] as? String, !bh.isEmpty {
            let clear = crypto.decrypt(bh, cid: cid, authorId: data["authorId"] as? String ?? "")
            self.blurhash = (clear.isEmpty || clear == "…" || clear == "🔒") ? nil : clear
        }
        // Sealed the same way, read the same way, and the same sentinels mean the same thing: an
        // unreadable one is no thumbnail rather than a broken image.
        if let th = data["thumb"] as? String, !th.isEmpty {
            let clear = crypto.decrypt(th, cid: cid, authorId: data["authorId"] as? String ?? "")
            self.thumb = (clear.isEmpty || clear == "…" || clear == "🔒") ? nil : clear
        }
        // The embedded link preview, sealed like the caption/blurhash. Sentinels (key not warm /
        // tampered) drop the whole card rather than rendering garbage.
        if let lp = data["linkPreview"] as? [String: Any] {
            let author = data["authorId"] as? String ?? ""
            func open(_ key: String) -> String {
                let raw = lp[key] as? String ?? ""
                guard !raw.isEmpty else { return "" }
                let clear = crypto.decrypt(raw, cid: cid, authorId: author)
                return (clear == "…" || clear == "🔒") ? "" : clear
            }
            let lpUrl = open("url")
            // F-27: a card opens only a web address (never file:, javascript: or other schemes).
            let lpScheme = URL(string: lpUrl)?.scheme?.lowercased() ?? ""
            // F-27 (2026-11-23, shared with Android): and only when that address is a link in the
            // message's own text, so the words cannot say one bank and the card open another.
            if !lpUrl.isEmpty, lpScheme == "https" || lpScheme == "http",
               CardLinkCheck.text(self.text, holds: lpUrl) {
                self.linkPreview = LinkPreviewData(
                    url: lpUrl, title: open("title"), desc: open("desc"),
                    imageUrl: lp["imageUrl"] as? String,
                    imageEnc: (lp["imageEnc"] as? [String: Any]).flatMap(EncMeta.init(map:)))
            }
        }
        self.callerUid = data["callerUid"] as? String
        self.callOutcome = data["callOutcome"] as? String
        self.callVideo = data["callVideo"] as? Bool ?? false
        self.callDuration = (data["callDuration"] as? NSNumber)?.intValue
        self.callJoinedUids = data["joinedUids"] as? [String]
        self.callRungUids = data["rungUids"] as? [String]
        self.disappearSeconds = (data["disappearSeconds"] as? NSNumber)?.intValue
        self.isRestrictRequest = data["restrictRequest"] as? Bool ?? false
        self.edited = data["edited"] as? Bool ?? false
        // Straight into the stored optional: the computed setters may not run before init is done.
        // H-42: counts a channel admin could fake are clamped, so sums and draws never overflow.
        let pc = PostCounts(
            views: SafeNum.count(data["views"]) ?? 0,
            quoteCount: SafeNum.count(data["quoteCount"]) ?? 0,
            quoteFaces: Array(((data["quoteFaces"] as? [Any]) ?? []).compactMap { $0 as? String }.prefix(3)),
            reactionCounts: ((data["reactionCounts"] as? [String: Any]) ?? [:])
                .compactMapValues { SafeNum.count($0) }.filter { $0.value > 0 },
            replyCount: SafeNum.count(data["replyCount"]).flatMap { $0 > 0 ? $0 : nil },
            // Kept as written, false too: a post's own "on" beats the channel's "off" (owner 2026-11-07).
            repliesOff: data["repliesOff"] as? Bool,
            replyFaces: {
                let f = Array(((data["replyFaces"] as? [Any]) ?? []).compactMap { $0 as? String }.prefix(3))
                return f.isEmpty ? nil : f
            }(),
            threadReplies: SafeNum.count(data["threadReplies"]).flatMap { $0 > 0 ? $0 : nil })
        self.countsStore = pc == PostCounts() ? nil : pc
        self.postSeq = SafeNum.count(data["postSeq"]).flatMap { $0 > 0 ? $0 : nil }
        self.collab = CollabLink(data["collab"])
        self.collabOf = CollabLink(data["collabOf"])
        self.deleted = data["deleted"] as? Bool ?? false
        self.deletedBy = data["deletedBy"] as? String   // 2026-09-24 feature-audit
        // A deleted ARTICLE (owner mockup 2026-12-01, S2): the server's marker, or an old app's
        // tombstone that still carries the card until the server strips it. Channels only.
        if self.deleted, !cid.contains("_"), data["wasArticle"] as? Bool == true || data["article"] is [String: Any] {
            self.wasArticle = true
        }
        // A channel article's card (2026-12-01). Channels only (a 1:1 cid has "_"), never on a tombstone.
        if !self.deleted, !cid.contains("_"), let card = data["article"] as? [String: Any] {
            self.article = ArticleCard(map: card)
        }
        self.forwarded = data["forwarded"] as? Bool ?? false
        // Where it was forwarded from (owner 2026-11-10): sealed like the text in a 1:1 and an
        // end-to-end group, a plain map in a plain group or channel. Unreadable = no source shown.
        if self.forwarded, !self.deleted {
            if let raw = data["fwd"] as? String, !raw.isEmpty {
                let clear = crypto.decrypt(raw, cid: cid, authorId: data["authorId"] as? String ?? "")
                if clear != "…", clear != "🔒" { self.forwardSource = ForwardSource(json: clear) }
            } else if let d = data["fwd"] as? [String: Any] {
                self.forwardSource = ForwardSource(map: d)
            }
        }
        if let qd = data["quote"] as? [String: Any], let q = qd["qid"] as? String, QuoteStore.isQid(q) {
            self.quoteId = q
            self.quoteSnap = QuoteCard(embedded: qd)   // nil when the message carries no copy
            if qd["mediaOnly"] as? Bool == true { self.quoteMediaOnly = true }   // text hidden (2026-11-21)
        }
        if let bs = data["bs"] as? String, !bs.isEmpty, bs.count <= 32 { self.bubbleStyle = bs }
        self.bubbleDecor = data["bsd"] as? Bool ?? false
        // A send effect (owner 2026-11-19): only a known id, never on a deleted message.
        if let f = data["fx"] as? String, SendEffect(rawValue: f) != nil, (data["deleted"] as? Bool) != true { self.fx = f }
        // A Scratch Card photo (2026-11-29): only on a photo that is still there. The tombstone keeps
        // the key on older rules (it is not on their strip list), so a deleted one must not read it.
        // A view-once photo is view-once only (2026-11-29 check): this build's sender never writes
        // both, but another app's could, and the scratch session would show it without using it up.
        if (data["deleted"] as? Bool) != true, (data["type"] as? String) == "image",
           (data["viewOnce"] as? Bool) != true {
            self.scratch = ScratchCard.parse(data["scratch"])
        }
        // Bold spans, opened like the text when sealed; checked against the text's length.
        // In a 1:1 only a sealed one over sealed text (owner 2026-11-11, the hardening above).
        if let raw = data["fmt"] as? String, !raw.isEmpty,
           !cid.contains("_") || (raw.hasPrefix("enc1:") && rawText.hasPrefix("enc1:")) {
            let clear = crypto.decrypt(raw, cid: cid, authorId: data["authorId"] as? String ?? "")
            self.boldSpans = TextFormat.spans(TextFormat.parse(clear, length: (decrypted as NSString).length))
            let links = TextFormat.parseLinks(clear, length: (decrypted as NSString).length)
            self.linkSpans = links.isEmpty ? nil : links
        }
        self.pollClosed = data["pollClosed"] as? Bool ?? false
        self.uploading = data["uploading"] as? Bool ?? false
        self.albumSizes = (data["albumSizes"] as? [[Double]]) ?? []
        self.clientId = data["clientId"] as? String
        self.enc = (data["enc"] as? [String: Any]).flatMap(EncMeta.init(map:))
        // Sealed like `fwd` in a 1:1 and an end-to-end group (bug 3); a clear key (older builds, a
        // plain group or channel) still reads. "<key>.<size>": the size binds it to the file (bug 4).
        let originAuthor = data["authorId"] as? String ?? ""
        let originClaim = MediaOrigin.open(data["origin"], cid: cid, authorId: originAuthor, crypto: crypto)
        self.origin = originClaim?.key
        self.originSize = originClaim?.size
        // Each reaction is sealed by ITS reactor (the map key), so decrypt with that uid as
        // the author — group reactions (encg1) need it; 1:1 ignores authorId. Skip sentinels
        // (…, 🔒) so a not-yet-decryptable or tampered reaction never renders as a garbage pill.
        self.reactions = (data["reactions"] as? [String: String])?
            .reduce(into: [String: String]()) { acc, kv in
                let e = crypto.decrypt(kv.value, cid: cid, authorId: kv.key)
                if !e.isEmpty, e != "…", e != "🔒" { acc[kv.key] = e }
            } ?? [:]
        self.mentions = data["mentions"] as? [String] ?? []
        self.viewOnce = data["viewOnce"] as? Bool ?? false
        self.consumed = data["consumed"] as? Bool ?? false
        self.held = data["held"] as? Bool ?? false
        self.album = (data["album"] as? [[String: Any]])?.compactMap { d in
            guard let url = d["imageUrl"] as? String,
                  let enc = (d["enc"] as? [String: Any]).flatMap(EncMeta.init(map:)) else { return nil }
            let itemClaim = MediaOrigin.open(d["origin"], cid: cid, authorId: originAuthor, crypto: crypto)
            return AlbumItem(imageUrl: url, enc: enc,
                             width: SafeNum.double(d["width"], in: 1...100_000) ?? 1,   // H-45
                             height: SafeNum.double(d["height"], in: 1...100_000) ?? 1,
                             kind: d["kind"] as? String ?? "image",
                             videoUrl: d["videoUrl"] as? String,
                             videoEnc: (d["videoEnc"] as? [String: Any]).flatMap(EncMeta.init(map:)),
                             duration: MediaDuration.clean((d["duration"] as? NSNumber)?.doubleValue) ?? 0,
                             origin: itemClaim?.key, originSize: itemClaim?.size)
        } ?? []
        // A playlist's songs (see `tracks`): the `kind: "audio"` items, which the photo reader above
        // has already passed over because they carry no `imageUrl`. Names are sealed per song in a
        // 1:1 exactly like a document's own (`fileNameEnc`), with the plain stand-in kept.
        // The send sheet (owner 2026-11-21) adds the typed `title` / `artist` to each item and the
        // playlist's `listName` to the first, all sealed like the caption; a seal that does not open
        // reads as not renamed. One item alone is a single song's renamed title, not a playlist.
        if type == "file", let items = data["album"] as? [[String: Any]] {
            let author = data["authorId"] as? String ?? ""
            func opened(_ v: Any?) -> String? {
                guard let sealed = v as? String, !sealed.isEmpty else { return nil }
                let clear = crypto.decrypt(sealed, cid: cid, authorId: author)
                return (clear.isEmpty || clear == "…" || clear == "🔒") ? nil : clear
            }
            let audio = items.filter { $0["kind"] as? String == "audio" }
            let songs: [Track] = audio.map { d in
                var name = d["fileName"] as? String ?? "Audio"
                if let clear = opened(d["fileNameEnc"]) { name = clear }
                return Track(url: d["fileUrl"] as? String ?? "",
                             enc: (d["enc"] as? [String: Any]).flatMap(EncMeta.init(map:)),
                             fileName: name,
                             fileSize: (d["fileSize"] as? NSNumber)?.intValue ?? 0,
                             title: opened(d["title"]), artist: opened(d["artist"]))
            }
            if songs.count >= 2 {
                tracks = songs
                if let raw = audio.first?["listName"] as? String { listName = opened(raw) ?? "" }
            } else if let only = songs.first {
                songTitle = only.title
                songArtist = only.artist
            }
        }
        // ⛔ A ONE-ITEM ALBUM IS THE PHOTO OR VIDEO IT HOLDS — owner, 2026-08-28 and again
        // 2026-09-26: send two, cancel one, and the survivor drew beside a BLANK tile, because the
        // mosaic is built for two and up and a lone tile leaves its partner empty. The sender used
        // to rewrite the document into a photo and the rules refused that write (see
        // `ChatService.sendAlbum`); the mixed-album path never tried. Read here instead, once, for
        // every send path and every phone: the fields the readers already consult become the
        // item's own, `isAlbum` turns false, and the message is a plain picture from here on. An
        // album still uploading is left alone — its tiles are not in yet.
        if type == "album", album.count == 1, !uploading, let only = album.first {
            album = []
            albumSizes = []
            if only.isVideo, let clip = only.videoUrl, let clipEnc = only.videoEnc {
                type = "video"
                videoUrl = clip
                enc = clipEnc            // a video's `enc` is the clip's key; the poster has its own
                thumbUrl = only.imageUrl
                thumbEnc = only.enc
                if only.duration > 0 { duration = only.duration }
            } else {
                type = "image"
                imageUrl = only.imageUrl
                enc = only.enc
            }
            width = only.width
            height = only.height
            origin = only.origin
            originSize = only.originSize
        }
        if type == "sticker" {
            stickerPack = data["stickerPack"] as? String
            stickerId = data["stickerId"] as? String
            stickerEmoji = data["emoji"] as? String
            // The sealed `text` of a built-in sticker is its emoji too (StickerSend). Read from there
            // when the plain field is missing, so a send that stops writing the plain copy in a 1:1
            // (audit L13) still labels the sticker here. Sentinels and the marker are not an emoji.
            if (stickerEmoji ?? "").isEmpty, !text.isEmpty, text.count <= 8, text != "…", text != "🔒",
               text != StickerSend.oldBuildMarker {
                stickerEmoji = text
            }
            stickerAnimated = data["animated"] as? Bool
            stickerWire = StickerWire(data: data, pack: stickerPack)   // 2026-12-01, nil on older ones
            // The sealed `text` is only what an OLDER build shows instead (StickerSend), never a
            // caption: dropped here so Copy, Edit, search and previews never see it.
            text = ""
        }
        if let m = data["storyMention"] as? [String: Any], let sid = m["id"] as? String, !sid.isEmpty {
            self.storyMention = StoryMentionRef(id: sid, thumbUrl: m["thumb"] as? String ?? "")
        }
        if let r = data["replyTo"] as? [String: Any] {
            self.replyTo = ReplyRef(
                id: r["id"] as? String ?? "",
                authorId: r["authorId"] as? String ?? "",
                // The reply snippet was sealed by the ENCLOSING message's sender, so decrypt
                // with that author (group). 1:1 ignores authorId (symmetric cid-pair key).
                text: crypto.decrypt(r["text"] as? String ?? "", cid: cid, authorId: data["authorId"] as? String ?? ""),
                isStatus: r["isStatus"] as? Bool ?? false,
                storyThumbUrl: r["storyThumb"] as? String,   // plaintext story URL, no decrypt
                isReaction: r["isReaction"] as? Bool,
                rootId: (r["rootId"] as? String).flatMap { $0.isEmpty || $0.count > 128 ? nil : $0 }
            )
        }
        if let ts = data["createdAt"] as? Timestamp {
            self.createdAt = ts.dateValue()
            self.hasServerTime = true
        } else {
            // Still in flight. Dated with this phone's clock so nothing is ever undated, and flagged so
            // the ordering knows this is not the server speaking.
            self.createdAt = Date()
        }
        // Written by the server, never by us — see the property's own note.
        if let ts = data["expiresAt"] as? Timestamp { self.expiresAt = ts.dateValue() }
        // H-48: the sender's clock, so only a finite time inside 2000...2100 is kept.
        if let raw = (data["clientTs"] as? NSNumber)?.doubleValue, let ms = SafeDate.ms(raw) {
            self.clientTs = Date(timeIntervalSince1970: ms / 1000)
        }
        // Sealed for keys this phone does not hold (owner 2026-11-10, see `sealUnreadable`). The text
        // answers for most messages; a photo, video, voice note or file without a caption is asked
        // about its file key. A group message with no wrap for me is `notForMe`, a different case.
        // A built-in sticker is not: its art is a plain pack reference and still draws. A sticker I
        // made ("mine") is its own sealed file, asked about like a caption-less photo (L-36).
        // L-36: "🔒" counts only when the seal really did not open; typed "🔒" words are a message.
        if !notForMe, !deleted {
            if type == "sticker" {
                if stickerPack == "mine", crypto.fileSealUnreadable(enc, cid: cid) {
                    self.sealUnreadable = true
                }
            } else if decrypted == "🔒" {
                if crypto.sealedTextLocked(rawText, cid: cid, authorId: data["authorId"] as? String ?? "") {
                    self.sealUnreadable = true
                }
            } else if decrypted.isEmpty, crypto.fileSealUnreadable(enc ?? album.first?.enc ?? thumbEnc, cid: cid) {
                self.sealUnreadable = true
            }
        }
        // A released key just arrived for one of this message's files: a photo or clip marked
        // "sent before you joined" can open now, so its permanent failure is lifted.
        if !freshKeys.isEmpty {
            var media: [(url: String, enc: EncMeta?, itemId: String)] = [
                (imageUrl ?? "", enc, id), (videoUrl ?? "", enc, id), (audioUrl ?? "", enc, id),
                (fileUrl ?? "", enc, id), (thumbUrl ?? "", thumbEnc, id),
                (linkPreview?.imageUrl ?? "", linkPreview?.imageEnc, id),
            ]
            for (i, it) in album.enumerated() {
                media.append((it.imageUrl, it.enc, "\(id)-\(i)"))
                if let v = it.videoUrl { media.append((v, it.videoEnc, "\(id)-\(i)")) }
            }
            let hits: [[String]] = media.compactMap { m in
                guard !m.url.isEmpty, let n = m.enc?.n, let d = Crypto.looseBase64(n),
                      freshKeys.contains(d) else { return nil }
                return [m.url, m.itemId]
            }
            if !hits.isEmpty {
                Task { @MainActor in
                    for h in hits { MediaDownloads.shared.clearUnreadable(h[0], itemId: h[1]) }
                }
            }
        }
        // Which file each media slot of this message is, for the cache by origin (owner 2026-11-15).
        MediaOrigin.note(self)
    }
}

/// ⛔ ROLE — owner 2026-10-18. A member's tag in one group: a few words and, if wanted, one emoji
/// in front. The second reference app's limits (MemberLabelViewController.swift:89, 24 glyphs; :479,
/// never an emoji alone). Stored at `roles.{uid}` = {text, emoji?}; firestore.rules checks the shape.
struct GroupRole: Equatable, Hashable {
    var text: String
    var emoji: String?
    /// One of `GroupRole.colors` (owner 2026-10-20: "I can add a colour to a tag"), nil = plain grey.
    var color: String? = nil

    /// The eight tag colours, by the name the rules accept, in the order the editor shows them.
    static let colors: [(name: String, rgb: UInt)] = [
        ("grey", 0x8E8E93), ("blue", 0x2392FE), ("green", 0x22A55B), ("teal", 0x14B8A6),
        ("orange", 0xF59E0B), ("red", 0xEF4444), ("pink", 0xEC4899), ("purple", 0x8B5CF6),
    ]
    static func rgb(_ name: String?) -> UInt? {
        guard let name, name != "grey" else { return nil }
        return colors.first { $0.name == name }?.rgb
    }

    /// The longest text. Counted in UTF-16 units, which is never fewer than the characters the
    /// rules' `size()` counts, so what the editor lets through the server lets through too.
    static let maxText = 24
    /// An emoji is one character to the eye but may be several underneath (a flag, a skin tone, a
    /// family): room for the longest common ones.
    static let maxEmoji = 16

    init(text: String, emoji: String?, color: String? = nil) {
        self.text = text
        self.emoji = (emoji?.isEmpty ?? true) ? nil : emoji
        self.color = GroupRole.rgb(color) == nil ? nil : color
    }

    /// From the stored map. Anything without words is no role.
    init?(_ raw: Any) {
        guard let m = raw as? [String: Any], let t = m["text"] as? String, !t.isEmpty else { return nil }
        self.init(text: t, emoji: m["emoji"] as? String, color: m["color"] as? String)
    }

    /// "🎨 Designer", or just "Designer".
    var display: String { emoji.map { "\($0) \(text)" } ?? text }

    /// Clean text as it will be saved: one line, runs of spaces made one, trimmed, cut to the limit.
    static func clean(_ raw: String) -> String {
        let one = raw.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return fit(one, max: maxText)
    }

    /// The longest prefix, whole characters only, that stays within `max` UTF-16 units.
    static func fit(_ s: String, max: Int) -> String {
        var out = ""
        for ch in s {
            if out.utf16.count + String(ch).utf16.count > max { break }
            out.append(ch)
        }
        return out
    }
}

/// 2026-10-18 group moderation: the group's `mod` map, written only by Fariin's admin panel
/// (functions-admin groupModSet / groupDisable). The ladder: a Scam / Fake `label`, then `limited`
/// (nobody new joins), `suspended` (nobody sends, joins, invites or edits; timed or until lifted),
/// `disabled` (the same, for good). The rules enforce every step; this only decides what to show.
/// A suspension whose `until` has passed reads as lifted, as the rules read it.
struct GroupMod: Equatable, Hashable {
    var state: String = "ok"
    var reason: String = ""
    var label: String = ""        // "", "scam" or "fake"
    var untilMillis: Double = 0   // 0 = no end date (only meaningful while suspended)
    var notice: String = ""       // the short public text members see

    init(data: [String: Any]?) {
        guard let d = data else { return }
        let s = d["state"] as? String ?? "ok"
        state = ["ok", "limited", "suspended", "disabled"].contains(s) ? s : "ok"
        reason = d["reason"] as? String ?? ""
        let l = d["label"] as? String ?? ""
        label = ["scam", "fake"].contains(l) ? l : ""
        untilMillis = ((d["until"] as? Timestamp)?.dateValue().timeIntervalSince1970 ?? 0) * 1000
        notice = String((d["notice"] as? String ?? "").prefix(200))
    }

    /// ⛔ UNAVAILABLE (owner 2026-10-26, the reference app's blocked group): suspended and not yet
    /// over, or disabled, by Fariin. Nothing to read, send, call, edit or add; only Leave. A group its
    /// owner ended is NOT this (its history stays).
    func locksGroup(now: Date = Date()) -> Bool {
        if state == "disabled" { return true }
        guard state == "suspended" else { return false }
        return untilMillis <= 0 || untilMillis > now.timeIntervalSince1970 * 1000
    }

    /// Nobody may send here right now (suspended and not yet over, disabled, or ended by its owner).
    func blocksSending(now: Date = Date()) -> Bool {
        if state == "disabled" || state == "ended" { return true }
        guard state == "suspended" else { return false }
        return untilMillis <= 0 || untilMillis > now.timeIntervalSince1970 * 1000
    }

    /// Nobody new comes in (audit 2026-10-26 item 5): `limited`, or closed as `blocksSending` reads it.
    /// The rules refuse a member add for each (firestore.rules, the group mod ladder).
    func takesNoNewMembers(now: Date = Date()) -> Bool { state == "limited" || blocksSending(now: now) }

    /// The sentence in place of the message bar. The server's own notice when it wrote one, else
    /// a plain line from the reason, with the end date of a timed suspension.
    var noticeText: String {
        if state == "ended" { return "This group has ended." }
        var text = notice
        if text.isEmpty {
            let why: String
            switch reason {
            case "spam": why = "spam"
            case "scam": why = "scams or fraud"
            case "copyright": why = "copyright complaints"
            case "fake": why = "impersonation"
            case "abuse": why = "abuse or violence"
            case "adult": why = "adult content"
            case "illegal": why = "illegal content"
            default: why = "breaking the Fariin rules"
            }
            text = state == "disabled" ? "This group was closed for \(why)." : "This group is suspended for \(why)."
        }
        if state == "suspended", untilMillis > 0 {
            let until = Date(timeIntervalSince1970: untilMillis / 1000)
            text += " Until " + until.formatted(date: .abbreviated, time: .shortened) + "."
        }
        return text
    }
}

/// ⛔ EVERY CHANNEL THIS DEVICE HAS SEEN, NOT ONLY THE CHAT LIST'S (owner 2026-10-29 audit U1).
/// `Conversation.Right.isChannel(cid)` looked only in the chat list, so a visitor, or someone who
/// had just unfollowed, got group words on a channel ("This group is unavailable"). Each decoder
/// that reads `channel: true` notes the id here. A channel never turns back into a group, so ids
/// are only added. Locked because conversation docs are decoded off the main thread too.
/// My own follow (+1) or leave (−1) on a channel, shown until the channel's `followerCount` moves
/// (the server batches it once a minute). Keyed by channel, with the count it was made against:
/// once the count is anything else, the server has it and the bias is dropped. Any thread.
/// Bumped whenever my follow or unfollow changes a channel's shown count, so every page that reads
/// the count redraws at once: the count itself lives in a lock-guarded dictionary nothing observes
/// (owner 2026-10-30: the header kept the old number until something else happened to redraw it).
@Observable final class ChannelCountTick {
    static let shared = ChannelCountTick()
    var n = 0
    static func bump() { DispatchQueue.main.async { shared.n &+= 1 } }
}

enum ChannelCountBias {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var bias: [String: (base: Int?, delta: Int)] = [:]   // guarded by `lock`

    /// ⛔ MY CHANGES ADD UP UNTIL THE SERVER'S NUMBER MOVES (owner 2026-10-30: follow, unfollow,
    /// follow again inside a minute and the channel said 2 where 3 was right). It kept only the LAST
    /// change, and a follow made from the search page, where the channel's live count is not known
    /// yet, kept nothing at all. Now the changes against one stored count are summed (one person, so
    /// -1...+1), and a change made before the count is known takes the count it first sees as base.
    static func note(_ cid: String, base: Int?, delta: Int) {
        guard !cid.isEmpty else { return }
        lock.withLock {
            taps[cid] = max(-1, min(1, (taps[cid] ?? 0) + delta))
            if let b = bias[cid], base == nil || b.base == nil || b.base == base {
                bias[cid] = (b.base ?? base, max(-1, min(1, b.delta + delta)))
            } else {
                bias[cid] = (base, delta)
            }
        }
        ChannelCountTick.bump()
    }

    /// The server's own word, from its answer to my follow or unfollow: the stored count and what the
    /// count buffer will add to it (mine included). Replaces any guess, so it never depends on which
    /// copy of the channel this phone happened to see first (owner 2026-10-30).
    static func set(_ cid: String, stored: Int, pending: Int) {
        guard !cid.isEmpty else { return }
        lock.withLock { bias[cid] = (stored, pending); known[cid] = max(0, stored + pending); taps[cid] = 0 }
        ChannelCountTick.bump()
    }

    /// ⛔ THE LATEST FOLLOWER NUMBER THE SERVER GAVE, FROM ANY ANSWER (owner 2026-10-30: left a
    /// channel, came back as a visitor and it said 3, followed and it said 4 then 3). A visitor page
    /// used the preview saved before I left. Every follow / unfollow answer and every fresh preview
    /// writes here (followers only, the buffer's pending included); the newest write wins, and the
    /// visitor pages show this plus the admins.
    nonisolated(unsafe) private static var known: [String: Int] = [:]   // guarded by `lock`
    /// My follow / unfollow taps since the server last answered (one person: -1...+1). Cleared by
    /// each answer, which already counts them.
    nonisolated(unsafe) private static var taps: [String: Int] = [:]   // guarded by `lock`
    static func noteKnown(_ cid: String, followers: Int) {
        guard !cid.isEmpty else { return }
        // ⛔ A PREVIEW THAT DOES NOT HAVE MY TAP YET KEEPS IT (owner 2026-10-31, his recording: Follow,
        // 3 → 4 → 3 → 4). The preview fetched again right after the tap carried the same number as
        // before it, and clearing `taps` here took my +1 away until the follow's own answer put it
        // back. Only a number that moved means the server has counted me.
        lock.withLock {
            let prev = known[cid]
            if prev == nil || prev != max(0, followers) { taps[cid] = 0 }
            known[cid] = max(0, followers)
        }
        ChannelCountTick.bump()
    }
    /// What a visitor page shows: the newest known followers (plus my change still on its way) and
    /// the admins, else the preview's own total.
    static func visitorCount(_ cid: String, memberCount: Int, followerCount: Int) -> Int {
        _ = ChannelCountTick.shared.n
        let k: Int? = lock.withLock { known[cid] }
        let admins = max(0, memberCount - followerCount)
        let t: Int = lock.withLock { taps[cid] ?? 0 }
        guard let k else { return max(0, memberCount + t) }
        return max(0, k + t) + admins
    }

    /// My change not yet tied to a stored count (a follow tapped while the channel is still shown from
    /// its search preview, guest mode): the guest header adds it, so the number moves at the tap.
    static func pendingDelta(_ cid: String) -> Int {
        _ = ChannelCountTick.shared.n
        return lock.withLock { (bias[cid].map { $0.base == nil ? $0.delta : 0 }) ?? 0 }
    }

    /// The followers to show: the stored count, plus my change while the count is still the old one.
    static func adjusted(_ cid: String, _ count: Int) -> Int {
        lock.withLock {
            guard let b = bias[cid] else { return count }
            guard let base = b.base else {
                bias[cid] = (count, b.delta)   // first sight of the count since my change: that is the base
                return max(0, count + b.delta)
            }
            if base == count { return max(0, count + b.delta) }
            // ⛔ A COPY THAT ALREADY COUNTS MY CHANGE IS NOT "THE BATCH LANDED" (owner 2026-10-31,
            // his recording: left, came back as a visitor and it said 4 where 3 was right, then 5 at
            // Follow). The previews carry stored + pending, so reading one dropped the -1 and the
            // stored copy still saying 3 then drew 3 + its admin. Keep it for the stored copies.
            if count == base + b.delta { return max(0, count) }
            bias[cid] = nil   // the batch landed: the server's number has it
            return count
        }
    }
}

enum KnownChannels {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var ids: Set<String> = []   // guarded by `lock`
    static func note(_ id: String) {
        guard !id.isEmpty else { return }
        lock.withLock { _ = ids.insert(id) }
    }
    static func contains(_ id: String) -> Bool { lock.withLock { ids.contains(id) } }
}

struct Conversation: Identifiable, Equatable, Hashable {
    let id: String            // cid ("uidA_uidB")
    var users: [String]
    var names: [String: String]
    var photos: [String: String]
    /// Per-member TALL header photo, mirroring `photos`. Carried on the conversation for the same
    /// reason the avatar is: a profile has to know on its FIRST frame whether it has one to draw,
    /// and a value fetched from the user document arrives after the page is already on screen.
    var posters: [String: String]
    var lastMessageCipher: String
    var lastImageUrl: String?          // last message's image (when it's a photo) → list thumbnail
    var lastImageEnc: EncMeta?         // enc meta to decrypt that thumbnail
    /// An album's first photos (up to 3) for the list's overlapped stack (owner, 2026-10-04).
    /// Belongs to the current summary only while its first entry is `lastImageUrl`.
    var lastImages: [ListThumb] = []
    struct ListThumb: Hashable { let url: String; let enc: EncMeta }
    var lastSender: String            // uid of who sent the last message ("" if unknown)
    /// The newest message is a forward (owner 2026-11-14, shared with Android and the server): a clear
    /// line's mark is read in `init`; a sealed line's mark is read off the opened words by the row.
    var lastForwarded = false
    /// A follower's channel row: the server's `postPreview.kind` ("article" for an article post, ""
    /// when the preview carries no kind). nil = not a follower preview (an admin's row reads
    /// `lastMessage`), or the preview is not known. The list shows the article look only on
    /// "article" here, so a plain post whose words start "Article: " stays a plain post.
    var postPreviewKind: String? = nil
    /// "↪ " starts the chat-list line of a forwarded message.
    static let forwardMark = "\u{21AA} "
    /// The line without the mark, or nil when it has none. The mark alone = a forward with no words.
    static func stripForwardMark(_ line: String) -> String? {
        if line.hasPrefix(forwardMark) { return String(line.dropFirst(forwardMark.count)) }
        if line == "\u{21AA}" { return "" }
        return nil
    }
    var unreadCount: [String: Int]
    /// Replies to each member's messages since they last read the group, server-written
    /// (onNewMessage, owner 2026-10-30): the chat row's reply sign. See `hasUnreadReply`.
    var replyUnread: [String: Int] = [:]
    var typing: [String: Bool]
    /// Seconds since 1970 each person's typing/recording flag was last refreshed (when known).
    var typingAt: [String: Double] = [:]
    /// Is `uid`'s typing or recording flag recent? Senders refresh it every few seconds while it
    /// is on, so one older than 25 s was left behind (an app killed, an account signed out).
    func activityFresh(_ uid: String) -> Bool {
        guard let at = typingAt[uid], at > 0 else { return true }   // an older build: the 15 s row clock decides
        return Date().timeIntervalSince1970 - at < 25
    }
    // Voice-note recording rides the SAME "typing" field, as a string value ("audio-<seconds>")
    // instead of a Bool — old clients' boolMap reads it as not-typing and shows nothing.
    var recording: [String: Bool]
    /// "sending a photo…" (owner 2026-11-14): who is uploading what, uid -> "photo" / "video" / "file",
    /// from the same typing field ("photo-<s>" etc.). Fresh-checked with `activityFresh` like the others.
    var sending: [String: String] = [:]
    // Stable digest of the RAW typing map. Recording's 10s refresh changes the value string without
    // changing the parsed Bools — the chat list's 15s self-clear restarts on THIS, so a live
    // recording never ages out while a crashed sender's stuck flag does.
    var typingRawKey: String
    var mutedBy: [String: Double]      // expiry in ms
    var pinnedBy: [String: Bool]
    var archivedBy: [String: Bool]
    var clearedAt: [String: Double]    // delete-for-me, ms
    // ⚠️ 2026-09-26: THE OLD, SHARED COPY OF A BLOCK, read only until `BlockList.migrate` moves it
    // to the owner's private list and deletes it here. Nothing writes these any more. Ask
    // `isBlockedByMe` / `BlockList`, never these maps directly.
    var blockedBy: [String: Bool]
    var blockedAt: [String: Double]    // when each user blocked (ms) — hides later messages
    var blockClearedAt: [String: Double] = [:]   // when each user unblocked (ms)
    var pinOrder: [String: Double]     // per-user manual order for pinned chats
    /// uid → the createdAt (ms) of the NEWEST voice note that person has played. A watermark, not a
    /// per-message flag, for the same reason `lastRead` is one: one small field on a document the chat
    /// already listens to, instead of a write against every message. See `voicePlayedByOther`.
    var lastPlayedVoice: [String: Double]
    /// 2026-09-25 delivered ticks: per member, the `updatedAt` (ms) their phone confirmed it had.
    var delivered: [String: Double]
    /// uid -> when that member last READ the chat (ms, from the `lastRead` server timestamps). Written
    /// only while their Read Receipts are on (`ChatService.markRead`), so it is the receipt itself.
    var lastRead: [String: Double] = [:]
    /// The newest message was held by a block on the recipient's side (server-written). Its sender
    /// keeps one tick in the list, whatever `delivered` / `unreadCount` say after an unblock.
    var lastHeld: Bool
    /// 2026-09-24 decision D13: Mark as Unread is its own per-user flag, not a sign on `unreadCount`.
    /// uid → true while that member has marked the chat unread by hand; cleared when they open it.
    var markedUnread: [String: Bool]
    var pinnedMessageId: String        // a pinned message in this chat ("" = none)
    var disappearSeconds: Int          // auto-delete timer (0 = off), shared by both members
    /// When the newest message falls due on the timer (server-written beside `expiresAt` on the
    /// message, 2026-10-07). The chat list burns a CLOSED chat on it; see ConversationsRepository.
    var lastExpiresAt: Date? = nil
    /// Restricted chat (owner, 2026-10-03). Shared by both members, like the timer: either may set
    /// them and they bind both. See `ChatRestrictions`.
    var noScreenshots = false
    var noForwarding = false
    var noSaving = false
    /// uid → true for each person who has switched Restricted Chat on for this chat.
    var restrictedBy: [String: Bool] = [:]
    /// A pending request to turn it off (the reference app's consent step): who asked, and when.
    var restrictRequestBy: String?
    var restrictRequestAt: Date?
    var convType: String              // "group" = group chat; "" / "direct" = 1:1
    var title: String                  // group name (groups only)
    var groupDescription: String       // group description / "about" (groups only)
    var avatarUrl: String?             // group photo (groups only)
    var admins: [String]               // uids allowed to manage the group
    var createdBy: String              // uid of the group creator (owner)
    var createdAt: Date?               // when the group was created
    var onlyAdminsSend: Bool           // announcement mode: only admins may send (groups)
    var membersCanAdd: Bool            // group: non-admins may add members (default false)
    var membersCanEditInfo: Bool       // group: non-admins may edit name/photo/desc (default false)
    var onlyAdminsCall = false         // group: only admins may START a call (joining stays open)
    /// owner 2026-10-27 (the founder): the group's profile hides its members, count, admins and
    /// Owner label from everyone but Fariin staff. Set only by staff (functions-groups
    /// setGroupHideMembers; the rules keep phones off it). Messages are unchanged.
    var hideMembers = false
    /// A channel (2026-10-28): a group with a hat. Set once by the server (functions-groups
    /// makeChannel), never by a phone. Admins are in `users`; followers are NOT (they live in
    /// conversations/{cid}/followers, mirrored in users/{me}/channels for my list).
    var isChannel = false
    var followerCount = 0
    /// Posts so far (server, onNewMessage). A follower's unread is this minus `followerRead`.
    var postCount = 0
    /// The numbers of posts deleted lately (server). They stay in `postCount`, which followers' read
    /// marks are counted against, so they are left out of the unread sum here.
    var deletedPostSeqs: [Int] = []
    /// Mine as a follower, from users/{me}/channels/{cid} (ChannelFollows), nil when I am not one.
    var followerRead: Int?
    var followerMuted = false
    /// When that mute ends (ms), 0 = always (audit E7: the list asks the clock, not a copy).
    var followerMutedUntil: Double = 0
    var followerPinned = false
    var followerArchived = false
    /// When I followed this channel, ms (`ChannelFollows`, from my follow entry's `at`); 0 otherwise.
    var followedAtMillis: Double = 0
    /// Admins' names under their posts (Channel Settings > Sign Posts).
    var signPosts = false
    /// A channel's reactions (2026-10-29): "all", "some" (only `reactList`, up to 6) or "off".
    var reactMode = "all"
    var reactList: [String] = []
    /// group: what members may send (2026-10-20), `memberSend` {photos, videos, voice, files,
    /// stickers, gifs, links, polls, location}; a missing key = allowed. firestore.rules
    /// `memberSendOk` enforces it.
    var memberSend: [String: Bool] = [:]
    /// group: seconds a member waits between messages (2026-10-20), 0 = off. Admins never wait.
    var slowModeSeconds: Int = 0
    /// ⛔ CHAT HISTORY FOR NEW MEMBERS (owner 2026-10-20): when it was set to Hidden (ms, 0 = Visible).
    /// Someone who joins after that sees the chat from the moment they came in, like a new group.
    var hideHistoryAt: Double = 0
    /// When each member came in (ms), written by the server (functions-groups stampMemberSince).
    var memberSince: [String: Double] = [:]

    /// Where `uid`'s chat starts: their join time when they came in after history was hidden,
    /// nil (everything) otherwise, including for anyone who joined before it was hidden.
    func historyStart(for uid: String) -> Date? {
        guard isGroup, hideHistoryAt > 0, let since = memberSince[uid], since >= hideHistoryAt else { return nil }
        return Date(timeIntervalSince1970: since / 1000)
    }
    var membersCanShareLink = false    // group: non-admins see Share and the QR of the invite link (owner 2026-10-19)
    /// 2026-10-19 groups v2 (owner): the group's document says `e2ee == false`, so its new messages
    /// are NOT end-to-end encrypted (ChatService.groupIsPlain). Server-written; false for every 1:1.
    var e2eeOff = false
    /// 2026-10-19 groups v2: written beside a member's PLAIN text in such a group, `plainTag` of that
    /// `lastMessage`. A notice ("X added Y") is plain words too and does not write it, so the list can
    /// still tell "Ayaan: hello" from a notice: the tag matches only the text it was written with.
    var lastPlainTag: String?

    /// A short, stable fingerprint of a summary line (FNV-1a, 64 bits). Not a secret and not a
    /// security check, only "is this still the line the tag was written for".
    static func plainTag(_ s: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    /// The newest line is a member's own words, sent in the clear in a group that switched.
    var lastIsPlainText: Bool {
        guard let t = lastPlainTag, !t.isEmpty, !lastMessageCipher.isEmpty else { return false }
        return t == Conversation.plainTag(lastMessageCipher)
    }
    /// ⛔ ROLE — owner 2026-10-18: uid → the short tag an ADMIN gives a member ("🎨 Designer"),
    /// shown beside their name in the group's bubbles, the members list and their card. Groups only.
    /// Replaces the self-set Member Label of the same day (`memberLabels`, never shipped).
    var roles: [String: GroupRole] = [:]
    /// owner 2026-10-18: the group's SHARED wallpaper (`ChatWallpaper.stored`, or "u:<download
    /// link>" for a photo). Set by whoever may change group info; beats each phone's own pick.
    /// nil = never set, so every phone keeps its own. Groups only; a 1:1 never carries it.
    var groupWallpaper: String? = nil
    /// owner 2026-11-19, Fariin Plus `sharedWallpaper`: the wallpaper one person set for BOTH people
    /// in a one-to-one chat (see `PairWallpaper`). Server-written only. nil = none, and every
    /// phone keeps its own as before. One-to-one chats only; a group never carries it.
    var pairWallpaper: PairWallpaper? = nil
    /// 2026-10-19 groups v2: a PUBLIC group has an @name in the same namespace as people, so it can be
    /// found in global search and opened from fariin.com/<name>. Written only by the server
    /// (functions-username setGroupUsername); "" and false for a private group and every 1:1.
    var isPublic = false
    var publicName = ""
    // Per-flag admin rights (the reference app model): uid → granted right slugs. An admin with NO entry
    // has ALL rights (legacy behaviour); the owner (createdBy) always has all. See Conversation.Right.
    var inviteCode: String             // group's current primary invite-link code ("" = none)
    /// H-66: the server's word on whether the group has a primary link, without the code itself
    /// (the code comes from getShareLink). nil from a server that does not write it yet.
    var inviteOn: Bool? = nil
    /// The group has a primary invite link: `inviteOn`, else the old copied code.
    var hasInviteLink: Bool { inviteOn ?? !inviteCode.isEmpty }
    var adminRights: [String: [String]]
    // owner 2026-10-18: admin uid → the admin who promoted them. Only that admin (or the owner) may
    // change their rights or demote them. Missing = the owner's appointment (or from before this).
    var adminBy: [String: String] = [:]
    // Per-member restrictions (the reference app bannedRights): uid → restricted flags + an auto-expiring
    // `until` timestamp (ms). Empty flags or a past `until` = no restriction. See Conversation.Restrict.
    var restrictedFlags: [String: [String]]
    var restrictedUntil: [String: Double]
    var lastReactionEnc: String?       // sealed emoji of the newest reaction (list preview)
    /// Sealed words for the message that reaction was on ("Voice message", the start of a text),
    /// so the list can say what was reacted to. Nil on reactions from before 2026-09-26.
    var lastReactionToEnc: String?
    /// The pictures the reaction was on, up to three (owner, 2026-10-03). Empty for text, and for
    /// reactions written before this existed.
    var lastReactionToImages: [ReactionThumb] = []
    var lastReactionBy: String         // who reacted ("" = none)
    var lastReactionToAuthor: String   // author of the reacted-to message
    var lastReactionAtMillis: Double   // 0 = none; previewed only while newer than updatedAt
    var updatedAtMillis: Double
    // MESSAGE REQUESTS. `startedBy` is who opened this 1:1; `accepted` is whether the other person
    // has answered. A conversation with NO `startedBy` predates the request system and is accepted —
    // otherwise every chat anyone already has would turn into a pending request overnight, which is
    // the one thing this must never do. Groups never carry it.
    var startedBy: String
    var accepted: Bool
    /// HOW this conversation came to be accepted: "pin" when somebody opened it with the owner's
    /// Chat Key, empty for the ordinary route (a reply, or Accept on a request). Written by
    /// `verifyChatPin` and read only to tell the owner — see `ContactInfoView` (audit S4).
    var acceptedVia: String
    /// The uid of whoever typed the key, when `acceptedVia` is "pin". Empty otherwise.
    /// 2026-10-10: also stamped by the server (onRequestAccepted) for an ordinary Accept: the uid
    /// of the person who accepted the request.
    var acceptedBy: String
    /// 2026-10-10: when the request was accepted (server stamp, onRequestAccepted). 0 = unknown.
    var acceptedAtMillis: Double
    /// owner 2026-10-21: this 1:1's first message went while Message Requests were OFF for the
    /// person written to (set once, with that message, and only then; the rules check it). Such a
    /// chat stays an ordinary chat if the switch comes back on (`MessageRequests.stance`), though
    /// friendship still begins at Accept or a reply (`rawStance` ignores it).
    var reqOff: Bool = false
    /// owner 2026-10-21: who last used Remove Friend on this chat (`MessageRequests.unfriend`). Tells
    /// "I removed them and wait for their knock" apart from "they opened this and never wrote".
    var unfriendedBy: String = ""
    /// owner 2026-10-18: members whose account was deleted for good. Written only by the server's
    /// purge (kpurgeOne, functions-loginalert), which also renames them to "Deleted Account" in
    /// `names`. Empty during the 30-day grace period: only a finished deletion lands here.
    var deletedUsers: [String] = []
    /// owner 2026-10-18: people removed from the group (ChatService.removeGroupMember). They cannot
    /// rejoin by link while listed; Removed Users in Group Settings lets one back.
    var bannedUids: [String] = []
    /// 2026-10-18 group moderation: where Fariin's moderators have put the group (`mod`, written
    /// only by the admin panel; the rules refuse any phone's write). See `GroupMod`.
    var groupMod: GroupMod = GroupMod(data: nil)
    /// 2026-10-18: the group's verified badge (`verified`, admin panel only).
    var groupVerified: Bool = false
    /// A channel with replies turned off for every post (`repliesOff`, set by `setReplies`).
    var repliesOff: Bool = false
    /// A channel whose Quotes switch is off (`quotesOff`, set by `setChannelQuotes`, owner 2026-11-07):
    /// its posts can't be quoted (the server refuses; the menu hides Quote).
    var quotesOff: Bool = false
    /// A group whose owner or admins turned Bubble styles off (`bubbleStylesOff`, server-written,
    /// owner 2026-11-07): every message in it draws as the normal bubble. Read only here.
    var bubbleStylesOff: Bool = false
    /// The badge's type (`verifiedType`, admin panel, owner 2026-10-26): the person list, gold for
    /// Business / Organization. Nil on an older badge or a type this build does not know: plain blue.
    var groupVerifiedType: Verification.Kind?
    /// The badge as it is shown: verified and no Scam / Fake label.
    var showsGroupBadge: Bool { isGroup && groupVerified && groupMod.label.isEmpty }
    /// The admin panel hid Report on this group (owner 2026-10-26: Fariin's official groups).
    var groupNoReport: Bool = false
    /// Suspended or disabled by Fariin right now (see `GroupMod.locksGroup`).
    var fariinLocked: Bool { isGroup && groupMod.locksGroup() }

    /// The label for a member whose account is gone. Same words the server writes into `names`.
    static let deletedAccountName = "Deleted Account"
    func isDeletedAccount(_ uid: String) -> Bool { !uid.isEmpty && deletedUsers.contains(uid) }

    /// `me`: the signed-in uid. Background decoders (the chat-list decode queue, the disk cache) pass
    /// the uid they were handed, so nothing here reads `AuthService` off the main thread
    /// (2026-11-11). Main-thread callers can leave it out.
    init(id: String, data: [String: Any], me signedIn: String? = AuthService.shared.uid) {
        self.id = id
        // H-43/H-44: each member once and uid-shaped, whatever another phone wrote into the list.
        self.users = SafeId.members(data["users"] as? [String] ?? [])
        self.names = data["names"] as? [String: String] ?? [:]
        self.photos = data["photos"] as? [String: String] ?? [:]
        self.posters = data["posters"] as? [String: String] ?? [:]
        self.lastMessageCipher = data["lastMessage"] as? String ?? ""
        // Stripped here, so every marker test (📷 thumbnail, voice, badges) sees the line as before.
        if let rest = Conversation.stripForwardMark(self.lastMessageCipher) {
            self.lastMessageCipher = rest
            self.lastForwarded = true
        }
        // A channel I only follow or visit (not in `users`, which is its owner and admins): the chat
        // list shows its last POST, never a notice (2026-11-06, server `postPreview`). Its notices are
        // not shown inside the channel to followers either.
        if data["channel"] as? Bool == true, let me = signedIn,
           !(data["users"] as? [String] ?? []).contains(me) {
            let pv = data["postPreview"] as? [String: Any]
            let text = (pv?["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let label: String = {
                switch pv?["type"] as? String ?? "" {
                case "image": return "📷 Photo"
                case "video": return "🎥 Video"
                case "album": return "📷 Album"
                case "audio": return "🎤 Voice message"
                case "file": return "📎 File"
                default: return ""
                }
            }()
            self.lastMessageCipher = !text.isEmpty ? text : label
            self.lastForwarded = false   // a follower's line is the post preview, never marked
            self.postPreviewKind = pv.map { ($0["kind"] as? String) ?? "" }
        }
        self.lastImageUrl = data["lastImageUrl"] as? String
        self.lastImageEnc = (data["lastImageEnc"] as? [String: Any]).flatMap(EncMeta.init(map:))
        self.lastImages = (data["lastImages"] as? [[String: Any]] ?? []).prefix(3).compactMap { d in
            guard let u = d["imageUrl"] as? String,
                  let e = (d["enc"] as? [String: Any]).flatMap(EncMeta.init(map:)) else { return nil }
            return ListThumb(url: u, enc: e)
        }
        self.lastSender = data["lastSender"] as? String ?? ""
        self.unreadCount = intMap(data["unreadCount"])
        self.replyUnread = intMap(data["replyUnread"])
        // Typing = Bool true (older builds) OR the "text-<seconds>" refresh string senders now write.
        self.typing = (data["typing"] as? [String: Any] ?? [:])
            .compactMapValues { ($0 as? Bool) == true || ($0 as? String)?.hasPrefix("text") == true ? true : nil }
        self.recording = (data["typing"] as? [String: Any] ?? [:])
            .compactMapValues { ($0 as? String)?.hasPrefix("audio") == true ? true : nil }
        self.sending = (data["typing"] as? [String: Any] ?? [:]).compactMapValues { v -> String? in
            guard let s = v as? String else { return nil }
            return ["photo", "video", "file"].first { s.hasPrefix($0 + "-") }
        }
        // When each flag was last refreshed ("text-<seconds>" / "audio-<seconds>"); a Bool from an
        // older build has no time (0). See `activityFresh` (owner 2026-10-29, a flag left on by a
        // sign-out showed "typing…" for minutes).
        self.typingAt = (data["typing"] as? [String: Any] ?? [:]).compactMapValues { v -> Double? in
            guard let s = v as? String, let dash = s.firstIndex(of: "-") else { return nil }
            return Double(s[s.index(after: dash)...])
        }
        self.typingRawKey = (data["typing"] as? [String: Any] ?? [:])
            .map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ",")
        self.mutedBy = doubleMap(data["mutedBy"])
        self.pinnedBy = boolMap(data["pinnedBy"])
        self.archivedBy = boolMap(data["archivedBy"])
        self.clearedAt = doubleMap(data["clearedAt"])
        self.blockedBy = boolMap(data["blockedBy"])
        self.blockedAt = doubleMap(data["blockedAt"])
        self.blockClearedAt = doubleMap(data["blockClearedAt"])
        self.pinOrder = doubleMap(data["pinOrder"])
        self.lastPlayedVoice = doubleMap(data["lastPlayedVoice"])
        self.delivered = doubleMap(data["delivered"])
        self.lastRead = (data["lastRead"] as? [String: Any] ?? [:]).compactMapValues {
            ($0 as? Timestamp).map { $0.dateValue().timeIntervalSince1970 * 1000 }
        }
        self.lastHeld = data["lastHeld"] as? Bool ?? false
        self.markedUnread = boolMap(data["markedUnread"])   // 2026-09-24 decision D13
        self.pinnedMessageId = data["pinnedMessageId"] as? String ?? ""
        self.disappearSeconds = (data["disappearSeconds"] as? NSNumber)?.intValue ?? 0
        self.lastExpiresAt = (data["lastExpiresAt"] as? Timestamp)?.dateValue()
        // ⛔ EACH PERSON'S OWN SWITCH — owner, 2026-10-03, the reference app's private-chat rule:
        // `restrictedBy[uid]` is set by that person alone; the chat is restricted while ANYONE'S is
        // on. The three older fields (one shared switch, 2026-10-03 morning) still count until a
        // newer build clears them. See `ChatRestrictions`.
        self.restrictedBy = (data["restrictedBy"] as? [String: Any] ?? [:]).compactMapValues { $0 as? Bool }
            .filter { $0.value }
        let anyone = !self.restrictedBy.isEmpty
        self.noScreenshots = anyone || (data["noScreenshots"] as? Bool ?? false)
        self.noForwarding = anyone || (data["noForwarding"] as? Bool ?? false)
        self.noSaving = anyone || (data["noSaving"] as? Bool ?? false)
        let request = data["restrictRequest"] as? [String: Any]
        self.restrictRequestBy = request?["by"] as? String
        self.restrictRequestAt = (request?["at"] as? Timestamp)?.dateValue()
        self.convType = data["type"] as? String ?? ""
        self.title = data["title"] as? String ?? ""
        self.groupDescription = data["desc"] as? String ?? ""
        self.avatarUrl = data["avatarUrl"] as? String
        self.admins = data["admins"] as? [String] ?? []
        self.createdBy = data["createdBy"] as? String ?? ""
        self.createdAt = (data["createdAt"] as? Timestamp)?.dateValue()
        self.onlyAdminsSend = data["onlyAdminsSend"] as? Bool ?? false
        self.membersCanAdd = data["membersCanAdd"] as? Bool ?? false
        // ⛔ ADMINS ONLY, WHATEVER AN OLDER GROUP STORED (owner 2026-10-19): editing group info and
        // sharing the link have no member switch any more, so a group that had them on reads off.
        // Change group info is a member switch again (owner 2026-10-19, later); the link stays admins'.
        self.membersCanEditInfo = data["membersCanEditInfo"] as? Bool ?? false
        self.onlyAdminsCall = data["onlyAdminsCall"] as? Bool ?? false
        self.hideMembers = data["hideMembers"] as? Bool ?? false
        self.isChannel = data["channel"] as? Bool ?? false
        if self.isChannel { KnownChannels.note(id) }
        self.signPosts = data["signPosts"] as? Bool ?? false
        if let rs = data["reactSet"] as? [String: Any] {
            self.reactMode = (rs["mode"] as? String).flatMap { ["all", "some", "off"].contains($0) ? $0 : nil } ?? "all"
            self.reactList = (rs["list"] as? [String]) ?? []
        }
        self.followerCount = SafeNum.count(data["followerCount"]) ?? 0
        self.postCount = SafeNum.count(data["postCount"]) ?? 0
        self.deletedPostSeqs = (data["deletedPostSeqs"] as? [NSNumber])?.map(\.intValue) ?? []
        self.memberSend = data["memberSend"] as? [String: Bool] ?? [:]
        self.slowModeSeconds = SafeNum.count(data["slowMode"], cap: 86_400) ?? 0   // H-119: at most a day
        func ms(_ v: Any?) -> Double {
            if let t = v as? Timestamp { return t.dateValue().timeIntervalSince1970 * 1000 }
            return (v as? NSNumber)?.doubleValue ?? 0
        }
        self.hideHistoryAt = ms(data["hideHistoryAt"])
        self.memberSince = (data["memberSince"] as? [String: Any] ?? [:]).mapValues { ms($0) }
        self.membersCanShareLink = false
        self.e2eeOff = (data["type"] as? String) == "group" && (data["e2ee"] as? Bool) == false
        self.lastPlainTag = data["lastPlainTag"] as? String
        // Released keys for the list's last line / reaction / thumbnails (owner 2026-10-23). Groups
        // only; Crypto ignores anything else. The worker that releases them hears of the group here.
        if self.e2eeOff {
            Crypto.shared.noteReleased(cid: id, rk: data["rk"])
            GroupKeyRelease.noteGroup(id)
        }
        self.roles = self.convType == "group"
            ? (data["roles"] as? [String: Any] ?? [:]).compactMapValues { GroupRole($0) }
            : [:]
        self.groupWallpaper = self.convType == "group" ? data["wallpaper"] as? String : nil
        self.pairWallpaper = self.convType == "group" ? nil : PairWallpaper(data["sharedWallpaper"])
        let pubName = self.convType == "group" ? (data["username"] as? String ?? "") : ""
        self.isPublic = !pubName.isEmpty && (data["isPublic"] as? Bool ?? false)
        self.publicName = self.isPublic ? pubName : ""
        self.inviteCode = data["inviteCode"] as? String ?? ""
        self.inviteOn = data["inviteOn"] as? Bool
        self.adminRights = stringArrayMap(data["adminRights"])
        self.adminBy = (data["adminBy"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
        self.startedBy = data["startedBy"] as? String ?? ""
        // Absent means "from before this existed" — accepted. Present means the flag decides.
        self.accepted = data["accepted"] as? Bool ?? (data["startedBy"] == nil)
        self.acceptedVia = data["acceptedVia"] as? String ?? ""
        self.acceptedBy = data["acceptedBy"] as? String ?? ""
        self.acceptedAtMillis = ((data["acceptedAt"] as? Timestamp)?.dateValue().timeIntervalSince1970 ?? 0) * 1000
        self.reqOff = data["reqOff"] as? Bool ?? false
        self.unfriendedBy = data["unfriendedBy"] as? String ?? ""
        self.deletedUsers = data["deletedUsers"] as? [String] ?? []
        self.bannedUids = data["bannedUids"] as? [String] ?? []
        self.groupMod = GroupMod(data: data["mod"] as? [String: Any])
        // ⛔ ENDED BY ITS OWNER (owner 2026-10-20, endGroup): closed for good, messages kept. Read as a
        // moderation state, so every place that already stops sending, calls and changes stops here too.
        if data["endedAt"] != nil, data["type"] as? String == "group" { self.groupMod.state = "ended" }
        // ⛔ Suspended or disabled by Fariin: no group photo either (owner 2026-10-26), the plain
        // group circle everywhere the app draws this group.
        if data["type"] as? String == "group", groupMod.locksGroup() { self.avatarUrl = nil }
        self.groupVerified = data["verified"] as? Bool ?? false
        // Off until the owner turns replies on (owner 2026-11-07; the server's replyCtx says the same).
        self.repliesOff = data["repliesOff"] as? Bool ?? true
        // ⛔ A PRIVATE CHANNEL STARTS WITH QUOTES OFF (owner 2026-11-08): no stored choice reads as
        // off for a private channel, on for a public one. The switch writes an explicit value, so
        // turning it on in Channel Settings sticks. The server (createQuote) reads it the same way.
        self.quotesOff = data["quotesOff"] as? Bool ?? (self.isChannel && !self.isPublic)
        self.bubbleStylesOff = data["bubbleStylesOff"] as? Bool ?? false
        self.groupVerifiedType = (data["verifiedType"] as? String).flatMap(Verification.Kind.init(rawValue:))
        self.groupNoReport = data["noReport"] as? Bool ?? false
        self.restrictedFlags = stringArrayMap(data["restrictedFlags"])
        self.restrictedUntil = doubleMap(data["restrictedUntil"])
        self.lastReactionEnc = data["lastReactionEnc"] as? String
        self.lastReactionToEnc = data["lastReactionToEnc"] as? String
        self.lastReactionToImages = (data["lastReactionToImages"] as? [[String: Any]] ?? []).prefix(3).compactMap { row in
            guard let url = row["url"] as? String, !url.isEmpty else { return nil }
            return ReactionThumb(url: url, enc: (row["enc"] as? [String: Any]).flatMap(EncMeta.init(map:)))
        }
        self.lastReactionBy = data["lastReactionBy"] as? String ?? ""
        self.lastReactionToAuthor = data["lastReactionToAuthor"] as? String ?? ""
        if let ts = data["lastReactionAt"] as? Timestamp {
            self.lastReactionAtMillis = ts.dateValue().timeIntervalSince1970 * 1000
        } else {
            self.lastReactionAtMillis = 0
        }
        if let ts = data["updatedAt"] as? Timestamp {
            self.updatedAtMillis = ts.dateValue().timeIntervalSince1970 * 1000
        } else {
            self.updatedAtMillis = 0
        }
    }

    func otherUid(_ me: String) -> String { users.first { $0 != me } ?? "" }
    func name(for me: String) -> String {
        let other = otherUid(me)
        // owner 2026-10-18: a deleted account is "Deleted Account" even under a saved contact name,
        // the way the reference app shows one. Only after the purge, never during the grace period.
        if !isGroup, isDeletedAccount(other) { return Self.deletedAccountName }
        // 1:1 only: a locally-saved contact name overrides the profile name.
        if !isGroup, let custom = ContactNames.shared.name(for: other) { return custom }
        return names[other] ?? "User"
    }
    /// ⛔ THE NEWER OF TWO COPIES — owner, 2026-09-27: "some users I can see their photo, some I
    /// cannot, though they have one and hide nothing". `photos` is this chat's MIRROR of each
    /// member's photo, and only the photo's OWNER keeps it right (`ProfileStore.healMyMirrors`, from
    /// their own chat list, on a current build). Someone on an old build, or who rarely opens the
    /// app, stayed blank or stale in every chat forever. Their own profile record, whenever this
    /// phone has read it (`ProfilePhotoIndex`), is the authority: whichever of the two carries the
    /// newer `?v=` stamp wins, and an empty mirror never hides a known photo.
    func photoUrl(for me: String) -> String? {
        let other = otherUid(me)
        // owner 2026-10-18: no picture for a deleted account, not even one this phone remembers.
        if !isGroup, isDeletedAccount(other) { return nil }
        let mirror = photos[other].flatMap { $0.isEmpty ? nil : $0 }
        let known = ProfilePhotoIndex.facts(other)?.photo
        guard let known, !known.isEmpty else { return photos[other] }
        guard let mirror else { return known }
        return Self.photoStamp(known) > Self.photoStamp(mirror) ? known : mirror
    }

    /// The `v=` stamp a published photo url carries (milliseconds of the upload); 0 when absent.
    static func photoStamp(_ url: String) -> Double {
        guard let q = URLComponents(string: url)?.queryItems,
              let v = q.first(where: { $0.name == "v" })?.value else { return 0 }
        return Double(v) ?? 0
    }
    /// nil when they have never set a poster — the profile then draws the classic circle, which is
    /// also what everyone who last set a photo before this existed will get until they set a new one.
    func posterUrl(for me: String) -> String? {
        isDeletedAccount(otherUid(me)) ? nil : posters[otherUid(me)]   // owner 2026-10-18
    }

    // ── Group helpers ──
    var isGroup: Bool { convType == "group" }
    func isAdmin(_ me: String) -> Bool { admins.contains(me) }
    func isOwner(_ me: String) -> Bool { !createdBy.isEmpty && createdBy == me }

    // Per-flag admin rights (reference-style). Slugs kept small, mapped to what Fariin actually gates.
    // Delegatable admin rights. Managing the admin TEAM belongs to the owner; owner 2026-10-18: the
    // owner may hand part of it on with `addAdmins`, which lets that admin promote members with at
    // most their own rights and manage only the admins they promoted (`adminBy`). See canManageAdmin.
    enum Right: String, CaseIterable, Identifiable {
        // postStories (owner 2026-10-25): group stories are a right of each admin, set on their own
        // page, instead of one group-wide "Allow Admins to Add Story" switch.
        case changeInfo, deleteMessages, banUsers, inviteUsers, pinMessages, manageCalls, postStories, addAdmins
        var id: String { rawValue }
        var label: String {
            switch self {
            case .changeInfo:     return "Change group info"
            case .deleteMessages: return "Delete messages"
            case .banUsers:       return "Restrict / remove members"
            case .inviteUsers:    return "Add members"
            case .pinMessages:    return "Pin messages"
            case .manageCalls:    return "Manage video chats"
            case .postStories:    return "Post group stories"
            case .addAdmins:      return "Add new admins"
            }
        }
        /// What a new admin gets: everything but `addAdmins`. Also what a legacy admin (no entry) holds.
        static var defaults: [Right] { allCases.filter { $0 != .addAdmins } }
    }
    /// Can `uid` perform `right`? Owner → always. Admin with no adminRights entry → the defaults
    /// (legacy: every right they had before `addAdmins` existed). Admin with an entry → only the
    /// granted slugs. Non-admin → never.
    func adminCan(_ uid: String, _ right: Right) -> Bool {
        if isOwner(uid) { return true }
        guard admins.contains(uid) else { return false }
        guard let granted = adminRights[uid] else { return right != .addAdmins }   // legacy admin
        return granted.contains(right.rawValue)
    }
    /// The rights `uid` holds as an admin, as granted (legacy = the defaults; owner = all).
    func adminRightsOf(_ uid: String) -> [Right] {
        Right.allCases.filter { adminCan(uid, $0) }
    }
    /// ⛔ ROLE — owner 2026-10-18: may `me` give `target` a role? Only admins, never yourself as a
    /// member. The owner: anyone, admins and themselves included. An admin: needs Change group info,
    /// and never the owner's. The same test as firestore.rules `roleWriteOK`.
    func canSetRole(_ me: String, _ target: String) -> Bool {
        // No tags in a channel (owner 2026-10-29): followers never see who the admins are.
        guard isGroup, !isChannel, users.contains(target) else { return false }
        if isOwner(me) { return true }
        return adminCan(me, .changeInfo) && !isOwner(target)
    }
    /// owner 2026-10-18: may `me` promote, demote or edit `target`? The owner: anyone but themselves.
    /// An admin with `addAdmins`: a member (to promote), or an admin they promoted. Never the owner.
    /// The same test as firestore.rules `delegatedAdminEditOK`.
    func canManageAdmin(_ me: String, _ target: String) -> Bool {
        guard isGroup, target != me, !isOwner(target), users.contains(target) else { return false }
        if isOwner(me) { return true }
        guard adminCan(me, .addAdmins), adminRights[me] != nil else { return false }
        return !admins.contains(target) || adminBy[target] == me
    }

    // Per-member restrictions (the reference app bannedRights). Slugs the client enforces at send time.
    enum Restrict: String, CaseIterable, Identifiable {
        case sendText, sendMedia, sendVoice, sendStickers, sendPolls, sendReactions, pinMessages, addMembers, changeInfo
        // owner 2026-10-18 (admin delete sheet, "What can this member do?"): `sendMedia` split three
        // ways. The old flag still means all three, so a restriction written by an older build keeps
        // its meaning; the sheet writes the finer ones (plus `sendMedia` when all three are off).
        case sendPhotos, sendFiles, sendLinks
        var id: String { rawValue }
    }
    /// Flags currently restricting `uid` (empty once the `until` timestamp passes). Admins/owner are never restricted.
    func activeRestrictions(_ uid: String, now: Double) -> Set<String> {
        if isOwner(uid) || admins.contains(uid) { return [] }
        guard (restrictedUntil[uid] ?? 0) > now, let flags = restrictedFlags[uid], !flags.isEmpty else { return [] }
        return Set(flags)
    }
    func isRestricted(_ uid: String, _ r: Restrict, now: Double) -> Bool {
        let active = activeRestrictions(uid, now: now)
        if active.contains(r.rawValue) { return true }
        // owner 2026-10-18: the old all-media flag covers each of the three it was split into.
        switch r {
        case .sendPhotos, .sendFiles, .sendLinks: return active.contains(Restrict.sendMedia.rawValue)
        default: return false
        }
    }
    /// owner 2026-10-18: what `uid` may not send right now, in words for the composer's notices
    /// ("photos and videos, files"). Empty when nothing is held back, or when everything is (the
    /// muted bar says that one).
    func blockedSendWords(_ uid: String, now: Double) -> [String] {
        guard !isMutedMember(uid, now: now) else { return [] }
        let words: [(Restrict, String)] = [(.sendPhotos, "photos and videos"), (.sendFiles, "files"),
                                           (.sendVoice, "voice messages"), (.sendStickers, "stickers and GIFs"),
                                           (.sendLinks, "links")]
        return words.filter { isRestricted(uid, $0.0, now: now) }.map(\.1)
    }
    /// The "mute everything" preset = every send flag restricted (what the simple Mute action sets).
    static let muteAllFlags: [String] = [Restrict.sendText, .sendMedia, .sendVoice, .sendStickers, .sendPolls, .sendReactions].map(\.rawValue)
    /// True if `uid` is fully muted (can't send any content) right now.
    func isMutedMember(_ uid: String, now: Double) -> Bool {
        activeRestrictions(uid, now: now).contains(Restrict.sendText.rawValue)
    }

    /// Slow mode applies to `me` here: a member (owner and admins never), with the switch on. The
    /// server's onNewMessage holds the same line, so a send it would remove is refused before it goes.
    func slowsMember(_ me: String) -> Bool {
        AppFeatures.slowMode && isGroup && slowModeSeconds > 0 && !isOwner(me) && !admins.contains(me)
    }
    /// Seconds `me` still waits, judged from the chat-list summary (my own message last). For screens
    /// without the message list, such as Forward; the chat itself uses its loaded messages.
    func slowWaitFromSummary(_ me: String, now: Double) -> Int {
        guard slowsMember(me), lastSender == me else { return 0 }
        let left = Double(slowModeSeconds) - (now - updatedAtMillis) / 1000
        return left > 0 ? Int(left.rounded(.up)) : 0
    }
    /// Audit 2026-11-26 (A13): the one wording for a slow-mode wait, m:ss over a minute and
    /// "1 second" / "N seconds" under it (the chat's own rule). Forward and Send Contact printed
    /// raw seconds ("in 3412 seconds", "1 seconds").
    static func slowWaitText(_ n: Int) -> String {
        n >= 60 ? String(format: "%d:%02d", n / 60, n % 60) : "\(n) second\(n == 1 ? "" : "s")"
    }

    /// Group Settings "Start group call" (2026-10-18): with Admins only, a member may join a call
    /// that is going but not start one (the server's `groupCallToken` and the rules say the same).
    func canStartCall(_ me: String) -> Bool {
        // A closed group starts no calls (audit 2026-10-26 item 4): ended by its owner, or
        // suspended / disabled by Fariin. The call buttons go with it.
        if isGroup && groupMod.blocksSending() { return false }
        // An admin needs Manage video chats (audit item 3): the same test as the server's groupRights.js.
        return !isGroup || !onlyAdminsCall || adminCan(me, .manageCalls)
    }

    /// The kinds a group can turn off for members, each on its own (owner 2026-10-20: "a switch
    /// for each, not modes"). Admins are never limited. firestore.rules `memberSendOk` holds them.
    enum SendKind: String, CaseIterable {
        case photos, videos, voice, files, stickers, gifs, links, polls, location
        var label: String {
            switch self {
            case .photos: "Photos"
            case .videos: "Videos"
            case .voice: "Voice messages"
            case .files: "Files"
            case .stickers: "Stickers"
            case .gifs: "GIFs"
            case .links: "Links"
            case .polls: "Polls"
            case .location: "Location"
            }
        }
        var icon: String {
            switch self {
            case .photos: "photo"
            case .videos: "video"
            case .voice: "mic"
            case .files: "doc"
            case .stickers: "face.smiling"
            case .gifs: "sparkles.rectangle.stack"
            case .links: "link"
            case .polls: "chart.bar.xaxis"
            case .location: "location"
            }
        }
        /// The words in "Admins turned off ___ in this group."
        var words: String {
            switch self {
            case .photos: "photos"
            case .videos: "videos"
            case .voice: "voice messages"
            case .files: "files"
            case .stickers: "stickers"
            case .gifs: "GIFs"
            case .links: "links"
            case .polls: "polls"
            case .location: "location sharing"
            }
        }
    }

    func maySend(_ kind: SendKind, _ me: String) -> Bool {
        guard isGroup, !admins.contains(me), !isOwner(me) else { return true }
        return membersMaySend(kind)
    }

    /// The group's own switch for a kind, admins aside. Builds 990/991 wrote one `media` key for
    /// photos and videos: it still counts until a newer switch is written.
    func membersMaySend(_ kind: SendKind) -> Bool {
        if kind == .photos || kind == .videos, memberSend[kind.rawValue] == nil {
            return memberSend["media"] != false
        }
        return memberSend[kind.rawValue] != false
    }

    // Announcement mode: in a group with onlyAdminsSend, non-admins can't send. Also blocks a
    // member restricted from sending text.
    func canSend(_ me: String) -> Bool {
        if !isGroup { return true }
        if onlyAdminsSend && !admins.contains(me) && !isOwner(me) { return false }
        return true
    }
    /// Send gate that also honours a live restriction (needs `now` for the expiry check).
    func canSend(_ me: String, now: Double) -> Bool {
        canSend(me) && !isMutedMember(me, now: now)
    }
    /// Everyone but me (the fan-out set; N-1 people in a group).
    func others(_ me: String) -> [String] { users.filter { $0 != me } }
    /// Header title: group name for groups, the other person's name for 1:1.
    func displayName(_ me: String) -> String { isGroup ? (title.isEmpty ? "Group" : title) : name(for: me) }
    /// Header photo: group avatar for groups, the other person's photo for 1:1.
    func displayPhoto(_ me: String) -> String? { isGroup ? avatarUrl : photoUrl(for: me) }
    /// Group header subtitle, e.g. "7 members".
    var memberCountLabel: String {
        if isChannel { return "\(subscriberCount) follower\(subscriberCount == 1 ? "" : "s")" }
        return "\(users.count) member\(users.count == 1 ? "" : "s")"
    }

    /// ⛔ A CHANNEL'S SHOWN SIZE, THE REFERENCE APP'S COUNT (owner 2026-10-29: "followers sometimes
    /// say 0, it must work like the reference app"). Its subscriber count is every participant: the
    /// owner and admins too, so a new channel reads "1", never "0". Ours keeps followers apart from
    /// `users` (the admins), so the two are added here. And my own follow or leave shows at once
    /// (`ChannelCountBias`), since `followerCount` itself lands in the server's once-a-minute batch.
    /// Gates (statistics, story minimum) still use `followerCount`, followers only.
    var subscriberCount: Int {
        guard isChannel else { return users.count }
        _ = ChannelCountTick.shared.n   // read so a view showing this redraws when my change lands
        return max(0, ChannelCountBias.adjusted(id, followerCount) + users.count)
    }
    /// I follow this channel and am not one of its admins.
    func isFollower(_ me: String) -> Bool { isChannel && followerRead != nil && !users.contains(me) }
    /// HOW MANY messages are waiting. Never negative: a negative value is the OLD manual "mark as
    /// unread" flag (before 2026-09-24), which means a dot and no number — see `ChatService.markUnread`.
    /// A follower's: the channel's posts past the ones they have read.
    func unread(_ me: String) -> Int {
        if isFollower(me) {
            let read = max(0, followerRead ?? 0)
            return max(0, postCount - read - deletedPostSeqs.filter { $0 > read }.count)
        }
        return max(0, unreadCount[me] ?? 0)
    }
    /// You marked this chat unread yourself. A reminder, not a claim that somebody sent you something,
    /// so the list shows a plain dot rather than "1".
    /// 2026-09-24 decision D13: read from its own `markedUnread` flag, so a new message (which bumps
    /// `unreadCount`) no longer cancels it. A chat still carrying the old -1 counts as marked until
    /// it is next opened, which writes the count back to 0.
    func manuallyUnread(_ me: String) -> Bool { (markedUnread[me] ?? false) || (unreadCount[me] ?? 0) < 0 }
    /// Someone replied to my message in this group and I have not read the chat since: the list's
    /// reply sign. Only while there is something unread, so reading the chat takes it off at once.
    func hasUnreadReply(_ me: String) -> Bool { isGroup && unread(me) > 0 && (replyUnread[me] ?? 0) > 0 }
    /// Anything at all to show in the list's badge slot, of either kind.
    func hasUnreadMark(_ me: String) -> Bool { unread(me) > 0 || manuallyUnread(me) }
    func isMuted(_ me: String, now: Double) -> Bool {
        if isFollower(me) { return followerMuted && (followerMutedUntil <= 0 || followerMutedUntil > now) }
        return (mutedBy[me] ?? 0) > now
    }
    /// 2026-09-26 block rebuild: `me` has blocked the other person in this 1:1. The account list
    /// (`BlockList`, private to me) decides; an old copy still on the chat counts until it is moved.
    /// Called with somebody else's uid it can only see that person's OLD shared copy, which is
    /// exactly as much as the app is allowed to know about who blocked whom. Never true for a group.
    func isBlockedByMe(_ me: String) -> Bool {
        guard !isGroup else { return false }
        let other = otherUid(me)
        if !other.isEmpty, other != me, BlockList.snapshot.contains(other) { return true }
        return blockedBy[me] ?? false
    }
    func blockedAtMillis(_ me: String) -> Double {
        if !isGroup, let at = BlockList.snapshot.entries[otherUid(me)], at > 0 { return at }
        return blockedAt[me] ?? 0
    }
    /// When the chat's latest activity is a message the block holds back (sent while I had them
    /// blocked, now or in a past block), the time the list must freeze at instead; nil when the
    /// latest activity may be shown. Silent block in the chat LIST: its preview/time/order freeze.
    private func hiddenLastSince(_ me: String) -> Double? {
        guard !isGroup, updatedAtMillis > 0 else { return nil }
        let other = otherUid(me)
        if isBlockedByMe(me) {
            let since = blockedAtMillis(me)
            return since > 0 && updatedAtMillis > since ? since : nil
        }
        // An ENDED block: only when the last message is theirs, from inside that block.
        guard lastSender == other else { return nil }
        let snap = BlockList.snapshot
        if let span = snap.spans[other]?.first(where: { $0.contains(updatedAtMillis) }) { return span.lowerBound }
        let at = blockedAt[me] ?? 0, cleared = blockClearedAt[me] ?? 0
        if at > 0, cleared >= at, (at...cleared).contains(updatedAtMillis) { return at }
        return nil
    }
    func leaksBlocked(_ me: String) -> Bool { hiddenLastSince(me) != nil }
    /// Sort/time key that ignores the blocked person's held-back messages (freezes at block time).
    func displayUpdatedAt(_ me: String) -> Double { hiddenLastSince(me) ?? updatedAtMillis }
    /// ⛔ WHERE THE CHAT LIST PUTS IT (owner 2026-10-29: "when I follow it should come to the top").
    /// A channel I follow sits by its last post OR the moment I followed, whichever is newer, as the
    /// reference app places a channel just joined; it then slides down like any chat. The row's
    /// TIME still says the last post (`displayUpdatedAt`).
    func listSortDate(_ me: String) -> Double {
        isFollower(me) ? max(displayUpdatedAt(me), followedAtMillis) : displayUpdatedAt(me)
    }
    func isPinned(_ me: String) -> Bool { isFollower(me) ? followerPinned : (pinnedBy[me] ?? false) }
    /// Manual order for pinned chats; defaults to recency so never-moved pins stay sensible.
    /// FROZEN recency (audit): the raw fallback let a silently-blocked pinned chat jump to the top
    /// of the pinned block on each of their messages — exactly the activity the freeze hides.
    func pinRank(_ me: String) -> Double { pinOrder[me] ?? displayUpdatedAt(me) }
    func isArchived(_ me: String) -> Bool { isFollower(me) ? followerArchived : (archivedBy[me] ?? false) }
    /// "delete for me" until a newer message arrives (parity with RN Db.isCleared).
    /// ⛔ NEVER FOR A GROUP I AM STILL IN (owner 2026-11-02): an owner hid her group from the list in
    /// October, stayed its owner, and could not find it again anywhere, search included. Removing a
    /// group from the list means leaving it (LeaveGroupAlert, ChatService.deleteChats), the way the
    /// reference apps do; a group I am a member of always shows.
    func isCleared(_ me: String) -> Bool {
        if isGroup && users.contains(me) { return false }
        return updatedAtMillis <= (clearedAt[me] ?? 0)
    }
    /// My message is the most recent one — show delivery/read ticks for it in the list.
    func lastIsMine(_ me: String) -> Bool { !lastSender.isEmpty && lastSender == me }
    /// My last message reached the other person's phone (1:1 only; a group has no delivered state).
    func lastDeliveredToOther(_ me: String) -> Bool {
        guard !isGroup, updatedAtMillis > 0, !lastHeld else { return false }
        return (delivered[otherUid(me)] ?? 0) >= updatedAtMillis
    }
    /// The other person has read my last message once their unread count hits 0.
    /// In a group, "read" = every other member's unread count is 0.
    /// `<= 0`, not `== 0`: somebody who marks YOUR chat unread on their side writes a negative flag,
    /// and they have still read your message — taking your second tick away because they wanted a
    /// reminder would be a lie about them.
    ///
    /// ⛔ READ RECEIPTS OFF HIDE THE BLUE HERE TOO (audit H4). Opening a chat zeroes the unread count
    /// whatever the setting, so the count alone turned the list blue for a reader who had switched
    /// receipts off, while the chat's own ticks (from `lastRead`) stayed grey. Read now also needs
    /// their `lastRead` at or after the last message, the stamp the chat screen reads.
    /// That holds only while `updatedAt` moves with messages alone: group setting writes and the 1:1
    /// pre-upload touches in ChatService leave it unstamped for this reason.
    func lastReadByOther(_ me: String) -> Bool {
        guard updatedAtMillis > 0 else { return false }
        if isGroup {
            return others(me).allSatisfy { (unreadCount[$0] ?? 0) <= 0 && (lastRead[$0] ?? 0) >= updatedAtMillis }
        }
        if lastHeld { return false }   // unblocking zeroes their unread count; it was never read
        let other = otherUid(me)
        return (unreadCount[other] ?? 0) <= 0 && (lastRead[other] ?? 0) >= updatedAtMillis
    }
    /// HAS SOMEBODY ELSE PLAYED MY VOICE NOTE? The reference app turns the sender's mic icon blue for exactly
    /// this, and it is the one voice-note signal we had nothing for: you could send a two-minute note
    /// and never learn whether it was heard.
    ///
    /// A watermark comparison, so it inherits the watermark's one flaw honestly: playing your newest
    /// note while skipping an older one marks the older one played too. That is the same approximation
    /// `PlayedVoice.upTo` already makes on the listening side, and it buys one small field instead of a
    /// write against every message.
    ///
    /// In a group it takes ANYBODY having played it, not everybody — a note read out to eight people is
    /// heard once it is heard, and holding the mark back until the last silent member opens the app
    /// would leave it dark forever.
    func voicePlayedByOther(_ me: String, createdAtMillis: Double) -> Bool {
        others(me).contains { (lastPlayedVoice[$0] ?? 0) >= createdAtMillis }
    }
    /// A reaction newer than the last message → the chat list previews it ("Reacted 🙏").
    /// Hidden for silently-blocked reactors, and for reactions older than a delete-for-me.
    func freshReaction(_ me: String) -> Bool {
        // A channel's list line is always its last post (2026-10-28), never somebody's reaction.
        !isChannel && !lastReactionBy.isEmpty && lastReactionEnc != nil
            && lastReactionAtMillis > updatedAtMillis
            && lastReactionAtMillis > (clearedAt[me] ?? 0)
            && !(isBlockedByMe(me) && lastReactionBy != me)
    }
}

extension EncMeta {
    init?(map: [String: Any]) {
        guard let n = map["n"] as? String,
              let k = map["k"] as? String,
              let kn = map["kn"] as? String else { return nil }
        self.init(v: (map["v"] as? Int) ?? 1, n: n, k: k, kn: kn,
                  w: map["w"] as? [String: String],   // group per-member wraps (was dropped!)
                  a: map["a"] as? String)              // group author
        // encV 2 chunked video (CHUNKED-VIDEO-ENCRYPTION-SPEC.md section 7). Firestore hands
        // numbers back as NSNumber; read them through it so an Int64 or Double still lands.
        encV = (map["encV"] as? NSNumber)?.intValue
        cs = (map["cs"] as? NSNumber)?.intValue
        ps = (map["ps"] as? NSNumber)?.intValue
    }
}

// MARK: - Local chat-list state (device-only; never written to the server)

/// Unsent composer drafts, keyed by conversation id: leave a chat with text still in
/// the box and the chat list shows "Draft: …" until you send or clear it.
/// ⛔ DRAFTS ARE ENCRYPTED AT REST — owner's decision, 2026-08-28, and it fixes the oddest hole in
/// the app: in a messenger whose whole premise is end-to-end encryption, the ONE message body that
/// was never encrypted anywhere was the one still being typed.
///
/// It used to be `UserDefaults.standard.set(map, forKey:)` on every keystroke, which lands the text
/// in `Library/Preferences/<bundle>.plist` in the clear, keyed by conversation. Readable by anything
/// with container access, and carried into an unencrypted computer backup.
///
/// The shape here is theirs in spirit: they keep the draft body on the thread record inside their
/// encrypted database, under the same protection as the messages. We have no such database, so the
/// equivalent is a device-local key in the keychain and the same AES-GCM seal the rest of the app
/// uses for content.
///
/// ⚠️ THE KEY IS DEVICE-ONLY AND SURVIVES REBOOT, deliberately: `Keychain.set` writes with
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so a draft is readable after the first unlock
/// (which is when the app can run at all) and never leaves this phone or reaches a backup that could
/// be restored elsewhere. Losing the key simply means the drafts are unreadable and are dropped —
/// which is the right failure for unsent text, and is why every read is fallible rather than
/// throwing.
@Observable
final class Drafts {
    static let shared = Drafts()
    private static let key = "chatDraftsSealed"
    /// The old plaintext key. Read once at startup so existing drafts are not lost, then deleted —
    /// leaving it behind would keep the very plaintext this change exists to remove.
    private static let legacyPlainKey = "chatDrafts"
    private static let keychainKey = "draftsKey"

    /// owner audit 2026-10-06 chat #44. EVERY KEY PRESS used to seal the whole map (all chats), read
    /// the key from the keychain, write UserDefaults, and change this observed property, which
    /// re-ran the chat list's body under the open chat. Small hitches while typing fast.
    ///
    /// Now: `live` takes each edit at once and is NOT observed, so `text(_:)` always answers with the
    /// latest words. Observers watch `version` only, which moves when the edits are flushed: after a
    /// short pause in typing, on leaving the chat (`flush()`), and when the app resigns active or goes
    /// to the background, which is also the step before any kill from the app switcher. A crash
    /// inside the pause can lose at most that pause's keystrokes of an unsent draft.
    @ObservationIgnored private var live: [String: String]
    private var version = 0
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private var pendingFlush: DispatchWorkItem?
    @ObservationIgnored private var lifecycleObservers: [NSObjectProtocol] = []
    private static let flushDelay: TimeInterval = 0.6

    /// Kept for any reader of the whole map; observing it observes the flushes. Drafts only: a
    /// draft's bold and links ride the same sealed store under keys of their own (see `setFormat`).
    var map: [String: String] { _ = version; return live.filter { !$0.key.hasPrefix(Self.fmtPrefix) } }

    // ── A draft's bold and links (2026-11-19 review: leaving a chat dropped them) ──────────────────
    // Sealed with the draft words themselves, tied to the exact text they were made for.
    private static let fmtPrefix = "\u{1}fmt:"

    func setFormat(_ cid: String, text: String, bold: [NSRange], links: [TextLink]) {
        let k = Self.fmtPrefix + cid
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var value: String?
        if !t.isEmpty, !(bold.isEmpty && links.isEmpty) {
            let obj: [String: Any] = ["t": t, "b": bold.map { [$0.location, $0.length] },
                                      "l": links.map { [$0.location, $0.length, $0.url] as [Any] }]
            value = (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) }
        }
        guard live[k] != value else { return }
        if let value { live[k] = value } else { live.removeValue(forKey: k) }
        dirty = true
        scheduleFlush()
    }

    /// The draft's bold and links when they belong to `text`.
    func format(_ cid: String, for text: String) -> (bold: [NSRange], links: [TextLink])? {
        guard let raw = live[Self.fmtPrefix + cid], let d = raw.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              (o["t"] as? String) == text.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        let n = (text as NSString).length
        let bold = (o["b"] as? [[Int]] ?? []).compactMap { a -> NSRange? in
            guard a.count == 2, a[0] >= 0, a[1] > 0, a[0] + a[1] <= n else { return nil }
            return NSRange(location: a[0], length: a[1])
        }
        let links = (o["l"] as? [[Any]] ?? []).compactMap { a -> TextLink? in
            guard a.count == 3, let loc = a[0] as? Int, let len = a[1] as? Int, let url = a[2] as? String,
                  loc >= 0, len > 0, loc + len <= n,
                  TextLink.cleanURL(url) != nil || CustomEmojiText.key(url) != nil else { return nil }   // custom emoji too (2026-11-28)
            return TextLink(location: loc, length: len, url: url)
        }
        return bold.isEmpty && links.isEmpty ? nil : (bold, links)
    }

    private init() {
        live = Self.load()
        // Migrate anything written by the old plaintext store, then take it off the disk.
        if let old = UserDefaults.standard.dictionary(forKey: Self.legacyPlainKey) as? [String: String] {
            for (cid, text) in old where live[cid] == nil { live[cid] = text }
            UserDefaults.standard.removeObject(forKey: Self.legacyPlainKey)
            Self.save(live)
        }
        // Never leave an edit only in memory when the app is about to stop running.
        let nc = NotificationCenter.default
        for name in [UIApplication.willResignActiveNotification,
                     UIApplication.didEnterBackgroundNotification,
                     UIApplication.willTerminateNotification] {
            lifecycleObservers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.flush()
            })
        }
    }

    func text(_ cid: String) -> String { _ = version; return live[cid] ?? "" }
    func set(_ cid: String, _ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard live[cid] ?? "" != t else { return }   // no-op → no observation churn per keystroke
        let wasEmpty = (live[cid] ?? "").isEmpty
        if t.isEmpty { live.removeValue(forKey: cid); live.removeValue(forKey: Self.fmtPrefix + cid) } else { live[cid] = t }
        dirty = true
        // A draft appearing or disappearing decides whether a chat row says "Draft" at all, so that
        // edge is flushed at once; edits inside an existing draft wait for the pause.
        if wasEmpty != t.isEmpty { flush(); return }
        scheduleFlush()
    }

    /// Writes any held edit now: seals it to disk and lets observers (the chat list) see it.
    func flush() {
        pendingFlush?.cancel(); pendingFlush = nil
        guard dirty else { return }
        dirty = false
        version &+= 1
        Self.save(live)
    }

    private func scheduleFlush() {
        pendingFlush?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        pendingFlush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.flushDelay, execute: work)
    }

    /// Sign-out/delete: drafts are unsent message text — wipe them, and the key with them, so the
    /// stored blob is not merely orphaned but unreadable.
    func clear() {
        pendingFlush?.cancel(); pendingFlush = nil
        dirty = false
        live = [:]
        version &+= 1
        UserDefaults.standard.removeObject(forKey: Self.key)
        Keychain.delete(Self.keychainKey)
        Self.keyLock.withLock { Self.cachedKey = nil }   // the next draft gets a fresh key
    }

    // MARK: - At-rest

    /// owner audit 2026-10-06 chat #44: the key is read from the keychain once and kept in memory;
    /// it was a keychain read on every save. Dropped by `clear()` together with the stored key.
    private static let keyLock = NSLock()
    private static var cachedKey: SymmetricKey?

    /// The device-local sealing key, created on first use.
    private static func sealingKey() -> SymmetricKey {
        keyLock.withLock {
            if let k = cachedKey { return k }
            if let stored = Keychain.get(keychainKey), let raw = Data(base64Encoded: stored) {
                let k = SymmetricKey(data: raw)
                cachedKey = k
                return k
            }
            let fresh = SymmetricKey(size: .bits256)
            let raw = fresh.withUnsafeBytes { Data($0) }
            Keychain.set(keychainKey, raw.base64EncodedString())
            cachedKey = fresh
            return fresh
        }
    }

    private static func save(_ map: [String: String]) {
        guard !map.isEmpty else { UserDefaults.standard.removeObject(forKey: key); return }
        guard let json = try? JSONSerialization.data(withJSONObject: map),
              let sealed = try? AES.GCM.seal(json, using: sealingKey()).combined else {
            // A draft we cannot seal is not written in the clear as a fallback. Losing unsent text is
            // a small harm; writing it as plaintext is the harm this whole type exists to prevent.
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        UserDefaults.standard.set(sealed, forKey: key)
    }

    private static func load() -> [String: String] {
        guard let blob = UserDefaults.standard.data(forKey: key),
              let box = try? AES.GCM.SealedBox(combined: blob),
              let json = try? AES.GCM.open(box, using: sealingKey()),
              let out = try? JSONSerialization.jsonObject(with: json) as? [String: String] else { return [:] }
        return out
    }
}

/// Which incoming voice notes have been PLAYED (not just seen). Drives the accent
/// "unheard" mic in the chat list and the dot on the bubble. Opening a chat is not
/// hearing a voice note, so this is separate from the unread count.
@Observable
final class PlayedVoice {
    static let shared = PlayedVoice()
    private static let idsKey = "playedVoiceIds"
    private static let upToKey = "playedVoiceUpTo"
    private(set) var ids: Set<String>
    private(set) var upTo: [String: Double]   // cid → createdAt ms of the newest played incoming note
    private init() {
        ids = Set(UserDefaults.standard.stringArray(forKey: Self.idsKey) ?? [])
        upTo = UserDefaults.standard.dictionary(forKey: Self.upToKey) as? [String: Double] ?? [:]
    }

    /// Sign-out/delete: reset played-state with the account.
    func clear() {
        ids = []
        upTo = [:]
        UserDefaults.standard.removeObject(forKey: Self.idsKey)
        UserDefaults.standard.removeObject(forKey: Self.upToKey)
    }

    /// Chat list: the newest message is an incoming voice note that hasn't been played.
    func lastVoiceUnplayed(_ conv: Conversation, me: String) -> Bool {
        guard conv.lastMessageCipher.hasPrefix("🎤 Voice message"),
              !conv.lastIsMine(me), !conv.leaksBlocked(me) else { return false }
        return conv.updatedAtMillis > (upTo[conv.id] ?? 0)
    }

    /// Thread bubble: this specific note hasn't been played on this device.
    func isUnplayed(cid: String, messageId: String, createdAt: Date) -> Bool {
        if ids.contains(messageId) { return false }
        // Anything at/before the newest played note counts as heard — keeps ancient
        // history quiet even when its ids have been trimmed from the capped set.
        return createdAt.timeIntervalSince1970 * 1000 > (upTo[cid] ?? 0)
    }

    func markPlayed(cid: String, messageId: String, createdAt: Date) {
        guard !ids.contains(messageId) else { return }
        ids.insert(messageId)
        var arr = UserDefaults.standard.stringArray(forKey: Self.idsKey) ?? []
        arr.append(messageId)
        if arr.count > 600 { arr.removeFirst(arr.count - 600) }   // cap the stored set
        UserDefaults.standard.set(arr, forKey: Self.idsKey)
        let ms = createdAt.timeIntervalSince1970 * 1000
        if ms > (upTo[cid] ?? 0) { upTo[cid] = ms }
        UserDefaults.standard.set(upTo, forKey: Self.upToKey)
    }
}

// Firestore returns map values as Any (NSNumber-backed); convert safely.
// Both maps are written by other members too (H-6): counts stay 0...99999, so a badge sum never
// overflows, and a time that is NaN or Infinity is dropped (Int() on it trapped later).
private func intMap(_ any: Any?) -> [String: Int] {
    guard let m = any as? [String: Any] else { return [:] }
    return m.compactMapValues { SafeNum.count($0, cap: 99_999) }
}
private func doubleMap(_ any: Any?) -> [String: Double] {
    guard let m = any as? [String: Any] else { return [:] }
    return m.compactMapValues { SafeNum.double($0, in: -1e15...1e15) }
}
private func boolMap(_ any: Any?) -> [String: Bool] {
    guard let m = any as? [String: Any] else { return [:] }
    return m.compactMapValues { $0 as? Bool }
}
private func stringArrayMap(_ any: Any?) -> [String: [String]] {
    guard let m = any as? [String: Any] else { return [:] }
    return m.compactMapValues { ($0 as? [Any])?.compactMap { $0 as? String } }
}

// MARK: - Shared contact card (rides the encrypted text pipeline as a marker — no new message fields)

struct SharedContactCard {
    let uid: String
    let name: String
    let photo: String?
}

/// AN ALBUM ITEM READ BACK FROM DISK IS CLEANED TOO (audit C2 check). `Message.init(data:)` clamps a
/// video's `duration` on the Firestore path, but ThreadMessageCache decodes `[Message]` through
/// Codable, and a chat cached by an older build can hold 1e300 or worse there. Here, in an
/// extension, so the memberwise init the senders use stays; every key reads as the synthesized
/// decoder read it, with the defaults for the ones that may be missing.
extension Message.AlbumItem {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        imageUrl = try c.decode(String.self, forKey: .imageUrl)
        enc = try c.decode(EncMeta.self, forKey: .enc)
        width = SafeNum.clamp(try c.decode(Double.self, forKey: .width), 1...100_000) ?? 1   // H-45
        height = SafeNum.clamp(try c.decode(Double.self, forKey: .height), 1...100_000) ?? 1
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "image"
        videoUrl = try c.decodeIfPresent(String.self, forKey: .videoUrl)
        videoEnc = try c.decodeIfPresent(EncMeta.self, forKey: .videoEnc)
        duration = MediaDuration.clean(try c.decodeIfPresent(Double.self, forKey: .duration)) ?? 0
        origin = MediaOrigin.valid(try c.decodeIfPresent(String.self, forKey: .origin))
        originSize = origin == nil ? nil : (try c.decodeIfPresent(Int.self, forKey: .originSize)).flatMap { $0 > 0 ? $0 : nil }
    }
}

extension Message {
    static let contactMarker = "fariin-contact:"
    /// Marker format: "fariin-contact:<uid>|<photoURL-or-empty>|<name>" (name last — it may contain "|"-free
    /// arbitrary text; uid/photo never contain "|"). Returns nil for normal messages.
    var contactCard: SharedContactCard? {
        guard text.hasPrefix(Self.contactMarker) else { return nil }
        let body = text.dropFirst(Self.contactMarker.count)
        let parts = body.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[2].isEmpty else { return nil }
        return SharedContactCard(uid: String(parts[0]),
                                 name: String(parts[2]),
                                 photo: parts[1].isEmpty ? nil : String(parts[1]))
    }
    static func contactMarkerText(uid: String, name: String, photo: String?) -> String {
        "\(contactMarker)\(uid)|\(photo ?? "")|\(name)"
    }
}

// MARK: - Shared location (same encrypted-text marker transport as contact cards)

struct SharedLocationCard {
    let lat: Double
    let lon: Double
    let label: String?
}

extension Message {
    static let locationMarker = "fariin-location:"
    /// "fariin-location:<lat>|<lon>|<label-or-empty>"
    var locationCard: SharedLocationCard? {
        guard text.hasPrefix(Self.locationMarker) else { return nil }
        let parts = text.dropFirst(Self.locationMarker.count)
            .split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2, let lat = Double(parts[0]), let lon = Double(parts[1]),
              lat.isFinite, lon.isFinite, abs(lat) <= 90, abs(lon) <= 180 else { return nil }   // H-5: typed by anyone
        let label = parts.count == 3 && !parts[2].isEmpty ? String(parts[2]) : nil
        return SharedLocationCard(lat: lat, lon: lon, label: label)
    }
    static func locationMarkerText(lat: Double, lon: Double, label: String?) -> String {
        "\(locationMarker)\(lat)|\(lon)|\(label ?? "")"
    }
}

// MARK: - Live location (owner 2026-11-13, plan 2026-11-13-live-location-plan.md). The message is a
// plain marker that never changes: "fariin-live:<lat>|<lon>|<untilMs>|<note>" (note last). Where the
// person is now lives in conversations/{cid}/live/{uid} (LiveLocation.swift).

struct LiveLocationCard: Equatable {
    let lat: Double
    let lon: Double
    let until: Date
    let note: String?
}

extension Message {
    static let liveMarker = "fariin-live:"
    var liveCard: LiveLocationCard? {
        guard text.hasPrefix(Self.liveMarker) else { return nil }
        let parts = text.dropFirst(Self.liveMarker.count)
            .split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count >= 3, let lat = Double(parts[0]), let lon = Double(parts[1]),
              let ms = Double(parts[2]) else { return nil }
        // Typed by anyone (H-5): a real spot on Earth and an end at most 48 h from now, as Android.
        guard lat.isFinite, lon.isFinite, abs(lat) <= 90, abs(lon) <= 180, ms.isFinite, ms >= 0,
              ms <= (Date().timeIntervalSince1970 + 48 * 3600) * 1000 else { return nil }
        let note = parts.count == 4 && !parts[3].isEmpty ? String(parts[3]) : nil
        return LiveLocationCard(lat: lat, lon: lon, until: Date(timeIntervalSince1970: ms / 1000), note: note)
    }
    static func liveMarkerText(lat: Double, lon: Double, until: Date, note: String?) -> String {
        "\(liveMarker)\(lat)|\(lon)|\(Int64((until.timeIntervalSince1970 * 1000).rounded()))|\(note ?? "")"
    }
}

// MARK: - Pinned-message notice (reference-style "X pinned …" row in the chat). E2EE-SAFE: the
// snippet rides the ENCRYPTED text pipeline as a feature marker — a plaintext system message would
// leak message content to the server.

struct PinNoticeCard {
    let messageId: String   // the pinned message → the notice is tappable (jump to it)
    let label: String       // "\"snippet…\"" or "a photo" / "a voice message" / …
}

extension Message {
    static let pinMarker = "fariin-pinned:"
    /// "fariin-pinned:<messageId>|<label>" (label last — may contain any characters).
    var pinNotice: PinNoticeCard? {
        guard text.hasPrefix(Self.pinMarker) else { return nil }
        let parts = text.dropFirst(Self.pinMarker.count)
            .split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return PinNoticeCard(messageId: String(parts[0]), label: String(parts[1]))
    }
    static func pinMarkerText(messageId: String, label: String) -> String {
        "\(pinMarker)\(messageId)|\(label)"
    }
}

// MARK: - Poll (reference-style). E2EE-SAFE: the question + options ride the ENCRYPTED text pipeline as
// a "fariin-poll:" marker (base64 JSON), so the server never sees them. Votes live in a per-voter
// subcollection (messages/{mid}/votes/{uid}) as plain option INDICES — meaningless without the
// end-to-end-encrypted options — and each voter can only write their own doc.

struct PollCard: Equatable {
    let id: String
    let question: String
    let options: [String]
    let multiple: Bool
    /// 2026-10-19: names stay off the results. Display only: each vote is still the voter's own
    /// document, which the group's members can read, so this is not a secret ballot.
    var hideVoters: Bool = false
    /// Quiz: the right option(s); empty = an ordinary poll. Sealed with the poll, like the options.
    var correct: [Int] = []
    /// When voting ends (ms), nil = never. Also written in the clear (`pollEndsAt`) for the rules.
    var endsAt: Double? = nil
    /// 2026-11-14: a picture per option, parallel to `options` (nil = no picture). Empty when the
    /// poll has none. Sealed with the poll; the file itself is stored like a chat photo.
    var images: [PollImage?] = []
    var isQuiz: Bool { !correct.isEmpty }
    func image(_ i: Int) -> PollImage? { i < images.count ? images[i] : nil }

    /// A poll read from its "fariin-poll:" marker text. Used by a message's own text and by a
    /// quoted channel post, whose text is the marker as the server copied it (owner 2026-11-14).
    static func parse(_ text: String) -> PollCard? {
        guard text.hasPrefix(Message.pollMarker) else { return nil }
        let b64 = String(text.dropFirst(Message.pollMarker.count))
        guard let data = Data(base64Encoded: b64),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = obj["id"] as? String,
              let q = obj["q"] as? String,
              let opts = obj["opts"] as? [String], opts.count >= 2 else { return nil }
        let correct = ((obj["quiz"] as? [Any]) ?? []).compactMap { ($0 as? NSNumber)?.intValue }
            .filter { $0 >= 0 && $0 < opts.count }
        // H-41: an end that is not a real date inside a year from now is dropped (Int() trapped on it).
        let latestEnd = (Date().timeIntervalSince1970 + 366 * 86_400) * 1000
        let ends = ((obj["ends"] as? NSNumber)?.doubleValue).flatMap { $0.isFinite && $0 <= latestEnd ? $0 : nil }
        // Pictures (2026-11-14): kept only when the array lines up with the options.
        var images: [PollImage?] = []
        if let raw = obj["imgs"] as? [Any], raw.count == opts.count {
            images = raw.map { PollImage(json: $0) }
            if images.allSatisfy({ $0 == nil }) { images = [] }
        }
        return PollCard(id: id, question: q, options: opts, multiple: obj["multi"] as? Bool ?? false,
                        hideVoters: obj["anon"] as? Bool ?? false, correct: correct,
                        endsAt: (ends ?? 0) > 0 ? ends : nil, images: images)
    }
}

/// One option's picture: the uploaded file and, when the chat seals media, its file key (the same
/// `enc` object a photo message carries). `enc` nil or `v: 0` = stored in the clear.
struct PollImage: Equatable, Hashable {
    let url: String
    let enc: EncMeta?

    init(url: String, enc: EncMeta?) { self.url = url; self.enc = enc }

    init?(json: Any?) {
        guard let o = json as? [String: Any], let url = o["url"] as? String, !url.isEmpty else { return nil }
        self.url = url
        if let e = o["enc"] as? [String: Any],
           let data = try? JSONSerialization.data(withJSONObject: e),
           let meta = try? JSONDecoder().decode(EncMeta.self, from: data) {
            enc = meta
        } else {
            enc = nil
        }
    }

    var json: [String: Any] {
        var o: [String: Any] = ["url": url]
        if let enc, !enc.isPlain { o["enc"] = enc.asDict }
        return o
    }
}

extension Message {
    static let pollMarker = "fariin-poll:"
    var poll: PollCard? { PollCard.parse(text) }
    static func pollMarkerText(id: String, question: String, options: [String], multiple: Bool,
                               hideVoters: Bool = false, correct: [Int] = [], endsAt: Double? = nil,
                               images: [PollImage?] = []) -> String {
        var obj: [String: Any] = ["id": id, "q": question, "opts": options, "multi": multiple]
        if images.count == options.count, images.contains(where: { $0 != nil }) {
            obj["imgs"] = images.map { $0.map { $0.json as Any } ?? NSNull() }
        }
        if hideVoters { obj["anon"] = true }
        if !correct.isEmpty { obj["quiz"] = correct }
        if let endsAt { obj["ends"] = Int64(endsAt) }
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        return pollMarker + data.base64EncodedString()
    }
}

// MARK: - Forward compatibility: structured feature payloads share the reserved "fariin-<feature>:"
// namespace over the text pipeline. A build that does NOT recognize a given feature (e.g. a stable
// version receiving a payload from a newer beta) renders it as a system "sent with a newer version"
// notice instead of the raw marker text. When you add a NEW feature marker, add its prefix to
// `knownFeatureMarkers` so THIS version keeps rendering it normally.
extension Message {
    /// A sticker's text for builds older than stickers (`StickerSend.oldBuildMarker`). Known here: a
    /// preview or quote that still sees it says "Sticker" (owner 2026-12-04).
    static let stickerMarker = "fariin-sticker:"
    static let knownFeatureMarkers: [String] = [contactMarker, locationMarker, pinMarker, pollMarker, liveMarker, stickerMarker]

    /// True when the text uses the reserved fariin-feature namespace with a feature this build doesn't
    /// know — i.e. it was sent by a newer app version. Matched strictly (`^fariin-<name>:`) so ordinary
    /// text that merely contains "fariin-" is never affected. (Alphanumeric so future names like
    /// `fariin-poll2:` / `fariin-livelocation:` are still caught.)
    static let featureMarkerPattern = "^fariin-[a-z0-9]+:"
    var isUnsupportedFeature: Bool {
        guard let r = text.range(of: Message.featureMarkerPattern, options: .regularExpression) else { return false }
        return !Message.knownFeatureMarkers.contains(String(text[r]))
    }

    /// True for ANY reserved feature marker (known or not), including a malformed one that failed to
    /// parse into a card — used to keep the raw marker out of text surfaces.
    var isFeatureMarker: Bool {
        text.range(of: Message.featureMarkerPattern, options: .regularExpression) != nil
    }

    /// A safe human-friendly label for surfaces that must NEVER show raw text/markers — reply quotes,
    /// clipboard, forward/info headers. For ordinary messages it is just the text; for feature markers
    /// it is a friendly noun (mirrors the chat-list preview). Media types keep their own snippet logic
    /// elsewhere; this only rescues the marker-carrying text messages.
    var safeText: String {
        if isSticker { return StickerSend.label(emoji: stickerEmoji) }   // 2026-10-17 chat stickers
        if contactCard != nil { return "Contact" }
        if locationCard != nil { return "Location" }
        if liveCard != nil { return "Live location" }
        if let p = poll { return "📊 \(p.question)" }
        if pinNotice != nil { return "Pinned a message" }
        if text.hasPrefix(Message.stickerMarker) { return StickerSend.label(emoji: stickerEmoji) }
        if isUnsupportedFeature { return "Message from a newer version" }
        if isFeatureMarker { return "Message" }   // malformed known marker → never leak the raw payload
        return text
    }
}

/// Direction and invisible marks that make text read as something it is not (bug hunt K-5, K-7,
/// K-41): U+202A-202E, U+2066-2069, U+200E, U+200F and U+061C. "niiraF" after a right-to-left
/// override draws as "Fariin"; "x<U+202E>fdp.html" reads as a PDF.
enum BidiControls {
    static let set = CharacterSet(charactersIn:
        "\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}\u{200E}\u{200F}\u{061C}")

    static func strip(_ s: String) -> String {
        guard s.rangeOfCharacter(from: set) != nil else { return s }
        return String(String.UnicodeScalarView(s.unicodeScalars.filter { !set.contains($0) }))
    }
}

/// Digits from any number pad as 0-9 (bug hunt K-50). An Arabic or Persian pad types
/// U+0660-0669 or U+06F0-06F9; codes and PINs are checked and hashed as ASCII.
enum AsciiDigits {
    /// Every Unicode decimal digit mapped to 0-9; everything else as it was.
    static func fold(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.map { u -> Unicode.Scalar in
            guard u.properties.numericType == .decimal, let v = u.properties.numericValue,
                  v >= 0, v <= 9, !(0x30...0x39).contains(u.value) else { return u }
            return Unicode.Scalar(UInt8(48 + Int(v)))
        }))
    }

    /// Only the digits, as 0-9: what a code or PIN box keeps.
    static func only(_ s: String) -> String {
        fold(s).filter { $0.isASCII && $0.isNumber }
    }
}

/// Words that open an address (Format > Link, owner 2026-11-16). UTF-16 range of the text.
struct TextLink: Codable, Equatable, Hashable {
    var location: Int
    var length: Int
    var url: String
    var range: NSRange { NSRange(location: location, length: length) }

    /// The address as it is stored and opened, or nil when it is not one we open. A bare
    /// "fariin.com" gets https; only web, mail, phone and our own links (never javascript: or file:).
    static func cleanURL(_ raw: String) -> String? {
        // A URL copied from right-to-left text often brings a direction mark at its ends
        // (U+200E, U+200F, U+061C): those are trimmed; one inside the address is still refused below.
        let edgeMarks = CharacterSet(charactersIn: "\u{200E}\u{200F}\u{061C}").union(.whitespacesAndNewlines)
        var s = raw.trimmingCharacters(in: edgeMarks)
        guard !s.isEmpty, s.count <= 2048, s.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        // Invisible characters hide what an address really is (2026-11-19 review).
        guard s.rangeOfCharacter(from: CharacterSet(charactersIn: "\u{200B}\u{200C}\u{200D}\u{2060}\u{FEFF}\u{202E}")) == nil else { return nil }
        // And every other direction mark (bug hunt K-7): the link would read as another site.
        guard s.rangeOfCharacter(from: BidiControls.set) == nil else { return nil }
        // ⛔ A SCHEME IS "letters:" AT THE START, NOT ANY COLON (2026-11-19 review): "site.com:8080",
        // "localhost:3000" and "fariin.com/a?t=1:30" were read as having a scheme and refused. A bare
        // e-mail address becomes mailto:, the way the reference app treats one (it opened as a website).
        let known = ["http", "https", "mailto", "tel", "fariin", "kulan"]
        if let r = s.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression),
           known.contains(String(s[r].dropLast()).lowercased()) {
            // Already has one of ours.
        } else if s.contains("@"), !s.contains("/"), !s.contains(":") {
            s = "mailto:" + s
        } else if s.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) != nil,
                  s.range(of: "^[A-Za-z0-9.-]+:[0-9]", options: .regularExpression) == nil {
            return nil   // some other scheme: javascript:, data:, file: ...
        } else {
            s = "https://" + s
        }
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased() else { return nil }
        switch scheme {
        case "http", "https":
            guard let host = u.host, host.contains(".") || host == "localhost" else { return nil }
            return s
        case "mailto", "tel":
            // Something after the colon: a bare "mailto:" opens an empty composer.
            guard s.count > scheme.count + 1 else { return nil }
            if scheme == "mailto" {
                let addr = s.dropFirst(scheme.count + 1).split(separator: "?").first.map(String.init) ?? ""
                guard addr.contains("@"), !addr.hasPrefix("@"), !addr.hasSuffix("@") else { return nil }
            }
            return s
        case "fariin", "kulan":
            return s
        default:
            return nil
        }
    }
}

/// One picture a chat-list reaction preview shows (see `Conversation.lastReactionToImages`).
struct ReactionThumb: Hashable {
    let url: String
    let enc: EncMeta?
}

/// Bold text (channel posts owner 2026-11-07, groups and 1:1 chats 2026-11-11). On the message, `fmt` is a JSON string
/// `[[location, length, "b"], ...]` in UTF-16 units of the sent text, sealed like `text` when the
/// chat seals. A string because Firestore cannot store a list inside a list.
///
/// LINKS (owner 2026-11-16, Format > Link like the reference app): an entry
/// `[location, length, "l", "https://..."]` in the same array. Builds before it, and Android until
/// it learns them, skip any kind but "b", so those readers see plain words.
/// Italic, underline and strikethrough (owner 2026-12-19, Format menu). In the app they ride the
/// links list as marker entries, the way custom emoji do, so every path that keeps links (send,
/// edit, backup, scheduled, the send queue) keeps them with no plumbing of its own. On the wire each
/// is its own kind, "i" / "u" / "s"; a reader that does not know a kind skips it and shows plain words.
enum TextStyleMark: String, CaseIterable {
    case italic = "i", underline = "u", strike = "s"

    static let prefix = "fariin-style:"
    var url: String { Self.prefix + rawValue }
    static func of(_ url: String) -> TextStyleMark? {
        guard url.hasPrefix(prefix) else { return nil }
        return TextStyleMark(rawValue: String(url.dropFirst(prefix.count)))
    }
    static func isMark(_ url: String) -> Bool { url.hasPrefix(prefix) }
    func link(_ r: NSRange) -> TextLink { TextLink(location: r.location, length: r.length, url: url) }
}

enum TextFormat {
    /// Sorted, clamped to `length`, overlaps and neighbours merged, empty spans dropped.
    static func normalized(_ rs: [NSRange], length: Int) -> [NSRange] {
        var out: [NSRange] = []
        for r in rs.sorted(by: { $0.location < $1.location }) {
            guard r.location != NSNotFound, r.location >= 0, r.length > 0, r.location < length else { continue }
            let c = NSRange(location: r.location, length: min(r.length, length - r.location))
            if let last = out.last, c.location <= NSMaxRange(last) {
                out[out.count - 1].length = max(NSMaxRange(last), NSMaxRange(c)) - last.location
            } else {
                out.append(c)
            }
        }
        return out
    }

    /// The wire form, or nil when nothing is bold and nothing is linked.
    static func json(_ rs: [NSRange], links: [TextLink] = []) -> String? {
        guard !rs.isEmpty || !links.isEmpty else { return nil }
        var arr: [[Any]] = rs.map { [$0.location, $0.length, "b"] }
        // A custom emoji (owner 2026-11-28, `CustomEmojiText`) rides the links in the app and goes
        // out as its own kind, "e", with the emoji's key; readers that skip "e" show the alt emoji.
        arr += links.map { l -> [Any] in
            if let key = CustomEmojiText.key(l.url) { return [l.location, l.length, "e", key] }
            if let m = TextStyleMark.of(l.url) { return [l.location, l.length, m.rawValue] }
            return [l.location, l.length, "l", l.url]
        }
        .filter { e in
            let kind = e[2] as? String ?? ""
            if kind == "e" || TextStyleMark(rawValue: kind) != nil { return true }
            return !CustomEmojiText.isMarker((e.count > 3 ? e[3] as? String : nil) ?? "")
        }
        guard let d = try? JSONSerialization.data(withJSONObject: arr) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// The links in the wire form; a bad address or range is dropped.
    static func parseLinks(_ s: String, length: Int) -> [TextLink] {
        guard s.contains("\"l\"") || s.contains("\"e\"") || s.contains("\"i\"") || s.contains("\"u\"")
                || s.contains("\"s\""), s.utf8.count <= 40_000, let d = s.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: d)) as? [Any] else { return [] }
        var out: [TextLink] = []
        for case let e as [Any] in arr.prefix(1000) where e.count >= 3 {
            // Italic / underline / strikethrough (owner 2026-12-19): back into their markers.
            if let kind = e[2] as? String, let m = TextStyleMark(rawValue: kind),
               let l = (e[0] as? NSNumber)?.intValue, let n = (e[1] as? NSNumber)?.intValue, n > 0 {
                out.append(m.link(NSRange(location: l, length: n)))
                continue
            }
            guard e.count >= 4 else { continue }
            // A custom emoji (owner 2026-11-28): back into the in-app link form, a known key only.
            if e[2] as? String == "e", let l = (e[0] as? NSNumber)?.intValue,
               let n = (e[1] as? NSNumber)?.intValue, let key = e[3] as? String, CustomReaction.isCustom(key), n > 0 {
                out.append(TextLink(location: l, length: n, url: CustomEmojiText.marker + key))
                continue
            }
            guard e[2] as? String == "l", let l = (e[0] as? NSNumber)?.intValue,
                  let n = (e[1] as? NSNumber)?.intValue, let raw = e[3] as? String,
                  let url = TextLink.cleanURL(raw) else { continue }
            out.append(TextLink(location: l, length: n, url: url))
        }
        return normalizedLinks(out, length: length)
    }

    /// Sorted, clamped to `length`, empty ones dropped; where two overlap the earlier one wins.
    static func normalizedLinks(_ ls: [TextLink], length: Int) -> [TextLink] {
        // Style marks (owner 2026-12-19) may lie over links, emoji and each other: each kind is
        // merged on its own, like bold, and comes after the links.
        var marks: [TextLink] = []
        if ls.contains(where: { TextStyleMark.isMark($0.url) }) {
            for m in TextStyleMark.allCases {
                let rs = ls.filter { TextStyleMark.of($0.url) == m }.map(\.range)
                marks += normalized(rs, length: length).map(m.link)
            }
        }
        var out: [TextLink] = []
        for k in ls.sorted(by: { $0.location < $1.location }) where !TextStyleMark.isMark(k.url) {
            guard k.location >= 0, k.length > 0, k.location < length else { continue }
            var c = k
            c.length = min(k.length, length - k.location)
            if let last = out.last, c.location < NSMaxRange(last.range) { continue }
            out.append(c)
        }
        return out + marks
    }

    /// Reads the wire form; anything malformed or out of range is dropped.
    static func parse(_ s: String, length: Int) -> [NSRange] {
        guard s.utf8.count <= 40_000, let d = s.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: d)) as? [Any] else { return [] }
        var rs: [NSRange] = []
        for case let e as [Any] in arr.prefix(1000) where e.count >= 3 {
            guard let l = (e[0] as? NSNumber)?.intValue, let n = (e[1] as? NSNumber)?.intValue,
                  e[2] as? String == "b", l >= 0, n > 0, l <= length, n <= length else { continue }
            rs.append(NSRange(location: l, length: n))
        }
        return normalized(rs, length: length)
    }

    /// Draws the italic / underline / strikethrough marks among `links` onto `a` (owner 2026-12-19).
    /// Italic keeps each run's own font (bold stays bold) and adds the slant.
    static func applyStyles(_ links: [TextLink], to a: NSMutableAttributedString) {
        for k in links {
            guard let m = TextStyleMark.of(k.url), k.location >= 0, NSMaxRange(k.range) <= a.length else { continue }
            switch m {
            case .underline: a.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: k.range)
            case .strike: a.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: k.range)
            case .italic:
                a.enumerateAttribute(.font, in: k.range) { v, r, _ in
                    let f = (v as? UIFont) ?? .systemFont(ofSize: 17)
                    a.addAttribute(.font, value: italic(f), range: r)
                }
            }
        }
    }

    /// The same font with a slant; the font itself when the system has no italic of it.
    static func italic(_ f: UIFont) -> UIFont {
        guard !f.fontDescriptor.symbolicTraits.contains(.traitItalic),
              let d = f.fontDescriptor.withSymbolicTraits(f.fontDescriptor.symbolicTraits.union(.traitItalic)) else { return f }
        return UIFont(descriptor: d, size: f.pointSize)
    }

    static func spans(_ rs: [NSRange]) -> [[Int]]? {
        rs.isEmpty ? nil : rs.map { [$0.location, $0.length] }
    }

    static func ranges(_ spans: [[Int]]?) -> [NSRange] {
        (spans ?? []).compactMap { $0.count == 2 ? NSRange(location: $0[0], length: $0[1]) : nil }
    }

    // MARK: Copy and paste keep bold (owner 2026-11-11)

    /// Copy: the plain words, plus rich text with the bold when there is some, so a paste here or
    /// in another app keeps it.
    static func copy(_ text: String, bold: [NSRange], links: [TextLink] = []) {
        let rs = normalized(bold, length: (text as NSString).length)
        let ls = normalizedLinks(links, length: (text as NSString).length)
        let rtf: Data? = rs.isEmpty && ls.isEmpty ? nil : {
            let a = NSMutableAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 17)])
            for r in rs { a.addAttribute(.font, value: UIFont.boldSystemFont(ofSize: 17), range: r) }
            // A custom emoji is copied as its alt emoji, never as a link (owner 2026-11-28).
            for k in ls where !CustomEmojiText.isMarker(k.url) && !TextStyleMark.isMark(k.url) { if let u = URL(string: k.url) { a.addAttribute(.link, value: u, range: k.range) } }
            TextFormat.applyStyles(ls, to: a)
            return try? a.data(from: NSRange(location: 0, length: a.length),
                               documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        }()
        guard let rtf else { UIPasteboard.general.string = text; return }
        UIPasteboard.general.items = [["public.utf8-plain-text": text, "public.rtf": rtf]]
    }

    /// The rich text on the pasteboard, if any of it is bold or linked: its plain words, bold spans
    /// and links. Nil sends the paste down the ordinary plain-text way.
    static func pastedBold() -> (text: String, bold: [NSRange], links: [TextLink])? {
        let pb = UIPasteboard.general
        let kinds: [(String, NSAttributedString.DocumentType)] = [
            ("com.apple.flat-rtfd", .rtfd), ("public.rtf", .rtf), ("public.html", .html)]
        for (uti, type) in kinds {
            guard let d = pb.data(forPasteboardType: uti), d.count <= 2_000_000,
                  let a = try? NSAttributedString(data: d, options: [.documentType: type],
                                                  documentAttributes: nil) else { continue }
            // Pictures or other attachments: not a text paste.
            if a.string.contains("\u{FFFC}") { return nil }
            var rs: [NSRange] = []
            a.enumerateAttribute(.font, in: NSRange(location: 0, length: a.length)) { v, r, _ in
                guard let f = v as? UIFont else { return }
                let w = (f.fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any])?[.weight] as? CGFloat ?? 0
                if f.fontDescriptor.symbolicTraits.contains(.traitBold) || w >= UIFont.Weight.semibold.rawValue - 0.01 {
                    rs.append(r)
                }
            }
            // Linked words (copied here, or from a web page), but not a bare address: the bubble
            // finds those itself.
            var ls: [TextLink] = []
            a.enumerateAttribute(.link, in: NSRange(location: 0, length: a.length)) { v, r, _ in
                let raw = (v as? URL)?.absoluteString ?? (v as? String)
                guard let raw, let url = TextLink.cleanURL(raw) else { return }
                let words = (a.string as NSString).substring(with: r)
                guard TextLink.cleanURL(words) != url else { return }
                ls.append(TextLink(location: r.location, length: r.length, url: url))
            }
            // Italic, underline, strikethrough (owner 2026-12-19), as markers beside the links.
            let all = NSRange(location: 0, length: a.length)
            a.enumerateAttribute(.font, in: all) { v, r, _ in
                if let f = v as? UIFont, f.fontDescriptor.symbolicTraits.contains(.traitItalic) { ls.append(TextStyleMark.italic.link(r)) }
            }
            a.enumerateAttribute(.underlineStyle, in: all) { v, r, _ in
                // A linked word's own line is the link's, not an underline.
                if let n = v as? Int, n != 0, a.attribute(.link, at: r.location, effectiveRange: nil) == nil {
                    ls.append(TextStyleMark.underline.link(r))
                }
            }
            a.enumerateAttribute(.strikethroughStyle, in: all) { v, r, _ in
                if let n = v as? Int, n != 0 { ls.append(TextStyleMark.strike.link(r)) }
            }
            // HTML ends with a line break of its own; the bold must not reach past the words.
            var text = a.string
            // Blank lines (owner 2026-11-19: TITLE, an empty line, the description lost the empty
            // line). Rich text read back from HTML folds empty paragraphs away, while the plain copy
            // on the same pasteboard still has them. When the two differ only in white space, the
            // plain words win and the bold and links are moved onto them.
            if let plain = pb.string, plain != text, let map = whitespaceMap(from: text, to: plain) {
                rs = rs.compactMap { map($0) }
                ls = ls.compactMap { k in map(k.range).map { TextLink(location: $0.location, length: $0.length, url: k.url) } }
                text = plain
            }
            while text.hasSuffix("\n") { text.removeLast() }
            let n = (text as NSString).length
            let out = normalized(rs, length: n), links = normalizedLinks(ls, length: n)
            return out.isEmpty && links.isEmpty ? nil : (text, out, links)
        }
        return nil
    }

    /// Moves a range in `a` onto `b` when the two strings hold the same characters apart from white
    /// space (spaces, tabs, line breaks). Nil when they differ in anything else.
    static func whitespaceMap(from a: String, to b: String) -> ((NSRange) -> NSRange?)? {
        let x = Array(a.utf16), y = Array(b.utf16)
        func ws(_ c: UInt16) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 || c == 0xA0 || c == 0x2028 || c == 0x2029 }
        var pos = [Int](repeating: 0, count: x.count + 1)   // where each unit of `a` lands in `b`
        var i = 0, j = 0
        while i < x.count || j < y.count {
            if i < x.count, j < y.count, x[i] == y[j] { pos[i] = j; i += 1; j += 1; continue }
            if j < y.count, ws(y[j]) { j += 1; continue }
            if i < x.count, ws(x[i]) { pos[i] = j; i += 1; continue }
            return nil
        }
        pos[x.count] = y.count
        return { r in
            guard r.location >= 0, NSMaxRange(r) <= x.count, r.length > 0 else { return nil }
            let s = pos[r.location], e = min(pos[NSMaxRange(r) - 1] + 1, y.count)
            return e > s ? NSRange(location: s, length: e - s) : nil
        }
    }
}


/// F-27: whether a link card's address is one of the links in its message's text. Compared without
/// the scheme, a leading "www." or a trailing "/", because the sender reads a bare "fariin.com" as
/// https (`LinkPreviewService.firstURL`).
enum CardLinkCheck {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func text(_ text: String, holds url: String) -> Bool {
        guard let d = detector, text.contains(".") else { return false }
        let want = key(url)
        let r = NSRange(text.startIndex..., in: text)
        return d.matches(in: text, range: r).contains { m in
            guard let u = m.url else { return false }
            return key(u.absoluteString) == want
        }
    }

    private static func key(_ s: String) -> String {
        var k = s.lowercased()
        for p in ["https://", "http://"] where k.hasPrefix(p) { k.removeFirst(p.count) }
        if k.hasPrefix("www.") { k.removeFirst(4) }
        while k.hasSuffix("/") { k.removeLast() }
        return k
    }
}
