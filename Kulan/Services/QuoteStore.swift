import Foundation
import FirebaseFunctions
import FirebaseAuth

/// What a quoted channel post's card shows (owner 2026-11-06). Everything here comes from the
/// server's `getQuotes`, which decides per reader, every time, whether the source channel may be
/// seen: `.ok` is the post as it was when quoted, `.deleted` keeps the channel's face and says Post
/// deleted, `.hidden` shows nothing of the post (the channel is private to this reader, or closed).
struct QuoteCard: Equatable, Codable {
    enum State: String, Equatable, Codable { case ok, deleted, hidden, gone }
    var state: State
    var cid = ""
    var mid = ""
    var title = ""
    var photoUrl = ""
    var username = ""
    var text = ""
    /// "text", "photo", "video", "album" or "music" (a song or a playlist, 2026-11-21).
    var kind = "text"
    var image = ""
    /// An album post's pictures, 2 to 4, in order (owner 2026-11-08: a 2 photo post quoted showed
    /// one). `image` is still the first. Optional so cards saved by older builds still decode.
    var images: [String]? = nil
    /// Shown because I can see the chat it was posted in, not the private channel it came from
    /// (owner 2026-11-08): the card shows, a tap says the channel is private.
    /// Optional so cards saved by older builds still decode.
    var locked: Bool? = nil
    /// A quoted video's length in seconds, for the card's play badge (2026-11-21). Optional so cards
    /// saved by older builds still decode; the server's answer does not carry it.
    var duration: Double? = nil
    /// The source channel's blue badge, as the server reads it each time (2026-11-21, owner: a quote
    /// of verified VE3 showed no seal). nil = not said (an older server, a card saved by an older
    /// build, a copy without it): the row then asks what this phone knows of the channel.
    var verified: Bool? = nil
    /// F-40: true for the copy a message carries (`init(embedded:)`). Anyone can write that copy, so
    /// it never shows the blue seal; only the server's answer does. Optional so older caches decode.
    var unconfirmed: Bool? = nil
    // ⛔ A QUOTED SONG OR PLAYLIST (owner 2026-11-21, design "QA": a playlist's quote read "Album").
    // `kind == "music"`: the cover is `image` (the post's preview picture), then the name over its
    // line, "Playlist · N songs" or "<artist> · 3:07" ("Song" until this phone knows the tags), and
    // the first song's own file, so the card's play glyph plays it here. All optional, so cards
    // saved by older builds still decode; an older server sends none of them.
    var musicTitle: String? = nil
    var musicSub: String? = nil
    /// The songs in a playlist (2 or more); 1 for a song.
    var count: Int? = nil
    /// The first song's file: an https link or the channel's R2 file, stored in the clear (the
    /// server only names one that is). nil = the card cannot play it; a tap opens the post.
    var fileUrl: String? = nil
    var fileName: String? = nil
    var fileSize: Int? = nil
    /// A quoted video's own file (2026-11-21, owner: a quote sent with its text hidden opens its
    /// media in the viewer): the post's clip, stored in the clear in the channel's own folder
    /// (`isPostFile`), so the viewer can play it. Read off the post by the phone that quotes it and
    /// carried in the message's copy; the server's answer has none. nil = only the poster is known.
    /// Optional so cards saved by older builds still decode.
    var video: String? = nil
    /// ⛔ MEDIA CARRIED FROM ANOTHER CHANNEL (owner 2026-11-26). A post sent while quoting with the
    /// quote's text hidden (`quote.mediaOnly`) shows the quoted post's photo, video or album as its
    /// own. Quoted again, this card keeps that media (the server's snapshot takes it from the inner
    /// quote) and names the channel it came from: its id, name and photo. The server sends the name
    /// only to a reader who may see that channel. nil for every other card; optional so cards saved
    /// by older builds still decode.
    var viaCid: String? = nil
    var viaTitle: String? = nil
    var viaPhoto: String? = nil

    init(state: State) { self.state = state }

    /// A file stored in the folder of this card's channel, or of the channel its media came from.
    func holdsFile(_ s: String) -> Bool {
        Self.isPostFile(s, cid: cid) || (viaCid.map { Self.isPostFile(s, cid: $0) } ?? false)
    }

    /// The via fields of a card answer or a message's copy, held to their shape and limits.
    fileprivate mutating func readVia(_ d: [String: Any]) {
        guard let v = d["via"] as? String, !v.isEmpty, v.count <= 128, !v.contains("_"), !v.contains("/"),
              ["photo", "video", "album"].contains(kind) else { return }
        viaCid = v
        let t = (d["viaTitle"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        viaTitle = t.isEmpty ? nil : String(t.prefix(128))
        let ph = d["viaPhotoUrl"] as? String ?? ""
        viaPhoto = ph.isEmpty || ph.count > 2048 || !(ph.hasPrefix("https://") || ph.hasPrefix("fariin-photo://")) ? nil : ph
    }

    /// A playlist (two songs or more), not a single song.
    var isPlaylist: Bool { kind == "music" && (count ?? 0) >= 2 }

    /// The music row's name: the playlist's or the song's.
    var musicName: String {
        let n = (musicTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? (isPlaylist ? "Playlist" : "Song") : n
    }

    /// The music row's second line.
    var musicLine: String {
        let s = (musicSub ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty { return s }
        return isPlaylist ? "Playlist · \(count ?? 0) songs" : "Song"
    }

    /// The song the card plays (the playlist's first): keyed by the post's id, the key the post's
    /// own bubble caches and plays that file under (`MusicTrackRef.id`), so a song already fetched
    /// in the channel plays at once and the two show the same state. nil when it cannot be played.
    var musicTrack: MusicTrackRef? {
        guard kind == "music", state == .ok, !mid.isEmpty, let url = fileUrl, !url.isEmpty else { return nil }
        return MusicTrackRef(id: mid, url: url, enc: .plain, fileName: fileName ?? "Audio", fileSize: fileSize ?? 0)
    }

    /// The music fields of a card answer or a message's copy, held to their shape and limits.
    /// `url` keeps only an address the card may load (an https link or the channel's R2 file).
    fileprivate mutating func readMusic(_ d: [String: Any], url: (String) -> String) {
        guard kind == "music" else { return }
        func line(_ k: String) -> String? {
            guard let s = d[k] as? String, !s.isEmpty else { return nil }
            return s.count > 128 ? String(s.prefix(128)) : s
        }
        musicTitle = line("musicTitle")
        musicSub = line("musicSub")
        if let n = (d["count"] as? NSNumber)?.intValue, n >= 1 { count = min(n, 100) }
        let f = url(d["fileUrl"] as? String ?? "")
        fileUrl = f.isEmpty ? nil : f
        if fileUrl != nil {
            let name = d["fileName"] as? String ?? ""
            fileName = name.isEmpty ? nil : String(name.prefix(200))
            if let n = (d["fileSize"] as? NSNumber)?.intValue, n > 0 { fileSize = n }
        }
    }

    /// An https link or a channel's R2 file (`isMediaRef`), else "".
    fileprivate static func cardUrl(_ s: String) -> String {
        (s.count <= 2048 && s.hasPrefix("https://")) || isMediaRef(s) ? s : ""
    }

    /// A video card's clip (`video`), only a file in its own channel's folder (`isPostFile`).
    fileprivate mutating func readVideo(_ d: [String: Any]) {
        guard kind == "video", let v = d["video"] as? String, holdsFile(v) else { return }
        video = v
    }

    /// The music fields this card leaves in a message's copy.
    private func writeMusic(_ w: inout [String: Any]) {
        guard kind == "music" else { return }
        if let musicTitle, !musicTitle.isEmpty { w["musicTitle"] = musicTitle }
        if let musicSub, !musicSub.isEmpty { w["musicSub"] = musicSub }
        if let count { w["count"] = count }
        if let fileUrl, !fileUrl.isEmpty {
            w["fileUrl"] = fileUrl
            if let fileName { w["fileName"] = fileName }
            if let fileSize { w["fileSize"] = fileSize }
        }
    }

    /// A quoted song's line from what this phone knows of it: "<artist> · 3:07" once its tags are
    /// read (the post was played or fetched here), else nil. The server cannot read a song's tags.
    @MainActor static func songLine(trackId: String) -> String? {
        let meta = MusicMetaStore.shared.meta(trackId)
        var length: Double? = nil
        if let d = meta?.duration, d > 0 { length = d } else { length = VoiceNotePlayer.shared.duration(for: trackId) }
        let parts = [meta?.artist ?? "", length.map { MusicFiles.clock($0) } ?? ""].filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Fills the music part from post `m` as it is on screen, when it is a song or a playlist. Used
    /// for the card the composer draws before the server answers; its line (the artist and length
    /// this phone read from the tags) and file are kept over the server's (`keepingMedia`).
    @MainActor mutating func fillMusic(from m: Message) {
        guard m.type == "file" else { return }
        let playlist = m.isPlaylist
        guard playlist || MusicFiles.isAudio(fileName: m.fileName) else { return }
        kind = "music"
        if playlist {
            let name = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let n = m.tracks?.count ?? 0
            musicTitle = (name.isEmpty || name == "…" || name == "🔒") ? nil : String(name.prefix(128))
            count = n
            musicSub = "Playlist · \(n) songs"
        } else {
            let base = ((m.fileName ?? "") as NSString).deletingPathExtension
            musicTitle = MusicMetaStore.shared.meta(m.id)?.title ?? (base.isEmpty ? nil : String(base.prefix(128)))
            count = 1
            musicSub = Self.songLine(trackId: m.id)
        }
        // The cover: the post's preview picture, when it is stored in the clear.
        if let t = m.thumbUrl, !t.isEmpty, m.thumbEnc?.isPlain ?? true { image = t } else { image = "" }
        images = nil
        if let u = m.fileUrl, !u.isEmpty, m.enc?.isPlain ?? true {
            fileUrl = u
            fileName = m.fileName
            fileSize = m.fileSize
        }
    }

    /// ⛔ A CHANNEL'S OWN MEDIA FILE ON R2 (2026-11-21, owner: "images/videos disappear when I
    /// quote VE3"). Channel media uploaded since r2Media went on is stored as "r2:chat/{cid}/{file}",
    /// not an https link, and the server's snapshot only kept https pictures, so every newer post
    /// was quoted with no picture. Accepted: a group's or channel's folder only (a forwarded post
    /// keeps the folder it came from), never a 1:1 chat's ("<uidA>_<uidB>", sealed end to end).
    /// Any signed-in reader may fetch such a file (`mediaSign`), as the post itself.
    static func isMediaRef(_ s: String) -> Bool {
        guard s.count <= 512, s.hasPrefix("r2:chat/") else { return false }
        let parts = s.dropFirst("r2:chat/".count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return false }
        let folder = parts[0], file = parts[1]
        return !folder.contains("_") && !folder.contains(".") && !file.contains("..")
    }

    /// A file stored in channel `cid`'s own folder (2026-11-21, a quoted video's clip): its R2 file
    /// ("r2:chat/{cid}/{file}"), or its Firebase Storage link ("…/o/chat%2F{cid}%2F…"). Anything
    /// else, a web address or another chat's file, is never taken as the post's clip.
    static func isPostFile(_ s: String, cid: String) -> Bool {
        guard !cid.isEmpty, !cid.contains("_"), s.count <= 2048 else { return false }
        if isMediaRef(s) { return s.hasPrefix("r2:chat/\(cid)/") }
        guard let u = URL(string: s), u.scheme == "https", u.host == "firebasestorage.googleapis.com" else { return false }
        return s.contains("/o/chat%2F\(cid)%2F")
    }

    /// This card with the post's picture(s) and length taken from `other`, a card of the SAME post
    /// that has them, when this one has none (the server's answer for a post whose media is on R2).
    /// Only R2 files are taken over (`isMediaRef`), never another web address.
    func keepingMedia(of other: QuoteCard) -> QuoteCard {
        guard state == .ok, other.state == .ok, !cid.isEmpty, cid == other.cid, mid == other.mid,
              kind != "text" else { return self }
        var c = self
        if c.image.isEmpty, Self.isMediaRef(other.image) {
            c.image = other.image
            let pics = (other.images ?? []).filter { Self.isMediaRef($0) }
            c.images = pics.count >= 2 ? Array(pics.prefix(4)) : nil
        }
        if c.kind == "video", c.duration == nil { c.duration = other.duration }
        // The clip itself (2026-11-21), only a file in this post's own channel folder.
        if c.kind == "video", c.video == nil, let v = other.video, c.holdsFile(v) { c.video = v }
        if c.verified == nil { c.verified = other.verified }
        // A song's line as this phone read it from the tags ("<artist> · 3:07"), over the server's
        // "Song"; the file when the answer has none (an R2 file only).
        if c.kind == "music", other.kind == "music" {
            if !c.isPlaylist, c.musicSub == nil || c.musicSub == "Song", let s = other.musicSub, !s.isEmpty { c.musicSub = s }
            if c.fileUrl == nil, let f = other.fileUrl, Self.isMediaRef(f) {
                c.fileUrl = f; c.fileName = other.fileName; c.fileSize = other.fileSize
            }
            if c.count == nil { c.count = other.count }
        }
        return c
    }

    init?(_ d: [String: Any]) {
        switch d["state"] as? String {
        case "ok": state = .ok
        case "deleted": state = .deleted
        case "private": state = .hidden
        case "gone": state = .gone
        default: return nil
        }
        cid = d["cid"] as? String ?? ""
        mid = d["mid"] as? String ?? ""
        title = d["title"] as? String ?? ""
        photoUrl = d["photoUrl"] as? String ?? ""
        username = d["username"] as? String ?? ""
        text = d["text"] as? String ?? ""
        kind = d["kind"] as? String ?? "text"
        image = d["image"] as? String ?? ""
        images = d["images"] as? [String]
        locked = d["locked"] as? Bool
        duration = Self.cleanDuration(d["dur"])
        verified = d["verified"] as? Bool
        readMusic(d, url: Self.cardUrl)
        readVia(d)
        readVideo(d)
    }

    private static func cleanDuration(_ v: Any?) -> Double? {
        guard let n = (v as? NSNumber)?.doubleValue, n.isFinite, n > 0, n <= 86_400 else { return nil }
        return n
    }

    // ⛔ THE CARD TRAVELS IN THE MESSAGE (2026-11-19, owner: quoted posts in a channel sat on grey
    // bars before the card came; in the reference app the quoted content is inside the message).
    // The sender writes a small copy of the card it got from `createQuote` into the message's own
    // `quote` map, beside `qid`:
    //   quote: { qid, state: "ok", cid, mid, title, photoUrl, username, text (<= 300 chars, a poll
    //            marker whole), kind, image, images (<= 4) }
    // Only in a chat whose messages go in the clear (a channel, a group that stopped end-to-end
    // encryption); a 1:1 or a still-sealed group writes `{ qid }` alone (`ChatService.quoteWire`).
    // Every key but `qid` is optional: older builds and other phones write `{ qid }` alone. A phone
    // with no server answer yet draws this copy at once; the server is still asked, and its answer
    // (deleted, private, gone) always wins once it lands. Anyone can write anything here, so the
    // copy is held to the card's own shape and limits and is never kept as an answer.

    /// The longest quoted text that travels in a message.
    static let wireTextMax = 300

    /// The copy a message carries, read back. nil when there is none, or it is not a shown card.
    init?(embedded d: [String: Any]) {
        guard d["state"] as? String == "ok" else { return nil }
        func str(_ k: String, _ max: Int) -> String {
            guard let s = d[k] as? String else { return "" }
            return s.count > max ? String(s.prefix(max)) : s
        }
        state = .ok
        cid = str("cid", 128)
        // An https link, or a channel's R2 file (`isMediaRef`).
        func url(_ s: String) -> String {
            (s.count <= 2048 && s.hasPrefix("https://")) || Self.isMediaRef(s) ? s : ""
        }
        mid = str("mid", 128)
        title = str("title", 256)
        photoUrl = url(d["photoUrl"] as? String ?? "")
        username = str("username", 64)
        let t = d["text"] as? String ?? ""
        text = PollCard.parse(t) != nil && t.count <= 4000 ? t : (t.count > Self.wireTextMax ? String(t.prefix(Self.wireTextMax)) : t)
        let k = d["kind"] as? String ?? "text"
        kind = ["text", "photo", "video", "album", "music"].contains(k) ? k : "text"
        image = url(d["image"] as? String ?? "")
        let pics = ((d["images"] as? [Any]) ?? []).compactMap { $0 as? String }.map(url).filter { !$0.isEmpty }
        images = pics.isEmpty ? nil : Array(pics.prefix(4))
        locked = nil
        duration = kind == "video" ? Self.cleanDuration(d["dur"]) : nil
        // F-40: the sender's word on the seal is not kept (see `unconfirmed`).
        verified = nil
        unconfirmed = true
        readMusic(d, url: url)
        readVia(d)
        readVideo(d)
        guard !title.isEmpty || !text.isEmpty || !image.isEmpty || kind == "music" else { return nil }
    }

    /// The copy this card leaves in a message's `quote` map (without `qid`). Empty when the card is
    /// not one to show (deleted, private, gone) or is only shown to me through another chat.
    var wire: [String: Any] {
        guard state == .ok, locked != true else { return [:] }
        var w: [String: Any] = ["state": "ok", "kind": kind]
        if !cid.isEmpty { w["cid"] = cid }
        if !mid.isEmpty { w["mid"] = mid }
        if !title.isEmpty { w["title"] = title }
        if !photoUrl.isEmpty { w["photoUrl"] = photoUrl }
        if !username.isEmpty { w["username"] = username }
        if !text.isEmpty {
            // A poll's marker goes whole (cut, it is no poll); any other text is cut to 300.
            w["text"] = PollCard.parse(text) != nil && text.count <= 4000
                ? text : (text.count > Self.wireTextMax ? String(text.prefix(Self.wireTextMax)) : text)
        }
        if !image.isEmpty { w["image"] = image }
        if let images, !images.isEmpty { w["images"] = Array(images.prefix(4)) }
        if kind == "video", let duration, duration > 0 { w["dur"] = Int(duration.rounded()) }
        if let verified { w["verified"] = verified }
        writeMusic(&w)
        if let viaCid, !viaCid.isEmpty {
            // Only the id travels in the copy (review 2026-11-26): the source may be a private channel,
            // and its name and photo come from the server, which leaves them out for a reader who may
            // not see it.
            w["via"] = viaCid
        }
        if kind == "video", let video, holdsFile(video) { w["video"] = video }
        return w
    }

    /// A quoted poll post (owner 2026-11-14): the question and options from the marker the post's
    /// text carries. The card draws them as a small live poll; every text surface says "Poll: ...".
    var poll: PollCard? { state == .ok ? PollCard.parse(text) : nil }

    /// The card's lines, as the bubble draws them.
    var heading: String {
        switch state {
        case .ok, .deleted: return title.isEmpty ? "Channel" : title
        case .hidden, .gone: return "Channel post"
        }
    }

    var body: String {
        switch state {
        case .ok:
            // A poll post's text is its marker (owner 2026-11-14: the card printed "fariin-poll:eyJ...").
            if let poll { return "Poll: \(poll.question)" }
            // A playlist says so ("Playlist · 2 songs"), a song its name (2026-11-21: it read "Album").
            if kind == "music" { return isPlaylist ? musicLine : musicName }
            if text.range(of: Message.featureMarkerPattern, options: .regularExpression) != nil { return "Post" }
            // An article's card post carries its old-app lines ("Update Fariin to read the full
            // article:" and a link); the quote bar above the composer showed them (mockup step 14).
            if let a = ArticleQuoteLines.parse(text, mid: mid) { return "Article: \(a.title)" }
            if !text.isEmpty { return text }
            switch kind {
            case "photo": return "Photo"
            case "video": return "Video"
            case "album": return "Album"
            default: return "Post"
            }
        case .deleted: return "Post deleted"
        case .hidden: return "This channel is private"
        case .gone: return "Content unavailable"
        }
    }
}

/// ⛔ THE QUOTE CARDS, ASKED FROM THE SERVER (owner 2026-11-06). Rows ask `card(_:)` as they are
/// drawn; misses and answers older than `fresh` are fetched together (up to 50 ids a call). A
/// changed answer bumps the open chat's rows (`LiveGroupCard.noteChanged`), so a channel that
/// becomes visible again shows its quote without anyone reopening the chat.
@MainActor final class QuoteStore {
    static let shared = QuoteStore()

    nonisolated static func isQid(_ s: String) -> Bool {
        s.count == 16 && s.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
    }

    private var cards: [String: QuoteCard] = [:]
    /// When each card was last drawn: the oldest go first past `keep` (2026-11-06 audit: the old
    /// trim kept an arbitrary 500, so random cards read "Loading…" again after a relaunch).
    private var lastUsed: [String: Date] = [:]
    private let keep = 800
    private var fetchedAt: [String: Date] = [:]
    private var queued = Set<String>()
    private var inFlight = Set<String>()
    /// qid -> every "cid/mid" message the quote card sits in (`noteHost`), oldest first. The newest
    /// is sent with `getQuotes`. A list, not one value (audit Q11): two rows with the same qid (a
    /// pending row beside the landed one, a retried send) swapped one host for the other on every
    /// model build, and each swap threw the answer away and asked the server again.
    private var hosts: [String: [String]] = [:]
    /// "private" answers for a card that has a host, asked again a few times (audit Q1).
    private var privateTries: [String: Int] = [:]

    /// ⛔ A QUOTE IS SEEN BY WHOEVER SEES THE CHAT IT WAS POSTED IN (owner 2026-11-08: a private
    /// channel's post quoted into his public channel read "This channel is private" to its
    /// followers). The server shows the snapshot to a reader of the hosting chat when the quote was
    /// really sent in that message and the source channel still allows sharing.
    func noteHost(_ qid: String, cid: String, mid: String) {
        guard Self.isQid(qid), !cid.isEmpty, !mid.isEmpty else { return }
        let h = cid + "/" + mid
        var list = hosts[qid] ?? []
        guard !list.contains(h) else { return }
        list.append(h)
        if list.count > 8 { list.removeFirst(list.count - 8) }
        hosts[qid] = list
        // Only a card that answered "private" is asked again with the new host; no other answer
        // depends on where the card sits.
        if cards[qid]?.state == .hidden {
            fetchedAt[qid] = nil
            // 0, not nil: the "private" now on hand is provisional again until the new host is asked
            // (`isProvisionalPrivate`).
            privateTries[qid] = 0
        }
    }

    /// The card answered "private" but is still being asked again (the hosting message's trigger may
    /// not have marked the quote as sent yet, audit Q1). The row keeps the copy the message carries
    /// meanwhile, so a good card does not flip to "This channel is private" and back. Once the
    /// retries are used up the server's "private" wins.
    func isProvisionalPrivate(_ qid: String) -> Bool {
        guard cards[qid]?.state == .hidden, let n = privateTries[qid] else { return false }
        return n <= 3
    }
    private var flushScheduled = false
    /// How long an answer is trusted before the server is asked again (access can change).
    private let fresh: TimeInterval = 120

    /// ⛔ THE CARDS ARE KEPT ON DISK (owner 2026-11-06: after a restart every quote in a channel read
    /// "Loading…" until the server answered). The last answers draw on the first frame; each is still
    /// asked again at once (no `fetchedAt` is restored), so access lost since then hides it within a
    /// moment. One file per account, up to 500 cards.
    /// v2 (2026-11-19) keeps when each card was last drawn beside it. v1 kept the cards alone, so
    /// after a relaunch every card had the same (no) age and the save and the trim kept an arbitrary
    /// 500 / 800 of them. A v1 file is still read once, its cards all aged the same.
    private static func fileURL(_ version: Int = 2) -> URL? {
        guard let uid = Auth.auth().currentUser?.uid else { return nil }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("quoteCards.\(uid).v\(version).json")
    }
    private struct Saved: Codable {
        var cards: [String: QuoteCard]
        /// qid -> last drawn, seconds since 1970.
        var used: [String: Double]
    }
    private var saveScheduled = false

    private init() {
        if let url = Self.fileURL(), let d = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode(Saved.self, from: d) {
            cards = saved.cards
            let old = Date().addingTimeInterval(-86_400)
            for k in saved.cards.keys { lastUsed[k] = saved.used[k].map { Date(timeIntervalSince1970: $0) } ?? old }
        } else if let url = Self.fileURL(1), let d = try? Data(contentsOf: url),
                  let saved = try? JSONDecoder().decode([String: QuoteCard].self, from: d) {
            cards = saved
            // No ages in a v1 file: all the same, older than anything drawn from now on.
            let old = Date().addingTimeInterval(-86_400)
            for k in saved.keys { lastUsed[k] = old }
            try? FileManager.default.removeItem(at: url)
            scheduleSave()   // written again as v2 at once, so the cards outlive this launch
        }
    }

    private func scheduleSave() {
        guard !saveScheduled, let url = Self.fileURL() else { return }
        saveScheduled = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            saveScheduled = false
            let newest = cards.keys.sorted { (lastUsed[$0] ?? .distantPast) > (lastUsed[$1] ?? .distantPast) }.prefix(500)
            var kept: [String: QuoteCard] = [:]
            var used: [String: Double] = [:]
            for k in newest {
                guard let c = cards[k] else { continue }
                kept[k] = c
                if let u = lastUsed[k] { used[k] = u.timeIntervalSince1970 }
            }
            let snap = Saved(cards: kept, used: used)
            Task.detached(priority: .utility) {
                if let d = try? JSONEncoder().encode(snap) { try? d.write(to: url, options: .atomic) }
            }
        }
    }

    /// The card for `qid`, or nil while the first answer is on its way. Asking also schedules a
    /// refresh when the answer is old.
    func card(_ qid: String) -> QuoteCard? {
        let stale = fetchedAt[qid].map { Date().timeIntervalSince($0) > fresh } ?? true
        if stale { request(qid) }
        if cards[qid] != nil { lastUsed[qid] = Date() }
        return cards[qid]
    }

    /// Past `keep` cards in memory, the least recently drawn go.
    private func trim() {
        guard cards.count > keep else { return }
        let old = cards.keys.sorted { (lastUsed[$0] ?? .distantPast) < (lastUsed[$1] ?? .distantPast) }.prefix(cards.count - keep)
        for k in old { cards[k] = nil; lastUsed[k] = nil; fetchedAt[k] = nil }
    }

    /// Sign-out (SessionWipe): nothing of this account's cards outlives it, in memory or on disk.
    func reset() {
        // Every account's card file (2026-11-06 audit: sign-out runs after Auth.signOut, so there is no
        // uid left to name this account's file by).
        if let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
           let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
            for n in names where n.hasPrefix("quoteCards.") { try? FileManager.default.removeItem(at: dir.appendingPathComponent(n)) }
        }
        for t in pending.values { t.cancel() }
        cards.removeAll(); lastUsed.removeAll(); fetchedAt.removeAll(); queued.removeAll()
        hosts.removeAll(); privateTries.removeAll()
        mediaOnlyQids.removeAll(); UserDefaults.standard.removeObject(forKey: Self.mediaOnlyKey)
        inFlight.removeAll()   // a call from the old account must not block the new one's cards
        pending.removeAll(); done.removeAll(); doneOrder.removeAll()
    }

    /// The served card on hand, asking nothing (a row signature must not start a request).
    func peek(_ qid: String) -> QuoteCard? { cards[qid] }

    /// What the row signature carries for this quote.
    func token(_ qid: String) -> String {
        guard let c = cards[qid] else { return "?" }
        return (isProvisionalPrivate(qid) ? "p" : "") + "\(c.state)\(c.title.hashValue):\(c.text.hashValue):\(c.image.hashValue):\((c.images ?? []).hashValue):\(c.photoUrl.hashValue):\(c.kind):\((c.musicSub ?? "").hashValue)"
    }

    /// The answer `createQuote` gave the quoting phone: shown at once, no second request.
    func seed(_ qid: String, _ card: QuoteCard) {
        cards[qid] = card
        fetchedAt[qid] = Date()
        lastUsed[qid] = Date()
        scheduleSave()
    }

    /// The `quote` map a message is written with: `qid`, and the copy of the card this phone holds
    /// (`QuoteCard.wire`, 2026-11-19) so the readers' phones draw it without waiting for the server.
    /// Only a card this phone got from the server (the `createQuote` answer, or `getQuotes`); never
    /// the copy another message carried. `withCopy` false (an end-to-end encrypted chat, see
    /// `ChatService.quoteWire`): `{ qid }` alone, as before.
    /// `mediaOnly` (2026-11-21): the sender hid the quoted text, so readers draw the post's media
    /// as the message's own with the channel's name on a chip. It travels in every chat, sealed or
    /// not: it says nothing about the post. Older apps ignore it and draw the normal card.
    /// An explicit `mediaOnly` wins; nil (a queued resend, a send that did not say) takes the choice
    /// this phone stored for the id (`setMediaOnly`), which every send writes.
    /// ⛔ A SEALED CHAT STILL GETS THE MEDIA (2026-11-21 audit): the reader's server answer leaves out
    /// a post's R2 picture, so with `{ qid }` alone the reader had no media to draw and fell back to
    /// the full card, showing the text the sender hid. A hidden-text quote therefore carries the
    /// card's media part (kind, picture(s), length, the channel's name and photo) in every chat. It is
    /// a public post's channel media, as the post itself; the post's TEXT never goes in a sealed chat.
    static func wire(_ qid: String, withCopy: Bool, mediaOnly: Bool? = nil) -> [String: Any] {
        let hidden = mediaOnly ?? shared.isMediaOnly(qid)
        var w: [String: Any] = [:]
        if withCopy {
            w = shared.cards[qid]?.wire ?? [:]
        } else if hidden, var c = shared.cards[qid], c.kind != "text" {
            c.text = ""
            // A playlist's name is the post's text: not in a sealed chat (the card says "Playlist").
            if c.isPlaylist { c.musicTitle = nil }
            w = c.wire
        }
        w["qid"] = qid
        if hidden { w["mediaOnly"] = true }
        return w
    }

    // MARK: Quote text hidden (2026-11-21)

    /// The quotes this phone sends with their text hidden. Kept on disk (the newest 200) so a send
    /// that waits in `SendQueue` across a relaunch still goes out the way it was written. A quote id
    /// is made fresh for every Quote, so one id is one choice.
    private static let mediaOnlyKey = "quoteMediaOnly.v1"
    private var mediaOnlyQids: [String] = UserDefaults.standard.stringArray(forKey: QuoteStore.mediaOnlyKey) ?? []

    func isMediaOnly(_ qid: String) -> Bool { mediaOnlyQids.contains(qid) }

    func setMediaOnly(_ qid: String, _ on: Bool) {
        guard Self.isQid(qid), on != isMediaOnly(qid) else { return }
        if on {
            mediaOnlyQids.append(qid)
            if mediaOnlyQids.count > 200 { mediaOnlyQids.removeFirst(mediaOnlyQids.count - 200) }
        } else {
            mediaOnlyQids.removeAll { $0 == qid }
        }
        UserDefaults.standard.set(mediaOnlyQids, forKey: Self.mediaOnlyKey)
    }

    /// ⛔ A CHAT'S QUOTE CARDS ARE ASKED FOR WHEN ITS MESSAGES LOAD (2026-11-19), all in one call,
    /// not row by row as each is drawn plus a 120 ms gather. `ThreadRepository` hands every quote in
    /// the loaded window here on each publish; only the ones without a fresh answer are asked.
    func prefetch(_ list: [(qid: String, cid: String, mid: String)]) {
        var any = false
        let now = Date()
        for e in list {
            guard Self.isQid(e.qid) else { continue }
            noteHost(e.qid, cid: e.cid, mid: e.mid)
            let stale = fetchedAt[e.qid].map { now.timeIntervalSince($0) > fresh } ?? true
            guard stale, !inFlight.contains(e.qid), !queued.contains(e.qid) else { continue }
            queued.insert(e.qid)
            any = true
        }
        guard any else { return }
        Task { @MainActor in await flush() }
    }

    private func request(_ qid: String) {
        guard Self.isQid(qid), !inFlight.contains(qid) else { return }
        queued.insert(qid)
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)   // gather a screenful of rows into one call
            flushScheduled = false
            await flush()
        }
    }

    private func flush() async {
        let batch = Array(queued.prefix(50))
        guard !batch.isEmpty else { return }
        queued.subtract(batch)
        inFlight.formUnion(batch)
        defer { inFlight.subtract(batch) }
        do {
            // A time limit (owner 2026-11-07: every card stuck on "Loading..."): a call that never
            // answered, e.g. across an account switch, kept its ids "in flight" for good, and an id in
            // flight is never asked again.
            let call = Functions.functions(region: "me-central1").httpsCallable("getQuotes")
            call.timeoutInterval = 15
            var hostsFor: [String: String] = [:]
            for q in batch { if let h = hosts[q]?.last { hostsFor[q] = h } }
            let r = try await call.call(["qids": batch, "hosts": hostsFor])
            let got = ((r.data as? [String: Any])?["quotes"] as? [String: Any]) ?? [:]
            var changed = false
            var askAgain: [String] = []
            var tries = 0
            for q in batch {
                fetchedAt[q] = Date()
                guard let d = got[q] as? [String: Any], var card = QuoteCard(d) else { continue }
                // The post's R2 picture this phone already had for it stays (`keepingMedia`).
                if let old = cards[q] { card = card.keepingMedia(of: old) }
                if cards[q] != card { cards[q] = card; changed = true }
                // ⛔ "PRIVATE" FOR A CARD WITH A HOST IS NOT FINAL YET (audit Q1). The server lets a
                // reader in through the hosting message only once that message's trigger has marked
                // the quote as sent, a few seconds after the message lands. The recipient's phone draws
                // the row before that, so the first answer was "private", trusted for two minutes.
                // Asked again by itself a few times (3, 6, 12 s) while the trigger catches up.
                if card.state == .hidden, hosts[q] != nil {
                    let n = privateTries[q] ?? 0
                    // Counted on past 3: the fourth "private" is final (`isProvisionalPrivate`), and
                    // the row is drawn again so the copy gives way to it.
                    privateTries[q] = n + 1
                    if n < 3 { askAgain.append(q); tries = max(tries, n) } else if n == 3 { changed = true }
                } else {
                    privateTries[q] = nil
                }
            }
            if changed { trim(); LiveGroupCard.noteChanged(); scheduleSave() }
            if !askAgain.isEmpty {
                let wait = UInt64(3 << tries) * 1_000_000_000
                let again = askAgain
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: wait)
                    guard let self else { return }
                    for q in again where self.cards[q]?.state == .hidden { self.request(q) }
                }
            }
        } catch {
            // Asked again on the next draw after a short pause, not in a loop.
            let retryAt = Date().addingTimeInterval(-fresh + 15)
            for q in batch where fetchedAt[q] == nil || fetchedAt[q]! < retryAt { fetchedAt[q] = retryAt }
            // And asked again by itself: a card still on "Loading..." may never be drawn again to ask.
            let missing = batch.filter { cards[$0] == nil }
            if !missing.isEmpty {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    guard let self else { return }
                    for q in missing where self.cards[q] == nil { self.request(q) }
                }
            }
        }
        if !queued.isEmpty { await flush() }
    }

    /// Quote a channel post: the server checks I may see it and keeps a snapshot. Returns the id the
    /// message will carry, and seeds the card so my own bubble shows it at once.
    /// ⛔ THE CHAT OPENS BEFORE THE SERVER ANSWERS (owner 2026-11-06: "I pick the chat in Quote in and
    /// wait seconds before it opens"). The quote is made in the background under a local token; the
    /// composer shows the card at once from the post on screen, and asks `made(_:)` for the real id
    /// when it needs it (a send). One request per quote, however many times it is asked.
    struct Made { let qid: String; let card: QuoteCard; let picture: Data? }
    private var pending: [String: Task<Made, Error>] = [:]
    /// Finished quotes by token, without their picture bytes (2026-11-06 audit: every Task kept its
    /// JPEG for the whole session). The few most recent are enough for a late send.
    private var done: [String: (qid: String, card: QuoteCard)] = [:]
    /// `done`'s tokens, oldest first: past the limit only the oldest goes (audit Q9: the whole map was
    /// emptied past 20, and a draft still holding an older token lost its quote).
    private var doneOrder: [String] = []

    /// `local`: the card as this phone drew it from the post on screen. Its R2 picture(s) and video
    /// length fill in what the server's answer leaves out (`QuoteCard.keepingMedia`), so the bar, my
    /// bubble and the copy the message carries keep the post's picture.
    func start(cid: String, mid: String, local: QuoteCard? = nil,
               picture: @escaping () async -> Data?) -> String {
        let token = UUID().uuidString
        pending[token] = Task { @MainActor in
            let pic = await picture()
            let r = try await Self.create(cid: cid, mid: mid, picture: pic)
            var card = r.card
            if let local {
                card = card.keepingMedia(of: local)
                if card != r.card { QuoteStore.shared.seed(r.qid, card) }
            }
            return Made(qid: r.qid, card: card, picture: pic)
        }
        return token
    }

    func made(_ token: String) async throws -> Made {
        if let d = done[token] { return Made(qid: d.qid, card: d.card, picture: nil) }
        guard let t = pending[token] else { throw NSError(domain: "Quote", code: 2) }
        let m: Made
        do { m = try await t.value } catch {
            pending[token] = nil   // a failed attempt is not asked again (a retry starts a new one)
            throw error
        }
        if pending[token] != nil {
            pending[token] = nil
            done[token] = (m.qid, m.card)
            doneOrder.append(token)
            while doneOrder.count > 50 { done[doneOrder.removeFirst()] = nil }
        }
        return m
    }

    static func create(cid: String, mid: String, picture: Data? = nil) async throws -> (qid: String, card: QuoteCard) {
        var args: [String: Any] = ["cid": cid, "mid": mid]
        // The post's picture as this phone has it open (channel media is sealed; see createQuote).
        if let picture { args["image"] = picture.base64EncodedString() }
        let r = try await Functions.functions(region: "me-central1").httpsCallable("createQuote").call(args)
        guard let d = r.data as? [String: Any], let qid = d["qid"] as? String, isQid(qid) else {
            throw NSError(domain: "Quote", code: 1, userInfo: [NSLocalizedDescriptionKey: "Couldn't quote this post."])
        }
        var card = QuoteCard(state: .ok)
        card.cid = cid; card.mid = mid
        card.title = d["title"] as? String ?? ""
        card.photoUrl = d["photoUrl"] as? String ?? ""
        card.username = d["username"] as? String ?? ""
        card.text = d["text"] as? String ?? ""
        card.kind = d["kind"] as? String ?? "text"
        card.image = d["image"] as? String ?? ""
        card.images = d["images"] as? [String]
        card.verified = d["verified"] as? Bool
        card.readMusic(d, url: QuoteCard.cardUrl)
        card.readVia(d)   // media carried from another channel (2026-11-26)
        await MainActor.run { shared.seed(qid, card) }
        return (qid, card)
    }
}
