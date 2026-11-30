import SwiftUI
import FirebaseFunctions

// MARK: - Public stories (owner 2026-11-30)
//
// Every "Everyone" story from people, groups and channels, in one grid. OWNER ACCOUNT ONLY: the
// compass on the Stories header shows for `ChatService.iAmOwnerAccount` and nowhere else.
//
// ⛔ THE LIST COMES FROM THE SERVER CALLABLE `publicStoriesAll`, which is NOT LIVE YET (2026-11-30).
// `publicStoriesList` answers for one author at a time and nothing lists every author's public
// stories, nor public group/channel stories. Until the callable is deployed (owner-only on the
// server too) this page says "Couldn't load public stories" with a Retry; it never fakes a list.
// Answer shape, the same rows `tagStories` sends plus the owner's kind:
//   { rows: [{ story: { id, authorUid, createdAtMs, expiresAtMs, mediaUrl, thumbUrl, type, caption,
//              duration, allowsReplies, blurThumb, captureProtected, stickers?, repostOf?, groupId? },
//              owner: { uid, kind: "user"|"group"|"channel", name, photoUrl } }],
//     next: String? }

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
        return ((d["rows"] as? [[String: Any]]) ?? []).compactMap { row in
            guard let s = row["story"] as? [String: Any], let o = row["owner"] as? [String: Any],
                  let uid = o["uid"] as? String, !uid.isEmpty, !uid.contains("/"),
                  let story = repo.storyFromServerRow(s) else { return nil }
            let kind = (o["kind"] as? String) ?? "user"
            let key = (kind == "group" || kind == "channel") ? StoryGroup.groupKeyPrefix + uid : uid
            let name = (o["name"] as? String) ?? ""
            let photo = o["photoUrl"] as? String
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
    private var next: String?
    private var done = false
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        Task { await load(first: true) }
    }

    func retry() {
        phase = .loading
        items = []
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
        // A page can come back empty with `next` set (the server skipped stories that expired or
        // went away); a few are asked for in a row before waiting for a scroll.
        var cursor = first ? nil : next
        do {
            for _ in 0..<4 {
                let d = try await PublicStoriesRemoteAll.fetch(cursor: cursor)
                let page = PublicStoriesRemoteAll.items(d)
                let base = first && cursor == nil ? [] : items
                var seen = Set(base.map(\.id))
                let fresh = page.filter { seen.insert($0.id).inserted }
                items = base + fresh
                next = d["next"] as? String
                if next == nil { done = true }
                if !fresh.isEmpty || done { break }
                cursor = next
            }
            phase = .ready
        } catch {
            if first && items.isEmpty { phase = .failed } else { moreFailed = true; phase = .ready }
        }
    }
}

/// The page: the Stories tab's header (••• left, title centred, camera right), the search field,
/// then a three-wide grid of tall story tiles.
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

    var body: some View {
        let list = shown
        ZStack {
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
                        .onAppear { if i >= list.count - 6 { loader.loadMore() } }
                    }
                }
                .padding(.horizontal, StoryTileGrid.margin)
                .padding(.top, 8)
                if loader.phase == .ready && loader.moreFailed {
                    Button("Couldn't load more. Retry") { loader.retryMore() }
                        .font(.system(size: 15, weight: .semibold))
                        .padding(.top, 12)
                }
                Spacer(minLength: 24)
            }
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
        .navigationTitle("Public stories")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Button { loader.retry() } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { onCamera() } label: {
                    Image("ic_story_camera").renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 22, height: 22)
                }
                .accessibilityLabel("Add Story")
            }
        }
        .searchable(text: $search, prompt: "Search")
        .onAppear { loader.start() }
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
        ZStack(alignment: .bottomLeading) {
            // Opaque, never clear: nothing behind the page shows through a loading tile.
            Color.black
                .aspectRatio(PublicStoriesView.aspect, contentMode: .fit)
                .overlay {
                    StoryImage(url: item.story.previewUrl, maxPixels: StoryImage.cardPixels,
                               blurThumb: item.story.blurThumb)
                        .scaledToFill()
                }
                .clipped()
            LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .bottom, endPoint: .top)
                .frame(height: 64)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .allowsHitTesting(false)
            HStack(spacing: 5) {
                AvatarView(name: item.name, photoUrl: item.photoUrl, size: 20)
                Text(item.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(8)
            if item.story.isVideo {
                Image(systemName: "play.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(6)
                    .background(.black.opacity(0.45), in: Circle())
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
        .compositingGroup()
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
