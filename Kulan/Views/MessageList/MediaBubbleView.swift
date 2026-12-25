import UIKit
import Combine

// ===== The photo / video / gif bubble, drawn =====
//
// The picture wears the bubble's own corners and sits flush against them; the caption, when there
// is one, is flush below it under the SAME background and the same clip. One bubble, never two.
//
// Every rect comes from `MediaPlan`. Nothing here measures anything.

/// An animated GIF, on the app's one gif pipeline (`GifStore`): the same byte-bounded memory cache,
/// the same `GifBytesCache` bytes on disk, the same decode. A second pipeline would re-download
/// every gif the SwiftUI path had already stored.
final class RowGifView: GifPlayerImageView {
    /// The url whose bytes are actually ON SCREEN — as opposed to one that was merely asked for.
    /// A request that fails must not look like a finished picture. See `configure`.
    private var displayedURL: String?
    /// The url currently being fetched. The third state: a reconfigure while this is set must not
    /// start a second download or clear the picture. See `configure`.
    private var inFlight: String?
    /// Bumped whenever this view moves on (a new url, a reset), so a job that lands for an answer
    /// the view no longer wants paints nothing. The job itself still finishes and caches.
    private var token = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentMode = .scaleAspectFill
        clipsToBounds = true
        backgroundColor = .secondarySystemFill
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(url: String?) {
        guard let url, !url.isEmpty else { token += 1; displayedURL = nil; inFlight = nil; show(nil); return }
        // ⛔ THREE STATES, NOT TWO: shown, in flight, and neither. Collapsing them is what broke this.
        //
        // The original guard was `url != loadedURL`, with `loadedURL` set BEFORE the fetch — which
        // stopped a re-configure re-downloading, and also made a FAILED fetch permanent, because the
        // sentinel said "handled" when nothing had arrived. Adding `|| image == nil` to catch the
        // failure was worse: this row reconfigures constantly (a tick, a reaction, a scroll), and
        // every one of those passes matched `image == nil` while the first download was still in
        // flight, so each reconfigure nulled the picture and started ANOTHER download. A gif could
        // sit grey indefinitely, re-fetching, which is what he is looking at.
        //
        // `inFlight` is the missing third state. A reconfigure during a download does nothing at
        // all; a reconfigure after a FAILED one tries again; a reconfigure after a successful one
        // returns at the first line.
        guard url != displayedURL else { return }
        guard inFlight != url else { return }

        // Bumped only when this view really moves on to a new answer (a hit or a new load), never
        // by a reconfigure that returned above, so a running load's completion still lands.
        token += 1
        let mine = token
        inFlight = nil
        if let hit = GifStore.cached(url) { show(hit); displayedURL = url; return }
        // ⛔ NO DISK READ OR DECODE ON MAIN - owner audit 2026-10-06 chat #42. Both run in the shared
        // job (`GifStore.load`), behind the grey fill.
        //
        // ⛔ ONE JOB PER URL, AND IT FINISHES WHETHER ANYONE IS STILL LOOKING - chat #43: a gif
        // scrolled past mid-download is still stored, and a view coming back joins the running job.
        // The small still stands in while the whole GIF downloads (2026-11-24). It never marks the
        // url as shown, so a failed whole GIF still retries on the next configure.
        if let still = GifStore.cachedStill(url) { show(still) } else { show(nil) }
        inFlight = url
        if GifStore.cachedStill(url) == nil, GifStore.stillURL(url) != nil {
            Task { @MainActor [weak self] in
                let still = await GifStore.loadStill(url)
                guard let self, self.token == mine, self.displayedURL != url, let still else { return }
                self.show(still, animated: true)
            }
        }
        Task { @MainActor [weak self] in
            let movie = await GifStore.load(url)
            guard let self, self.token == mine else { return }
            self.inFlight = nil
            // ⚠️ A FAILURE LEAVES NOTHING BEHIND, so the next configure retries: nil means the
            // bytes were not an image at all (an error page, an empty body).
            guard let movie else { return }
            self.displayedURL = url
            self.show(movie, animated: true)
        }
    }

    func reset() { token += 1; displayedURL = nil; inFlight = nil; show(nil) }
}

final class MediaBubbleView: UIView {
    private let picture = RowImageView(frame: .zero)
    private var gif: RowGifView?
    private var sticker: RowStickerView?   // 2026-10-17 chat stickers
    /// The sticker on show, if this bubble is one and it is visible (the long-press lift, 2026-10-21).
    var stickerView: RowStickerView? { (sticker?.isHidden ?? true) ? nil : sticker }
    private let playBadge = UIImageView()
    private let durationPill = UIView()
    private let durationLabel = UILabel()
    /// This bubble has a duration to show (owner 2026-11-28, see `download`).
    private var hasDuration = false
    private let metaCapsule = UIView()
    private let captionLabel = UILabel()
    private var ring: UploadRingView?
    /// A quote sent with its text hidden: the channel on the media (2026-11-21). Made on first use.
    private var quoteChip: QuoteChipView?
    /// A Scratch Card photo's cover (owner 2026-11-29), right above the picture. Made on first use.
    private var scratchCover: ScratchBubbleCover?
    private var flightKey = ""
    private var visibilityToken: AnyCancellable?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false     // the cell hit-tests the plan and routes every tap
        addSubview(picture)
        playBadge.contentMode = .scaleAspectFit
        playBadge.tintColor = UIColor.white.withAlphaComponent(0.95)
        playBadge.layer.shadowColor = UIColor.black.cgColor
        playBadge.layer.shadowOpacity = 0.4
        playBadge.layer.shadowRadius = 3
        playBadge.layer.shadowOffset = .zero
        addSubview(playBadge)
        durationPill.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        durationPill.isUserInteractionEnabled = false
        addSubview(durationPill)
        durationLabel.textColor = .white
        durationLabel.textAlignment = .center
        addSubview(durationLabel)
        metaCapsule.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        metaCapsule.isUserInteractionEnabled = false
        addSubview(metaCapsule)
        captionLabel.numberOfLines = 0
        captionLabel.lineBreakMode = .byWordWrapping
        captionLabel.lineBreakStrategy = []   // measured without one — see MessageRowView's bodyLabel
        addSubview(captionLabel)
        // THE SOURCE STEPS ASIDE FOR THE FLIGHT. A swipe-down dismiss carries a copy of the picture
        // back to this rect, so for the length of the drag the same picture would otherwise be on
        // screen twice — the copy under the finger and the original still sitting in the row. The
        // stories row has honoured this signal since it was written; the chat rows were migrated to
        // UIKit without it, which is why the duplicate showed up here and nowhere else.
        //
        // Alpha, never `isHidden`: a hidden view stops reporting its frame, and its frame is the
        // very rect the copy is flying towards.
        // ⛔ THE ONE FIELD, DE-DUPLICATED — 2026-09-11 performance pass. This was
        // `objectWillChange`, which wakes for `hidesLabel` too (nothing here reads it) and fires on
        // the WILL-set, so the value is not settled yet — which is the only reason the main-queue
        // hop was needed. Taking `hiddenId` directly gives the settled value, drops the hop, and
        // `removeDuplicates` means a write that does not move the id costs nothing at all.
        //
        // ⚠️ THE SWIPE IS WHY. Every change of person in the story viewer writes this singleton
        // once, so every live bubble woke and rewrote its alphas mid-transition. The SwiftUI half
        // of the same problem is written up on `MediaSourceVisibility.hiddenIdPublisher`.
        //
        // ⛔ THE VALUE IN THE PIPE, NOT THE PROPERTY — owner, 2026-09-24, fourth report of "the
        // closed image never returns to its bubble" (blank purple bubble after a swipe-down close).
        //
        // The 09-11 pass above assumed `$hiddenId` publishes AFTER the property is set. It does
        // not: a `@Published` projected publisher emits inside the property's `willSet`, so a sink
        // that re-reads `MediaSourceVisibility.shared.hiddenId` sees the PREVIOUS value, every
        // time. The stories row kept its `receive(on: .main)` hop and so never hit this; the two
        // chat bubble views dropped the hop and started reading one step behind. Traced:
        //   1. drag begins → `MediaDismiss.hideSource` → `hide("chat|<id>")` → publisher emits the
        //      key → this sink → `applyVisibility` read `hiddenId`, still nil → bubble stays
        //      VISIBLE for the whole flight (the copy lands on an already-visible tile, harmless).
        //   2. landing completion → `restoreSource` → `reveal()` → publisher emits nil → this sink
        //      → `applyVisibility` read `hiddenId`, still "chat|<id>" → alpha 0 → the picture goes
        //      BLANK at the exact moment the copy is about to be removed. That is "the image
        //      disappears during the closing animation".
        //   3. the property then becomes nil and nothing fires again, so the bubble stays blank
        //      until the cell is reconfigured, or until the NEXT flight anywhere in the app hides
        //      some other key (step 1 again, which reads the now-nil value and restores it). That
        //      is why it looked intermittent and why two guessed fixes changed nothing.
        // Both closes (drag and the chevron) share `hideSource`/`restoreSource`, so both blanked.
        // The published value is the settled answer; `configure` still reads the property, which
        // is correct there because nothing is mid-assignment.
        visibilityToken = MediaSourceVisibility.shared.hiddenIdPublisher
            .removeDuplicates()
            .sink { [weak self] id in self?.applyVisibility(hiddenId: id) }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Everything the flying copy replaces — the picture and the badges drawn over it. The caption
    /// is not on the copy, so it stays put; it belongs to the bubble, not to the photograph.
    /// The row empties the bubble behind the picture while it is lifted (owner 2026-10-29).
    var onLifted: ((Bool) -> Void)?

    private func applyVisibility(hiddenId: String?) {
        let hidden = !flightKey.isEmpty && hiddenId == flightKey
        let a: CGFloat = hidden ? 0 : 1
        // ⛔ NO FILL ON THIS VIEW, LIFTED OR NOT (owner 2026-10-29: a grey/white square behind an
        // animated sticker). 7635a146 set `.secondarySystemFill` whenever a photo came back, which
        // painted every media bubble, stickers too, on the first visibility change. A photo's
        // loading grey is its own picture view's; this view never had one.
        backgroundColor = nil
        onLifted?(hidden)
        picture.alpha = a
        gif?.alpha = a
        sticker?.alpha = a
        playBadge.alpha = a
        durationPill.alpha = a
        durationLabel.alpha = a
        metaCapsule.alpha = a
        ring?.alpha = a
        download.alpha = a
        quoteChip?.alpha = a
        scratchCover?.alpha = a
    }

    /// The channel chip's frame in this view, when one is shown (a hidden-text quote's media).
    var quoteChipFrame: CGRect? { quoteChip.flatMap { $0.isHidden ? nil : $0.frame } }

    func configure(_ m: BubbleBody.MediaBody, plan: MediaPlan, cid: String, glass: Bool = false) {
        // A reused row lets go of the key its cover (or its revealed picture) was registered under
        // (see the cover below).
        let sameMessage = flightKey == m.flightKey
        if let v = scratchCover, !sameMessage {
            MediaOpenRects.releaseView(flightKey, ifItIs: v)
            MediaOpenRects.releaseView(flightKey, ifItIs: picture)
        }
        flightKey = m.flightKey
        // The picture. A gif is its own view because it animates; everything else is one image.
        if m.kind != .sticker { sticker?.reset(); sticker?.isHidden = true }
        switch m.kind {
        case .sticker:
            // 2026-10-17 chat stickers: no picture view, no gif view, its own layer-backed view.
            picture.isHidden = true
            picture.reset()
            gif?.isHidden = true
            gif?.reset()
            let v = sticker ?? {
                let v = RowStickerView(frame: .zero)
                insertSubview(v, at: 0)
                sticker = v
                return v
            }()
            v.isHidden = false
            v.frame = plan.media
            if let s = m.sticker {
                // A video sticker (2026-12-01) also plays over its poster (`video`).
                v.configure(s, url: m.url, enc: m.enc, cid: cid, mid: m.messageId, localData: m.localData,
                            video: m.stickerMessage)
            } else {
                v.reset()
            }
        case .gif:
            picture.isHidden = true
            picture.reset()
            let v = gif ?? {
                let v = RowGifView(frame: .zero)
                insertSubview(v, at: 0)
                gif = v
                return v
            }()
            v.isHidden = false
            v.frame = plan.media
            v.configure(url: m.url)
        case .photo, .video:
            gif?.isHidden = true
            gif?.reset()
            picture.isHidden = false
            picture.frame = plan.media
            if let data = m.localData, picture.showLocalBytes(data) {
                // The optimistic local copy, shown before the upload lands. It is the real bytes, so
                // it must beat anything the url would fetch. Decoded once (chat #82).
            } else {
                // A video shows its POSTER, not its file.
                let url = m.kind == .video ? m.posterUrl : m.url
                let enc = m.kind == .video ? m.posterEnc : m.enc
                // A single photo usually has a blurhash to sit behind, but not always — a message
                // from an older build, or one whose hash did not survive, showed nothing at all.
                picture.showsLoadingIndicator = true
                // The photo itself obeys the auto-download policy; a video's poster always loads.
                picture.gated = m.kind == .photo && m.gated
                picture.configure(url: url, enc: enc, cid: cid,
                                  placeholder: InlineThumbCache.image(id: m.thumbCacheId,
                                                                      base64: m.inlineThumbBase64)
                                      ?? m.blurhash.flatMap { BlurHash.decode($0) })
            }
        }
        // ⛔ A SCRATCH CARD'S COVER IS SET IN THE SAME PASS AS ITS PICTURE (owner 2026-11-29), so a
        // reused row can never draw the photo open for a frame before the cover comes back.
        if m.kind == .photo, let id = m.scratchCover, let cover = ScratchCard.cover(id) {
            let v = scratchCover ?? {
                let v = ScratchBubbleCover(frame: .zero)
                insertSubview(v, aboveSubview: picture)
                scratchCover = v
                return v
            }()
            v.isHidden = false
            v.frame = plan.media
            // The cover is the bubble's live view for the scratch session's flight (owner
            // 2026-11-30): the session asks it where the bubble is at the moment it flies, so a list
            // that moved after the tap (the keyboard going down) is still met where it is now.
            MediaOpenRects.captureView(m.flightKey, v)
            // The pill only on a card I still have to scratch, and not while my own send's ring
            // sits in the middle (2026-11-29 check).
            // ⛔ ONE SEED FOR THE COVER ART: the clientId the card was sent with, else the message id
            // (2026-11-30 audit). The id changes from the clientId to the server's id when my own send
            // lands, which reshuffled every sticker and dropped the still for a frame; the clientId is
            // on the wire, so the receiver draws the same card, and the send editor seeds its preview
            // with it too. Stills are keyed the same way (`Message.rowId`).
            let art = m.clientId ?? m.messageId
            v.configure(cover: cover, seed: art, showsPill: m.scratchLocked && plan.uploadRing == nil)
            // The photo viewer's close looks a covered bubble up by the MESSAGE id.
            ScratchBubbleCover.coveredIds.insert(m.messageId)
            if cover.isGift {
                // The Gift's paper is opaque: no still is made under it (2026-11-30 audit). Asked
                // with nothing, so a reused row still drops the last message's still.
                v.setStill(key: art, sharp: { nil }, rough: { nil })
            } else {
                // The cover's blurred still (never a live blur, never the photo under a thin
                // material): from the photo itself when the phone has it, else from the tiny
                // picture the message carries. Made off the main thread once per message.
                let url = m.url, local = m.localData
                v.setStill(key: art, sharp: {
                    if let local { return .data(local) }
                    if let url, !url.isEmpty, let img = DiskImageCache.shared.memoryImage(url) { return .image(img) }
                    return nil
                }, rough: {
                    InlineThumbCache.image(id: m.thumbCacheId, base64: m.inlineThumbBase64)
                        ?? m.blurhash.flatMap { BlurHash.decode($0) }
                })
            }
        } else if let v = scratchCover {
            MediaOpenRects.releaseView(m.flightKey, ifItIs: v)
            // ⛔ REVEALED IN PLACE, THE PICTURE ANSWERS FOR THE BUBBLE (owner 2026-11-30, build 1283:
            // the card flying home landed off the bubble and then snapped). The session repaints the
            // bubble as the photo while the card is still up, which took the cover and with it the
            // live view the close asks; the close then flew to the rect written at some layout pass.
            // The picture of the same message now carries the key, so the close converts the
            // bubble where it is at that moment.
            if sameMessage, !v.isHidden { MediaOpenRects.captureView(m.flightKey, picture) }
            if !v.isHidden {
                v.isHidden = true
                v.reset()
            }
        }

        if let badge = plan.playBadge {
            playBadge.isHidden = false
            playBadge.frame = badge
            MediaPlayGlyph.set(playBadge, glass: glass)
            // The glyph is a filled circle: its shadow is given that circle, not worked out from
            // the image's alpha offscreen on every scroll frame (perf audit 2026-11-11 L9).
            playBadge.layer.shadowPath = UIBezierPath(ovalIn: playBadge.bounds.insetBy(dx: badge.width * 0.04, dy: badge.height * 0.04)).cgPath
        } else {
            playBadge.isHidden = true
        }

        hasDuration = plan.duration != nil && m.durationText != nil
        if let d = plan.duration, let text = m.durationText {
            durationPill.isHidden = false
            durationLabel.isHidden = false
            durationPill.frame = d
            MediaPlayGlyph.stylePill(durationPill, glass: glass)
            durationPill.layer.cornerRadius = d.height / 2
            durationLabel.frame = d
            durationLabel.attributedText = NSAttributedString(string: text, attributes: [
                .font: UIFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: UIColor.white])
        } else {
            durationPill.isHidden = true
            durationLabel.isHidden = true
        }

        if let capsule = plan.metaCapsule {
            metaCapsule.isHidden = false
            metaCapsule.frame = capsule
            metaCapsule.layer.cornerRadius = capsule.height / 2
        } else {
            metaCapsule.isHidden = true
        }

        if let rect = plan.captionText, let attr = plan.captionAttr {
            captionLabel.isHidden = false
            captionLabel.frame = rect
            captionLabel.attributedText = attr
        } else {
            captionLabel.isHidden = true
        }

        if let r = plan.uploadRing {
            let v = ring ?? {
                let v = UploadRingView(frame: .zero)
                addSubview(v)
                ring = v
                return v
            }()
            v.isHidden = false
            v.frame = r
            v.clientId = m.clientId
            v.setGlass(glass)
            v.sendFailed = m.sendFailed
            v.showsCancel = m.cancellable
            v.start()
        } else {
            ring?.stop()
            ring?.isHidden = true
        }

        // After the play badge, which it hides while the clip is not on the phone yet.
        if download.onBadgeShown == nil {
            // A Scratch Card's pill and the download badge both sit in the middle: the pill steps
            // aside while the badge is up (2026-11-29 check).
            download.onBadgeShown = { [weak self] shown in self?.scratchCover?.setPillBlocked(shown) }
        }
        configureDownload(m, plan: plan, cid: cid, glass: glass)
        scratchCover?.setPillBlocked(download.isBadgeVisible)

        if let chip = m.quoteChip {
            let v = quoteChip ?? {
                let v = QuoteChipView()
                addSubview(v)
                quoteChip = v
                return v
            }()
            v.isHidden = false
            v.configure(chip, cid: cid)
            // Bottom left on the picture, clear of the time's capsule when it floats there.
            v.place(in: plan.media, rightLimit: plan.metaCapsule.map { $0.minX - 6 } ?? plan.media.maxX - 8)
            bringSubviewToFront(v)
        } else {
            quoteChip?.isHidden = true
        }

        // Last, because the branches above create the gif view and the ring lazily and a row can be
        // reconfigured in the middle of a drag — a scroll or a reload would otherwise hand the
        // picture back at full alpha while its copy is still in the air.
        applyVisibility(hiddenId: MediaSourceVisibility.shared.hiddenId)
    }

    func prepareForReuse() {
        picture.reset()
        scratchCover?.reset()
        gif?.reset()
        sticker?.reset()
        ring?.stop()
        unwatchDownload()
        download.endPreload()
    }

    /// 2026-10-17 chat stickers: an animated sticker plays only while its row is on screen.
    /// 2026-11-11: a plain video on screen also fetches its opening (see `MediaDownloadOverlay.setOnScreen`).
    func setOnScreen(_ on: Bool) {
        sticker?.setOnScreen(on)
        gif?.onScreen = on
        download.setOnScreen(on)
        scratchCover?.setOnScreen(on)   // the Plain cover's dust runs only on screen (2026-11-30)
    }

    /// The sticker's decrypted bytes, when this bubble is a sticker that has loaded.
    var stickerBytes: Data? { sticker?.isHidden == false ? sticker?.loadedBytes : nil }

    // MARK: - Receiving: the download's own states (2026-09-26 media pass)
    //
    // Both references draw the incoming media's network state on the media itself, from one enum -
    // see `MediaDownloadOverlay`, shared with every album tile.

    // ⛔ ONE PILL IN THE CORNER (owner 2026-11-28, screenshot: "37 MB" drawn over "2:36"). The
    // download badge's size pill and this view's duration pill both sat in the top-leading corner,
    // one on the other. While the size pill is up it carries the duration too ("2:36 · 37 MB",
    // "12 / 37 MB" while fetching, as the reference app does) and our own pill steps aside.
    private lazy var download = MediaDownloadOverlay(host: self, playBadge: playBadge, pillInset: 10,
                                                     onPillShown: { [weak self] shown in
        guard let self else { return }
        let hide = !self.hasDuration || shown
        self.durationPill.isHidden = hide
        self.durationLabel.isHidden = hide
    })

    private func configureDownload(_ m: BubbleBody.MediaBody, plan: MediaPlan, cid: String, glass: Bool) {
        // My own send in flight wears the upload ring; nothing to download there. A quoted post's
        // media (2026-11-21, `quoteChip`) loads as the quote card's picture does, never held.
        let receiving = plan.uploadRing == nil && m.localData == nil && m.quoteChip == nil
        var target: MediaDownloadOverlay.Target?
        if receiving {
            switch m.kind {
            case .photo:
                if let u = m.url, !u.isEmpty {
                    target = .init(url: u, isVideo: false, enc: m.enc, cid: cid,
                                   itemId: m.messageId, authorId: m.authorId, gated: m.gated)
                }
            case .video:
                if let u = m.videoUrl, !u.isEmpty {
                    target = .init(url: u, isVideo: true, enc: m.enc, cid: cid,
                                   itemId: m.messageId, authorId: m.authorId, gated: true,
                                   durationText: hasDuration ? m.durationText : nil)
                }
            case .gif, .sticker:
                break
            }
        }
        // The photo view's own small spinner would sit under the ring; the ring replaces it.
        if target != nil { picture.showsLoadingIndicator = false }
        download.configure(target, frame: plan.media, glass: glass)
    }

    private func unwatchDownload() { download.reset() }

    /// The tap on the media, asked BEFORE it opens anything. See `MediaDownloadOverlay.handleTap`.
    /// `point` is in this view's coordinates (a video's corner pill takes the download's taps).
    func handleDownloadTap(at point: CGPoint? = nil) -> Bool { download.handleTap(at: point) }
    /// VoiceOver's way to the video's corner pill (`MediaDownloadOverlay.videoPillActionName`).
    var videoDownloadActionName: String? { download.videoPillActionName }
    func toggleVideoDownload() -> Bool { download.toggleVideoDownload() }
}

/// ⛔ ONE RECEIVE-SIDE DOWNLOAD, DRAWN AND TAPPED THE SAME WAY EVERYWHERE — 2026-09-26 media pass.
///
/// Both references draw an incoming item's network state on the item itself, from one enum:
/// waiting → Download arrow (and the size), fetching → a ring filled by bytes with an X that cancels,
/// local → nothing on a photo / the play button on a video, failed → try again. A video is downloaded
/// IN PLACE, not by opening the player, because the clip is sealed as one piece and cannot be
/// streamed — the reference's non-streamable path is exactly this. Owned by the single-media bubble
/// and by every album tile, so the two cannot drift.
@MainActor
final class MediaDownloadOverlay {
    struct Target {
        var url: String
        var isVideo: Bool
        var enc: EncMeta?
        var cid: String
        /// VideoCache's and DeadMedia's key: the message id, or "<messageId>-<index>" in an album.
        var itemId: String
        var authorId: String
        /// The photos policy and the automatic ceiling apply (videos always obey the videos policy).
        var gated: Bool
        /// Shown in the badge's size pill (owner 2026-11-28); nil where the duration has its own spot.
        var durationText: String? = nil
    }

    private weak var host: UIView?
    private weak var playBadge: UIView?
    private var badge: MediaDownloadBadge?
    private var target: Target?
    private var watched: (url: String, id: UUID)?
    private var sizeAskedFor: String?
    /// The row is on screen (willDisplay / didEndDisplaying), and the clip whose opening it fetches.
    private var onScreen = false
    private var preloadingId: String?
    /// The badge has drawn a state for the current target, so a change after that is a change the
    /// eye can see and gets animated. False on every configure: the first state is drawn as is.
    private var badgeShown = false
    /// Bumped whenever the badge is shown again, so a fade-out still running cannot hide it after.
    private var hideGen = 0
    private var hiding = false
    private let pillInset: CGFloat
    private let onPillShown: ((Bool) -> Void)?

    init(host: UIView, playBadge: UIView?, pillInset: CGFloat = 8, onPillShown: ((Bool) -> Void)? = nil) {
        self.host = host
        self.playBadge = playBadge
        self.pillInset = pillInset
        self.onPillShown = onPillShown
    }

    var alpha: CGFloat = 1 { didSet { badge?.alpha = alpha } }

    /// Told whether the badge is on screen at all (a Scratch Card's pill steps aside for it).
    var onBadgeShown: ((Bool) -> Void)? { didSet { badge?.onShown = onBadgeShown } }
    var isBadgeVisible: Bool { badge.map { !$0.isHidden } ?? false }

    /// nil, or a file that is already on the phone: nothing is drawn and taps open as before.
    func configure(_ t: Target?, frame: CGRect, glass: Bool = false) {
        reset()
        badgeShown = false
        if hiding, let badge { cancelHide(badge) }
        if let p = preloadingId, p != t?.itemId { Self.cancelStreamPreload(p); preloadingId = nil }
        guard let t, let host, !isLocal(t) else { badge?.isHidden = true; return }
        target = t
        let v = badge ?? {
            let v = MediaDownloadBadge(frame: .zero)
            v.pillInset = pillInset
            v.onPillShown = onPillShown
            v.onShown = onBadgeShown
            host.addSubview(v)
            badge = v
            return v
        }()
        v.setGlass(glass)
        v.alpha = alpha
        v.isHidden = false
        v.frame = frame
        host.bringSubviewToFront(v)
        if t.isVideo {
            if DeadMedia.contains(t.itemId) {
                v.show(.failed(permanent: true), size: nil, isVideo: true, duration: t.durationText)
                playBadge?.isHidden = true
                return
            }
            // The row being laid out is the trigger, as in the reference (and the sweep on chat open
            // covers single videos too). The policy decides whether this starts or waits for a tap.
            MediaFetch.requestVideo(url: t.url, enc: t.enc, cid: t.cid, messageId: t.itemId,
                                    authorId: t.authorId, priority: .auto)
        }
        let url = t.url
        let id = MediaDownloads.shared.observe(url) { [weak self] state in self?.render(state) }
        watched = (url, id)
        if onScreen { startPreload(t) }
    }

    /// A plain video in a group or channel: a tap opens the player, which streams it.
    private func streams(_ t: Target) -> Bool {
        t.isVideo && (ChatVideoStream.canStream(enc: t.enc, cid: t.cid, url: t.url)
                      || EncVideoStream.canStream(enc: t.enc, url: t.url))   // sealed encV 2 (2026-11-29)
    }

    /// Both streams' preloads go; each ignores an id it does not hold.
    private static func cancelStreamPreload(_ id: String) {
        ChatVideoStream.cancelPreload(itemId: id)
        EncVideoStream.cancelPreload(itemId: id)
    }

    /// ⛔ THE OPENING OF A VIDEO ON SCREEN IS FETCHED BEFORE THE TAP (owner approved 2026-11-11),
    /// about 1.5 MB into the same partial file the player reads, so Play starts at once. On Wi-Fi
    /// always; on mobile data only when Settings > Storage and Data lets videos download there.
    /// Nothing when the full download is already running or done. Leaving the screen cancels it.
    func setOnScreen(_ on: Bool) {
        onScreen = on
        if on, let t = target { startPreload(t) } else if !on { endPreload() }
    }

    func endPreload() {
        guard let p = preloadingId else { return }
        preloadingId = nil
        Self.cancelStreamPreload(p)
    }

    private func startPreload(_ t: Target) {
        guard streams(t), preloadingId != t.itemId, !isLocal(t), !DeadMedia.contains(t.itemId) else { return }
        switch MediaDownloads.shared.state(for: t.url) {
        case .downloading, .done: return
        default: break
        }
        let cellularOK = AutoDownloadPrefs.policy(.videos) == "always"
        guard AutoDownloadPrefs.currentNetwork == .wifi || cellularOK else {
            // Mobile data with videos on Wi-Fi only: a small opening of a plain clip, so Play still
            // starts at once (speed plan item 14). Never in Low Data Mode; sealed clips wait.
            guard AutoDownloadPrefs.smallVideoStartAllowedNow,
                  ChatVideoStream.canStream(enc: t.enc, cid: t.cid, url: t.url) else { return }
            preloadingId = t.itemId
            ChatVideoStream.preload(itemId: t.itemId, url: t.url, allowCellular: true,
                                    bytes: ChatVideoStream.cellularPreloadBytes, allowConstrained: false)
            return
        }
        preloadingId = t.itemId
        if let enc = t.enc, EncVideoStream.canStream(enc: enc, url: t.url) {
            EncVideoStream.preload(itemId: t.itemId, url: t.url, enc: enc, allowCellular: cellularOK)
        } else {
            ChatVideoStream.preload(itemId: t.itemId, url: t.url, allowCellular: cellularOK)
        }
    }

    func reset() {
        if let w = watched { MediaDownloads.shared.stopObserving(w.url, w.id) }
        watched = nil
        target = nil
    }

    private func isLocal(_ t: Target) -> Bool {
        t.isVideo ? VideoCache.url(for: t.itemId) != nil : DiskImageCache.shared.isCached(t.url)
    }

    /// The size for a Download button, asked once and only when one is showing — a file that simply
    /// downloads learns its length from the response and never costs this call.
    private func askSizeIfNeeded(_ url: String) {
        guard sizeAskedFor != url, MediaDownloads.shared.knownSize(for: url) == nil else { return }
        sizeAskedFor = url
        Task { @MainActor [weak self] in
            _ = await MediaDownloads.shared.fetchSize(url)
            guard let self, self.target?.url == url else { return }
            self.render(MediaDownloads.shared.state(for: url))
        }
    }

    private func render(_ state: MediaDownloadState) {
        guard let t = target, let v = badge else { return }
        switch state {
        case .done:
            // Seen arriving: the disc leaves the way the reference app's status node does (fade
            // with a slight shrink, 0.2 s) and the play button fades back. Already done on the
            // first callback after a configure: hidden at once, nothing to watch.
            let animate = badgeShown && !v.isHidden && v.window != nil
            badgeShown = false
            if animate { hideAnimated(v) } else { v.isHidden = true }
            if t.isVideo, let pb = playBadge {
                if animate, pb.isHidden {
                    let to = pb.alpha
                    pb.alpha = 0
                    pb.isHidden = false
                    UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                        pb.alpha = to
                    }
                } else {
                    pb.isHidden = false
                }
            }
            reset()
            return
        case .failed(true) where t.isVideo:
            DeadMedia.mark(t.itemId)
        case .none where t.isVideo, .waitingTap where t.isVideo, .failed(false) where t.isVideo,
             .downloading where t.isVideo:
            // ⛔ PLAY IN THE MIDDLE, THE DOWNLOAD IN THE CORNER (owner 2026-11-29, screenshot: a
            // 37 MB channel clip at "33 MB / 37 MB" with a cancel ring in the middle, nothing to
            // watch until the last byte). Every video shows Play in the middle and the tap opens the
            // player: a plain group/channel clip streams there; a sealed one (every 1:1 clip, old
            // encrypted groups: one MAC over the whole file) joins the same download in the player
            // and plays at its last byte. The download lives in the small corner pill with its own
            // arrow (start) or X (cancel), as the reference app draws it.
            if hiding { cancelHide(v) }
            v.isHidden = false
            playBadge?.isHidden = false
            if case .downloading = state {} else { askSizeIfNeeded(t.url) }
            v.show(state, size: MediaDownloads.shared.knownSize(for: t.url), isVideo: true,
                   duration: t.durationText, animated: badgeShown, compact: true)
            badgeShown = true
            return
        case .none where !t.isVideo:
            // A photo with no job yet: the picture view is about to ask. Draw nothing rather than
            // flash a Download arrow at a photo that is on its way by itself.
            v.isHidden = true
            return
        default:
            break
        }
        if hiding { cancelHide(v) }
        v.isHidden = false
        if t.isVideo { playBadge?.isHidden = true }
        switch state {
        case .waitingTap, .none: askSizeIfNeeded(t.url)
        default: break
        }
        v.show(state, size: MediaDownloads.shared.knownSize(for: t.url), isVideo: t.isVideo,
               duration: t.durationText, animated: badgeShown)
        badgeShown = true
    }

    /// Fade with a slight shrink, then hidden. Reduce Motion: the fade alone.
    private func hideAnimated(_ v: MediaDownloadBadge) {
        hideGen &+= 1
        hiding = true
        let gen = hideGen
        let shrink = !UIAccessibility.isReduceMotionEnabled
        UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            v.alpha = 0
            if shrink { v.transform = CGAffineTransform(scaleX: 0.8, y: 0.8) }
        } completion: { [weak self] _ in
            guard let self, self.hideGen == gen else { return }
            self.hiding = false
            v.isHidden = true
            v.transform = .identity
            v.alpha = self.alpha
        }
    }

    /// Stops a running fade-out and puts the badge back to its resting transform and alpha, before
    /// anything sets its frame or shows it again.
    private func cancelHide(_ v: MediaDownloadBadge) {
        hideGen &+= 1
        hiding = false
        v.layer.removeAllAnimations()
        v.transform = .identity
        v.alpha = alpha
    }

    /// The tap on the media, asked BEFORE it opens anything. True when the tap was the download's:
    /// start it (waiting or failed), or cancel it (downloading) — both references. A file that is
    /// here returns false and opens as it always did, so a tap never restarts a finished download.
    /// `point`: where the tap landed, in the host's coordinates, when the caller knows it. On a clip
    /// video, only a tap on the corner pill is the download's; anywhere else opens the player.
    /// VoiceOver (it activates the middle, which opens the player): what the video's corner pill
    /// would do right now, "Download" or "Cancel download". Nil when the pill does nothing.
    var videoPillActionName: String? {
        guard let t = target, t.isVideo, !isLocal(t), !DeadMedia.contains(t.itemId) else { return nil }
        switch MediaDownloads.shared.state(for: t.url) {
        case .downloading: return "Cancel download"
        case .done, .failed(true): return nil
        case .none, .waitingTap, .failed(false): return "Download"
        }
    }

    /// The video pill's tap without a point (the VoiceOver action above).
    func toggleVideoDownload() -> Bool {
        guard let t = target, t.isVideo, !isLocal(t), !DeadMedia.contains(t.itemId) else { return false }
        switch MediaDownloads.shared.state(for: t.url) {
        case .downloading:
            MediaDownloads.shared.cancel(t.url)
        case .done, .failed(true):
            return false
        case .none, .waitingTap, .failed(false):
            MediaFetch.requestVideo(url: t.url, enc: t.enc, cid: t.cid, messageId: t.itemId,
                                    authorId: t.authorId, priority: .user)
        }
        return true
    }

    func handleTap(at point: CGPoint? = nil) -> Bool {
        guard let t = target, !isLocal(t) else { return false }
        // Known gone: the player says so in words; a download would only 404 again.
        if t.isVideo, DeadMedia.contains(t.itemId) { return false }
        // A video opens the player (a plain one streams there, 2026-11-11; a sealed one shows the
        // shared download and plays when it lands). The pill's arrow starts the full download, its
        // X stops it (owner 2026-11-29).
        if t.isVideo {
            guard let point, let v = badge, let host, !v.isHidden,
                  v.pillHitFrame.contains(v.convert(point, from: host)) else { return false }
            switch MediaDownloads.shared.state(for: t.url) {
            case .downloading:
                MediaDownloads.shared.cancel(t.url)
            case .done, .failed(true):
                return false
            case .none, .waitingTap, .failed(false):
                MediaFetch.requestVideo(url: t.url, enc: t.enc, cid: t.cid, messageId: t.itemId,
                                        authorId: t.authorId, priority: .user)
            }
            return true
        }
        switch MediaDownloads.shared.state(for: t.url) {
        case .downloading:
            MediaDownloads.shared.cancel(t.url)
        case .done, .failed(true):
            return false
        case .none, .waitingTap, .failed(false):
            if t.isVideo {
                MediaFetch.requestVideo(url: t.url, enc: t.enc, cid: t.cid, messageId: t.itemId,
                                        authorId: t.authorId, priority: .user)
            } else {
                MediaFetch.requestPhoto(url: t.url, enc: t.enc, cid: t.cid, gated: t.gated, priority: .user)
            }
        }
        return true
    }
}

/// The receive-side indicator: a 48pt dimmed disc holding an arrow (waiting), a byte-filled ring
/// with an X (downloading; the tap cancels), a circular arrow (failed, tap to retry) or a slashed
/// cloud (gone for good). A size pill in the top-leading corner names the cost: "15 MB" while
/// waiting, "1.2 / 15 MB" while downloading, the way both references label a pending file.
final class MediaDownloadBadge: UIView {
    func setGlass(_ enabled: Bool) {
        for host in [disc, pill] {
            host.backgroundColor = enabled ? .clear : UIColor.black.withAlphaComponent(0.45)
            PlainGlass.set(enabled ? .media : nil, on: host)
        }
    }

    private let disc = UIView()
    private let icon = UIImageView()
    private let track = CAShapeLayer()
    private let ring = CAShapeLayer()
    private let pill = UIView()
    private let pillLabel = UILabel()
    /// The small arrow / X inside the pill when the badge is compact (a clip that streams).
    private let pillIcon = UIImageView()
    /// Compact: no disc in the middle (the host's Play stays there), the state rides in the pill.
    private var compact = false
    private var spinning = false
    var pillInset: CGFloat = 8
    /// Told whether the size pill is on screen, so the host can step its own duration pill aside
    /// (owner 2026-11-28: the two were drawn one over the other).
    var onPillShown: ((Bool) -> Void)?
    /// Told whether the badge itself is on screen (`MediaDownloadOverlay.onBadgeShown`).
    var onShown: ((Bool) -> Void)?
    override var isHidden: Bool { didSet { notePill(); onShown?(!isHidden) } }
    private func notePill() { onPillShown?(!isHidden && !pill.isHidden) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        disc.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        addSubview(disc)
        for l in [track, ring] {
            l.fillColor = UIColor.clear.cgColor
            l.lineWidth = 2.5
            l.lineCap = .round
            disc.layer.addSublayer(l)
        }
        track.strokeColor = UIColor.white.withAlphaComponent(0.25).cgColor
        ring.strokeColor = UIColor.white.cgColor
        icon.tintColor = .white
        icon.contentMode = .center
        disc.addSubview(icon)
        pill.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        addSubview(pill)
        pillLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        pillLabel.textColor = .white
        pill.addSubview(pillLabel)
        pillIcon.tintColor = .white
        pillIcon.contentMode = .center
        pillIcon.isHidden = true
        pill.addSubview(pillIcon)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Where a tap counts as the pill's, in this view's coordinates: the pill grown to a finger.
    var pillHitFrame: CGRect {
        guard !pill.isHidden else { return .null }
        return pill.frame.insetBy(dx: -10, dy: -12)
    }

    /// The glyph on show, so a progress tick (many a second) neither rebuilds the symbol image nor
    /// re-runs the change animation.
    private var shownSymbol: String?

    /// `animated`: this badge already showed a state for the same item, so a new glyph (arrow to X,
    /// X to retry) cross-fades instead of snapping. The first state after a configure never animates.
    /// `compact`: a clip that streams (owner 2026-11-29). The middle is left to the host's Play
    /// button; the pill carries a small arrow (start) or X (stop) beside the size.
    func show(_ state: MediaDownloadState, size: Int64?, isVideo: Bool, duration: String? = nil,
              animated: Bool = false, compact: Bool = false) {
        if compact {
            showCompact(state, size: size, duration: duration)
            return
        }
        if self.compact {
            self.compact = false
            disc.isHidden = false
            pillIcon.isHidden = true
        }
        let symbol: String
        var fraction: Double? = nil
        var sizeText: String? = nil
        var showsRing = false
        switch state {
        case .downloading(let received, let total):
            symbol = "xmark"
            showsRing = true
            fraction = state.fraction
            if let t = total ?? size, t > 0 { sizeText = "\(Self.mb(received)) / \(Self.mb(t))" }
        case .failed(let permanent):
            symbol = permanent ? "icloud.slash" : "arrow.clockwise"
            // Said in words (owner 2026-10-21): a file gone from the server, or sealed for the
            // group's members before I joined, will not come; the icon alone read as "loading".
            if permanent { sizeText = "Unavailable" }
        case .waitingTap(let total):
            symbol = "arrow.down"
            if let t = total ?? size { sizeText = Self.mb(t) }
        case .none, .done:
            symbol = "arrow.down"
            if let size { sizeText = Self.mb(size) }
        }
        let symbolChanged = symbol != shownSymbol
        let ringOn = showsRing
        let glyph = symbolChanged
            ? UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .bold))
            : nil
        // The reference app cross-fades its status glyph (0.2 s) when the state changes.
        if animated, symbolChanged, shownSymbol != nil, window != nil {
            UIView.transition(with: disc, duration: 0.2,
                              options: [.transitionCrossDissolve, .allowUserInteraction]) {
                self.applyGlyph(glyph, ringOn: ringOn)
            }
        } else {
            applyGlyph(glyph, ringOn: ringOn)
        }
        shownSymbol = symbol
        if showsRing {
            if let fraction {
                stopSpin()
                // Never an empty ring: a sliver says "started", the reference's 0.027 floor.
                ring.strokeEnd = CGFloat(max(0.03, fraction))
            } else {
                // No length yet (or queued): an honest spinner, not a guessed fraction.
                ring.strokeEnd = 0.25
                startSpin()
            }
        } else {
            stopSpin()
        }
        // Size is shown for video always, and for a photo only while it waits for a tap (then it is
        // the reason it is waiting). A downloading photo shows the ring alone, like the references.
        var text = (isVideo || { if case .waitingTap = state { return true }; return false }()) ? sizeText : nil
        // owner 2026-11-28: one pill, "2:36 · 37 MB"; while fetching the bytes alone ("12 / 37 MB").
        if let duration, !showsRing { text = text.map { "\(duration) · \($0)" } ?? duration }
        pill.isHidden = text == nil
        pillLabel.text = text
        notePill()
        setNeedsLayout()
    }

    private var shownPillSymbol: String?

    private func showCompact(_ state: MediaDownloadState, size: Int64?, duration: String?) {
        if !compact {
            compact = true
            stopSpin()
            disc.isHidden = true
            shownSymbol = nil
        }
        let symbol: String
        var sizeText: String? = nil
        switch state {
        case .downloading(let received, let total):
            symbol = "xmark"
            if let t = total ?? size, t > 0 { sizeText = "\(Self.mb(received)) / \(Self.mb(t))" }
        case .failed:
            symbol = "arrow.clockwise"
            if let size { sizeText = Self.mb(size) }
        case .waitingTap(let total):
            symbol = "arrow.down"
            if let t = total ?? size { sizeText = Self.mb(t) }
        case .none, .done:
            symbol = "arrow.down"
            if let size { sizeText = Self.mb(size) }
        }
        if symbol != shownPillSymbol {
            pillIcon.image = UIImage(systemName: symbol,
                                     withConfiguration: UIImage.SymbolConfiguration(pointSize: 9, weight: .bold))
            shownPillSymbol = symbol
        }
        var text = sizeText
        if let duration, !state.isActive { text = text.map { "\(duration) · \($0)" } ?? duration }
        // Always up: the arrow is the way to save the whole clip, even before its size is known.
        pill.isHidden = false
        pillIcon.isHidden = false
        pillLabel.text = text ?? ""
        notePill()
        setNeedsLayout()
    }

    private func applyGlyph(_ glyph: UIImage?, ringOn: Bool) {
        if let glyph { icon.image = glyph }
        track.isHidden = !ringOn
        ring.isHidden = !ringOn
    }

    private static func mb(_ bytes: Int64) -> String {
        let m = Double(bytes) / 1_048_576
        if m < 0.1 { return String(format: "%.0f KB", max(1, Double(bytes) / 1024)) }
        return m < 10 ? String(format: "%.1f MB", m) : String(format: "%.0f MB", m)
    }

    private func startSpin() {
        guard !spinning else { return }
        spinning = true
        let a = CABasicAnimation(keyPath: "transform.rotation.z")
        a.fromValue = 0
        a.toValue = 2 * Double.pi
        a.duration = 1
        a.repeatCount = .infinity
        a.isRemovedOnCompletion = false
        ring.add(a, forKey: "spin")
    }

    private func stopSpin() {
        guard spinning else { return }
        spinning = false
        ring.removeAnimation(forKey: "spin")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side: CGFloat = 48
        disc.frame = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        disc.layer.cornerRadius = side / 2
        icon.frame = disc.bounds
        let r = side / 2 - 4
        let path = UIBezierPath(arcCenter: CGPoint(x: side / 2, y: side / 2), radius: r,
                                startAngle: -.pi / 2, endAngle: 1.5 * .pi, clockwise: true).cgPath
        for l in [track, ring] {
            l.frame = disc.bounds
            l.path = path
        }
        pillLabel.sizeToFit()
        let ph: CGFloat = 20
        if compact {
            // [arrow] 12 / 37 MB: the glyph leads, the words follow.
            let iconW: CGFloat = 12
            let textW = pillLabel.text?.isEmpty == false ? pillLabel.bounds.width + 4 : 0
            let pw = 7 + iconW + textW + 7
            pill.frame = CGRect(x: pillInset, y: pillInset, width: pw, height: ph)
            pillIcon.frame = CGRect(x: 7, y: 0, width: iconW, height: ph)
            pillLabel.frame = CGRect(x: 7 + iconW + 4, y: 0, width: max(0, textW - 4), height: ph)
            pillLabel.textAlignment = .left
        } else {
            let pw = pillLabel.bounds.width + 14
            pill.frame = CGRect(x: pillInset, y: pillInset, width: pw, height: ph)
            pillLabel.frame = pill.bounds
            pillLabel.textAlignment = .center
        }
        pill.layer.cornerRadius = ph / 2
    }
}

// ── The album mosaic ──

final class AlbumBubbleView: UIView {
    private var tiles: [AlbumTileView] = []
    /// A quoted album sent with its text hidden (2026-11-21). Made on first use.
    private var quoteChip: QuoteChipView?
    private let metaCapsule = UIView()
    private let captionLabel = UILabel()
    /// One key per tile, in tile order. An album flies ONE picture, so the hide has to be per tile —
    /// alpha-ing the whole grid would blank the three photos that never left.
    private var flightKeys: [String] = []
    private var visibilityToken: AnyCancellable?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        metaCapsule.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        addSubview(metaCapsule)
        captionLabel.numberOfLines = 0
        captionLabel.lineBreakMode = .byWordWrapping
        captionLabel.lineBreakStrategy = []   // measured without one — see MessageRowView's bodyLabel
        addSubview(captionLabel)
        // See `MediaBubbleView`: the tile the dismissing copy is flying home to steps aside so the
        // same picture is not on screen twice for the length of the drag.
        // ⛔ THE ONE FIELD, DE-DUPLICATED — 2026-09-11 performance pass. This was
        // `objectWillChange`, which wakes for `hidesLabel` too (nothing here reads it) and fires on
        // the WILL-set, so the value is not settled yet — which is the only reason the main-queue
        // hop was needed. Taking `hiddenId` directly gives the settled value, drops the hop, and
        // `removeDuplicates` means a write that does not move the id costs nothing at all.
        //
        // ⚠️ THE SWIPE IS WHY. Every change of person in the story viewer writes this singleton
        // once, so every live bubble woke and rewrote its alphas mid-transition. The SwiftUI half
        // of the same problem is written up on `MediaSourceVisibility.hiddenIdPublisher`.
        // ⛔ THE VALUE IN THE PIPE, NOT THE PROPERTY. `$hiddenId` emits in `willSet`, so a sink that
        // re-reads the property is one step behind: the hide never applied and the reveal blanked
        // the tile. The full trace is on the single-media view's subscription above.
        visibilityToken = MediaSourceVisibility.shared.hiddenIdPublisher
            .removeDuplicates()
            .sink { [weak self] id in self?.applyVisibility(hiddenId: id) }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// A tap on tile `i` that belongs to its download (start / cancel / retry) rather than the viewer.
    /// `point`: in this view's coordinates, when known (a video tile's corner pill).
    func handleDownloadTap(tile i: Int, at point: CGPoint? = nil) -> Bool {
        guard tiles.indices.contains(i) else { return false }
        let tile = tiles[i]
        return tile.handleDownloadTap(at: point.map { tile.convert($0, from: self) })
    }

    private func applyVisibility(hiddenId id: String?) {
        for (i, v) in tiles.enumerated() {
            let key = i < flightKeys.count ? flightKeys[i] : ""
            v.alpha = (!key.isEmpty && key == id) ? 0 : 1
        }
    }

    /// The channel chip's frame in this view, when one is shown (a hidden-text quote's album).
    var quoteChipFrame: CGRect? { quoteChip.flatMap { $0.isHidden ? nil : $0.frame } }

    func configure(_ a: BubbleBody.AlbumBody, plan: AlbumPlan, cid: String, glass: Bool = false) {
        flightKeys = a.tiles.map(\.flightKey)
        while tiles.count < plan.tiles.count {
            let v = AlbumTileView()
            insertSubview(v, at: 0)
            tiles.append(v)
        }
        for (i, v) in tiles.enumerated() {
            guard i < plan.tiles.count else { v.isHidden = true; v.reset(); continue }
            v.isHidden = false
            let t = plan.tiles[i]
            v.frame = t.rect.offsetBy(dx: plan.grid.minX, dy: plan.grid.minY)
            v.configure(a.tiles.indices.contains(i) ? a.tiles[i] : nil, tile: t,
                        // The blurhash and the inline thumbnail belong to the FIRST tile only —
                        // they were sealed into the message for the album as a whole.
                        placeholder: i == 0 ? (InlineThumbCache.image(id: a.thumbCacheId,
                                                                      base64: a.inlineThumbBase64)
                                               ?? a.blurhash.flatMap { BlurHash.decode($0) }) : nil,
                        cid: cid, cancellable: a.cancellable, sendFailed: a.sendFailed,
                        quoted: a.quoteChip != nil, glass: glass)
        }

        if let capsule = plan.metaCapsule {
            metaCapsule.isHidden = false
            metaCapsule.frame = capsule
            metaCapsule.layer.cornerRadius = capsule.height / 2
        } else {
            metaCapsule.isHidden = true
        }
        if let rect = plan.captionText, let attr = plan.captionAttr {
            captionLabel.isHidden = false
            captionLabel.frame = rect
            captionLabel.attributedText = attr
        } else {
            captionLabel.isHidden = true
        }

        if let chip = a.quoteChip {
            let v = quoteChip ?? {
                let v = QuoteChipView()
                addSubview(v)
                quoteChip = v
                return v
            }()
            v.isHidden = false
            v.configure(chip, cid: cid)
            v.place(in: plan.grid, rightLimit: plan.metaCapsule.map { $0.minX - 6 } ?? plan.grid.maxX - 8)
            bringSubviewToFront(v)
        } else {
            quoteChip?.isHidden = true
        }

        // Last, and for the same reason as the single-media view: the loop above may have just
        // built a tile, and a reconfigure mid-drag must not hand the picture back at full alpha.
        applyVisibility(hiddenId: MediaSourceVisibility.shared.hiddenId)
    }

    /// Which tile is at this point, in this view's coordinates? The album opens the tile you hit,
    /// not the message.
    func tileIndex(at point: CGPoint, plan: AlbumPlan) -> Int? {
        for (i, t) in plan.tiles.enumerated()
        where t.rect.offsetBy(dx: plan.grid.minX, dy: plan.grid.minY).contains(point) {
            return i
        }
        return nil
    }

    func prepareForReuse() { tiles.forEach { $0.reset() } }
}

final class AlbumTileView: UIView {
    private let picture = RowImageView(frame: .zero)
    private let playBadge = UIImageView()
    private let durationPill = UIView()
    private let durationLabel = UILabel()
    private let extraScrim = UIView()
    private let extraLabel = UILabel()
    private var ring: UploadRingView?
    /// The receive side's download states, the same helper the single-media bubble uses.
    private lazy var download = MediaDownloadOverlay(host: self, playBadge: playBadge)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        addSubview(picture)
        playBadge.contentMode = .scaleAspectFit
        playBadge.tintColor = UIColor.white.withAlphaComponent(0.95)
        addSubview(playBadge)
        durationPill.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        addSubview(durationPill)
        durationLabel.textAlignment = .center
        addSubview(durationLabel)
        extraScrim.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        addSubview(extraScrim)
        extraLabel.textAlignment = .center
        addSubview(extraLabel)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// `quoted`: a tile of a quoted post's album (2026-11-21): loads as the quote card's pictures
    /// do, never held behind a tap and with no download badge.
    func configure(_ model: BubbleBody.AlbumBody.Tile?, tile: AlbumPlan.Tile,
                   placeholder: UIImage?, cid: String, cancellable: Bool, sendFailed: Bool,
                   quoted: Bool = false, glass: Bool = false) {
        let local = CGRect(origin: .zero, size: tile.rect.size)
        picture.frame = local
        if let data = model?.localData, picture.showLocalBytes(data) {
            // The optimistic local copy, decoded once and reused across reconfigures (chat #82).
        } else {
            // An album tile is the case that needed this most: it usually has neither an inline
            // thumb nor a blurhash, so without an indicator it was a flat grey square with nothing
            // to say whether it was downloading, stuck, or broken.
            picture.showsLoadingIndicator = true
            // A photo tile obeys the photos policy like a single photo; a video tile's poster always loads.
            // (Not the "+N" tile: it has no Download button to lift a hold, so it always loads.)
            picture.gated = !quoted && !(model?.isVideo ?? false) && tile.extraAttr == nil
            picture.configure(url: model?.url, enc: model?.enc, cid: cid, placeholder: placeholder)
        }

        if let b = tile.playBadge {
            playBadge.isHidden = false
            playBadge.frame = b.offsetBy(dx: -tile.rect.minX, dy: -tile.rect.minY)
            MediaPlayGlyph.set(playBadge, glass: glass)
        } else {
            playBadge.isHidden = true
        }

        if let d = tile.duration, let attr = tile.durationAttr {
            let r = d.offsetBy(dx: -tile.rect.minX, dy: -tile.rect.minY)
            durationPill.isHidden = false; durationLabel.isHidden = false
            durationPill.frame = r
            MediaPlayGlyph.stylePill(durationPill, glass: glass)
            durationPill.layer.cornerRadius = r.height / 2
            durationLabel.frame = r
            durationLabel.attributedText = attr
        } else {
            durationPill.isHidden = true; durationLabel.isHidden = true
        }

        if let attr = tile.extraAttr {
            extraScrim.isHidden = false; extraLabel.isHidden = false
            extraScrim.frame = local
            extraLabel.frame = local
            extraLabel.attributedText = attr
        } else {
            extraScrim.isHidden = true; extraLabel.isHidden = true
        }

        // Receiving: the tile's own download state, drawn after the play badge it may hide. A tile
        // still uploading (its ring below) or holding local bytes is not a download.
        var target: MediaDownloadOverlay.Target?
        // Not on the "+N" tile: its tap opens the whole album, and the badge would cover the count.
        if let model, !quoted, tile.ring == nil, tile.extraAttr == nil, model.localData == nil {
            if model.isVideo, let v = model.videoUrl, !v.isEmpty {
                target = .init(url: v, isVideo: true, enc: model.videoEnc, cid: cid,
                               itemId: model.itemId, authorId: model.authorId, gated: true)
            } else if !model.isVideo, let u = model.url, !u.isEmpty {
                target = .init(url: u, isVideo: false, enc: model.enc, cid: cid,
                               itemId: model.itemId, authorId: model.authorId, gated: true)
            }
        }
        if target != nil { picture.showsLoadingIndicator = false }
        download.configure(target, frame: local, glass: glass)

        if let r = tile.ring {
            let v = ring ?? {
                let v = UploadRingView(frame: .zero); addSubview(v); ring = v; return v
            }()
            v.isHidden = false
            v.frame = r.offsetBy(dx: -tile.rect.minX, dy: -tile.rect.minY)
            v.clientId = model?.uploadKey
            v.setGlass(glass)
            v.sendFailed = sendFailed
            v.showsCancel = cancellable
            // The X drops THIS item and the album ships without it — so the tile has to say so.
            v.onCancelled = { [weak self] c in self?.picture.alpha = c ? 0.4 : 1 }
            v.start()
        } else {
            picture.alpha = 1
            ring?.stop(); ring?.isHidden = true
        }
    }

    func reset() {
        picture.reset()
        picture.alpha = 1
        ring?.stop()
        download.reset()
    }

    func handleDownloadTap(at point: CGPoint? = nil) -> Bool { download.handleTap(at: point) }
}

// ── A document ──

final class FileBubbleView: UIView {
    private let filePlate = UIView()
    private let preview = RowImageView(frame: .zero)
    private let glyph = UIImageView()
    private let nameLabel = UILabel()
    private let sizeLabel = UILabel()
    private var spinner: UIActivityIndicatorView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        preview.layer.cornerRadius = 7
        preview.layer.cornerCurve = .continuous
        preview.layer.borderWidth = 0.5
        preview.layer.borderColor = UIColor.black.withAlphaComponent(0.12).cgColor
        preview.backgroundColor = .white
        addSubview(preview)
        addSubview(filePlate)
        glyph.contentMode = .center
        addSubview(glyph)
        nameLabel.lineBreakMode = .byTruncatingTail
        sizeLabel.lineBreakMode = .byTruncatingTail
        addSubview(nameLabel)
        addSubview(sizeLabel)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ f: BubbleBody.FileBody, plan: FilePlan, tint: UIColor, cid: String, plain: Bool = false) {
        preview.layer.cornerRadius = plain ? 12 : 7
        filePlate.frame = plan.slot
        PlainGlass.set(plain && !plan.slotIsPreview ? .selected : nil, on: filePlate)
        if plan.slotIsPreview {
            preview.isHidden = false
            glyph.isHidden = true
            preview.frame = plan.slot
            if let data = f.localPreview, preview.showLocalBytes(data) {
                // The optimistic local preview, decoded once and reused (chat #82).
            } else {
                preview.configure(url: f.previewUrl, enc: f.previewEnc, cid: cid, cornerRadius: plain ? 12 : 7)
            }
        } else {
            preview.isHidden = true
            preview.reset()
            glyph.isHidden = false
            glyph.frame = plan.slot
            glyph.image = UIImage(systemName: "doc.fill",
                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 26))
            glyph.tintColor = plain ? .systemBackground : tint
            glyph.isHidden = plain && plan.spinner != nil
        }

        nameLabel.frame = plan.name
        nameLabel.attributedText = plan.nameAttr
        sizeLabel.frame = plan.size
        sizeLabel.attributedText = plan.sizeAttr

        if let rect = plan.spinner {
            let v = spinner ?? {
                let v = UIActivityIndicatorView(style: .medium); addSubview(v); spinner = v; return v
            }()
            v.isHidden = false
            v.frame = rect
            v.color = plan.slotIsPreview ? .white : (plain ? .systemBackground : tint)
            v.startAnimating()
        } else {
            spinner?.stopAnimating()
            spinner?.isHidden = true
        }
    }

    func prepareForReuse() {
        preview.reset()
        spinner?.stopAnimating()
    }
}

/// The upload indicator: a soft dark disc, a white ring that FILLS with the real bytes, and a bold
/// X in its centre that cancels this transfer.
///
/// Owner 2026-08-27, off his side-by-side against another messenger: ours was a 20pt thread on a
/// 36pt disc and read as a speck on a full-width photo. Theirs is 52 across with a 3pt ring, and
/// the cancel lives IN the indicator rather than behind a long press.
///
/// ⚠️ THE FILL IS REAL, AND THE NOTE THAT USED TO SIT HERE SAID IT COULD NOT BE. It claimed
/// Firebase reports no byte progress so the ring had to be indeterminate. It reports them:
/// `ChatService` observes `.progress` on the upload task and writes every event into
/// `UploadProgress` — which is exactly what the SwiftUI bubble this view replaced read. The port
/// dropped the fill and kept the spinner, so every upload looked identical from first byte to last.
///
/// The spinner is only what runs BEFORE the first byte lands ("not started" is not "zero"), and its
/// two phases are still the reference's: the stroke opens from nothing to a half circle over the
/// first second while turning, then that half circle spins at one turn a second.
final class UploadRingView: UIView {
    func setGlass(_ enabled: Bool) {
        disc.backgroundColor = enabled ? .clear : UIColor.black.withAlphaComponent(0.35)
        PlainGlass.set(enabled ? .media : nil, on: disc)
    }

    private let disc = UIView()
    private let arc = CAShapeLayer()
    private let cross = UIImageView()
    private var bag = Set<AnyCancellable>()
    private var spinning = false
    private var finishing = false
    /// The last value handed to `onCancelled`, so `paint` — which runs many times a second while an
    /// upload is progressing — tells its owner only when the answer actually changes.
    private var lastCancelled: Bool?
    /// `paint` drew this ring running since the last `stop`, so its settling is something the eye
    /// sees and fades out instead of vanishing.
    private var paintedLive = false

    /// Where this ring's bytes are filed: a single photo's `clientId`, an album tile's
    /// "clientId#index". The cell reads it back to know what the X cancels.
    var clientId: String?
    /// ⛔ THE SEND FAILED, SO THE RING MUST STOP. An upload that errors leaves no progress entry, is
    /// not done and is not cancelled — so `paint` fell through to the indeterminate branch and the
    /// ring turned forever on a photo that is never going to send, with nothing to distinguish dead
    /// from slow. The red badge outside the bubble already says what happened; the ring's job is to
    /// stop claiming the transfer is still running.
    var sendFailed = false {
        didSet { if sendFailed != oldValue { paint() } }
    }

    /// False on a photo somebody ELSE is still uploading: same ring, no X. See
    /// `MediaBody.cancellable`.
    var showsCancel = true {
        didSet { cross.isHidden = !showsCancel }
    }

    /// Told when THIS item is cancelled, so an album tile can dim the picture it just dropped. A
    /// cancel with no visible answer reads as a dead button.
    var onCancelled: ((Bool) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false     // the cell hit-tests the plan and routes every tap
        disc.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        addSubview(disc)
        arc.fillColor = UIColor.clear.cgColor
        arc.strokeColor = UIColor.white.cgColor
        arc.lineCap = .round
        arc.strokeStart = 0
        arc.strokeEnd = 0
        layer.addSublayer(arc)
        // Added AFTER the arc layer on purpose: a bare CAShapeLayer sits under every subview added
        // after it, which is where the X belongs.
        cross.contentMode = .center
        cross.tintColor = .white
        addSubview(cross)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Called on every configure. `clientId` must already be set.
    func start() {
        subscribe()
        paint()
    }

    func stop() {
        bag.removeAll()
        spinning = false
        finishing = false
        arc.removeAllAnimations()
        arc.strokeEnd = 0
        layer.removeAllAnimations()          // a fade-out still running for the last item
        paintedLive = false
        alpha = 1                            // a recycled cell must not inherit a hidden ring
        onCancelled = nil
        lastCancelled = nil
    }

    /// One subscription, rebuilt on every configure so a recycled cell never keeps the previous
    /// upload's.
    ///
    /// ⚠️ `receive(on:)` IS LOAD-BEARING, the same reason `VoiceBubbleView` states it:
    /// `objectWillChange` fires BEFORE the value changes, so painting synchronously would read the
    /// state we are being told is about to be replaced.
    private func subscribe() {
        bag.removeAll()
        Publishers.Merge(UploadProgress.shared.objectWillChange,
                         MediaSend.shared.objectWillChange)
            // DispatchQueue.main, not RunLoop.main - owner audit 2026-10-06 chat #81. RunLoop.main
            // delivers in the default mode only, so while a finger scrolled the list (tracking
            // mode) nothing painted and the progress froze, then jumped. The main queue runs in
            // every mode and still hops to the next turn, so the load-bearing delay above stays.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.paint() }
            .store(in: &bag)
    }

    /// Bytes → the ring. No geometry: the plan owns every rect, and this runs many times a second.
    private func paint() {
        // No key: a photo somebody else is still uploading, whose sender's id never reached us.
        // There is nothing to fill and nothing to cancel, so it spins — which is exactly what this
        // view did for every case before it learned to read the bytes.
        guard let key = clientId else { startSpinning(); return }
        // This transfer has landed or been X'd. The MESSAGE may still be committing — `sendState`
        // is per-message and an album tile finishes long before its siblings — so the per-ITEM
        // truth is the only one that can take an indicator off a finished photo.
        let cancelled = MediaSend.shared.isItemCancelled(key)
        if cancelled != lastCancelled {
            lastCancelled = cancelled
            onCancelled?(cancelled)
        }
        let settled = cancelled || sendFailed || MediaSend.shared.isItemDone(key)
        if settled, paintedLive, alpha > 0, window != nil {
            // Seen finishing (or cancelled, or failed): the ring fades out over 0.25 s rather than
            // vanishing in one frame. Only a ring that was drawn running on this configure; one
            // that is already settled when its cell is configured is simply not shown.
            paintedLive = false
            UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.alpha = 0
            }
        } else if settled {
            paintedLive = false
            if alpha != 0 { alpha = 0 }
        } else {
            if !paintedLive { layer.removeAllAnimations() }   // running again (a retry): no fade left over
            paintedLive = true
            alpha = 1
        }
        guard !settled else { stopSpinning(); return }

        // ⛔ ZERO IS "WAITING ITS TURN", NOT A FILL (owner 2026-09-30, two album screenshots: some
        // tiles sat on a still dash while their neighbours finished). Storage reports 0/total the
        // moment a transfer is queued, long before a byte moves, so a tile queued behind the others
        // drew the 0.03 hair and nothing more: a ring that looks frozen. Spin until bytes move.
        guard let fraction = UploadProgress.shared.fraction(key), fraction > 0 else { startSpinning(); return }
        // ⛔ ALL BYTES SENT, SERVER NOT DONE (owner, 2026-10-17): the ring sat frozen at 99% while
        // the server finished. It turns instead until the item is really done (`settled` above).
        if fraction >= 0.999 { startFinishing(); return }
        stopSpinning()
        // A hair of ring at zero, so the first determinate frame is still an indicator and not an
        // empty circle.
        let end = max(0.03, CGFloat(fraction))
        guard abs(arc.strokeEnd - end) > 0.001 else { return }
        let fill = CABasicAnimation(keyPath: "strokeEnd")
        fill.fromValue = arc.strokeEnd
        fill.toValue = end
        fill.duration = 0.2                  // the reference's determinate step
        fill.timingFunction = CAMediaTimingFunction(name: .easeOut)
        arc.strokeEnd = end
        arc.add(fill, forKey: "fill")
    }

    private func startSpinning() {
        // ⚠️ THE FLAG ALONE IS NOT ENOUGH. iOS strips a layer's animations when its view leaves the
        // window (scrolled off, app sent to the background), and `spinning` stayed true, so the
        // ring came back STILL and this guard refused to restart it. Ask the layer, not the flag.
        guard !spinning || arc.animation(forKey: "spin") == nil else { return }
        spinning = true
        finishing = false
        let open = CABasicAnimation(keyPath: "strokeEnd")
        open.fromValue = 0
        open.toValue = 0.5
        open.duration = 1
        open.timingFunction = CAMediaTimingFunction(name: .easeIn)
        open.fillMode = .forwards
        open.isRemovedOnCompletion = false
        arc.add(open, forKey: "open")

        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = Double.pi * 2
        spin.duration = 1
        spin.repeatCount = .infinity
        arc.add(spin, forKey: "spin")
    }

    /// ⚠️ The opening animation is `isRemovedOnCompletion = false`, so the arc DRAWS half a circle
    /// while the model still says zero. Removing it is what lets the real fraction take over
    /// instead of being masked by a presentation value that outlived its animation.
    private func stopSpinning() {
        guard spinning || finishing else { return }
        spinning = false
        finishing = false
        arc.removeAnimation(forKey: "open")
        arc.removeAnimation(forKey: "spin")
    }

    /// The "finishing" turn (2026-10-17): every byte is sent and the server has not answered yet.
    /// The arc stops just short of a full circle so the gap shows it turning, and it never reads as
    /// done before it is. Core Animation on the layer, not a SwiftUI repeat-forever animation.
    private func startFinishing() {
        guard !finishing || arc.animation(forKey: "spin") == nil else { return }
        if spinning { stopSpinning() }
        finishing = true
        arc.removeAnimation(forKey: "fill")
        arc.strokeEnd = 0.9
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = Double.pi * 2
        spin.duration = 1
        spin.repeatCount = .infinity
        arc.add(spin, forKey: "spin")
    }

    /// Back on screen: repaint, which restarts a spinner iOS stripped while it was away.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, !bag.isEmpty { paint() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(bounds.width, bounds.height)
        disc.frame = bounds
        disc.layer.cornerRadius = bounds.height / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arc.frame = bounds
        arc.lineWidth = max(2, round(side * 0.058))       // 3 at the standard 52
        // ⚠️ THE PATH STARTS AT TWELVE O'CLOCK so `strokeEnd` fills clockwise from the top with no
        // rotation on the layer. A rotation would be fighting the spin animation, which drives that
        // same property.
        arc.path = UIBezierPath(arcCenter: CGPoint(x: bounds.midX, y: bounds.midY),
                                radius: side * 0.4225,    // a 44 ring inside a 52 disc
                                startAngle: -.pi / 2, endAngle: .pi * 1.5,
                                clockwise: true).cgPath
        CATransaction.commit()
        cross.frame = bounds
        cross.image = UIImage(systemName: "xmark", withConfiguration:
            UIImage.SymbolConfiguration(pointSize: round(side * 0.34), weight: .semibold))
    }
}

/// ⛔ THE VIDEO'S PLAY BUTTON (owner 2026-10-28, "fix play button"): a dark see-through circle with a
/// solid white triangle. It was `play.circle.fill` tinted white, so the triangle was a hole showing
/// the video through it and the whole button read as a washed-out white disc on bright frames.
enum MediaPlayGlyph {
    @MainActor static func stylePill(_ host: UIView, glass: Bool) {
        host.backgroundColor = glass ? .clear : UIColor.black.withAlphaComponent(0.5)
        PlainGlass.set(glass ? .media : nil, on: host)
    }

    /// Keep the plate and glyph in the same host the download overlay hides and fades.
    @MainActor static func set(_ host: UIImageView, glass: Bool) {
        PlainGlass.set(glass ? .media : nil, on: host)
        let side = host.bounds.height
        let existing = host.subviews.first { $0 is UIImageView } as? UIImageView
        guard glass else {
            existing?.removeFromSuperview()
            host.image = image(side: side)
            return
        }
        host.image = nil
        let icon = existing ?? UIImageView()
        if existing == nil { host.addSubview(icon) }
        icon.frame = host.bounds.offsetBy(dx: side * 0.025, dy: 0)
        icon.contentMode = .center
        icon.tintColor = .white
        icon.image = UIImage(systemName: "play.fill", withConfiguration:
            UIImage.SymbolConfiguration(pointSize: side * 0.40, weight: .semibold))
    }

    static func image(side: CGFloat) -> UIImage? {
        let cfg = UIImage.SymbolConfiguration(pointSize: side)
            .applying(UIImage.SymbolConfiguration(paletteColors: [.white, UIColor.black.withAlphaComponent(0.45)]))
        return UIImage(systemName: "play.circle.fill", withConfiguration: cfg)
    }
}


/// The channel's photo, name and tick on a quoted post's media (2026-11-21, a quote sent with its
/// text hidden): a dark capsule at the media's bottom left. It draws only; the row routes the tap
/// (`MessageRowView.hitsQuoteChip`: the chip opens the post, the rest of the media the viewer).
final class QuoteChipView: UIView {
    private enum M {
        static let height: CGFloat = 28, photo: CGFloat = 20, seal: CGFloat = 13
        static let inset: CGFloat = 8
        static let font = UIFont.systemFont(ofSize: 13, weight: .semibold)
    }
    private let photo = RowImageView(frame: .zero)
    private let name = UILabel()
    private let seal = UIImageView()
    private var chip: BubbleBody.QuoteChip?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = UIColor.black.withAlphaComponent(0.55)
        layer.cornerRadius = M.height / 2
        layer.cornerCurve = .continuous
        clipsToBounds = true
        photo.backgroundColor = UIColor.white.withAlphaComponent(0.2)
        addSubview(photo)
        name.font = M.font
        name.textColor = .white
        name.lineBreakMode = .byTruncatingTail
        addSubview(name)
        seal.contentMode = .scaleAspectFit
        seal.image = VerifiedMark.badge(size: M.seal * VerifiedMark.scale, blue: VerifiedMark.blue, weight: VerifiedMark.weight)
        addSubview(seal)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ c: BubbleBody.QuoteChip, cid: String) {
        chip = c
        name.text = c.name
        seal.isHidden = !c.verified
        // The channel's photo in the channel's squircle (2026-11-21, owner: channels are never round;
        // `AvatarShape`), a mask set in `place`. An R2 or https picture, never sealed.
        photo.configure(url: c.photoUrl, enc: nil, cid: cid, cornerRadius: 0)
        accessibilityLabel = c.name
    }

    /// Sits at `box`'s bottom left, no wider than up to `rightLimit` (the time's capsule).
    func place(in box: CGRect, rightLimit: CGFloat) {
        let nameW = ceil(((name.text ?? "") as NSString).size(withAttributes: [.font: M.font]).width)
        let sealW: CGFloat = seal.isHidden ? 0 : M.seal + 4
        let natural = 4 + M.photo + 6 + nameW + sealW + 10
        let maxW = max(M.height, rightLimit - (box.minX + M.inset))
        let w = min(natural, maxW)
        frame = CGRect(x: box.minX + M.inset, y: box.maxY - M.inset - M.height, width: w, height: M.height)
        photo.frame = CGRect(x: 4, y: (M.height - M.photo) / 2, width: M.photo, height: M.photo)
        let squircle = CAShapeLayer()
        squircle.path = AvatarShape.cgPath(in: CGRect(origin: .zero, size: photo.frame.size))
        photo.layer.mask = squircle
        let nameX = photo.frame.maxX + 6
        let shownNameW = max(0, min(nameW, w - nameX - sealW - 10))
        name.frame = CGRect(x: nameX, y: 0, width: shownNameW, height: M.height)
        seal.frame = CGRect(x: name.frame.maxX + 4, y: (M.height - M.seal) / 2, width: M.seal, height: M.seal)
    }
}
