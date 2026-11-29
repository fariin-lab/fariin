import SwiftUI
import UIKit
import FirebaseFunctions

// THE TAG SHEET'S MY CHATS AND STORIES TABS (owner 2026-11-28, his words: "My Chats means all my chats,
// groups, channels and chats I already joined, that use that hashtag, show them to me. Public Posts
// means public posts from channels using that hashtag. Also add a new tab Stories: show public
// stories that have that hashtag in the caption.")
//
// My Chats is searched ON THIS PHONE: 1:1 chats and E2EE groups are sealed on the server, so the
// only copy anybody can read is the one this phone decrypted and filed in `LocalMessageDB`. Channels
// I follow are also asked of the server (`tagPosts` scope 'following'), because their posts may never
// have been opened here. The tab says so: only messages saved on this phone are searched.
//
// Stories come from the server's `tagStories` callable, which re-checks every story against the live
// Everyone mirror (expired, Hide Story From, blocks) the way `publicStoriesList` does. A tap opens
// the story viewer through `StoriesRepository.publicStoryGroup`, the same server-checked path a
// profile ring uses, so the index never decides on its own who watches a story.

// MARK: - The tag, compared

enum TagMatch {
    /// "#Fariin" / "$FARIIN" -> "#fariin": NFC, lower case, '$' read as '#' (owner 2026-11-26: one
    /// search for both sigils, as the server's `canon`).
    static func canon(_ tag: String) -> String {
        let t = tag.precomposedStringWithCanonicalMapping.lowercased()
        return t.hasPrefix("$") ? "#" + String(t.dropFirst()) : t
    }

    /// The UTF-16 ranges in `text` of the tags that are `tag` (canon form), by the bubble's own rules.
    static func ranges(of tag: String, in text: String) -> [NSRange] {
        let want = canon(tag)
        let ns = text as NSString
        return BubbleText.tagRanges(in: text).filter { r in
            r.location + r.length <= ns.length && canon(ns.substring(with: r)) == want
        }
    }

    /// At most ~160 characters of `text` around its first hit, so the tag is on the two lines shown.
    static func snippet(_ text: String, tag: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        let ns = flat as NSString
        guard let first = ranges(of: tag, in: flat).first, first.location > 60 else {
            return ns.length > 200 ? ns.substring(to: 200) : flat
        }
        // Start a little before the tag, on a whole character (never inside a surrogate pair).
        let start = ns.rangeOfComposedCharacterSequence(at: max(0, first.location - 40)).location
        let rest = ns.substring(from: start)
        return "…" + ((rest as NSString).length > 200 ? (rest as NSString).substring(to: 200) : rest)
    }

    /// `text` with every run of `tag` in the tint colour and semibold.
    static func highlighted(_ text: String, tag: String) -> AttributedString {
        var out = AttributedString(text)
        for r in ranges(of: tag, in: text) {
            guard let rr = Range(r, in: text),
                  let lo = AttributedString.Index(rr.lowerBound, within: out),
                  let hi = AttributedString.Index(rr.upperBound, within: out), lo < hi else { continue }
            out[lo..<hi].foregroundColor = .accentColor
            out[lo..<hi].font = .subheadline.weight(.semibold)
        }
        return out
    }
}

// MARK: - My Chats

struct TagChatHit: Identifiable {
    let id: String          // cid + "/" + mid
    let cid: String
    let mid: String
    let name: String
    let photoUrl: String?
    let text: String        // the snippet shown, around the tag
    let date: Date
    let isChannel: Bool
    let isPublic: Bool

    /// Where a tap goes: that chat, at this message (`ThreadView.openForwardSource`, the route chat
    /// search's jump and "Forwarded from" use; it pushes my own chats and jumps inside this one).
    var source: ForwardSource? {
        ForwardSource(cid: cid, mid: mid, title: name, photo: photoUrl, isPublic: isPublic, isChannel: isChannel)
    }
}

@MainActor
enum TagChats {
    /// How many stored rows the phone looks at for one tag (newest first).
    static let localLimit = 600
    /// Pages of followed channels' posts asked of the server.
    static let channelPages = 3

    /// The messages on this phone, in chats I am still in, whose own words carry the tag. The same
    /// exclusions as the global search (`MessageSearch.loadCorpus`): view-once, deleted for me,
    /// deleted, cleared, after my block, a blocked member's, a chat I left or never had.
    static func localHits(tag: String, me: String) async -> [TagChatHit] {
        let want = TagMatch.canon(tag)
        let body = String(want.dropFirst())
        guard !body.isEmpty, !me.isEmpty else { return [] }
        var needles = ["#" + body]
        if body.count <= 8, body.allSatisfy({ $0.isASCII && $0.isLetter }) { needles.append("$" + body) }
        let found: [LocalMessageDB.Found] = await withCheckedContinuation { c in
            LocalMessageDB.shared.search(uid: me, needles: needles, limit: localLimit) { c.resume(returning: $0) }
        }
        var chats: [String: Conversation] = [:]
        for c in MessageSearch.searchableConversations(me: me) { chats[c.id] = c }
        for c in ChannelFollows.shared.conversations where chats[c.id] == nil { chats[c.id] = c }
        var out: [TagChatHit] = []
        for f in found {
            let m = f.message
            guard let c = chats[f.cid] else { continue }
            if m.viewOnce || m.deleted || m.isSystem || m.pinNotice != nil { continue }
            if HiddenMessages.isHidden(m.id) { continue }
            let ms = m.createdAt.timeIntervalSince1970 * 1000
            if ms <= (c.clearedAt[me] ?? 0) { continue }
            if m.authorId != me {
                if c.isBlockedByMe(me), ms > c.blockedAtMillis(me) { continue }
                if BlockList.snapshot.hides(author: m.authorId, atMillis: ms) { continue }
            }
            guard !TagMatch.ranges(of: want, in: m.text).isEmpty else { continue }
            // The chat list's own name and photo (owner 2026-11-28 screenshot: channel and group hits
            // read "User" with an empty face; `name(for:)` is the one-to-one lookup).
            let name = c.displayName(me)
            out.append(TagChatHit(id: f.cid + "/" + m.id, cid: f.cid, mid: m.id,
                                  name: name.isEmpty ? (c.isChannel ? "Channel" : "Chat") : name,
                                  photoUrl: c.displayPhoto(me),
                                  text: TagMatch.snippet(quoteSafeLabel(m.text), tag: want),
                                  date: m.createdAt, isChannel: c.isChannel, isPublic: c.isPublic))
        }
        return out
    }

    enum Remote {
        case rows([TagChatHit])
        case locked, off, failed
    }

    /// Posts with the tag in public channels I follow, from the server's index (they are public, so
    /// the server may read them; they may never have been opened on this phone).
    static func followedChannelHits(tag: String) async -> Remote {
        var out: [TagChatHit] = []
        var cursor: String?
        for _ in 0..<channelPages {
            let d: [String: Any]
            do { d = try await TagPosts.fetch(tag: tag, scope: "following", cursor: cursor) } catch {
                return out.isEmpty ? .failed : .rows(out)
            }
            switch d["state"] as? String ?? "on" {
            case "locked": return .locked
            case "off": return .off
            default: break
            }
            for r in TagPosts.results(d) {
                out.append(TagChatHit(id: r.cid + "/" + r.id, cid: r.cid, mid: r.id, name: r.name,
                                      photoUrl: r.photoUrl,
                                      text: TagMatch.snippet(quoteSafeLabel(r.message.text), tag: tag),
                                      date: r.message.createdAt, isChannel: true, isPublic: true))
            }
            cursor = d["next"] as? String
            if cursor == nil { break }
        }
        return .rows(out)
    }
}

@MainActor @Observable
final class TagChatsLoader {
    enum Phase: Equatable { case loading, ready, locked, off }

    let tag: String
    private(set) var phase: Phase = .loading
    private(set) var hits: [TagChatHit] = []
    /// The followed channels could not be asked: the phone's own results still show, with a Retry.
    private(set) var channelsFailed = false
    private var started = false

    init(tag: String) { self.tag = tag }

    func start() {
        guard !started else { return }
        started = true
        Task { await load() }
    }

    func retry() {
        channelsFailed = false
        phase = .loading
        Task { await load() }
    }

    private func load() async {
        let me = AuthService.shared.uid ?? ""
        async let remote = TagChats.followedChannelHits(tag: tag)
        let local = await TagChats.localHits(tag: tag, me: me)
        let server = await remote
        var merged = local
        switch server {
        case .locked: phase = .locked; return
        case .off: phase = .off; return
        case .failed: channelsFailed = true
        case .rows(let rows):
            channelsFailed = false
            var seen = Set(local.map(\.id))
            merged += rows.filter { seen.insert($0.id).inserted }
        }
        merged.sort { $0.date > $1.date }
        hits = merged
        phase = .ready
    }
}

/// The My Chats page: one row per message (chat photo, name, the words with the tag lit, time).
struct TagChatsPage: View {
    let loader: TagChatsLoader
    let active: Bool
    let topInset: CGFloat
    let onOpen: (ForwardSource) -> Void
    let onScrolledChange: (Bool) -> Void

    var body: some View {
        ZStack {
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(loader.hits) { h in
                        Button { if let f = h.source { onOpen(f) } } label: { TagChatRow(hit: h, tag: loader.tag) }
                            .buttonStyle(.plain)
                    }
                    if loader.phase == .ready && (!loader.hits.isEmpty || loader.channelsFailed) {
                        footer
                    }
                }
                .padding(.top, 6)
                .padding(.bottom, 24)
            }
            .onScrollGeometryChange(for: Bool.self, of: { $0.contentOffset.y + $0.contentInsets.top > 0.5 }) { _, past in
                onScrolledChange(past)
            }
            .scrollEdgeEffectHidden(true, for: .top)
            .safeAreaBar(edge: .top, spacing: 0) {
                Color.clear.frame(height: max(0, topInset)).allowsHitTesting(false).accessibilityHidden(true)
            }
            // Rows in the chat list's shape while the search runs (owner 2026-11-29: no spinner).
            // Only while there are no rows yet: Retry keeps the local hits listed, and the
            // skeleton was drawn over them (the Stories page has the same guard).
            if loader.phase == .loading && loader.hits.isEmpty {
                TagChatsSkeleton()
                    .padding(.top, topInset + 6)
                    .transition(.opacity)
            }
            if loader.phase == .ready && loader.hits.isEmpty && !loader.channelsFailed {
                TagSheetNote(title: "No Results",
                             detail: "No messages with \(loader.tag) in your chats on this phone.",
                             topInset: topInset)
            }
        }
        .animation(.easeOut(duration: 0.2), value: loader.phase)
        .onAppear { if active { loader.start() } }
        .onChange(of: active) { _, on in if on { loader.start() } }
    }

    /// Honest about what was searched (owner 2026-11-28: no fake results).
    private var footer: some View {
        VStack(spacing: 8) {
            Text("Only messages saved on this phone are searched. Posts from channels you follow come from the server.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if loader.channelsFailed {
                Button("Couldn't load channels. Retry") { loader.retry() }
                    .font(.system(size: 15, weight: .semibold))
            }
        }
        .padding(.horizontal, 32)
        .padding(.top, 16)
        .frame(maxWidth: .infinity)
    }
}

private struct TagChatRow: View {
    let hit: TagChatHit
    let tag: String

    var body: some View {
        // THE CHAT LIST'S ROW, MEASURE FOR MEASURE (owner 2026-11-29): the 56pt photo with 12 above
        // and below, 12 to the words, the name in `.headline` semibold, the time and the two-line
        // preview in `.subheadline`, 1 between them, 7 above and 9 below the words, 16 at the sides
        // (`ChatListTable.conversationRowHeight`, the chat row in `MainShell`).
        HStack(spacing: 12) {
            AvatarView(name: hit.name, photoUrl: hit.photoUrl, size: 56)
                .frame(width: 56, height: 56)
                .padding(.vertical, 12)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(hit.name).font(.headline.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(TagPostCard.ago(hit.date))
                        .font(.subheadline).foregroundStyle(.secondary)
                        .lineLimit(1).fixedSize()
                }
                ZStack(alignment: .topLeading) {
                    // The same two-line reserve as a chat row, so every row is the same height.
                    Text(" \n ").font(.subheadline).hidden().accessibilityHidden(true)
                    Text(TagMatch.highlighted(hit.text, tag: tag))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(.top, 7)
            .padding(.bottom, 9)
        }
        .padding(.horizontal, 16)
        .contentShape(Rectangle())
    }
}

// MARK: - Stories

struct TagStoryResult: Identifiable {
    let id: String          // the story's id
    let ownerUid: String
    let ownerName: String
    let ownerPhoto: String?
    let thumbUrl: String
    /// The story's own ~30px blurred cover (`blurThumb`), drawn while the picture loads, the way the
    /// Stories page's cards do (owner 2026-11-28: the tile was an empty see-through card).
    var blurThumb: String = ""
    let isVideo: Bool
    let createdAt: Date

    /// The key the tile files its on-screen frame under, so the story viewer zooms out of this tile
    /// and back into it (owner 2026-11-28). Never ends with the owner's uid, so `StoryDoor`'s key
    /// namespace leaves it as it is.
    var rectKey: String { "tagstory-\(id)" }
}

enum TagStories {
    static func fetch(tag: String, cursor: String?) async throws -> [String: Any] {
        var args: [String: Any] = ["tag": tag]
        if let cursor { args["cursor"] = cursor }
        let r = try await Functions.functions(region: "me-central1").httpsCallable("tagStories").call(args)
        return (r.data as? [String: Any]) ?? [:]
    }

    static func results(_ d: [String: Any]) -> [TagStoryResult] {
        ((d["rows"] as? [[String: Any]]) ?? []).compactMap { row in
            guard let s = row["story"] as? [String: Any], let o = row["owner"] as? [String: Any],
                  let id = s["id"] as? String, !id.isEmpty, !id.contains("/"),
                  let uid = o["uid"] as? String, !uid.isEmpty, !uid.contains("/") else { return nil }
            let isVideo = (s["type"] as? String) == "video"
            let thumb = (s["thumbUrl"] as? String) ?? ""
            let media = (s["mediaUrl"] as? String) ?? ""
            let picture = isVideo ? thumb : (thumb.isEmpty ? media : thumb)
            guard !picture.isEmpty else { return nil }
            let raw = (s["createdAtMs"] as? NSNumber)?.doubleValue
            let ms = raw.flatMap { SafeDate.ms($0) } ?? 0
            let name = (o["name"] as? String) ?? ""
            let photo = o["photoUrl"] as? String
            return TagStoryResult(id: id, ownerUid: uid, ownerName: name.isEmpty ? "Member" : name,
                                  ownerPhoto: (photo?.isEmpty ?? true) ? nil : photo,
                                  thumbUrl: picture, blurThumb: (s["blurThumb"] as? String) ?? "",
                                  isVideo: isVideo,
                                  createdAt: Date(timeIntervalSince1970: ms / 1000))
        }
    }

    /// Opens the story viewer on this story. Mine, or one sent to me: from the stories this phone
    /// holds. Anyone else's: through `publicStoryGroup`, which asks `publicStoriesList` (the server
    /// leaves out what the author hid from me or a block forbids). False when it is not there now.
    @MainActor static func open(_ r: TagStoryResult) async -> Bool {
        guard !StoryDoor.isOpen else { return true }
        let repo = StoriesRepository.shared
        if let g = (repo.others + [repo.mine].compactMap { $0 })
            .first(where: { $0.stories.contains { $0.id == r.id } }) {
            // ⛔ FROM THE TILE, NOT FROM NOWHERE (owner 2026-11-28: "how it opens and how it goes back
            // to its position when I scroll down is not working well"). `from: ""` gave the viewer no
            // source, so it opened flat and closed toward the middle of the screen. The tile's key
            // makes it zoom out of the tile; on close the viewer asks the tile's live view where it
            // is at that instant (`onScreenRect`, global coordinates), so a grid scrolled meanwhile
            // still lands in the right place, and a tile scrolled away closes loose.
            StoryDoor.open(g, from: r.rectKey, startStoryId: r.id, deliveredToMe: !g.isMine)
            return true
        }
        guard let g = await repo.publicStoryGroup(for: r.ownerUid, name: r.ownerName, photoUrl: r.ownerPhoto),
              g.stories.contains(where: { $0.id == r.id }) else { return false }
        StoryDoor.open(g, from: r.rectKey, startStoryId: r.id)
        return true
    }
}

@MainActor @Observable
final class TagStoriesLoader {
    enum Phase: Equatable { case loading, ready, failed, locked, off }

    let tag: String
    private(set) var phase: Phase = .loading
    private(set) var results: [TagStoryResult] = []
    private(set) var loadingMore = false
    private(set) var moreFailed = false
    private var next: String?
    private var done = false
    private var started = false

    init(tag: String) { self.tag = tag }

    func start() {
        guard !started else { return }
        started = true
        Task { await load(first: true) }
    }

    func retry() {
        phase = .loading
        results = []
        next = nil
        done = false
        moreFailed = false
        Task { await load(first: true) }
    }

    func loadMore() {
        guard phase == .ready, !loadingMore, !done, !moreFailed, next != nil else { return }
        loadingMore = true
        Task { await load(first: false) }
    }

    func retryMore() {
        moreFailed = false
        loadMore()
    }

    private func load(first: Bool) async {
        defer { loadingMore = false }
        // A page can come back empty with `next` set (the server skipped stories this person may not
        // see); a few are asked for in a row before waiting for a scroll.
        var cursor = first ? nil : next
        do {
            for _ in 0..<4 {
                let d = try await TagStories.fetch(tag: tag, cursor: cursor)
                switch d["state"] as? String ?? "on" {
                case "locked": phase = .locked; return
                case "off": phase = .off; return
                default: break
                }
                let page = TagStories.results(d)
                var seen = Set((first && cursor == nil ? [] : results).map(\.id))
                let fresh = page.filter { seen.insert($0.id).inserted }
                results = (first && cursor == nil ? [] : results) + fresh
                next = d["next"] as? String
                if next == nil { done = true }
                if !fresh.isEmpty || done { break }
                cursor = next
            }
            phase = .ready
        } catch {
            if first && results.isEmpty { phase = .failed } else { moreFailed = true; phase = .ready }
        }
    }
}

/// The Stories page: a three-wide grid of story pictures, each with the poster's photo and name.
struct TagStoriesPage: View {
    let loader: TagStoriesLoader
    let active: Bool
    let topInset: CGFloat
    let onScrolledChange: (Bool) -> Void

    @State private var unavailable = false
    @State private var opening: String?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)

    var body: some View {
        ZStack {
            ScrollView(.vertical) {
                LazyVGrid(columns: columns, spacing: 6) {
                    ForEach(Array(loader.results.enumerated()), id: \.element.id) { i, r in
                        let pic = picture(r)
                        Button { tapped(r) } label: {
                            TagStoryTile(story: r, pictureUrl: pic.url, blurThumb: pic.blur,
                                         opening: opening == r.id)
                        }
                            .buttonStyle(.plain)
                            // ⛔ THE TILE IS THE VIEWER'S SOURCE (owner 2026-11-28). On the button, outside
                            // the tile's clip, the way the profile's story tile files it: the viewer zooms
                            // out of this frame, hides the tile while it is open, and on close re-reads
                            // the tile's live view (not this frame as it was at the tap), so it shrinks
                            // back into the tile wherever the grid has scrolled to since.
                            .modifier(MediaRectReporter(id: r.rectKey, scope: .storyRow,
                                                        cornerRadius: StoryTileGrid.corner))
                            .onAppear { if i >= loader.results.count - 6 { loader.loadMore() } }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
                if loader.phase == .ready && loader.moreFailed {
                    Button("Couldn't load more. Retry") { loader.retryMore() }
                        .font(.system(size: 15, weight: .semibold))
                        .padding(.top, 12)
                }
                Spacer(minLength: 24)
            }
            .onScrollGeometryChange(for: Bool.self, of: { $0.contentOffset.y + $0.contentInsets.top > 0.5 }) { _, past in
                onScrolledChange(past)
            }
            .scrollEdgeEffectHidden(true, for: .top)
            .safeAreaBar(edge: .top, spacing: 0) {
                Color.clear.frame(height: max(0, topInset)).allowsHitTesting(false).accessibilityHidden(true)
            }
            // Tiles in the grid's own shape while the first page comes (owner 2026-11-29: no spinner).
            if loader.phase == .loading && loader.results.isEmpty {
                TagStoriesSkeleton()
                    .padding(.top, topInset + 6)
                    .transition(.opacity)
            }
            if loader.phase == .ready && loader.results.isEmpty && !loader.moreFailed {
                TagSheetNote(title: "No Stories", detail: "No public stories with \(loader.tag) right now.",
                             topInset: topInset)
            }
            if loader.phase == .failed {
                TagSheetNote(title: "Couldn't load stories", detail: nil, button: "Retry",
                             topInset: topInset) { loader.retry() }
            }
        }
        .animation(.easeOut(duration: 0.2), value: loader.phase)
        .onAppear { if active { loader.start() } }
        .onChange(of: active) { _, on in if on { loader.start() } }
        .alert("Story Unavailable", isPresented: $unavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This story has expired or is no longer shared with you.")
        }
    }

    /// The picture for a tile. A story this phone already holds (mine, or one sent to me) draws from
    /// its own story, whose bytes the tray and the viewer have most likely cached already; anyone
    /// else's from what the server sent. A video's is its poster frame (`previewUrl`).
    private func picture(_ r: TagStoryResult) -> (url: String, blur: String) {
        let repo = StoriesRepository.shared
        let groups = repo.others + [repo.mine].compactMap { $0 }
        for g in groups {
            if let s = g.stories.first(where: { $0.id == r.id }), !s.previewUrl.isEmpty {
                return (s.previewUrl, s.blurThumb.isEmpty ? r.blurThumb : s.blurThumb)
            }
        }
        return (r.thumbUrl, r.blurThumb)
    }

    private func tapped(_ r: TagStoryResult) {
        guard opening == nil else { return }
        opening = r.id
        Task { @MainActor in
            let ok = await TagStories.open(r)
            opening = nil
            if !ok { unavailable = true }
        }
    }
}

private struct TagStoryTile: View {
    let story: TagStoryResult
    let pictureUrl: String
    let blurThumb: String
    let opening: Bool

    var body: some View {
        // ⛔ AN OPAQUE TILE WITH THE STORY'S OWN PICTURE (owner 2026-11-28, screenshot: the tile was
        // an empty see-through grey card with the My Chats page's footer showing through it). The
        // box is solid black, never `Color.clear`, so nothing behind the page can show through it;
        // the picture is the card-size copy the Stories page cards draw (`maxPixels`, cached under
        // its own key, decoded from the viewer's bytes when this phone has them), and while it loads
        // the story's own blurred cover, or the dark skeleton, fills the tile.
        ZStack(alignment: .bottomLeading) {
            Color.black
                .aspectRatio(GlowStoryCardView.aspect, contentMode: .fit)
                .overlay {
                    StoryImage(url: pictureUrl, maxPixels: StoryImage.cardPixels, blurThumb: blurThumb)
                        .scaledToFill()
                }
                .clipped()
            LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .bottom, endPoint: .top)
                .frame(height: 56)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .allowsHitTesting(false)
            HStack(spacing: 5) {
                AvatarView(name: story.ownerName, photoUrl: story.ownerPhoto, size: 20)
                Text(story.ownerName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(6)
            if story.isVideo {
                Image(systemName: "play.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(6)
                    .background(.black.opacity(0.45), in: Circle())
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
            // Opening: the skeleton sweep over a dimmed tile, not a spinner (owner 2026-11-29).
            if opening {
                Color.black.opacity(0.25)
                    .overlay { SkeletonSweep(dark: true) }
                    .allowsHitTesting(false)
            }
        }
        .compositingGroup()
        .clipShape(RoundedRectangle(cornerRadius: StoryTileGrid.corner, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: StoryTileGrid.corner, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(story.isVideo ? "Video story" : "Photo story") by \(story.ownerName)")
    }
}

// MARK: - Shared

/// The note in the middle of an empty or failed page: centred words on the page, no card.
struct TagSheetNote: View {
    let title: String
    let detail: String?
    var button: String? = nil
    let topInset: CGFloat
    var action: () -> Void = {}

    var body: some View {
        VStack(spacing: 8) {
            Text(title).font(.system(size: 20, weight: .semibold))
            if let detail {
                Text(detail)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let button {
                Button(button, action: action)
                    .font(.system(size: 17, weight: .semibold))
                    .padding(.top, 6)
            }
        }
        // No card (owner 2026-11-29): the words alone, centred on the page.
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.top, topInset)
    }
}

/// My Chats while the search runs: the chat list's own skeleton row (`ChatRowSkeleton`, 56pt photo,
/// 80pt tall), a screenful of them.
private struct TagChatsSkeleton: View {
    private static let widths: [CGFloat] = [220, 150, 240, 120, 200, 170, 230, 140, 190, 160]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Self.widths.indices, id: \.self) { i in ChatRowSkeleton(previewWidth: Self.widths[i]) }
        }
        .pinnedTop()
    }
}

/// Stories while the first page comes: the grid's own tiles (three wide, 6 apart, 12 from the
/// sides, the story card's shape and corner) as skeleton blocks, with a small round face and a name
/// bar at the bottom left where the real tile has them.
private struct TagStoriesSkeleton: View {
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let ink = scheme == .dark ? Color.white.opacity(0.22) : Color.white.opacity(0.6)
        LazyVGrid(columns: columns, spacing: 6) {
            ForEach(0..<12, id: \.self) { i in
                SkeletonFill()
                    .aspectRatio(GlowStoryCardView.aspect, contentMode: .fit)
                    .overlay(alignment: .bottomLeading) {
                        HStack(spacing: 5) {
                            Circle().fill(ink).frame(width: 20, height: 20)
                            Capsule().fill(ink).frame(width: i % 2 == 0 ? 44 : 32, height: 8)
                        }
                        .padding(6)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: StoryTileGrid.corner, style: .continuous))
            }
        }
        .padding(.horizontal, 12)
        .pinnedTop()
    }
}

private extension View {
    /// Laid from the top of the page and cut at its bottom. A flexible frame around content taller
    /// than the page reports the content's height and the page centres it, which pushed the first
    /// skeleton row up under the tab bar (owner 2026-11-29, TF screenshot). A clear box takes the
    /// page's size whatever the content is, and the content hangs from its top.
    func pinnedTop() -> some View {
        Color.clear
            .overlay(alignment: .top) { self }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
