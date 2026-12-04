import SwiftUI
import UIKit

/// A channel post made ready for the story editor: its background photo and its card sticker.
struct PostStoryDraft: Identifiable {
    let id = UUID()
    var background: UIImage
    var card: StoryEditorView.PostCardSeed
}

/// ⛔ "REPOST TO STORY" ON A CHANNEL POST — owner 2026-11-15. The first circle of the post's Share
/// with sheet (`SendContactSheet.repostToStory`).
///
/// ⛔ V2, AFTER HE TESTED V1 (which rendered the whole story and went straight to the audience
/// sheet): the tap opens the STORY EDITOR, as the reference app does. The photo is the post's
/// background (`PostStoryCard.background`), the post itself is ONE sticker on it
/// (`PostStoryCard.cardSticker`) linking to the post, with a day/night switch; then the usual text,
/// drawing and stickers, Next, the normal audience sheet and the normal post. Every kind of post,
/// a video one included, is a PHOTO story here: a video shows its poster with a play mark.
/// (`PostStoryVideo`, v1's clip-in-the-card encode, is kept but has no caller.)
///
/// The link sticker becomes the story's tap target, and `post {cid, mid}` is derived from it when
/// the story is written (`StoryPostLink.ref(in:)`), as in v1.
///
/// ⚠️ ONE JOB AT A TIME, AND IT CAN BE STOPPED. Fetching the picture and drawing run in `job`;
/// leaving the chat or sending the app to the background cancels it (`cancel`), and each phase
/// checks. Nothing is written to disk on this path any more.
@MainActor enum PostToStory {
    private static var job: Task<Void, Never>?
    private static var jobToken: UUID?
    private static var busy: Bool { job != nil }
    private static var backgroundObserver: NSObjectProtocol?

    private enum Kind {
        case text
        /// `expected` = the photo's long side in pixels as the message records it (0 = unknown).
        case photo(url: String, enc: EncMeta?, expected: Double)
        /// A still card: `clipKey` names the clip in `VideoCache` (the message id for a video post,
        /// "<id>-<index>" for an album item), the poster is the fallback when the clip is not here.
        case video(clipKey: String, posterUrl: String?, posterEnc: EncMeta?)
        /// An album of two or more (owner 2026-11-15: it showed one picture): its first four items
        /// as `.photo` / `.video`, and how many more there are ("+N").
        indirect case album([Kind], extra: Int)

        var isVideo: Bool { if case .video = self { return true }; return false }
    }

    /// Only a PUBLIC channel's delivered photo, video, album (photos and/or videos; the card shows its
    /// FIRST item, a video one as its still poster like a single video) or text post (owner
    /// decision 2026-11-15: a private channel's followers-only post never goes onto a story), never a
    /// poll, sticker, GIF, voice note, file, deleted or view-once one, and not in a chat with No
    /// Forwarding or No Saving on. (The app has no round video messages, so there is nothing to
    /// exclude for them.)
    static func eligible(_ m: Message, in conv: Conversation?) -> Bool {
        guard Flags.postToStory, AppFeature.on(.postToStory), AppLimits.shared.storiesEnabled, let conv, conv.isChannel, conv.isPublic,
              !conv.noForwarding, !conv.noSaving, !DemoMode.isDemoConversation(conv.id),
              m.sendState == nil, !m.deleted, !m.isSystem, !m.viewOnce, m.pinNotice == nil,
              !m.isSticker, !m.isGif, !m.isAudio, !m.isFile, !m.isFeatureMarker, m.poll == nil,
              m.contactCard == nil, m.locationCard == nil, m.liveCard == nil,
              m.callOutcome == nil, m.storyMention == nil,
              StoryPostLink.url(cid: conv.id, mid: m.id) != nil else { return false }
        return kind(m) != nil
    }

    private static func kind(_ m: Message) -> Kind? {
        if m.isVideo { return .video(clipKey: m.id, posterUrl: m.thumbUrl, posterEnc: m.thumbEnc) }
        if m.isImage, let u = m.imageUrl, !u.isEmpty {
            return .photo(url: u, enc: m.enc, expected: max(m.width ?? 0, m.height ?? 0))
        }
        // An album is its FIRST item, as the album's own bubble leads with it. For a video item
        // `imageUrl`/`enc` are its poster (`Message.AlbumItem`) and the clip is cached as "<id>-0".
        if m.isAlbum, m.album.count >= 2 {
            let pieces: [Kind] = m.album.prefix(4).enumerated().compactMap { (i, item) -> Kind? in
                if item.isVideo {
                    return .video(clipKey: "\(m.id)-\(i)", posterUrl: item.imageUrl, posterEnc: item.enc)
                }
                guard !item.imageUrl.isEmpty else { return nil }
                return .photo(url: item.imageUrl, enc: item.enc, expected: max(item.width, item.height))
            }
            if pieces.count >= 2 { return .album(pieces, extra: max(0, m.album.count - 4)) }
        }
        if m.isAlbum, let first = m.album.first {
            if first.isVideo {
                return .video(clipKey: "\(m.id)-0", posterUrl: first.imageUrl, posterEnc: first.enc)
            }
            if !first.imageUrl.isEmpty {
                return .photo(url: first.imageUrl, enc: first.enc, expected: max(first.width, first.height))
            }
        }
        let words = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if m.type == nil || m.type == "text", !words.isEmpty { return .text }
        return nil
    }

    // MARK: The job

    /// Builds the background and the card for `m` and hands them to `ready` (which opens the editor,
    /// `openEditor`). `toast` says what is happening and what went wrong, in the chat underneath.
    static func start(_ m: Message, in conv: Conversation, toast: @escaping (String) -> Void,
                      ready: @escaping (PostStoryDraft) -> Void) {
        if busy { toast("Still preparing your last story"); return }
        // Asked again at the tap: the channel's rules (public, No Forwarding, No Saving) or the post
        // may have changed since the sheet opened.
        guard eligible(m, in: conv) else { toast("This post can't be shared to a story"); return }
        // The link carries the channel's name for the viewer's live "Shared from" (`StoryPostLink.url`).
        guard let postKind = kind(m),
              let link = StoryPostLink.url(cid: conv.id, mid: m.id, name: conv.displayName(AuthService.shared.uid ?? "")),
              let linkURL = URL(string: link) else { return }
        guard AppLimits.shared.storiesEnabled else { toast(AppLimits.storiesOffMessage); return }
        if StoriesService.shared.dailyLimitReached {
            toast("You've reached today's story limit")
            return
        }
        watchBackground()
        let token = UUID()
        jobToken = token
        job = Task { @MainActor in
            defer {
                if jobToken == token { job = nil; jobToken = nil }
            }
            guard let draft = await build(m, in: conv, kind: postKind, link: linkURL, toast: toast),
                  !Task.isCancelled else { return }
            ready(draft)
        }
    }

    /// Stops the running job (the chat closed, the app went to the background). The flag is free
    /// at once.
    static func cancel() {
        job?.cancel()
        job = nil
        jobToken = nil
    }

    private static func watchBackground() {
        guard backgroundObserver == nil else { return }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PostToStory.cancel() }
        }
    }

    private static func build(_ m: Message, in conv: Conversation, kind postKind: Kind, link: URL,
                              toast: @escaping (String) -> Void) async -> PostStoryDraft? {
        // No "Preparing your story…" toast (owner 2026-11-15): the editor opening is the feedback.
        // Errors (photo could not load, not eligible, still busy) still say so.
        let me = AuthService.shared.uid ?? ""
        var content = PostStoryContent(channelName: conv.displayName(me), channelPhoto: nil, badge: nil,
                                       text: m.text, picture: nil, videoAspect: nil)
        if conv.showsGroupBadge {
            content.badge = VerifiedMark.badge(size: 48 * VerifiedMark.scale,
                                               blue: VerifiedMark.color(for: conv.groupVerifiedType),
                                               weight: VerifiedMark.weight)
        }
        if let u = conv.avatarUrl, !u.isEmpty { content.channelPhoto = await DiskImageCache.shared.image(for: u) }
        if Task.isCancelled { return nil }

        switch postKind {
        case .text:
            break
        case .photo(let url, let enc, let expected):
            // ⛔ THE FULL PICTURE ONLY (owner 2026-11-15: the card's photo was blurry). Never the
            // inline `thumb`: a card made from 40 pixels is worse than no card.
            let picture = await photo(url: url, enc: enc, cid: conv.id, expectedLongSide: expected)
            if Task.isCancelled { return nil }
            guard let pic = picture else { toast("Couldn't load this photo. Try again."); return nil }
            content.picture = pic
        case .video(let clipKey, let posterUrl, let posterEnc):
            let poster = await videoStill(clipKey: clipKey, posterUrl: posterUrl, posterEnc: posterEnc, cid: conv.id)
            if Task.isCancelled { return nil }
            guard let still = poster else { toast("Couldn't load this video. Try again."); return nil }
            content.picture = still
            content.playMark = true
        case .album(let pieces, let extra):
            // Every item at full resolution, in parallel, each with the single photo's rules (one
            // refetch at most, the download job's timeout), then shrunk to about its drawn size.
            let cid = conv.id
            let got: [(Int, UIImage)] = await withTaskGroup(of: (Int, UIImage?).self) { group in
                for (i, p) in pieces.enumerated() {
                    group.addTask {
                        let img = await PostToStory.still(p, cid: cid)
                        return (i, img.map { PostStoryCard.downscaled($0, maxPixels: 1400) })
                    }
                }
                var out: [(Int, UIImage)] = []
                for await (i, img) in group {
                    if let img { out.append((i, img)) }
                }
                return out.sorted { $0.0 < $1.0 }
            }
            if Task.isCancelled { return nil }
            guard let first = got.first else { toast("Couldn't load this album. Try again."); return nil }
            content.picture = first.1
            if got.count >= 2 {
                content.album = got.map { $0.1 }
                content.albumVideo = got.map { pieces[$0.0].isVideo }
                // Items that did not load count as "more" rather than leaving a gap.
                content.albumExtra = extra + (pieces.count - got.count)
            } else {
                content.playMark = pieces[first.0].isVideo
            }
        }
        if Task.isCancelled { return nil }

        let frozen = content
        // Only the night card now; the day card is drawn if and when the switch is used
        // (`StoryEditorView.togglePostCard`), so one ~20 MB card picture is held at a time.
        let drawn = await Task.detached(priority: .userInitiated) { () -> (UIImage, PostStoryCard.CardSticker) in
            (PostStoryCard.background(frozen),
             PostStoryCard.cardSticker(frozen, light: false))
        }.value
        if Task.isCancelled { return nil }
        let seed = StoryEditorView.PostCardSeed(dark: drawn.1.image, content: frozen,
                                                cardShare: drawn.1.cardShare, link: link)
        return PostStoryDraft(background: drawn.0, card: seed)
    }

    /// One album item's picture: a photo at full resolution, or a video's still.
    private static func still(_ k: Kind, cid: String) async -> UIImage? {
        switch k {
        case .photo(let url, let enc, let expected):
            return await photo(url: url, enc: enc, cid: cid, expectedLongSide: expected)
        case .video(let clipKey, let posterUrl, let posterEnc):
            return await videoStill(clipKey: clipKey, posterUrl: posterUrl, posterEnc: posterEnc, cid: cid)
        default:
            return nil
        }
    }

    /// A video's still: the clip's own first frame at full size when the clip is on the phone,
    /// else the largest poster (cached or fetched, never the whole clip). No clip here: the post's
    /// own poster file is the largest still it has (the inline `thumb` is never used). Its size is
    /// whatever the sender's phone made, so a small poster makes a softer card than a photo post;
    /// the frame from the clip would mean downloading the whole video.
    private static func videoStill(clipKey: String, posterUrl: String?, posterEnc: EncMeta?,
                                   cid: String) async -> UIImage? {
        if let local = VideoCache.url(for: clipKey), let frame = await PostStoryVideo.firstFrame(local).image {
            return frame
        }
        if Task.isCancelled { return nil }
        guard let t = posterUrl, !t.isEmpty else { return nil }
        return await photo(url: t, enc: posterEnc, cid: cid, expectedLongSide: 0)
    }

    /// A draft that will not be opened (the chat closed first). It holds only pictures in memory
    /// (this path writes no files), so dropping it is the whole cleanup; kept as one door so a
    /// future draft with a file on disk is cleaned up from every place that drops one.
    static func discard(_ d: PostStoryDraft) { _ = d.id }

    /// Opens the story editor on a draft, over whatever is on screen. A presenter that finds no
    /// screen to present from closes at once; that is said rather than left silent. The editor
    /// holds the draft's pictures (`PostCardSeed`) and they go with it when it closes; nothing here
    /// keeps a reference.
    static func openEditor(_ d: PostStoryDraft, toast: @escaping (String) -> Void) {
        let opened = Date()
        let editor = StoryEditorView(source: d.background,
                                     onPosted: { toast("Posting to your story") },
                                     postCard: d.card)
        StoryComposerPresenter.present(editor, onDismissed: {
            if Date().timeIntervalSince(opened) < 0.3 { toast("Couldn't open the story editor. Try again.") }
        })
    }

    // MARK: Media

    /// A post's picture: the cache, else the one shared download job.
    /// The cache's copy is the decrypted original bounded to 2048 px (`DiskImageCache.image`), the
    /// one the photo viewer shows. One that is clearly smaller than the post says it is
    /// (`expectedLongSide`, the message's pixel size; 0 = unknown) is fetched again, and so is a
    /// download job that says done while the cache has nothing: the bytes come straight from the
    /// url through the same finisher.
    private static func photo(url: String, enc: EncMeta?, cid: String, expectedLongSide: Double) async -> UIImage? {
        func fullEnough(_ img: UIImage) -> Bool {
            guard expectedLongSide > 0 else { return true }
            let long = Double(max(img.size.width, img.size.height) * img.scale)
            return long >= min(1200, expectedLongSide * 0.9)
        }
        // ONE REFETCH AT MOST, then whatever the cache has is accepted (review 2026-11-15: a post
        // whose stated size the cache never reaches was fetched three times).
        if let img = await DiskImageCache.shared.image(for: url) {
            if fullEnough(img) { return img }
            _ = await fetchDirect(url, enc: enc, cid: cid)   // cached but too small: once, straight
            return await DiskImageCache.shared.image(for: url) ?? img
        }
        if await download(url, finish: MediaFetch.photoFinisher(url: url, enc: enc, cid: cid)),
           let img = await DiskImageCache.shared.image(for: url) { return img }
        if Task.isCancelled { return nil }
        // The job said done (or failed) and the cache has nothing: the bytes straight from the url.
        _ = await fetchDirect(url, enc: enc, cid: cid)
        return await DiskImageCache.shared.image(for: url)
    }

    /// The file straight from its url, through the photo viewer's finisher (decrypt, store in
    /// `DiskImageCache`). True when it was stored.
    private static func fetchDirect(_ url: String, enc: EncMeta?, cid: String) async -> Bool {
        guard !Task.isCancelled, let u = URL(string: url), u.scheme?.lowercased() == "https",
              let got = try? await URLSession.shared.download(from: u) else { return false }
        defer { try? FileManager.default.removeItem(at: got.0) }
        guard (got.1 as? HTTPURLResponse)?.statusCode == 200 else { return false }
        let finish = MediaFetch.photoFinisher(url: url, enc: enc, cid: cid)
        return await finish(got.0)
    }

    /// The shared download job, waited on for two minutes at most and stopped waiting when the job
    /// is cancelled. The download itself carries on either way (`MediaDownloads.download`).
    private static func download(_ url: String, finish: @escaping MediaDownloads.Finisher) async -> Bool {
        let waiter = Task { @MainActor in
            await MediaDownloads.shared.download(url, priority: .user, finish: finish)
        }
        let timer = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000_000)
            waiter.cancel()
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await waiter.value
        } onCancel: {
            waiter.cancel()
        }
    }
}
