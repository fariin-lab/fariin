import SwiftUI
import FirebaseFunctions

// MARK: - Public stories (owner 2026-11-30)
//
// Every "Everyone" story from people, groups and channels, in one grid. OWNER ACCOUNT ONLY: the
// compass on the Stories header shows for `ChatService.iAmOwnerAccount` and nowhere else.
//
// ⛔ THE LIST COMES FROM THE SERVER CALLABLE `publicStoriesAll` (live 2026-11-30, me-central1,
// owner-only on the server too: anyone else gets permission-denied). Newest first, 24 a page.
// Answer shape (functions/publicStoriesAll.js; story fields = publicStoriesList's publicStoryFields):
//   { rows: [{ story: { id, authorUid, createdAtMs, expiresAtMs, mediaUrl, thumbUrl, type, caption,
//              duration, allowsReplies, blurThumb, captureProtected, stickers?, repostOf?, groupId? },
//              owner: { id, kind: "user"|"group"|"channel", name, photoUrl|null } }],
//     next: String|null }   (`next` is an opaque cursor, sent back as `cursor`)
// The owner's key is `id`, NOT `uid`: reading `uid` dropped every row. Times are plain millis
// numbers (`createdAtMs` can be null on an old doc). A group's/channel's story carries `groupId`
// but no `groupName`/`groupPhoto`; those are filled in here from the owner so the viewer labels it.

/// One tile: a story and who posted it. A group's or channel's story carries the ring key
/// ("g:" + conversation id) so the viewer shows it as that group's, as the Stories row does.
struct PublicStoryItem: Identifiable {
    let story: Story
    let ownerKey: String
    let name: String
    let photoUrl: String?

    var id: String { story.id }
    /// The tile's on-screen frame key, so the viewer zooms out of the tile and back into it. Never
    /// ends with the owner's uid, so `StoryDoor`'s key namespace leaves it alone.
    var rectKey: String { "pubstory-\(story.id)" }
}

enum PublicStoriesRemoteAll {
    static func fetch(cursor: String?) async throws -> [String: Any] {
        var args: [String: Any] = [:]
        if let cursor { args["cursor"] = cursor }
        let r = try await Functions.functions(region: "me-central1").httpsCallable("publicStoriesAll").call(args)
        return (r.data as? [String: Any]) ?? [:]
    }

    @MainActor static func items(_ d: [String: Any]) -> [PublicStoryItem] {
        let repo = StoriesRepository.shared
        return ((d["rows"] as? [[String: Any]]) ?? []).compactMap { row -> PublicStoryItem? in
            guard let s = row["story"] as? [String: Any], let o = row["owner"] as? [String: Any],
                  let uid = (o["id"] as? String) ?? (o["uid"] as? String), !uid.isEmpty, !uid.contains("/")
            else { return nil }
            let kind = (o["kind"] as? String) ?? "user"
            let isGroup = kind == "group" || kind == "channel"
            let key = isGroup ? StoryGroup.groupKeyPrefix + uid : uid
            let name = (o["name"] as? String) ?? ""
            let photo = o["photoUrl"] as? String   // null arrives as NSNull, which reads as nil
            var fields = s
            if isGroup {
                if fields["groupId"] == nil { fields["groupId"] = uid }
                if !name.isEmpty { fields["groupName"] = name }
                if let photo, !photo.isEmpty { fields["groupPhoto"] = photo }
            }
            guard let story = repo.storyFromServerRow(fields) else { return nil }
            return PublicStoryItem(story: story, ownerKey: key,
                                   name: name.isEmpty ? "Member" : name,
                                   photoUrl: (photo?.isEmpty ?? true) ? nil : photo)
        }
    }
}

@MainActor @Observable
final class PublicStoriesLoader {
    enum Phase: Equatable { case loading, ready, failed }

    private(set) var phase: Phase = .loading
    private(set) var items: [PublicStoryItem] = []
    private(set) var loadingMore = false
    private(set) var moreFailed = false
    /// The server's cursor for the page after the last one in; nil = no more pages.
    private var next: String?
    private var started = false
    /// Bumped by every refresh, so a page that lands after a newer refresh is dropped, never mixed in.
    private var gen = 0

    func start() {
        guard !started else { return }
        started = true
        Task { await refresh() }
    }

    /// The first page again (on appear, pull-to-refresh, Retry). The grid on
    /// screen stays until the new first page is in; a failed refresh keeps it rather than blanking it.
    func refresh() async {
        gen += 1
        let g = gen
        loadingMore = false
        moreFailed = false
        if items.isEmpty { phase = .loading }
        do {
            let (page, nxt) = try await Self.fetchFilling(cursor: nil, known: [])
            guard g == gen else { return }
            items = page
            next = nxt
            phase = .ready
        } catch {
            guard g == gen else { return }
            phase = items.isEmpty ? .failed : .ready
        }
    }

    func retry() { Task { await refresh() } }

    /// The next page, while the server still hands out a cursor.
    func loadMore() {
        guard phase == .ready, !loadingMore, !moreFailed, let cursor = next else { return }
        loadingMore = true
        let g = gen
        let known = Set(items.map(\.id))
        Task {
            defer { if g == gen { loadingMore = false } }
            do {
                let (page, nxt) = try await Self.fetchFilling(cursor: cursor, known: known)
                guard g == gen else { return }
                // Deduped again against the list as it is now, not as it was when this started.
                var seen = Set(items.map(\.id))
                items += page.filter { seen.insert($0.id).inserted }
                next = nxt
            } catch {
                guard g == gen else { return }
                moreFailed = true
            }
        }
    }

    func retryMore() {
        moreFailed = false
        loadMore()
    }

    /// One page of stories not already in `known` (deduped by story id). A page can come back
    /// empty with `next` set (everything in it was hidden or had expired), so a few are asked for
    /// in a row before waiting for the next scroll.
    private static func fetchFilling(cursor start: String?,
                                     known: Set<String>) async throws -> ([PublicStoryItem], String?) {
        var seen = known
        var fresh: [PublicStoryItem] = []
        var cursor = start
        for _ in 0..<4 {
            let d = try await PublicStoriesRemoteAll.fetch(cursor: cursor)
            fresh += PublicStoriesRemoteAll.items(d).filter { seen.insert($0.id).inserted }
            cursor = (d["next"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if !fresh.isEmpty || cursor == nil { break }
        }
        return (fresh, cursor)
    }
}

/// The page: a pushed page's header (system Back left, title centred, camera right), a three-wide
/// grid of tall story tiles, and the system search field in the bottom bar.
struct PublicStoriesView: View {
    /// The Stories tab's own compose, so the daily limit and the stories-off switch still apply.
    let onCamera: () -> Void

    @State private var loader = PublicStoriesLoader()
    @State private var search = ""

    private let columns = Array(repeating: GridItem(.flexible(), spacing: StoryTileGrid.gap),
                                count: StoryTileGrid.columns)
    static let corner: CGFloat = 22
    static let aspect: CGFloat = 9.0 / 16.0

    private var shown: [PublicStoryItem] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return loader.items }
        return loader.items.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    // ⛔ THE SCROLL VIEW IS THE PAGE'S ROOT, LIKE THE FRIENDS PAGE — owner, build 1282: the first
    // tile sat at the very top-left of the screen, over the status bar, the back button and the
    // search field, with the rest of the page blank. The grid used to live inside a `ZStack` beside
    // the skeleton and the notes, and the whole `ZStack` carried `.animation(value: loader.phase)`.
    // The first page lands in the same update that flips the phase to `.ready`, so the grid's first
    // cells were inserted INSIDE that animation: a lazy grid gives a new cell no frame until it is
    // laid out, so the animation started it from the origin, top-left of the window, above the bar.
    // Now the page is the `ScrollView` itself (so the bar and the search field inset it, as on every
    // other Stories page), the states sit in its overlay, and only the overlay animates.
    // The search field is at the foot since build 1283 (see the toolbar below).
    var body: some View {
        let list = shown
        ScrollView(.vertical) {
            LazyVGrid(columns: columns, spacing: StoryTileGrid.gap) {
                ForEach(Array(list.enumerated()), id: \.element.id) { i, item in
                    Button { open(item, among: list) } label: {
                        PublicStoryTile(item: item)
                    }
                    .buttonStyle(.plain)
                    // The viewer's source: it zooms out of this tile and, on close, back into
                    // wherever the tile has scrolled to.
                    .modifier(MediaRectReporter(id: item.rectKey, scope: .storyRow,
                                                cornerRadius: Self.corner))
                    // The grid's last row (and the one above it, so it is ready in time)
                    // asks for the next page.
                    .onAppear {
                        if i >= list.count - 2 * StoryTileGrid.columns { loader.loadMore() }
                    }
                }
            }
            .padding(.horizontal, StoryTileGrid.margin)
            .padding(.top, 8)
            // Tiles a search filters in or out appear and go in place, never inside whatever
            // animation the field's open/close carries (a lazy cell inserted in an animation
            // starts from the window's origin: the 1282 bug).
            .transaction(value: search) { $0.animation = nil }
            if loader.phase == .ready && loader.moreFailed {
                Button("Couldn't load more. Retry") { loader.retryMore() }
                    .font(.system(size: 15, weight: .semibold))
                    .padding(.top, 12)
            }
            Spacer(minLength: 24)
        }
        .refreshable { await loader.refresh() }
        .overlay { stateOverlay(list) }
        .navigationTitle("Public stories")
        .navigationBarTitleDisplayMode(.inline)
        // Back on the left is the system's (this is a pushed page); Refresh is pull-to-refresh, so
        // the old ••• menu that sat beside Back is gone (owner, build 1282: two buttons on the left).
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { onCamera() } label: {
                    Image("ic_story_camera").renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 22, height: 22)
                }
                .accessibilityLabel("Add Story")
            }
            // ⛔ THE SEARCH FIELD AT THE FOOT, THE SYSTEM'S iOS 26 BOTTOM BAR — owner, build 1283:
            // tap Search, then X, and the first tile jumped up over Back and the search field. In
            // the bar's drawer (the default placement) focusing the field hides the bar and Cancel
            // brings it back, animated, so this scroll view's top inset shrinks and grows under a
            // lazy grid; the grid was left drawn at the old offset, over the header. At the foot
            // the header never moves, so the top inset is the same in every state (focused,
            // typing, X, cleared, no results, loading, pull to refresh). The same placement as
            // Archived, Blocked Users and the Glow lists.
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
        }
        .searchable(text: $search, prompt: "Search")
        .onAppear { loader.start() }
    }

    /// Skeleton, empty and failed states, over the scroll view (never around it). The fade is
    /// scoped to this overlay so the grid's own inserts are never animated.
    @ViewBuilder private func stateOverlay(_ list: [PublicStoryItem]) -> some View {
        ZStack {
            if loader.phase == .loading && loader.items.isEmpty {
                PublicStoriesSkeleton().transition(.opacity)
            }
            if loader.phase == .ready && list.isEmpty && !loader.moreFailed {
                TagSheetNote(title: search.isEmpty ? "No Public Stories" : "No Results",
                             detail: search.isEmpty ? "Nobody has a public story right now." : nil,
                             topInset: 0)
            }
            if loader.phase == .failed {
                TagSheetNote(title: "Couldn't load public stories", detail: nil, button: "Retry",
                             topInset: 0) { loader.retry() }
            }
        }
        .animation(.easeOut(duration: 0.2), value: loader.phase)
    }

    /// Opens the viewer on this story. Swiping goes on through the grid as it is shown (search
    /// applied): one ring per poster, in the order each poster first appears, holding that
    /// poster's tiles from the grid.
    private func open(_ item: PublicStoryItem, among list: [PublicStoryItem]) {
        guard !StoryDoor.isOpen else { return }
        let me = AuthService.shared.uid ?? ""
        var order: [String] = []
        var byKey: [String: [PublicStoryItem]] = [:]
        for it in list {
            if byKey[it.ownerKey] == nil { order.append(it.ownerKey) }
            byKey[it.ownerKey, default: []].append(it)
        }
        let groups: [StoryGroup] = order.compactMap { key in
            guard let its = byKey[key], let first = its.first else { return nil }
            return StoryGroup(authorUid: key, name: first.name, photoUrl: first.photoUrl,
                              stories: its.map(\.story).sorted { $0.createdAt < $1.createdAt },
                              lastViewedAt: nil, isMine: key == me)
        }
        guard let g = groups.first(where: { $0.authorUid == item.ownerKey }) else { return }
        StoryDoor.open(g, among: groups, from: item.rectKey, startStoryId: item.story.id)
    }
}

private struct PublicStoryTile: View {
    let item: PublicStoryItem

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PublicStoriesView.corner, style: .continuous)
        // The size comes from ONE view (a 9:16 box, the cell's width) and everything else is an
        // overlay pinned inside it, as `GlowStoryCardView` builds its card: nothing in the tile can
        // propose a size of its own or be laid out outside the box.
        Color.clear
            .aspectRatio(PublicStoriesView.aspect, contentMode: .fit)
            // Opaque, never clear: nothing behind the page shows through a loading tile.
            .background(Color.black)
            .overlay {
                StoryImage(url: item.story.previewUrl, maxPixels: StoryImage.cardPixels,
                           blurThumb: item.story.blurThumb)
            }
            .overlay(alignment: .bottom) {
                LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .bottom, endPoint: .top)
                    .frame(height: 64)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 5) {
                    AvatarView(name: item.name, photoUrl: item.photoUrl, size: 20)
                    Text(item.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                .padding(8)
            }
            .overlay(alignment: .topTrailing) {
                if item.story.isVideo {
                    Image(systemName: "play.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(.black.opacity(0.45), in: Circle())
                        .padding(8)
                }
            }
            .clipShape(shape)
        .contentShape(shape)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(item.story.isVideo ? "Video story" : "Photo story") by \(item.name)")
    }
}

/// The grid's own tiles as skeleton blocks while the first page comes (no spinner).
private struct PublicStoriesSkeleton: View {
    private let columns = Array(repeating: GridItem(.flexible(), spacing: StoryTileGrid.gap),
                                count: StoryTileGrid.columns)

    var body: some View {
        Color.clear
            .overlay(alignment: .top) {
                LazyVGrid(columns: columns, spacing: StoryTileGrid.gap) {
                    ForEach(0..<12, id: \.self) { _ in
                        SkeletonFill()
                            .aspectRatio(PublicStoriesView.aspect, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: PublicStoriesView.corner,
                                                        style: .continuous))
                    }
                }
                .padding(.horizontal, StoryTileGrid.margin)
                .padding(.top, 8)
            }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
