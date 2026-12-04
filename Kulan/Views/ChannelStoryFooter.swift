import SwiftUI
import FirebaseFirestore

/// ⛔ A CHANNEL STORY'S FOOTER (owner 2026-10-29, with a picture): nobody can send the channel a
/// message from its story, and every follower sees the same three numbers, views, reposts and likes,
/// with Share on the right. No names anywhere; the numbers come from `stories/{id}/meta/public`,
/// which the server (`mirrorChannelStoryCounts`) keeps and any signed-in reader may read.
///
/// Drawn through the story library's `StoryFooterAccessory`, which hands over only a story id, so
/// the viewer registers each channel story here as it builds the pages (`register`).
@MainActor
enum ChannelStoryFooter {
    struct Info {
        var canRepost: Bool
        var canShare: Bool
        /// The story's `allowsReplies` (owner 2026-10-29 review fix): the rules refuse the like
        /// (`reactionAllowed`) when the poster turned replies off, so the heart must not turn red
        /// and move the count for a write that never lands.
        var canLike: Bool = true
    }
    private static var stories: [String: Info] = [:]

    static func register(_ storyId: String, _ info: Info) { stories[storyId] = info }
    /// Not (or no longer) a follower's channel story: no counts row. ⛔ Called on every build of the
    /// pages (owner 2026-10-29: his own channel story showed the counts row AND his poster bar). A
    /// story once seen as a follower's stayed registered, and the row drew over the owner's bar.
    static func unregister(_ storyId: String) { stories[storyId] = nil }
    static func info(_ storyId: String) -> Info? { stories[storyId] }

    /// The heart, handled by the viewer (it owns the like path, `handle(storyId:…)`).
    static let likeNote = Notification.Name("channelStoryLike")
}

/// The live numbers for the story on screen. One listener, following whichever story is showing.
@Observable
@MainActor
final class ChannelStoryCounts {
    static let shared = ChannelStoryCounts()
    private init() {}

    struct Counts: Equatable { var views = 0, likes = 0, reposts = 0 }
    private(set) var counts: [String: Counts] = [:]
    /// My heart, shown at once; dropped when the next server number arrives.
    private(set) var likeDelta: [String: Int] = [:]
    /// ⛔ REACTION STICKER COUNTS (owner 2026-12-04): story id -> { emoji: n }, the server's per-emoji
    /// numbers for the story's reaction stickers. A channel story's followers get them from
    /// meta/public (this listener); the author from meta/views (`StoriesService`, `setReact`).
    private(set) var react: [String: [String: Int]] = [:]

    func setReact(_ storyId: String, _ raw: Any?) {
        let next = Self.parseReact(raw)
        if react[storyId] != next { react[storyId] = next }
    }

    /// My sticker reaction per story on this phone, so a second tap knows what it replaces.
    @ObservationIgnored private var myReact: [String: String] = [:]

    /// A reaction sticker tap shows in its number AT ONCE (owner 2026-12-04, "badge not appearing
    /// realtime"): the server's count lands seconds later, after its trigger. One reaction per
    /// viewer, so a new emoji takes one from the one it replaces. The next server number wins.
    func bumpReact(_ storyId: String, emoji: String, previous: String?) {
        let old = myReact[storyId] ?? previous
        guard old != emoji else { return }
        var d = react[storyId] ?? [:]
        if let old, let n = d[old] { d[old] = n > 1 ? n - 1 : nil }
        d[emoji, default: 0] += 1
        myReact[storyId] = emoji
        react[storyId] = d
    }

    nonisolated static func parseReact(_ raw: Any?) -> [String: Int] {
        guard let d = raw as? [String: Any] else { return [:] }
        var out: [String: Int] = [:]
        for (k, v) in d { if let n = (v as? NSNumber)?.intValue, n > 0 { out[k] = n } }
        return out
    }
    @ObservationIgnored private var watchId = ""
    @ObservationIgnored private var listener: ListenerRegistration?

    func watch(_ storyId: String) {
        guard storyId != watchId else { return }
        listener?.remove()
        watchId = storyId
        listener = FirestoreHub.db.collection("stories").document(storyId)
            .collection("meta").document("public")
            .addSnapshotListener { [weak self] snap, _ in
                guard let self, self.watchId == storyId else { return }
                // A listener error is not "no views": the last numbers stay on screen (audit L15).
                // The dead listener is let go, so the next look at this story listens again.
                guard let snap else {
                    self.listener?.remove()
                    self.listener = nil
                    self.watchId = ""
                    return
                }
                let d = snap.data() ?? [:]
                let next = Counts(views: (d["views"] as? NSNumber)?.intValue ?? 0,
                                  likes: (d["likes"] as? NSNumber)?.intValue ?? 0,
                                  reposts: (d["reposts"] as? NSNumber)?.intValue ?? 0)
                self.setReact(storyId, d["react"])
                if next.likes != self.counts[storyId]?.likes { self.likeDelta[storyId] = nil }
                self.counts[storyId] = next
            }
    }

    /// Sign-out (audit P15): let go of the last story's listener and the old account's numbers.
    func stop() {
        listener?.remove()
        listener = nil
        watchId = ""
        counts = [:]
        likeDelta = [:]
        react = [:]
    }

    func noteLike(_ storyId: String, _ liked: Bool) {
        likeDelta[storyId, default: 0] += liked ? 1 : -1
    }

    func likes(_ storyId: String) -> Int {
        max(0, (counts[storyId]?.likes ?? 0) + (likeDelta[storyId] ?? 0))
    }
}

struct ChannelStoryFooterView: View {
    let storyId: String
    let info: ChannelStoryFooter.Info
    @State private var liked = false
    private var model: ChannelStoryCounts { .shared }

    var body: some View {
        let c = model.counts[storyId] ?? .init()
        HStack(spacing: 22) {
            stat(Image("ic_views").renderingMode(.template).resizable(), c.views)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(c.views) views")
            repostItem(c.reposts)
            Button(action: toggleLike) {
                HStack(spacing: 7) {
                    Image(systemName: liked ? "heart.fill" : "heart")
                        .font(.system(size: 23))
                        .foregroundStyle(liked ? Color.red : Color.white)
                        .scaleEffect(liked ? 1.12 : 1)
                        .animation(.spring(response: 0.3, dampingFraction: 0.45), value: liked)
                    Text(BubbleText.compactViews(model.likes(storyId))).font(.system(size: 17, weight: .medium)).monospacedDigit()
                        .contentTransition(.numericText())
                }
                .frame(height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(liked ? "Unlike" : "Like")
            Spacer(minLength: 0)
            if info.canShare {
                Button {
                    NotificationCenter.default.post(name: .init("storyActionShareLink"), object: nil)
                } label: {
                    Image(systemName: "arrowshape.turn.up.right")
                        .font(.system(size: 22))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Share")
            }
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.35), radius: 4, y: 1)
        .padding(.horizontal, 6)
        .frame(height: 52)
        .task(id: storyId) {
            liked = StoryPrefs.isStoryLiked(storyId)
            model.watch(storyId)
        }
    }

    /// Repost when it is allowed; otherwise the count alone, not a button that does nothing
    /// (owner 2026-10-29 audit U6).
    @ViewBuilder private func repostItem(_ n: Int) -> some View {
        let icon = Image("ic_repost").renderingMode(.template).resizable()
        if info.canRepost {
            Button {
                NotificationCenter.default.post(name: .init("storyRepostTapped"), object: storyId)
            } label: {
                stat(icon, n)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Repost, \(n) reposts")
        } else {
            stat(icon, n)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(n) reposts")
        }
    }

    private func stat(_ icon: Image, _ n: Int) -> some View {
        HStack(spacing: 7) {
            icon.scaledToFit().font(.system(size: 21)).frame(width: 24, height: 24)
            // 1.2K, 3.4M (audit E9), the posts' own formatter.
            Text(BubbleText.compactViews(n)).font(.system(size: 17, weight: .medium)).monospacedDigit()
                .contentTransition(.numericText())
        }
        .frame(height: 44).contentShape(Rectangle())
    }

    private func toggleLike() {
        // The like is a mark on my own view receipt; with receipts off none is written (see
        // `handle`), so the heart says so instead of turning red for nothing.
        guard StoryPrefs.viewReceiptsOn else {
            ToastNotice.show("Turn on Read Receipts for stories to like them.")
            return
        }
        // Replies off = likes off on the server (`reactionAllowed`). Taking back a like I already
        // gave is allowed (an empty reaction), so only a new like is stopped.
        guard info.canLike || liked else {
            ToastNotice.show("Likes are turned off for this story.")
            return
        }
        liked.toggle()
        model.noteLike(storyId, liked)
        UIImpactFeedbackGenerator(style: liked ? .medium : .light).impactOccurred()
        NotificationCenter.default.post(name: ChannelStoryFooter.likeNote, object: storyId,
                                        userInfo: ["liked": liked])
    }
}
