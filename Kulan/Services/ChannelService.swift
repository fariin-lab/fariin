import Foundation
import FirebaseAuth
import FirebaseFirestore
import FirebaseFunctions

/// ⛔ A CHANNEL'S EMOJI, COMPARED THE SERVER'S WAY (owner 2026-10-29 audit E2/E3). "❤" and "❤️"
/// differ only by a variation selector (U+FE0F, or U+FE0E for the text style), and the server
/// (`canonEmoji`) treats them as one. The app compared them exactly: an allowed "❤️" refused a
/// typed "❤", my pick was not marked as mine on its chip, and an old post with both keys drew two
/// chips. Every channel comparison and count merge goes through here.
enum ChannelEmoji {
    static func key(_ e: String) -> String {
        e.replacingOccurrences(of: "\u{FE0F}", with: "").replacingOccurrences(of: "\u{FE0E}", with: "")
    }
    static func same(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return false }
        return key(a) == key(b)
    }
    static func contains(_ list: [String], _ e: String) -> Bool { list.contains { same($0, e) } }

    /// A post's counts as shown: keys that are the same emoji folded into one (shown in the form
    /// with the selector), and my pick still on its way moved in at once.
    static func merged(_ base: [String: Int], mine: String?, held: String?) -> [String: Int] {
        var shown: [String: String] = [:]   // key -> the form drawn
        var total: [String: Int] = [:]      // key -> count
        for (e, n) in base {
            let k = key(e)
            if let cur = shown[k], cur.unicodeScalars.count >= e.unicodeScalars.count {} else { shown[k] = e }
            total[k, default: 0] += n
        }
        if (mine != nil || held != nil) && !same(mine, held) {
            if let h = held { total[key(h)] = max(0, (total[key(h)] ?? 0) - 1) }
            if let x = mine {
                let k = key(x)
                if shown[k] == nil { shown[k] = x }
                total[k, default: 0] += 1
            }
        }
        var out: [String: Int] = [:]
        for (k, n) in total where n > 0 { out[shown[k] ?? k] = n }
        return out
    }
}

/// CHANNELS (owner 2026-10-28): a group with a hat. Only admins post, nobody sees who follows, and
/// followers are not members: they live in conversations/{cid}/followers/{uid} (server-written),
/// mirrored in users/{me}/channels/{cid} with my `read` count and `muted`. The server calls live in
/// functions-groups (makeChannel, followChannel, unfollowChannel, addChannelFollowers).
enum ChannelService {
    private static var fn: Functions { Functions.functions(region: "me-central1") }
    private static var me: String { Auth.auth().currentUser?.uid ?? "" }

    /// Turns the group I just created (and am alone in) into a channel.
    static func makeChannel(cid: String) async throws {
        var data: [String: Any] = ["cid": cid]
        // Where Discover lists it: this phone's region (two letters), when it has one.
        if let region = Locale.current.region?.identifier, region.count == 2 { data["country"] = region }
        _ = try await fn.httpsCallable("makeChannel").call(data)
    }

    /// One channel on the Discover page.
    struct Discovered: Identifiable, Equatable, Codable {
        let cid: String
        let handle: String
        let title: String
        let photoUrl: String?
        let description: String
        let followerCount: Int
        /// The admins inside `followerCount` (0 from an older server).
        var admins: Int = 0
        let verified: Bool
        let label: String
        /// The official Fariin channel (owner 2026-10-30): pinned first by the server's ranking.
        var official: Bool = false
        var id: String { cid }
    }

    /// Public channels in the server's ranked order (`discoverChannels`, `rankChannels`): the official
    /// channel, then this phone's country, then everyone's.
    static func discover() async throws -> [Discovered] {
        var data: [String: Any] = [:]
        if let region = Locale.current.region?.identifier, region.count == 2 { data["country"] = region }
        let r = try await fn.httpsCallable("discoverChannels").call(data)
        let rows = (r.data as? [String: Any])?["channels"] as? [[String: Any]] ?? []
        return rows.compactMap(discovered)
    }

    /// owner 2026-10-31: channels similar to this one, for me (server `getSimilarChannels`): up to 10,
    /// none I follow or run. Empty under 1,000 followers, except for app staff.
    static func similar(cid: String) async -> [Discovered] {
        guard let r = try? await fn.httpsCallable("getSimilarChannels").call(["cid": cid]) else { return [] }
        let rows = (r.data as? [String: Any])?["channels"] as? [[String: Any]] ?? []
        return rows.compactMap(discovered)
    }

    private static func discovered(_ d: [String: Any]) -> Discovered? {
        guard let cid = d["cid"] as? String, GroupDirectory.safeId(cid) else { return nil }
        let photo = d["photoUrl"] as? String ?? ""
        return Discovered(cid: cid, handle: d["handle"] as? String ?? "",
                          title: d["title"] as? String ?? "Channel",
                          photoUrl: photo.isEmpty ? nil : photo,
                          description: d["description"] as? String ?? "",
                          followerCount: (d["followerCount"] as? NSNumber)?.intValue ?? 0,
                          admins: (d["admins"] as? NSNumber)?.intValue ?? 0,
                          verified: d["verified"] as? Bool ?? false,
                          label: d["label"] as? String ?? "",
                          official: d["official"] as? Bool ?? false)
    }

    /// Follows sent and not yet answered, per channel. An unfollow waits for them, so a Leave
    /// tapped right after Follow can never reach the server first and be undone by the late follow.
    @MainActor private static var followsInFlight: [String: Int] = [:]

    /// Follow a public channel, or a private one with its invite `code`. "following" or "already".
    @discardableResult
    static func follow(cid: String, code: String? = nil) async throws -> String {
        var data: [String: Any] = ["cid": cid]
        if let code, !code.isEmpty { data["code"] = code }
        // Following on screen from the tap (owner 2026-11-20): the channel page offers Leave at once.
        // Taken back below if the server refuses or only files a request.
        await MainActor.run {
            followsInFlight[cid, default: 0] += 1
            ChannelFollows.shared.noteFollowed(cid)
        }
        // ⛔ MY +1 IS NOTED BEFORE THE SERVER ANSWERS (owner 2026-10-30: following from the feed,
        // the header said 2 for about a minute, then 3). My follow entry's snapshot can redraw the
        // channel before this call returns, and nothing redrew it after the +1 was noted, so it was
        // known and never shown. Noted first, taken back if the follow fails or only files a request.
        let base = await MainActor.run { knownFollowerCount(cid) }
        // News "Add to Chats" (newsfeed SPEC 5.1): a News-only follower moving into Chats is already
        // counted, so no +1 for the flip.
        let flip = await MainActor.run { ChannelFollows.shared.isNewsOnly(cid) }
        if !flip { ChannelCountBias.note(cid, base: base, delta: 1) }
        let status: String
        let rData: [String: Any]
        do {
            let r = try await fn.httpsCallable("followChannel").call(data)
            rData = r.data as? [String: Any] ?? [:]
            status = (rData["status"] as? String) ?? "following"
        } catch {
            if !flip { ChannelCountBias.note(cid, base: base, delta: -1) }
            await MainActor.run {
                followDone(cid)
                ChannelFollows.shared.forgetFollowed(cid)
            }
            throw error
        }
        if status == "requested" { if !flip { ChannelCountBias.note(cid, base: base, delta: -1) } }
        else { await adoptServerCount(cid, r: rData) }
        await MainActor.run {
            followDone(cid)
            LeaveGroupUndo.shared.reopen(cid)   // unfollowed before: back in the list
            if status != "requested" { SimilarChannels.justFollowed.insert(cid) }
            else { ChannelFollows.shared.forgetFollowed(cid) }
        }
        return status
    }

    @MainActor private static func followDone(_ cid: String) {
        let left = (followsInFlight[cid] ?? 1) - 1
        followsInFlight[cid] = left > 0 ? left : nil
    }

    static func unfollow(cid: String) async throws {
        // A follow still on its way goes first (up to 15 s), then this one.
        for _ in 0..<75 {
            if await MainActor.run(body: { followsInFlight[cid] == nil }) { break }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        let base = await MainActor.run { knownFollowerCount(cid) }
        ChannelCountBias.note(cid, base: base, delta: -1)   // first, for the same reason as `follow`
        do {
            let r = try await fn.httpsCallable("unfollowChannel").call(["cid": cid])
            await MainActor.run { ChannelFollows.shared.forgetFollowed(cid) }
            await adoptServerCount(cid, r: r.data as? [String: Any] ?? [:])
        } catch {
            ChannelCountBias.note(cid, base: base, delta: 1)
            throw error
        }
    }

    /// The server's count in its answer (stored + what the buffer will add) replaces the guess, and
    /// every page showing this channel redraws with it now, not when the next snapshot happens by.
    static func adoptServerCount(_ cid: String, r: [String: Any]) async {
        guard let stored = (r["followerCount"] as? NSNumber)?.intValue,
              let pending = (r["pending"] as? NSNumber)?.intValue else { return }
        ChannelCountBias.set(cid, stored: stored, pending: pending)
        await MainActor.run { ConversationsRepository.shared.channelsChanged() }
    }

    /// The channel's `followerCount` as this phone has it (followed, or one I run), for the bias.
    @MainActor private static func knownFollowerCount(_ cid: String) -> Int? {
        ConversationsRepository.shared.conversations.first { $0.id == cid }?.followerCount
            ?? ChannelFollows.shared.conversations.first { $0.id == cid }?.followerCount
    }

    /// Admins add people; anyone whose own settings refuse it is skipped and comes back in `refused`.
    /// `linkOnly`: the refused whose only reason is their own "Who can add me" (owner 2026-10-30):
    /// they can be sent the invite link instead. The count moves with the server's own numbers.
    /// `capped`: past the channel's ten adds (owner 2026-10-30); they can follow by the link only.
    static func addFollowers(cid: String, uids: [String]) async throws
        -> (added: [String], refused: [String], linkOnly: [String], capped: [String]) {
        var added: [String] = [], refused: [String] = [], linkOnly: [String] = [], capped: [String] = []
        for start in stride(from: 0, to: uids.count, by: 50) {
            let part = Array(uids[start..<min(uids.count, start + 50)])
            let r = try await fn.httpsCallable("addChannelFollowers").call(["cid": cid, "uids": part])
            let d = r.data as? [String: Any] ?? [:]
            added += d["added"] as? [String] ?? []
            refused += d["refused"] as? [String] ?? []
            linkOnly += d["linkOnly"] as? [String] ?? []
            capped += d["capped"] as? [String] ?? []
            await adoptServerCount(cid, r: d)
        }
        return (added, refused, linkOnly, capped)
    }

    /// The link that brings someone to this channel: its public name, else its invite link (made if
    /// it has none). Nil when I may not share a private channel or the server cannot be reached.
    @MainActor static func shareLink(_ conv: Conversation) async -> String? {
        if conv.isPublic, !conv.publicName.isEmpty { return "https://fariin.com/" + conv.publicName }
        guard conv.adminCan(AuthService.shared.uid ?? "", .inviteUsers) else { return nil }
        guard let code = await ChannelInviteLink.code(conv.id) else { return nil }
        return KulanApp.groupLink(code: code)
    }

    /// "Send Invite Link" (owner 2026-10-30): the channel's link, as a message in each person's chat
    /// with me. Returns how many went.
    static func sendInviteLink(_ conv: Conversation, to uids: [String]) async -> Int {
        guard let link = await shareLink(conv) else { return 0 }
        let me = AuthService.shared.uid ?? ""
        let text = "Follow \u{201C}\(conv.title)\u{201D} on Fariin: " + link
        var sent = 0
        for u in uids where !u.isEmpty && u != me {
            do { try await ChatService.sendText(cid: ChatService.convId(me, u), text: text); sent += 1 } catch {}
        }
        return sent
    }

    /// A text post waiting to go out (functions-groups scheduleChannelPost).
    struct ScheduledPost: Identifiable, Equatable { let id: String; let text: String; let at: Date }

    /// Audit round 2, A7 (2026-11-26): `fmt` is the post's bold and named links in the plain wire
    /// form a channel post carries (`TextFormat.json`); the server checks it and copies it onto the
    /// post it publishes. Nil = plain text, the call an older app makes. Answers the post's id.
    @discardableResult
    static func schedule(cid: String, text: String, at: Date, fmt: String? = nil) async throws -> String {
        var data: [String: Any] = ["cid": cid, "text": text, "at": (at.timeIntervalSince1970 * 1000).rounded()]
        if let fmt { data["fmt"] = fmt }
        let r = try await fn.httpsCallable("scheduleChannelPost").call(data)
        return (r.data as? [String: Any])?["id"] as? String ?? ""
    }

    /// Audit round 2, A7: did the server keep `fmt` on scheduled post `id`? A server from before
    /// the change takes the call and drops the field without a word, so the app asks. False = the
    /// post is there without it; nil = not known (the read failed, or the post is not listed).
    static func scheduledKeepsFormat(cid: String, id: String) async -> Bool? {
        guard !id.isEmpty, let r = try? await fn.httpsCallable("listScheduledPosts").call(["cid": cid]) else { return nil }
        let rows = (r.data as? [String: Any])?["posts"] as? [[String: Any]] ?? []
        guard let row = rows.first(where: { $0["id"] as? String == id }) else { return nil }
        return !((row["fmt"] as? String) ?? "").isEmpty
    }

    static func scheduled(cid: String) async throws -> [ScheduledPost] {
        let r = try await fn.httpsCallable("listScheduledPosts").call(["cid": cid])
        let rows = (r.data as? [String: Any])?["posts"] as? [[String: Any]] ?? []
        return rows.compactMap { d in
            guard let id = d["id"] as? String, let ms = (d["at"] as? NSNumber)?.doubleValue else { return nil }
            return ScheduledPost(id: id, text: d["text"] as? String ?? "", at: Date(timeIntervalSince1970: ms / 1000))
        }
    }

    static func cancelScheduled(id: String) async throws {
        _ = try await fn.httpsCallable("cancelScheduledPost").call(["id": id])
    }

    /// Admins: a page of followers, newest first.
    static func followers(cid: String, after: String?) async throws -> (rows: [ChannelFollowersView.Follower], more: Bool) {
        var data: [String: Any] = ["cid": cid]
        if let after { data["after"] = after }
        let r = try await fn.httpsCallable("listChannelFollowers").call(data)
        let d = r.data as? [String: Any] ?? [:]
        let rows = (d["followers"] as? [[String: Any]] ?? []).compactMap { f -> ChannelFollowersView.Follower? in
            guard let uid = f["uid"] as? String, !uid.isEmpty else { return nil }
            let p = f["photoUrl"] as? String ?? ""
            return .init(uid: uid, name: f["name"] as? String ?? "Fariin user", photoUrl: p.isEmpty ? nil : p,
                         username: f["username"] as? String ?? "")
        }
        return (rows, d["more"] as? Bool ?? false)
    }

    /// Admins: take a follower out, and keep them out when `ban`.
    static func removeFollower(cid: String, uid: String, ban: Bool) async throws {
        _ = try await fn.httpsCallable("removeChannelFollower").call(["cid": cid, "uid": uid, "ban": ban])
    }

    /// Opening a channel wakes the reaction and view steps on the server (2026-10-29): a step
    /// nobody used for a while sleeps, and the first reaction waited a second or two for it.
    /// At most once a minute per channel; the answer is not needed.
    private static var lastWarm: [String: Date] = [:]
    static func warm(cid: String) {
        if let t = lastWarm[cid], Date().timeIntervalSince(t) < 60 { return }
        lastWarm[cid] = Date()
        fn.httpsCallable("reactChannelPost").call(["warm": true]) { _, _ in }
        fn.httpsCallable("channelViews").call(["warm": true]) { _, _ in }
        // Follow or Unfollow is the likely next tap, so wake that one too (owner 2026-10-29: both
        // sat on "…" for seconds on a cold start).
        let next = ChannelFollows.shared.follows(cid) ? "unfollowChannel" : "followChannel"
        fn.httpsCallable(next).call(["warm": true]) { _, _ in }
    }

    /// React to a post (nil takes mine back). The server keeps who picked what private and answers
    /// with the post's counts.
    /// The post's counts with my change in them, as the server answers (nil if it sent none).
    @discardableResult
    static func react(cid: String, mid: String, emoji: String?) async throws -> [String: Int]? {
        var data: [String: Any] = ["cid": cid, "mid": mid]
        if let emoji { data["emoji"] = emoji }
        let r = try await fn.httpsCallable("reactChannelPost").call(data)
        guard let raw = (r.data as? [String: Any])?["counts"] as? [String: Any] else { return nil }
        var out: [String: Int] = [:]
        for (k, v) in raw { if let n = (v as? NSNumber)?.intValue, n > 0 { out[k] = n } }
        return out
    }

    /// The channel's reactions: "all", "some" (with up to 6) or "off".
    /// Returns the set the server kept (audit E2): it drops emoji it refuses, and "some" with none
    /// left comes back "off". nil when the answer has no set (an older server).
    @discardableResult
    static func setReactions(cid: String, mode: String, list: [String]) async throws -> (mode: String, list: [String])? {
        let r = try await fn.httpsCallable("setChannelReactions").call(["cid": cid, "mode": mode, "list": list])
        guard let d = r.data as? [String: Any], let m = d["mode"] as? String else { return nil }
        return (m, d["list"] as? [String] ?? [])
    }

    /// Dismiss an admin (the owner, or the admin who brought them in): they go back to following.
    static func dismissAdmin(cid: String, uid: String) async throws {
        _ = try await fn.httpsCallable("dismissChannelAdmin").call(["cid": cid, "uid": uid])
    }

    /// I have read up to `count` posts (only ever forward).
    static func markRead(cid: String, count: Int) {
        let uid = me
        guard !uid.isEmpty, count > (ChannelFollows.shared.entry(cid)?.read ?? Int.max) else { return }
        ChannelFollows.shared.noteLocal(cid, read: count)
        FirestoreHub.db.collection("users").document(uid).collection("channels").document(cid)
            .updateData(["read": count]) { err in
                if let err { debugLog("[channel] markRead refused:", err.localizedDescription) }
            }
    }

    /// Pinned / archived on my own entry (a follower may not write the channel's document).
    static func setFlag(cid: String, _ key: String, _ on: Bool) {
        let uid = me
        guard !uid.isEmpty, key == "pinned" || key == "archived" else { return }
        ChannelFollows.shared.noteLocal(cid, pinned: key == "pinned" ? on : nil, archived: key == "archived" ? on : nil)
        FirestoreHub.db.collection("users").document(uid).collection("channels").document(cid)
            .updateData([key: on]) { err in
                guard let err else { return }
                debugLog("[channel] \(key) refused:", err.localizedDescription)
                // Said and undone (owner 2026-10-29 audit U12): it used to flip back later in silence.
                DispatchQueue.main.async {
                    ChannelFollows.shared.noteLocal(cid, pinned: key == "pinned" ? !on : nil,
                                                    archived: key == "archived" ? !on : nil)
                    ToastNotice.show("Couldn't change that. Try again.")
                }
            }
    }

    /// Mark as Unread on a followed channel: one post back (the badge shows 1).
    static func markUnread(cid: String, posts: Int) {
        let uid = me
        guard !uid.isEmpty, posts > 0 else { return }
        let back = posts - 1
        ChannelFollows.shared.setReadBack(cid, to: back)
        FirestoreHub.db.collection("users").document(uid).collection("channels").document(cid)
            .updateData(["read": back]) { err in
                if let err { debugLog("[channel] markUnread refused:", err.localizedDescription) }
            }
    }

    /// `until`: ms when the mute ends, 0 = always (owner 2026-10-29: the group menu's durations).
    static func setMuted(cid: String, _ muted: Bool, until: Double = 0) {
        let uid = me
        guard !uid.isEmpty else { return }
        let end = muted ? until : 0
        let before = ChannelFollows.shared.entry(cid)
        ChannelFollows.shared.noteLocal(cid, muted: muted, mutedUntil: end)
        FirestoreHub.db.collection("users").document(uid).collection("channels").document(cid)
            .updateData(["muted": muted, "mutedUntil": end]) { err in
                guard let err else { return }
                debugLog("[channel] setMuted refused:", err.localizedDescription)
                // Said and undone (owner 2026-10-29 audit U12): the bell had already said "Channel
                // muted", then flipped back later with no word.
                DispatchQueue.main.async {
                    if let before {
                        ChannelFollows.shared.noteLocal(cid, muted: before.muted, mutedUntil: before.mutedUntil)
                    }
                    ToastNotice.show("Couldn't change that. Try again.")
                }
            }
    }
}

/// The channels I follow, live: my users/{me}/channels list, plus one listener on each channel's
/// own document (its name, photo, last post, post count). Merged into the chat list by
/// `ConversationsRepository.withPinnedExtras`. Admins of a channel are members and come through
/// the normal chat list instead.
@Observable
final class ChannelFollows {
    static let shared = ChannelFollows()

    struct Entry: Equatable {
        var read: Int; var muted: Bool; var pinned = false; var archived = false
        /// When a timed mute ends, ms (owner 2026-10-29: the group menu's 1 hour … 1 week); 0 = always.
        var mutedUntil: Double = 0
        /// A light "Add to News" follow (newsfeed SPEC 4.2, server-written `news: true`): in News,
        /// not in Chats. Only the News testers can make one.
        var news = false
        /// Muted now: on, and its time (if any) not yet passed.
        var isMuted: Bool { muted && (mutedUntil <= 0 || mutedUntil > Date().timeIntervalSince1970 * 1000) }
    }

    /// The most channels kept live at once (a listener each on the channel's own document).
    static let maxLive = 300
    /// The most follow entries read (owner 2026-10-29 audit E4). Was 300, the same as `maxLive`, so
    /// the 301st channel followed was missing everywhere: no bell, no reactions, no stories, and
    /// `follows` said no. Now every entry up to this many is known (`follows`, mute, reactions);
    /// only the chat-list row needs a live document, and those go to the pinned ones first, then
    /// the most recently followed `maxLive`.
    static let maxEntries = 1000

    private(set) var entries: [String: Entry] = [:]
    private var docs: [String: Conversation] = [:]
    /// My reaction on each post, per channel (cid -> mid -> emoji), from my own entry's `rx`.
    /// Apart from `entries` so a reaction never redraws the chat list.
    private(set) var myReactions: [String: [String: String]] = [:]
    /// A pick on screen before the server has it (cid -> mid -> emoji, "" = taken back).
    private(set) var pendingReactions: [String: [String: String]] = [:]
    @ObservationIgnored private var listListener: ListenerRegistration?
    /// My picks in channels I run (owner/admin, 2026-10-29): `users/{me}/channelRx`, kept apart
    /// from follow entries because an admin is not a follower. Merged into `myReactions`.
    @ObservationIgnored private var adminRxListener: ListenerRegistration?
    @ObservationIgnored private var followRx: [String: [String: String]] = [:]
    @ObservationIgnored private var adminRx: [String: [String: String]] = [:]
    @ObservationIgnored private var docListeners: [String: ListenerRegistration] = [:]
    @ObservationIgnored private var uid: String?
    /// Mark as Unread waiting for the server to agree (cid -> the lowered read count).
    @ObservationIgnored private var lowered: [String: Int] = [:]
    /// When each entry was followed (ms), to choose which channels get a live document (E4).
    @ObservationIgnored private var followedAt: [String: Double] = [:]
    /// The first follow-list snapshot has been applied. The launch's first snapshot does not ask
    /// for channel stories again: the tray's own start already did (audit P10, a double run).
    @ObservationIgnored private var listLoaded = false
    /// Each live channel document as Firestore sent it, for the chat list's disk copy (owner
    /// 2026-11-11: VE3 popped in after the first frame and pushed the rows below it down).
    @ObservationIgnored private var rawDocs: [String: [String: Any]] = [:]
    /// Channels whose own document has answered at least once this session (found or gone).
    @ObservationIgnored private var answered: Set<String> = []
    /// One chat-list rebuild per burst (audit P9): at launch every channel's document arrives on
    /// its own, and each one rebuilt the whole list.
    @ObservationIgnored private var listRebuildQueued = false
    /// Redraws once the earliest timed mute ends (audit E7/U13): `isMuted` depends on the clock,
    /// and nothing else changes when the hour is up.
    @ObservationIgnored private var muteExpiryTask: Task<Void, Never>?
    /// Bumped when a timed mute ends; read by `entry`, so every view that asks redraws then.
    private(set) var muteTick = 0

    func entry(_ cid: String) -> Entry? { _ = muteTick; return entries[cid] }
    /// Followed as a chat. ⛔ NEWS SPLIT (newsfeed SPEC 6.8, M36/M37): while News is on for me, a
    /// News-only follow is NOT followed here, so the chat list, badges, forward picker, stories,
    /// pushes and every other reader leave it alone. While News is off it is today's muted
    /// followed channel, so turning the flag off strands nothing.
    func follows(_ cid: String) -> Bool {
        guard let e = entries[cid] else { return false }
        return !(e.news && newsSplitOn)
    }

    // MARK: News (newsfeed SPEC 6.8)

    /// News is on for the account these lists belong to. Pure inputs only (no main-actor read), so
    /// every reader of `conversations` can ask it; reading `LiveFeatures` makes an observing view
    /// redraw when the flag moves.
    var newsSplitOn: Bool {
        NewsFeature.isOn(uid: uid ?? Auth.auth().currentUser?.uid, users: LiveFeatures.shared.newsFeedUsers,
                         off: LiveFeatures.shared.newsFeedOff)
    }
    /// A light follow (in News, not in Chats), whatever the flag says. The channel bars and News ask this.
    func isNewsOnly(_ cid: String) -> Bool { entries[cid]?.news == true }
    /// Every News-only follow.
    var newsOnly: Set<String> { Set(entries.compactMap { $0.value.news ? $0.key : nil }) }
    /// Every follow entry, News-only ones included (News' Added reads this; nothing else should).
    var allIncludingNews: [String: Entry] { entries }
    /// The channel's live document whatever kind of follow it is (restrictions fallback). Nil when it has
    /// no live listener (News-only follows get none while News is on).
    func liveDoc(_ cid: String) -> Conversation? { docs[cid] }

    /// The News flag moved (RemoteFeatures): live slots and the chat list follow it now.
    func newsGateChanged() {
        guard uid != nil else { return }
        syncLive(entries)
        ConversationsRepository.shared.channelsChanged()
        Task { @MainActor in StoriesRepository.shared.refreshChannelStories() }
    }

    /// ⛔ LEAVE RIGHT AFTER JOIN (owner 2026-11-20: join a channel, then Leave took a long time).
    /// The channel page only offered Leave once my follow entry came back through the follow-list
    /// listener, which lags the server's yes; until then the page still said Follow. The server's
    /// yes is noted here, so the page shows the follower's buttons (and Leave) at once. Let go when
    /// the listener brings the entry, when an unfollow lands, or on sign-out.
    private(set) var justFollowed: Set<String> = []
    func noteFollowed(_ cid: String) { if entries[cid] == nil { justFollowed.insert(cid) } }
    func forgetFollowed(_ cid: String) { justFollowed.remove(cid) }
    /// Following, as the screen should show it: the listener's entry, or the server's yes just now.
    func followsNow(_ cid: String) -> Bool { follows(cid) || justFollowed.contains(cid) }

    /// Each followed channel as a conversation carrying my read count and mute. News-only follows
    /// stay out while News is on (`NewsFollowFilter`).
    var conversations: [Conversation] {
        let split = newsSplitOn
        return docs.compactMap { cid, c in
            guard let e = entries[cid], NewsFollowFilter.inChats(news: e.news, newsOn: split) else { return nil }
            var c = c
            c.followerRead = e.read
            // Muted as of this build, AND its end, so `Conversation.isMuted(me, now:)` also asks the
            // clock (audit E7). The value as of now makes the row differ once a mute runs out, so
            // the list redraws it at `scheduleMuteExpiry`'s rebuild.
            c.followerMuted = e.isMuted
            c.followerMutedUntil = e.mutedUntil
            c.followerPinned = e.pinned
            c.followerArchived = e.archived
            c.followedAtMillis = followedAt[cid] ?? 0
            return c
        }
    }

    /// The followed channels as raw documents for `ConversationsDiskCache`, each carrying my
    /// follower state under "__follow" (read, mute, pin, archive), so the next launch draws them in
    /// the first frame exactly as they were.
    var rawForDisk: [(id: String, data: [String: Any])] {
        let split = newsSplitOn
        return rawDocs.compactMap { cid, data in
            guard let e = entries[cid], NewsFollowFilter.inChats(news: e.news, newsOn: split) else { return nil }
            var d = data
            d["__follow"] = ["read": e.read, "muted": e.muted, "mutedUntil": e.mutedUntil,
                             "pinned": e.pinned, "archived": e.archived, "at": followedAt[cid] ?? 0]
            return (cid, d)
        }
    }

    /// News ADDED (newsfeed SPEC 6.2): a followed channel's own document as Firestore last sent it
    /// (its `postPreview` is the channel's head), nil when it has no live document. Reading it costs
    /// nothing; ADDED reads the head of a channel without one itself.
    func newsRawDoc(_ cid: String) -> [String: Any]? {
        entries[cid] != nil ? rawDocs[cid] : nil
    }
    /// The follow list has answered at least once (News must not drop a channel's rows before it has).
    var newsListLoaded: Bool { listLoaded }

    /// A followed channel drawn from the disk copy may stay on screen until its live document
    /// answers, unless the follow list (once loaded) no longer has it. Never a blink out and back.
    func savedRowStillValid(_ cid: String) -> Bool {
        docs[cid] == nil && !answered.contains(cid) && !(listLoaded && entries[cid] == nil)
            && !(entries[cid]?.news == true && newsSplitOn)   // a News-only follow is not a chat row
    }

    func start(uid: String) {
        if self.uid == uid, listListener != nil { return }
        stop()
        self.uid = uid
        listListener = FirestoreHub.db.collection("users").document(uid).collection("channels")
            .limit(to: Self.maxEntries)
            .addSnapshotListener { [weak self] snap, error in
                guard let self, let snap else {
                    if let error { debugLog("[channel] follow list error:", error.localizedDescription) }
                    return
                }
                var next: [String: Entry] = [:]
                var rx: [String: [String: String]] = [:]
                var at: [String: Double] = [:]
                for d in snap.documents {
                    let data = d.data()
                    if let r = data["rx"] as? [String: String], !r.isEmpty { rx[d.documentID] = r }
                    at[d.documentID] = ((data["at"] as? Timestamp)?.dateValue().timeIntervalSince1970 ?? 0) * 1000
                    next[d.documentID] = Entry(read: (data["read"] as? NSNumber)?.intValue ?? 0,
                                               muted: data["muted"] as? Bool ?? false,
                                               pinned: data["pinned"] as? Bool ?? false,
                                               archived: data["archived"] as? Bool ?? false,
                                               mutedUntil: (data["mutedUntil"] as? NSNumber)?.doubleValue ?? 0,
                                               news: data["news"] as? Bool ?? false)
                }
                self.followedAt = at
                self.apply(next, fromServer: !snap.metadata.isFromCache)
                self.followRx = rx
                self.mergeRx()
            }
        adminRxListener = FirestoreHub.db.collection("users").document(uid).collection("channelRx")
            .limit(to: Self.maxLive)
            .addSnapshotListener { [weak self] snap, _ in
                guard let self, let snap else { return }
                var rx: [String: [String: String]] = [:]
                for d in snap.documents {
                    if let r = d.data()["rx"] as? [String: String], !r.isEmpty { rx[d.documentID] = r }
                }
                self.adminRx = rx
                self.mergeRx()
            }
    }

    private func mergeRx() {
        var merged = followRx.merging(adminRx) { f, a in f.merging(a) { x, _ in x } }
        // A pick settled in the last few seconds wins over a listener echo of an earlier step.
        let now = Date()
        settledAt = settledAt.filter { now.timeIntervalSince($0.value.at) < 5 }
        for (key, s) in settledAt {
            let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2, s.emoji != nil || merged[parts[0]] != nil else { continue }
            merged[parts[0], default: [:]][parts[1]] = s.emoji
        }
        if merged != myReactions { myReactions = merged }
    }

    /// My reaction on a post as shown now: a pending pick first, then what the server holds.
    func myReaction(_ cid: String, _ mid: String) -> String? {
        if let p = pendingReactions[cid]?[mid] { return p.isEmpty ? nil : p }
        return myReactions[cid]?[mid]
    }
    /// What the counts being drawn already include: while the server's answer is the one drawn
    /// (`displayCounts`), the pick that answer was for; otherwise what the server holds.
    /// ⛔ FROM THE SAME ANSWER AS THE COUNTS (owner 2026-10-30, fast taps on one pill still showed
    /// wrong numbers): the follow list's listener could hand over a pick one step ahead of or behind
    /// the counts on screen, and mixing the two put the count off by one per step.
    func confirmedReaction(_ cid: String, _ mid: String) -> String? {
        if let o = countOverrides[cid]?[mid], Date().timeIntervalSince(o.at) < Self.answerHolds { return o.pick }
        return myReactions[cid]?[mid]
    }

    func setPendingReaction(_ cid: String, _ mid: String, _ emoji: String?) {
        pendingReactions[cid, default: [:]][mid] = emoji ?? ""
    }
    /// The server answered: what it holds now, and nothing pending.
    /// ⛔ THE SERVER'S COUNTS UNTIL THE POST CATCHES UP (2026-10-29 review fix). Others' reactions
    /// reach the post in a once-a-minute batch now, so right after my pick lands the post's own
    /// `reactionCounts` do not have it yet, and the chip vanished or showed the old count for up to a
    /// minute. The server's answer (the post's counts with my change applied) is shown instead.
    /// ⛔ THE ANSWER HOLDS FOR ONE WHOLE BATCH, HOWEVER THE POST MOVES (owner 2026-11-01: fast double
    /// taps sometimes left a fake count). The answer is the count as it WILL land: it already has
    /// everything still waiting in the buffer. It used to give way the moment the post changed at
    /// all, but a batch landing between two taps holds the first tap and not the second, so the
    /// post was one step behind and that stale number stayed until the next batch. Now the answer
    /// stands until a batch after my last tap has surely landed, then the post is the truth again.
    struct CountOverride: Hashable { let counts: [String: Int]; let at: Date; var pick: String? = nil }
    private(set) var countOverrides: [String: [String: CountOverride]] = [:]
    /// The batch runs each minute; a little longer than that, so its run time is covered.
    private static let answerHolds: TimeInterval = 75

    func noteServerCounts(_ cid: String, _ mid: String, counts: [String: Int], pick: String?) {
        let o = CountOverride(counts: counts, at: Date(), pick: pick)
        countOverrides[cid, default: [:]][mid] = o
        // Dropped by the clock too: when the post has not changed, nothing else would redraw it.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((Self.answerHolds + 1) * 1_000_000_000))
            guard let self, self.countOverrides[cid]?[mid] == o else { return }
            self.countOverrides[cid]?[mid] = nil
        }
    }

    /// The counts to draw for a post: my last answer from the server while it holds, else the post.
    func displayCounts(_ cid: String, _ mid: String, post: [String: Int]) -> [String: Int] {
        guard let o = countOverrides[cid]?[mid], Date().timeIntervalSince(o.at) < Self.answerHolds else { return post }
        return o.counts
    }

    func settleReaction(_ cid: String, _ mid: String, confirmed: String?) {
        pendingReactions[cid]?[mid] = nil
        settledAt[cid + "/" + mid] = (confirmed, Date())
        // Into the source it came from, so the next snapshot of the OTHER listener's merge keeps it.
        // Any follow entry (a News-only one too) carries its picks in `rx`.
        if entries[cid] != nil { followRx[cid, default: [:]][mid] = confirmed }
        else { adminRx[cid, default: [:]][mid] = confirmed }
        mergeRx()
    }

    // ⛔ ONE REACTION REQUEST PER POST AT A TIME (owner 2026-10-30 video: fast taps on one heart made
    // its count jump 2, 1, 3, 4, 2). Every tap used to send its own request; the answers raced, an
    // older one wiped the newer tap's pending pick and drew its stale count, and the server could
    // even apply them out of order. Now a tap only changes what I want (`pendingReactions`); one
    // request travels at a time, and when it lands while the wish has moved on, the newest wish is
    // sent next and nothing stale is drawn. Only the answer that matches the last tap is shown.
    @ObservationIgnored private var rxInFlight: Set<String> = []
    /// What I last settled on a post, and when: a listener echo of an earlier step that lands just
    /// after must not undo it.
    @ObservationIgnored private var settledAt: [String: (emoji: String?, at: Date)] = [:]

    @MainActor
    func react(cid: String, mid: String, emoji: String?, failed: @escaping (String) -> Void) {
        let held = confirmedReaction(cid, mid)
        setPendingReaction(cid, mid, emoji)
        let key = cid + "/" + mid
        guard !rxInFlight.contains(key) else { return }
        rxInFlight.insert(key)
        Task { @MainActor in
            var onServer = held   // what the server holds after the last request that went through
            while let want = pendingReactions[cid]?[mid] {
                let e: String? = want.isEmpty ? nil : want
                do {
                    let counts = try await ChannelService.react(cid: cid, mid: mid, emoji: e)
                    onServer = e
                    // Every answer, even one the next tap has already overtaken: the counts on screen
                    // and the pick they include must always come from the same answer.
                    if let counts { noteServerCounts(cid, mid, counts: counts, pick: e) }
                    guard pendingReactions[cid]?[mid] == want else { continue }   // tapped again meanwhile
                    settleReaction(cid, mid, confirmed: e)
                } catch {
                    settleReaction(cid, mid, confirmed: onServer)
                    failed(error.localizedDescription)
                }
            }
            rxInFlight.remove(key)
        }
    }

    func stop() {
        FirestoreHub.drop([listListener, adminRxListener] + docListeners.values.map { Optional($0) })
        listListener = nil
        adminRxListener = nil
        docListeners = [:]
        muteExpiryTask?.cancel()
        muteExpiryTask = nil
        listLoaded = false
        followedAt = [:]
        entries = [:]
        docs = [:]
        rawDocs = [:]
        answered = []
        myReactions = [:]
        followRx = [:]
        adminRx = [:]
        pendingReactions = [:]
        countOverrides = [:]
        justFollowed = []
        uid = nil
    }

    /// After `FirestoreHub.swapped`: the listeners belong to the stuck client. Let go of them but
    /// keep the rows on screen; the next `start` listens again on the fresh client.
    func detachForSwap() {
        FirestoreHub.drop([listListener, adminRxListener] + docListeners.values.map { Optional($0) })
        listListener = nil
        adminRxListener = nil
        docListeners = [:]
        uid = nil
    }

    /// Mark as Unread: the one place `read` goes backwards (noteLocal only moves it forward).
    func setReadBack(_ cid: String, to read: Int) {
        guard var e = entries[cid] else { return }
        e.read = read
        entries[cid] = e
        lowered[cid] = read
        ConversationsRepository.shared.channelsChanged()
    }

    /// The snapshot-driven list rebuild, coalesced to one per 100 ms (audit P9). My own changes
    /// (`noteLocal`, `setReadBack`) still rebuild at once.
    private func queueListRebuild() {
        guard !listRebuildQueued else { return }
        listRebuildQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.listRebuildQueued = false
            ConversationsRepository.shared.channelsChanged()
        }
    }

    /// One wake-up at the earliest timed mute still to end; it redraws and plans the next.
    private func scheduleMuteExpiry() {
        muteExpiryTask?.cancel()
        muteExpiryTask = nil
        let now = Date().timeIntervalSince1970 * 1000
        let ends = entries.values.filter { $0.muted && $0.mutedUntil > now }.map { $0.mutedUntil }
        guard let next = ends.min() else { return }
        // At most a day per wait (review fix 2026-10-29): a far-off or absurd `mutedUntil` (the rules
        // only ask for a number) would overflow UInt64 and trap. A longer mute simply waits again.
        let waitMs = min(max(0, next - now) + 500, 86_400_000)
        let waitNs = UInt64(waitMs) * 1_000_000
        muteExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: waitNs)
            guard !Task.isCancelled, let self else { return }
            self.muteTick += 1
            ConversationsRepository.shared.channelsChanged()
            self.scheduleMuteExpiry()
        }
    }

    /// My own change, shown at once (the listener confirms it a moment later).
    func noteLocal(_ cid: String, read: Int? = nil, muted: Bool? = nil, mutedUntil: Double? = nil,
                   pinned: Bool? = nil, archived: Bool? = nil) {
        guard var e = entries[cid] else { return }
        if let read { e.read = max(e.read, read) }
        if let muted { e.muted = muted }
        if let mutedUntil { e.mutedUntil = mutedUntil }
        if let pinned { e.pinned = pinned }
        if let archived { e.archived = archived }
        entries[cid] = e
        ConversationsRepository.shared.channelsChanged()
        if muted != nil || mutedUntil != nil { scheduleMuteExpiry() }
    }

    /// H-60: the full channel document (admins, rights, ban list, invite code) may become admins
    /// and members only. A follower it refuses reads the server's `channelPublic/{cid}` instead, the
    /// header with the same field names. Today's rules still let the full read through.
    private func attachDocListener(_ cid: String, header: Bool = false) {
        let ref = header ? FirestoreHub.db.collection("channelPublic").document(cid)
                         : FirestoreHub.db.collection("conversations").document(cid)
        docListeners[cid] = ref
            .addSnapshotListener { [weak self] snap, error in
                guard let self else { return }
                // A passing error is not a deleted channel (bug search 2026-11-01): the row stays and
                // the dead listener is replaced. Only a refusal or a missing document drops it.
                if let error, (error as NSError).code != FirestoreErrorCode.permissionDenied.rawValue {
                    self.docListeners[cid]?.remove()
                    self.docListeners[cid] = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                        guard let self, self.entries[cid] != nil, self.docListeners[cid] == nil else { return }
                        self.attachDocListener(cid)
                    }
                    return
                }
                if error != nil, !header {
                    self.docListeners[cid]?.remove()
                    self.attachDocListener(cid, header: true)
                    return
                }
                // A deleted (or no longer readable) channel just drops off the list.
                self.answered.insert(cid)
                guard let snap, snap.exists, let data = snap.data(with: .estimate) else {
                    self.rawDocs[cid] = nil
                    if self.docs.removeValue(forKey: cid) != nil { self.queueListRebuild() }
                    return
                }
                let c = Conversation(id: cid, data: data)
                self.docs[cid] = c
                self.rawDocs[cid] = data
                // The store of a closed channel catches up from its change counter, so a post the
                // owner deleted is already gone when the channel opens (owner 2026-11-17). The
                // cache's copy of the counter can be old: only the server's answer is used.
                if !snap.metadata.isFromCache {
                    let seq = (data["chSeq"] as? NSNumber)?.intValue
                    Task { @MainActor in ChannelCatchUp.note(cid: cid, chSeq: seq) }
                }
                // ⛔ THE CHANNEL'S WALLPAPER REACHES ITS FOLLOWERS (owner 2026-11-03: "when I set a
                // wallpaper users can't see it"). Shared wallpapers were only read off the chat
                // list's own feed, and a follower is not in `users`, so a followed channel arrives
                // only through here and its wallpaper was never handed on.
                WallpaperStore.shared.syncGroupWallpapers([c])
                self.queueListRebuild()
            }
    }

    private func apply(_ next: [String: Entry], fromServer: Bool) {
        // A channel followed again by any road (link, public page, Follow): back in the list.
        for cid in next.keys where entries[cid] == nil {
            Task { @MainActor in LeaveGroupUndo.shared.reopen(cid) }
        }
        // A channel just followed (or unfollowed): its stories join (or leave) the tray now, not
        // at the next five-minute ask (2026-10-29).
        // A follow moved between News and Chats too (the server leaves News-only channels' stories out).
        if listLoaded, Set(next.keys) != Set(entries.keys)
            || Set(next.compactMap { $0.value.news ? $0.key : nil }) != newsOnly {
            Task { @MainActor in StoriesRepository.shared.refreshChannelStories() }
        }
        // A channel no longer followed, by any road (my Unfollow, removed by an admin, the channel
        // deleted): its decrypted posts leave this phone (audit C5). The server's answer only; a
        // cache answer can simply be missing an entry.
        if listLoaded, fromServer {
            let left = entries.keys.filter { next[$0] == nil }
            if !left.isEmpty {
                Task { @MainActor in left.forEach { ThreadRepository.channelLeft($0) } }
            }
        }
        listLoaded = true
        // The listener has these now: the stand-in from the server's yes is no longer needed.
        if !justFollowed.isDisjoint(with: next.keys) { justFollowed.subtract(next.keys) }
        syncLive(next)
        // Keep what I marked locally if the server has not caught up yet (a Mark as Unread is
        // taken as the server says once it has).
        var merged = next
        for (cid, e) in merged {
            if let low = lowered[cid] {
                if e.read <= low { lowered[cid] = nil } else { merged[cid]?.read = low; continue }
            }
            if let mine = entries[cid], mine.read > e.read { merged[cid]?.read = mine.read }
        }
        entries = merged
        queueListRebuild()
        scheduleMuteExpiry()
    }

    /// A live document for the pinned channels first, then the most recently followed, up to
    /// `maxLive` (audit E4). The rest are still followed and known, just not listed live.
    /// News (SPEC 6.8, M45): normal follows rank before News-only ones, and while News is on a
    /// News-only follow gets no live slot at all (News reads its head itself).
    private func syncLive(_ next: [String: Entry]) {
        let live = NewsFollowFilter.liveIds(
            next.mapValues { NewsFollowFilter.LiveCandidate(pinned: $0.pinned, news: $0.news) },
            followedAt: followedAt, newsOn: newsSplitOn, max: Self.maxLive)
        // Not listed live: no document will answer, so a saved row of it must not wait for one.
        answered.formUnion(next.keys.filter { !live.contains($0) })
        for (cid, l) in docListeners where !live.contains(cid) {
            l.remove()
            docListeners[cid] = nil
            docs[cid] = nil
            rawDocs[cid] = nil
        }
        for cid in live where docListeners[cid] == nil { attachDocListener(cid) }
    }
}

/// Channel post views, sent the reference app's way (2026-10-28): the posts that came on screen go
/// into a set per channel, sent no later than 5 s after the first one, at most 100 per call
/// (`channelViews`). A post sent once is never sent again this session; the server counts each
/// person once per post anyway, so a resend after a relaunch only costs a read.
final class ChannelViewQueue {
    static let shared = ChannelViewQueue()

    private let lock = NSLock()
    private var pending: [String: Set<String>] = [:]   // cid -> post ids waiting
    private var sent: Set<String> = []                 // "cid/mid" already sent
    private var flushScheduled = false

    /// Sign-out (audit P14): the next account's views are its own, not skipped as already sent.
    func reset() {
        lock.lock()
        pending = [:]
        sent = []
        lock.unlock()
    }

    func note(cid: String, ids: [String]) {
        guard !ids.isEmpty else { return }
        lock.lock()
        var waiting = pending[cid] ?? []
        for id in ids where !sent.contains("\(cid)/\(id)") { waiting.insert(id) }
        pending[cid] = waiting
        let schedule = !flushScheduled && !waiting.isEmpty
        if schedule { flushScheduled = true }
        lock.unlock()
        guard schedule else { return }
        // 1.5 s (owner 2026-10-29: the first look should count right away), still one call per screenful.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.flush() }
    }

    private func flush() {
        lock.lock()
        let batch = pending
        pending = [:]
        flushScheduled = false
        for (cid, ids) in batch { for id in ids { sent.insert("\(cid)/\(id)") } }
        lock.unlock()
        let fn = Functions.functions(region: "me-central1").httpsCallable("channelViews")
        for (cid, ids) in batch where !ids.isEmpty {
            let all = Array(ids)
            for start in stride(from: 0, to: all.count, by: 100) {
                let part = Array(all[start..<min(all.count, start + 100)])
                fn.call(["cid": cid, "mids": part]) { [weak self] _, error in
                    guard let error, let self else { return }
                    debugLog("[channel] views not sent:", error.localizedDescription)
                    // A refusal (not a follower, banned, channel closed) stays refused: those posts
                    // are not sent again this session (owner 2026-10-29 audit F7: a visitor's views
                    // were refused and re-sent every 1.5 s while they scrolled). Only a failure
                    // that may pass (offline, busy) frees them to go again on the next look.
                    let code = FunctionsErrorCode(rawValue: (error as NSError).code)
                    let refused: Set<FunctionsErrorCode> = [.permissionDenied, .failedPrecondition,
                                                            .notFound, .invalidArgument, .unauthenticated]
                    if (error as NSError).domain == FunctionsErrorDomain, let code, refused.contains(code) { return }
                    self.lock.lock()
                    for id in part { self.sent.remove("\(cid)/\(id)") }
                    self.lock.unlock()
                }
            }
        }
    }
}

/// A channel admin's "post without sound" (2026-10-28), the reference app's bell in the broadcast
/// field: on until switched off, per channel, mine only (users/{me}/channelPrefs/{cid}). The server
/// reads it for each post (onNewMessage) and sends the followers' banner without sound.
@Observable
final class ChannelPosting {
    static let shared = ChannelPosting()
    private(set) var silent: [String: Bool] = [:]
    @ObservationIgnored private var loaded = Set<String>()

    func isSilent(_ cid: String) -> Bool { silent[cid] ?? false }

    /// Read once per channel per launch, when its chat opens.
    func load(_ cid: String) {
        guard let uid = Auth.auth().currentUser?.uid, loaded.insert(cid).inserted else { return }
        FirestoreHub.db.collection("users").document(uid).collection("channelPrefs").document(cid)
            .getDocument { [weak self] snap, _ in
                guard let self, let on = snap?.data()?["silent"] as? Bool else { return }
                DispatchQueue.main.async { self.silent[cid] = on }
            }
    }

    func setSilent(_ cid: String, _ on: Bool) {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        silent[cid] = on
        FirestoreHub.db.collection("users").document(uid).collection("channelPrefs").document(cid)
            // Merge (audit B5-08): the same doc holds the post-reply alert switch; an overwrite wiped it.
            .setData(["silent": on], merge: true) { [weak self] err in
                guard let err else { return }
                debugLog("[channel] silent not saved:", err.localizedDescription)
                DispatchQueue.main.async {
                    self?.silent[cid] = !on
                    ToastNotice.show("Couldn't change that. Try again.")
                }
            }
    }
}

/// Channel admin invites (2026-10-29): invited, never added (functions-groups).
enum ChannelAdminInvites {
    private static var fn: Functions { Functions.functions(region: "me-central1") }

    struct Info: Equatable {
        let code: String, cid: String, title: String, photoUrl: String?
        let expiresAt: Date?, state: String, forMe: Bool, canRevoke: Bool, fromName: String
    }

    struct Pending: Identifiable, Equatable {
        let code: String, uid: String, name: String, photoUrl: String?, expiresAt: Date
        var id: String { code }
    }

    static func link(_ code: String) -> String { "https://fariin.com/a/" + code }

    /// A follower made an admin at once (owner 2026-10-31), no invite to accept. `makeChannelAdmin`.
    static func makeAdmin(cid: String, uid: String) async throws {
        _ = try await fn.httpsCallable("makeChannelAdmin").call(["cid": cid, "uid": uid])
    }

    /// Creates the invites, then sends each person the link in our 1:1 chat. Returns who was refused.

    static func invite(cid: String, title: String, people: [CallMember]) async throws -> [String] {
        let r = try await fn.httpsCallable("inviteChannelAdmins").call(["cid": cid, "uids": people.map(\.uid)])
        let d = r.data as? [String: Any] ?? [:]
        let me = Auth.auth().currentUser?.uid ?? ""
        for row in d["invites"] as? [[String: Any]] ?? [] {
            guard let uid = row["uid"] as? String, let code = row["code"] as? String else { continue }
            let text = "I invited you to be an admin of \u{201C}\(title)\u{201D} on Fariin: " + link(code)
            _ = try? await ChatService.sendText(cid: ChatService.convId(me, uid), text: text)
        }
        let refused = d["refused"] as? [String] ?? []
        return people.filter { refused.contains($0.uid) }.map(\.name)
    }

    static func info(_ code: String) async throws -> Info {
        let r = try await fn.httpsCallable("adminInviteInfo").call(["code": code])
        let d = r.data as? [String: Any] ?? [:]
        let photo = d["photoUrl"] as? String ?? ""
        let exp = (d["expiresAt"] as? NSNumber)?.doubleValue ?? 0
        return Info(code: code, cid: d["cid"] as? String ?? "", title: d["title"] as? String ?? "Channel",
                    photoUrl: photo.isEmpty ? nil : photo,
                    expiresAt: exp > 0 ? Date(timeIntervalSince1970: exp / 1000) : nil,
                    state: d["state"] as? String ?? "open", forMe: d["forMe"] as? Bool ?? false,
                    canRevoke: d["canRevoke"] as? Bool ?? false, fromName: d["fromName"] as? String ?? "Someone")
    }

    /// Accept or decline; the channel's id on accept.
    static func answer(_ code: String, accept: Bool) async throws -> String? {
        let r = try await fn.httpsCallable("answerAdminInvite").call(["code": code, "accept": accept])
        return (r.data as? [String: Any])?["cid"] as? String
    }

    static func revoke(_ code: String) async throws {
        _ = try await fn.httpsCallable("revokeAdminInvite").call(["code": code])
    }

    static func pending(cid: String) async throws -> [Pending] {
        let r = try await fn.httpsCallable("listAdminInvites").call(["cid": cid])
        let rows = (r.data as? [String: Any])?["invites"] as? [[String: Any]] ?? []
        return rows.compactMap { d in
            guard let code = d["code"] as? String, let uid = d["uid"] as? String,
                  let exp = (d["expiresAt"] as? NSNumber)?.doubleValue else { return nil }
            let p = d["photoUrl"] as? String ?? ""
            return Pending(code: code, uid: uid, name: d["name"] as? String ?? "Fariin user",
                           photoUrl: p.isEmpty ? nil : p, expiresAt: Date(timeIntervalSince1970: exp / 1000))
        }
    }
}

// MARK: - A channel post's own link (owner 2026-11-08)

/// ⛔ "COPY LINK" ON A CHANNEL POST (owner 2026-11-08: "when I send a user the post link, show a
/// preview of the post"). The reference app's two shapes:
///   https://fariin.com/<name>/<post>     a public channel, by its @name: anyone can open it
///   https://fariin.com/c/<cid>/<post>    a private one: it opens only for members and followers
/// <post> is the post's NUMBER in its channel (owner 2026-11-12: fariin.com/vee/1, /vee/2), the
/// server's `postSeq`. A post from before the numbers (2026-10-28) has none and uses its id; links
/// made with an id before the numbers keep working. A number is all digits, an id never is.
/// Opened in the app, it goes to the channel and to the post (`pendingMessageId`, the jump a quote
/// uses). Sent in a chat, the bubble shows the post itself: the sender's phone quotes it
/// (`ThreadView.sendPostLink`), so the card is the quote card, checked per reader by the server.
@MainActor enum ChannelPostLink {
    struct Target: Equatable { var name: String?; var cid: String?; var mid: String }

    /// The link for one post, or nil when it cannot have one (not a channel, an unsent post).
    static func link(_ conv: Conversation, post: Message) -> String? {
        if let n = post.postSeq, n > 0 { return link(conv, ref: String(n)) }
        return isNumber(post.id) ? nil : link(conv, ref: post.id)
    }

    private static func link(_ conv: Conversation, ref: String) -> String? {
        guard conv.isChannel, KulanApp.safeSegment(ref),
              let m = ref.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        if conv.isPublic, !conv.publicName.isEmpty { return "\(KulanApp.linkHost)/\(conv.publicName)/\(m)" }
        guard KulanApp.safeSegment(conv.id),
              let c = conv.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        return "\(KulanApp.linkHost)/c/\(c)/\(m)"
    }

    static func target(in url: URL) -> Target? {
        guard case .post(let name, let cid, let mid)? = KulanApp.route(from: url) else { return nil }
        return Target(name: name, cid: cid, mid: mid)
    }

    /// The first post link in a message's words, or nil.
    static func first(in text: String) -> Target? {
        guard text.range(of: "fariin.com/", options: .caseInsensitive) != nil else { return nil }
        let edges = CharacterSet(charactersIn: ".,;:!?()[]{}<>\"'")
        for token in text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }) {
            var s = String(token).trimmingCharacters(in: edges)
            guard s.range(of: "fariin.com/", options: .caseInsensitive) != nil else { continue }
            if s.lowercased().hasPrefix("http://") { s = "https://" + s.dropFirst(7) }
            if !s.lowercased().hasPrefix("https://") { s = "https://" + s }
            if let u = URL(string: s), let t = target(in: u) { return t }
        }
        return nil
    }

    /// The channel a link names: its id as written, or its @name looked up.
    static func cid(for t: Target) async -> String? {
        if let c = t.cid { return c }
        guard let n = t.name else { return nil }
        if case .group(let c) = await GroupDirectory.resolve(n) { return c }
        return nil
    }

    /// A post number rather than an id: digits only (ids are never only digits).
    static func isNumber(_ s: String) -> Bool {
        s.range(of: "^[0-9]{1,9}$", options: .regularExpression) != nil
    }

    /// The post's id: as written, or its number looked up in the channel (one read; the read rule
    /// is the channel's own, so a visitor of a public channel gets it and a stranger to a private
    /// one does not). `local` is the posts this phone holds, checked first.
    static func mid(for t: Target, cid: String, local: [Message] = []) async -> String? {
        guard isNumber(t.mid), let n = Int(t.mid) else { return t.mid }
        if let m = local.first(where: { $0.postSeq == n }) { return m.id }
        guard KulanApp.safeSegment(cid) else { return nil }
        // Through the one door (2026-11-26 audit A37), not the default client a swap leaves stuck.
        let q = FirestoreHub.db.collection("conversations").document(cid).collection("messages")
            .whereField("postSeq", isEqualTo: n).limit(to: 1)
        guard let snap = try? await q.getDocuments(), let d = snap.documents.first else { return nil }
        return d.documentID
    }

    /// ⛔ A POST LINK TAPPED IN A STORY (Repost to Story's "View post", owner 2026-11-15). The url
    /// was written by somebody else's phone, so it is checked before anything opens: the ids are
    /// plain path pieces (`StoryPostLink.segmentOK`), and the target must be a CHANNEL, known on this
    /// phone or read from its own document (a visitor may read a public channel's). Anything else
    /// does nothing. Returns the target with its channel id, or nil.
    static func storyTarget(_ t: Target) async -> Target? {
        guard StoryPostLink.segmentOK(t.mid) else { return nil }
        if let c = t.cid, !StoryPostLink.segmentOK(c) { return nil }
        guard let cid = await Self.cid(for: t), StoryPostLink.segmentOK(cid) else { return nil }
        var channel = Conversation.Right.isChannel(cid) || ChannelFollows.shared.follows(cid)
        if !channel,
           let snap = try? await FirestoreHub.db.collection("conversations").document(cid).getDocument() {   // 2026-11-26 audit A37
            channel = snap.data()?["channel"] as? Bool == true
        }
        guard channel else { return nil }
        return Target(name: t.name, cid: cid, mid: t.mid)
    }

    /// Story "View post": the channel as a chat to push under the story, with the post to land on.
    /// Nil whenever `open` would do anything else (not a channel I am in or follow: its public page;
    /// the channel already on screen), and the caller then takes the old path.
    static func chatUnderStory(_ t: Target) async -> (chat: ChatTarget, mid: String)? {
        guard let cid = await Self.cid(for: t) else { return nil }
        var t = t
        if isNumber(t.mid) { t.mid = await Self.mid(for: t, cid: cid) ?? "" }
        let me = AuthService.shared.uid ?? ""
        guard AppRouter.shared.activeChatId != cid,
              let mine = ConversationsRepository.shared.conversations.first(where: { $0.id == cid && ($0.users.contains(me) || $0.isFollower(me)) })
                ?? ChannelFollows.shared.conversations.first(where: { $0.id == cid }) else { return nil }
        return (ChatTarget(id: cid, name: mine.title, photo: mine.avatarUrl), t.mid)
    }

    /// A channel I neither follow nor am in: its visitor page (`PublicGroupSheet`, a public one shows
    /// its posts there), pushed over the story the same way (owner 2026-11-16: it closed the story,
    /// went to the chat list, then opened). Nil when the link names no channel this phone can find.
    static func pageUnderStory(_ t: Target) async -> (page: PublicGroupTarget, mid: String)? {
        guard let cid = await Self.cid(for: t), AppRouter.shared.activeChatId != cid else { return nil }
        var t = t
        if isNumber(t.mid) { t.mid = await Self.mid(for: t, cid: cid) ?? "" }
        return (PublicGroupTarget(cid: cid, name: nil), t.mid)
    }

    /// Opens the channel at the post. False when the link names no channel this phone can find.
    static func open(_ t: Target, push: Bool) async -> Bool {
        guard let cid = await Self.cid(for: t) else { return false }
        // A number is turned into the post's id now; one that cannot be found still opens the channel.
        var t = t
        if isNumber(t.mid) { t.mid = await Self.mid(for: t, cid: cid) ?? "" }
        let me = AuthService.shared.uid ?? ""
        let r = AppRouter.shared
        // The channel already on screen (a story's "View post" over it, or a link opened from
        // outside): it scrolls to the post and flashes it, the jump a gallery "Show in Chat" uses
        // (`.goToMessage`, ThreadView). A tap inside that channel never gets here (openPostLink).
        if r.activeChatId == cid {
            if !t.mid.isEmpty {
                NotificationCenter.default.post(name: .goToMessage, object: GoToMessage(cid: cid, messageId: t.mid))
            }
            return true
        }
        r.pendingMessageId = t.mid.isEmpty ? nil : t.mid
        // Spent by the channel's ThreadView as it opens; one that never opens (refused, private)
        // must not wait for the next chat.
        let jump = t.mid
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if AppRouter.shared.pendingMessageId == jump { AppRouter.shared.pendingMessageId = nil }
        }
        let mine = ConversationsRepository.shared.conversations.first { $0.id == cid && ($0.users.contains(me) || $0.isFollower(me)) }
            ?? ChannelFollows.shared.conversations.first { $0.id == cid }
        if let mine {
            GroupDirectory.openChat(cid, title: mine.title, photo: mine.avatarUrl, push: push)
            return true
        }
        // Not mine: the channel's page (a public one shows its posts to visitors), the same door as
        // its @name link.
        GroupDirectory.open(cid: cid, name: t.name, push: push)
        return true
    }
}
