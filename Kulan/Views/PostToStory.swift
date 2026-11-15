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
@MainActor enum PostToStory {
    private static var busy = false

    private enum Kind {
        case text
        case photo(url: String, enc: EncMeta?)
        case video
    }

    /// Only a channel's delivered photo, video, album (its first photo) or text post, never a poll,
    /// sticker, GIF, voice note, file, deleted or view-once one, and not in a chat with No Forwarding
    /// or No Saving on.
    static func eligible(_ m: Message, in conv: Conversation?) -> Bool {
        guard Flags.postToStory, AppLimits.shared.storiesEnabled, let conv, conv.isChannel,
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

    /// Builds the story for `m` and hands it to `ready` (which opens the audience sheet). `toast`
    /// says what is happening and what went wrong, in the chat underneath.
    static func start(_ m: Message, in conv: Conversation, toast: @escaping (String) -> Void,
                      ready: @escaping (PostStoryDraft) -> Void) {
        guard !busy, let postKind = kind(m), let link = StoryPostLink.url(cid: conv.id, mid: m.id) else { return }
        guard AppLimits.shared.storiesEnabled else { toast(AppLimits.storiesOffMessage); return }
        if StoriesService.shared.dailyLimitReached {
            toast("You've reached today's story limit")
            return
        }
        busy = true
        let tapped = Date()
        Task { @MainActor in
            defer { busy = false }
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
                if picture == nil, let t = m.thumb, let d = Data(base64Encoded: t) { picture = UIImage(data: d) }
                guard let pic = picture else { toast("Couldn't load this photo. Try again."); return }
                content.picture = pic
            case .video:
                guard let local = await clipFile(m, cid: conv.id, toast: toast) else {
                    toast("Couldn't download this video. Try again.")
                    return
                }
                toast("Preparing your story…")
                clip = local
                let first = await PostStoryVideo.firstFrame(local)
                content.picture = first.image
                content.videoAspect = first.aspect ?? (16.0 / 9.0)
            }

            let layout = PostStoryCard.layout(content)
            let tap = PostStoryCard.tapTarget(layout, url: link)
            let isVideo = clip != nil
            let frozen = content
            let still: UIImage = await Task.detached(priority: .userInitiated) {
                PostStoryCard.render(frozen, layout, drawMedia: !isVideo)
            }.value

            let draft: PostStoryDraft
            if let clip {
                guard let media = layout.media,
                      let out = await PostStoryVideo.render(source: clip, still: still, media: media,
                                                            corner: PostStoryCard.mediaCorner,
                                                            maxSeconds: Double(Limits.storyVideoSeconds)) else {
                    toast("Couldn't make the video story. Try again.")
                    return
                }
                var cover = await PostStoryVideo.poster(out)
                if cover == nil { cover = still.jpegData(compressionQuality: 0.85) }
                guard let coverData = cover else { toast("Couldn't make the video story. Try again."); return }
                draft = PostStoryDraft(image: coverData, video: StoryVideoPayload(url: out, thumbnail: coverData),
                                       stickers: [tap])
            } else {
                let data: Data = await Task.detached(priority: .userInitiated) {
                    StoryPhoto.encode(still, quality: 0.92)
                }.value
                guard !data.isEmpty else { toast("Couldn't make the story. Try again."); return }
                draft = PostStoryDraft(image: data, video: nil, stickers: [tap])
            }
            // The Share with sheet is still going down if this was quick; a sheet presented while
            // another is leaving is dropped by SwiftUI.
            let wait = 0.65 - Date().timeIntervalSince(tapped)
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            ready(draft)
        }
    }

    /// A photo post's picture: the cache, else the one shared download job.
    private static func photo(url: String, enc: EncMeta?, cid: String) async -> UIImage? {
        if let img = await DiskImageCache.shared.image(for: url) { return img }
        let ok = await MediaDownloads.shared.download(url, priority: .user,
                                                      finish: MediaFetch.photoFinisher(url: url, enc: enc, cid: cid))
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
        var shown = -1
        let watch = MediaDownloads.shared.observe(s) { state in
            guard let f = state.fraction else { return }
            let step = Int(f * 10) * 10
            if step != shown, step > 0 {
                shown = step
                toast("Downloading video \(step)%")
            }
        }
        let ok = await MediaDownloads.shared.download(
            s, priority: .user,
            finish: MediaFetch.videoFinisher(url: s, enc: m.enc, cid: cid, messageId: m.id, authorId: m.authorId))
        MediaDownloads.shared.stopObserving(s, watch)
        guard ok else { return VideoCache.url(for: m.id) }
        return VideoCache.url(for: m.id)
    }
}
