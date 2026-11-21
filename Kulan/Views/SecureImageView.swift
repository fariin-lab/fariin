import SwiftUI
import UIKit

// Downloads the encrypted bytes and decrypts them locally (the server only ever
// stored ciphertext), then caches the decrypted image to memory + disk via
// DiskImageCache — so reopening the chat or relaunching the app loads it INSTANTLY
// from local storage (and it stays viewable offline). Shows a shimmer while loading.
struct SecureImageView: View {
    let imageUrl: String
    let enc: EncMeta?
    let cid: String
    var fill: Bool = true
    var placeholderHash: String? = nil   // BlurHash → a real blurred preview instead of the gray shimmer
    /// THE INLINE THUMBNAIL, already decoded. Beats the hash whenever there is one: it is an actual
    /// small photo rather than a sketch of one, and it came inside the message, so it is ready
    /// before this view has asked the network for anything. Callers pass `message.previewImage`,
    /// which already resolves thumbnail-then-hash — the hash below stays for the places that have
    /// only that (a message sent before the thumbnail existed).
    var placeholderImage: UIImage? = nil
    // Chat photo bubbles pass true: the photos auto-download POLICY can hold the download
    // until tapped (blur + arrow shown). Everything already cached is untouched.
    var gated: Bool = false
    /// Opt in to the synchronous first-frame disk read. ONLY for small images (a link preview
    /// thumbnail, a document tile). A chat photo must not use it: decoding one on the main thread
    /// is exactly the scroll hitch the async path exists to avoid.
    var smallSync: Bool = false
    /// False where a grid of small tiles would wear a spinner on every one (All Media): the preview
    /// alone says the photo is on its way, as in the reference app's media grid.
    var showsProgress: Bool = true

    @State private var image: UIImage?
    @State private var failed = false
    @State private var waitingTap = false
    @State private var userRequested = false
    /// The url `load()` last ran for, so per-photo state resets only when the photo changes.
    @State private var loadedFor: String?
    /// ⛔ THE DOWNLOAD'S OWN STATE, NOT A TIMER — his instruction 2026-08-27, and the reference's
    /// model exactly. Their `CVAttachmentProgressView` has four:
    ///
    ///     case none              — nothing is drawn
    ///     case tapToDownload     — the affordance
    ///     case unknownProgress   — a spinner, until the size is known
    ///     case progress(Float)   — a real ring, driven by bytes
    ///
    /// and they pick between them from the attachment's state: `.none/.failed → tapToDownload`,
    /// `.enqueuedOrDownloading → progress` when the byte count is known and `unknownProgress` when it
    /// is not. Ours is the same four, expressed as the two flags this view already had plus these:
    /// `downloading` says the bytes are moving RIGHT NOW, and `progress` is nil until the response
    /// says how many there are. Both are cleared on every path out of `load()`, so the indicator
    /// cannot outlive the download that owns it.
    @State private var downloading = false
    @State private var progress: Double?

    var body: some View {
        // Synchronous memory-cache read so an already-cached image renders on the FIRST frame
        // (the async path caused a one-frame skeleton flash even on a pure memory hit).
        // Memory is empty on every launch, so a small image that IS on disk still had nothing to
        // draw on its first frame and appeared a beat late (owner report on link previews).
        let shown = image ?? (smallSync ? DiskImageCache.shared.smallImageSync(imageUrl)
                                        : DiskImageCache.shared.memoryImage(imageUrl))
        return ZStack {
            if let shown {
                // Fades in over whatever held its place when it arrives from disk or the network
                // (`load`). A memory hit is drawn on the first frame and never animates.
                if fill {
                    Image(uiImage: shown).resizable().scaledToFill()
                        .transition(.opacity)
                } else {
                    Image(uiImage: shown).resizable().scaledToFit()
                        .transition(.opacity)
                }
            } else if failed {
                Rectangle().fill(Color.gray.opacity(0.18))
                    .overlay { Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary) }
            } else if let preview = placeholderImage ?? placeholderHash.flatMap({ BlurHash.decode($0) }) {
                // Placeholder chain, best first: the inline thumbnail is a real (tiny) photo carried
                // inside the message, and the blurhash is a ~28-char sketch of one. Either beats a
                // grey skeleton while the bytes download.
                // ⛔ THE INDICATOR BELONGS ON THIS BRANCH TOO, and its absence here is the bug he
                // reported: "I see the placeholder but no loading indicator while it downloads."
                // Every photo of his carries a blurhash or an inline thumbnail, so every photo takes
                // THIS branch — and it only ever overlaid the tap affordance, never the spinner. The
                // shimmer at the bottom of this chain was the only progress this view had, and it is
                // on the branch that runs when there is nothing to draw, which for his messages is
                // never.
                Image(uiImage: preview).resizable().scaledToFill()
                    .overlay { stateOverlay }
            } else if waitingTap {
                Rectangle().fill(Color.gray.opacity(0.18)).overlay { downloadBadge }
            } else if DiskImageCache.shared.isCached(imageUrl) {
                // ALREADY ON DISK — this is a decode, not a download, so it lands within a frame or two.
                // A shimmer here was actively misleading: it says "waiting on the network" for a file the
                // phone has had for a week, and it fired on EVERY relaunch and every app switch because
                // the only synchronous check available was memory-only. Hold a calm blank instead, so the
                // image simply appears. Skeleton.swift's own contract says the shimmer is for a cold load;
                // this restores that meaning.
                Color.clear
            } else {
                SkeletonFill()   // shimmer skeleton while genuinely downloading
            }
        }
        .onTapGesture {
            // Only intercepts while the policy is holding the download; a loaded image's
            // taps pass through to the bubble's own open-viewer gesture as before.
            if waitingTap { userRequested = true; waitingTap = false; Task { await load() } }
            // A photo that failed with no signal wore the warning triangle for good, with nothing
            // to press (audit, 2026-09-24). A tap on it tries again, the reference's
            // `.failed → tapToDownload`.
            else if failed { userRequested = true; Task { await load() } }
        }
        .allowsHitTesting(waitingTap || failed)   // transparent to taps unless held or failed
        .task(id: imageUrl) { await load() }
        // A group photo sealed before I joined, whose key a member has just released (2026-10-23).
        .onReceive(NotificationCenter.default.publisher(for: .groupKeyReleased)) { note in
            guard failed, note.userInfo?["url"] as? String == imageUrl else { return }
            Task { await load() }
        }
    }

    /// The reference's four states, chosen in their order of precedence: an affordance beats a
    /// spinner, and a finished picture draws neither (this whole overlay only exists while `shown`
    /// is nil).
    @ViewBuilder private var stateOverlay: some View {
        if waitingTap {
            downloadBadge
        } else if downloading, showsProgress {
            if let p = progress {
                progressRing(p)          // theirs: `progress(Float)`
            } else {
                unknownProgressSpinner   // theirs: `unknownProgress`
            }
        }
    }

    /// Their `CircularProgressView`: a ring that fills with the bytes, on a pill of dimmed backdrop
    /// so it reads on a light photo as well as a dark one. Starts at the top and turns clockwise.
    private func progressRing(_ p: Double) -> some View {
        ZStack {
            Circle().fill(.black.opacity(0.45)).frame(width: 44, height: 44)
            Circle().stroke(.white.opacity(0.3), lineWidth: 2.5).frame(width: 26, height: 26)
            Circle()
                .trim(from: 0, to: max(0.02, min(1, p)))
                .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: 26, height: 26)
                .animation(.linear(duration: 0.15), value: p)
        }
    }

    /// Before the response has said how big the file is there is no honest fraction to draw, so this
    /// is a plain spinner rather than a ring guessing at one — the same split theirs makes.
    private var unknownProgressSpinner: some View {
        ZStack {
            Circle().fill(.black.opacity(0.45)).frame(width: 44, height: 44)
            ProgressView().progressViewStyle(.circular).tint(.white)
        }
    }

    private var downloadBadge: some View {
        Image(systemName: "arrow.down.circle.fill")
            .font(.system(size: 34))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, .black.opacity(0.55))
    }

    private func load() async {
        // A NEW url is a new photo (2026-10-04 audit): the old one's "waiting for a tap" and "the
        // user asked for it" must not carry over, or the first tap on the new photo is swallowed
        // and the next held photo skips the download policy. Only on a url change, because a tap
        // on THIS photo sets `userRequested` and then calls load() again.
        if loadedFor != imageUrl {
            loadedFor = imageUrl
            waitingTap = false
            userRequested = false
        }
        // ⛔ ALREADY HERE MEANS NO INDICATOR, EVER. Both cache hits return before `downloading` is
        // ever set, so a photo the phone already holds draws on its first frame with nothing over it
        // — his requirement, and the reference's `.none` state.
        // Sync memory hit → instant (and clears any stale image left on a reused cell).
        if let mem = DiskImageCache.shared.memoryImage(imageUrl) { image = mem; failed = false; return }
        // Cell reuse: the url changed → drop the previous image so we never show the WRONG photo.
        image = nil; failed = false; progress = nil
        // Disk hit → show instantly, no network or decrypt.
        // Both async arrivals below fade in (the reference app fades a grid tile or photo in when
        // its bytes come back); the memory hit above stays instant.
        if let cached = await DiskImageCache.shared.image(for: imageUrl) {
            withAnimation(.easeOut(duration: 0.2)) { image = cached }
            return
        }
        // Photos auto-download policy: hold the network fetch until tapped.
        if gated, !userRequested, !AutoDownloadPrefs.allowedNow(.photos) {
            waitingTap = true
            return
        }
        guard !imageUrl.isEmpty else { return }
        // ⛔ THE INDICATOR IS RAISED HERE AND DROPPED ON EVERY WAY OUT. Past this line a request is
        // genuinely in flight, which is the only thing that should ever put a spinner on screen.
        downloading = true
        defer { downloading = false; progress = nil }
        // ⛔ THE SHARED JOB — 2026-09-26 media pass (see MediaDownloads). This view used to run its
        // own download beside the chat bubble's, so opening a photo that was still loading in the
        // chat fetched it twice. It joins the one job now: same bytes, same progress, and the size
        // ceiling is enforced by the job at the first response, as the probe here used to.
        let url = imageUrl
        // ⚠️ THROUGH THE BINDING, NOT THE VIEW: the observer is an escaping callback, and a captured
        // copy of this struct is not a handle on its live `@State`.
        let progressBinding = $progress
        let watch = MediaDownloads.shared.observe(url) { state in progressBinding.wrappedValue = state.fraction }
        defer { MediaDownloads.shared.stopObserving(url, watch) }
        // A tap is consent: once he has asked for this picture, the policy and its size stop mattering.
        let held = gated && !userRequested
        // Sealed before I joined the group: it can never open, so no download (2026-10-21).
        if MediaFetch.sealedWithoutMe(enc) { MediaDownloads.shared.markUnreadable(url); failed = true; return }
        let ok = await MediaDownloads.shared.download(
            url, priority: held ? .auto : .user,
            autoAllowed: !held || AutoDownloadPrefs.allowedNow(.photos),
            autoLimit: held ? MediaAutoDownloader.photoAutoBytes : nil,
            finish: MediaFetch.photoFinisher(url: url, enc: enc, cid: cid))
        if ok, let stored = await DiskImageCache.shared.image(for: url) {
            withAnimation(.easeOut(duration: 0.2)) { image = stored }
            return
        }
        // A task cancelled because the cell moved on to another photo is not a failure; the shared
        // download carries on and the next appearance picks the picture up from the cache.
        if Task.isCancelled { return }
        switch MediaDownloads.shared.state(for: url) {
        case .waitingTap:
            // Not a failure — the picture is fine, it is just bigger than we download unasked.
            waitingTap = true
        case .failed:
            failed = true
        default:
            break
        }
    }
}

