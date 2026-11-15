import SwiftUI
import UIKit

/// A rendered channel post, ready for the audience sheet (`ShareStorySheet`).
struct PostStoryDraft: Identifiable {
    let id = UUID()
    /// The still (a photo or text post) or the video's cover.
    var image: Data
    var video: StoryVideoPayload?
    /// The "View post" pill's tap target (`StoryPostLink`).
    var stickers: [StoryTapTarget]
}

/// ⛔ "REPOST TO STORY" ON A CHANNEL POST — owner 2026-11-15, his approved mockups. The first circle
/// of the post's Share with sheet (`SendContactSheet.repostToStory`). The tap closes the sheet, the
/// post is drawn as a story card (`PostStoryCard`, `PostStoryVideo`), and the normal "Share Story"
/// audience sheet opens on it: the same audiences, queue, outbox, upload and "posting" ring as any
/// story, because it IS one (`ShareStorySheet` → `StoriesService.postStoryBackground` /
/// `postVideoStoryBackground`). Nothing is posted until Post Story is pressed there.
///
/// ⚠️ A VIDEO POST NEEDS ITS CLIP ON THIS PHONE. A clip already watched is in `VideoCache` (channel
/// files are plain); one that is not is downloaded first through the one shared download job
/// (`MediaDownloads`), with its progress said in the chat's toast.
///
/// ⚠️ ONE JOB AT A TIME, AND IT CAN BE STOPPED. The download, the drawing and the video encode run in
/// `job`; leaving the chat or sending the app to the background cancels it (`cancel`), each phase
/// checks for that, and the encode itself stops its reader. A video draft's mp4 (`PostStoryTemp`) is
/// deleted when the audience sheet closes without a post, when a job fails or is cancelled, once the
/// upload is over after a post (the upload reads this file), and in a sweep at launch.
@MainActor enum PostToStory {
    private static var job: Task<Void, Never>?
    private static var jobToken: UUID?
    private static var busy: Bool { job != nil }
    /// The chat's toast for the running job, for progress reported off the main actor.
    private static var progressToast: ((String) -> Void)?
    private static var backgroundObserver: NSObjectProtocol?
    /// The draft on the audience sheet: whether the sheet appeared and whether it was posted.
    private static var shown: (draft: PostStoryDraft, appeared: Bool, posted: Bool)?

    private enum Kind {
        case text
        case photo(url: String, enc: EncMeta?)
        case video
    }

    /// Only a PUBLIC channel's delivered photo, video, album (its first photo) or text post (owner
    /// decision 2026-11-15: a private channel's followers-only post never goes onto a story), never a
    /// poll, sticker, GIF, voice note, file, deleted or view-once one, and not in a chat with No
    /// Forwarding or No Saving on. (The app has no round video messages, so there is nothing to
    /// exclude for them.)
    static func eligible(_ m: Message, in conv: Conversation?) -> Bool {
        guard Flags.postToStory, AppLimits.shared.storiesEnabled, let conv, conv.isChannel, conv.isPublic,
              !conv.noForwarding, !conv.noSaving, !DemoMode.isDemoConversation(conv.id),
              m.sendState == nil, !m.deleted, !m.isSystem, !m.viewOnce, m.pinNotice == nil,
              !m.isSticker, !m.isGif, !m.isAudio, !m.isFile, !m.isFeatureMarker, m.poll == nil,
              m.contactCard == nil, m.locationCard == nil, m.liveCard == nil,
              m.callOutcome == nil, m.storyMention == nil,
              StoryPostLink.url(cid: conv.id, mid: m.id) != nil else { return false }
        return kind(m) != nil
    }

    private static func kind(_ m: Message) -> Kind? {
        if m.isVideo { return .video }
        if m.isImage, let u = m.imageUrl, !u.isEmpty { return .photo(url: u, enc: m.enc) }
        if m.isAlbum, let first = m.album.first(where: { !$0.isVideo }), !first.imageUrl.isEmpty {
            return .photo(url: first.imageUrl, enc: first.enc)
        }
        let words = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if m.type == nil || m.type == "text", !words.isEmpty { return .text }
        return nil
    }

    // MARK: The job

    /// Builds the story for `m` and hands it to `ready` (which opens the audience sheet). `toast`
    /// says what is happening and what went wrong, in the chat underneath.
    static func start(_ m: Message, in conv: Conversation, toast: @escaping (String) -> Void,
                      ready: @escaping (PostStoryDraft) -> Void) {
        if busy { toast("Still preparing your last story"); return }
        guard let postKind = kind(m), let link = StoryPostLink.url(cid: conv.id, mid: m.id) else { return }
        guard AppLimits.shared.storiesEnabled else { toast(AppLimits.storiesOffMessage); return }
        if StoriesService.shared.dailyLimitReached {
            toast("You've reached today's story limit")
            return
        }
        watchBackground()
        let token = UUID()
        jobToken = token
        progressToast = toast
        job = Task { @MainActor in
            defer {
                if jobToken == token { job = nil; jobToken = nil; progressToast = nil }
            }
            guard let draft = await build(m, in: conv, kind: postKind, link: link, toast: toast) else { return }
            guard !Task.isCancelled else { discard(draft); return }
            ready(draft)
        }
    }

    /// Stops the running job (the chat closed, the app went to the background). Its own cleanup runs
    /// as it unwinds; the flag is free at once.
    static func cancel() {
        job?.cancel()
        job = nil
        jobToken = nil
        progressToast = nil
    }

    private static func watchBackground() {
        guard backgroundObserver == nil else { return }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PostToStory.cancel() }
        }
    }

    private static func build(_ m: Message, in conv: Conversation, kind postKind: Kind, link: String,
                              toast: @escaping (String) -> Void) async -> PostStoryDraft? {
        let me = AuthService.shared.uid ?? ""
        var content = PostStoryContent(channelName: conv.displayName(me), channelPhoto: nil, badge: nil,
                                       text: m.text, picture: nil, videoAspect: nil)
        if conv.showsGroupBadge {
            content.badge = VerifiedMark.badge(size: 48 * VerifiedMark.scale,
                                               blue: VerifiedMark.color(for: conv.groupVerifiedType),
                                               weight: VerifiedMark.weight)
        }
        if let u = conv.avatarUrl, !u.isEmpty { content.channelPhoto = await DiskImageCache.shared.image(for: u) }

        var clip: URL?
        switch postKind {
        case .text:
            toast("Preparing your story…")
        case .photo(let url, let enc):
            toast("Preparing your story…")
            var picture = await photo(url: url, enc: enc, cid: conv.id)
            if Task.isCancelled { return nil }
            if picture == nil, let t = m.thumb, let d = Data(base64Encoded: t) { picture = UIImage(data: d) }
            guard let pic = picture else { toast("Couldn't load this photo. Try again."); return nil }
            content.picture = pic
        case .video:
            let fetched = await clipFile(m, cid: conv.id, toast: toast)
            if Task.isCancelled { return nil }
            guard let local = fetched else { toast("Couldn't download this video. Try again."); return nil }
            toast("Preparing your story…")
            clip = local
            let first = await PostStoryVideo.firstFrame(local)
            content.picture = first.image
            content.videoAspect = first.aspect ?? (16.0 / 9.0)
        }
        if Task.isCancelled { return nil }

        let layout = PostStoryCard.layout(content)
        let tap = PostStoryCard.tapTarget(layout, url: link)
        let isVideo = clip != nil
        let frozen = content
        let still: UIImage = await Task.detached(priority: .userInitiated) {
            PostStoryCard.render(frozen, layout, drawMedia: !isVideo)
        }.value
        if Task.isCancelled { return nil }

        guard let clip else {
            let data: Data = await Task.detached(priority: .userInitiated) {
                StoryPhoto.encode(still, quality: 0.92)
            }.value
            if Task.isCancelled { return nil }
            guard !data.isEmpty else { toast("Couldn't make the story. Try again."); return nil }
            return PostStoryDraft(image: data, video: nil, stickers: [tap])
        }

        guard let media = layout.media else { toast("Couldn't make the video story. Try again."); return nil }
        toast("Preparing 0%")
        let steps = PostStoryProgressSteps()
        let out = await PostStoryVideo.render(source: clip, still: still, media: media,
                                              corner: PostStoryCard.mediaCorner,
                                              maxSeconds: Double(Limits.storyVideoSeconds),
                                              progress: { f in
            let step = Int(f * 10) * 10
            guard steps.advance(to: step) else { return }
            Task { @MainActor in PostToStory.progressToast?("Preparing \(step)%") }
        })
        if Task.isCancelled { PostStoryTemp.remove(out); return nil }
        guard let out else { toast("Couldn't make the video story. Try again."); return nil }
        var cover = await PostStoryVideo.poster(out)
        if cover == nil { cover = still.jpegData(compressionQuality: 0.85) }
        if Task.isCancelled { PostStoryTemp.remove(out); return nil }
        guard let coverData = cover else {
            PostStoryTemp.remove(out)
            toast("Couldn't make the video story. Try again.")
            return nil
        }
        // Kept on screen until the audience sheet opens over it.
        toast("Preparing 100%")
        return PostStoryDraft(image: coverData, video: StoryVideoPayload(url: out, thumbnail: coverData),
                              stickers: [tap])
    }

    // MARK: The draft on the audience sheet

    /// The chat is about to show this draft's audience sheet.
    static func presented(_ d: PostStoryDraft) { shown = (d, false, false) }
    /// The audience sheet for this draft is on screen. Kept after the sheet closes (a quick post
    /// must not read as "never appeared"), so a small set of ids.
    static func appeared(_ id: UUID) {
        appearedIds.insert(id)
        if shown?.draft.id == id { shown?.appeared = true }
    }
    static func didAppear(_ id: UUID) -> Bool { appearedIds.contains(id) }
    private static var appearedIds: Set<UUID> = []
    /// Post Story was pressed: the upload now owns the file until it ends.
    static func markPosted() { shown?.posted = true }

    /// The sheet could not be shown: forget the draft and its file.
    static func failedToPresent(_ d: PostStoryDraft) {
        guard !appearedIds.contains(d.id) else { return }
        if shown?.draft.id == d.id { shown = nil }
        discard(d)
    }

    /// The audience sheet went down, posted or not.
    static func sheetClosed() {
        guard let s = shown else { return }
        shown = nil
        if s.posted { removeAfterUpload(s.draft) } else { discard(s.draft) }
    }

    /// A draft that will not be posted: its mp4 goes now.
    static func discard(_ d: PostStoryDraft) { PostStoryTemp.remove(d.video?.url) }

    /// ⚠️ NOT AT ONCE AFTER A POST. `VideoStoryOutbox.remember` copies the clip for a resume, but the
    /// running upload (`postVideoStory`) reads THIS file, so it is deleted only once no story is
    /// uploading any more (checked every few seconds, two hours at most; the launch sweep is the net).
    private static func removeAfterUpload(_ d: PostStoryDraft) {
        guard let url = d.video?.url else { return }
        Task { @MainActor in
            for _ in 0..<2400 {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if StoriesService.shared.inFlight.isEmpty { break }
            }
            PostStoryTemp.remove(url)
        }
    }

    // MARK: Media

    /// A photo post's picture: the cache, else the one shared download job.
    private static func photo(url: String, enc: EncMeta?, cid: String) async -> UIImage? {
        if let img = await DiskImageCache.shared.image(for: url) { return img }
        let ok = await download(url, finish: MediaFetch.photoFinisher(url: url, enc: enc, cid: cid))
        guard ok else { return nil }
        return await DiskImageCache.shared.image(for: url)
    }

    /// A video post's clip as a local file: `VideoCache`, my own clip still on disk, else downloaded
    /// now with its progress in the toast (the same order as the video viewer's own load).
    private static func clipFile(_ m: Message, cid: String, toast: @escaping (String) -> Void) async -> URL? {
        if let local = VideoCache.url(for: m.id) { return local }
        if let path = m.localMediaURL, FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        guard !DeadMedia.contains(m.id), let s = m.videoUrl, !s.isEmpty else { return nil }
        toast("Downloading video…")
        var shownStep = -1
        let watch = MediaDownloads.shared.observe(s) { state in
            guard let f = state.fraction else { return }
            let step = Int(f * 10) * 10
            if step != shownStep, step > 0 {
                shownStep = step
                toast("Downloading video \(step)%")
            }
        }
        defer { MediaDownloads.shared.stopObserving(s, watch) }
        _ = await download(s, finish: MediaFetch.videoFinisher(url: s, enc: m.enc, cid: cid,
                                                               messageId: m.id, authorId: m.authorId))
        return VideoCache.url(for: m.id)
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

/// Lets the encode's progress through at each new tenth only (it reports every frame, off the main
/// thread).
final class PostStoryProgressSteps: @unchecked Sendable {
    private let lock = NSLock()
    private var last = -1
    func advance(to step: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard step > last else { return false }
        last = step
        return true
    }
}
