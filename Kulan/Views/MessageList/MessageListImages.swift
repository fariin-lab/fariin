import SwiftUI   // AvatarPalette hands back SwiftUI Colors
import UIKit
import ImageIO

// ===== The UIKit half of the app's existing image pipeline =====
//
// `SecureImageView` and `AvatarView` are SwiftUI views that own their own async load. The UIKit rows
// need the same bytes with the same caching and the same decryption, so these two views call the
// same `DiskImageCache` / `MediaSession` / `Crypto` the SwiftUI ones do rather than introducing a
// second pipeline. Nothing here downloads anything the SwiftUI path would not have downloaded.
//
// ⚠️ EVERY LOAD IS TOKENED. Cells recycle, and an async load that lands after the view has been
// handed a different url would paint the WRONG photo into someone else's row — the class of bug the
// story code hit repeatedly. `token` is bumped on every `configure`, and a completion whose token is
// stale drops its result on the floor.

/// A small image inside a row: the reply quote's thumbnail, an album tile's placeholder, a link
/// preview's picture. Encrypted urls are decrypted with the conversation's key.
final class RowImageView: UIImageView {
    /// Where a downloaded photo is decoded and resized. Off the main thread, because both of those
    /// are real work and doing them on main is what kept the blur up after the bytes had landed.
    private static let decodeQueue = DispatchQueue(label: "fariin.rowimage.decode",
                                                   qos: .userInitiated, attributes: .concurrent)
    private var token = 0
    private var currentUrl: String?
    /// ⛔ A DOWNLOAD THAT IS HAPPENING SHOULD LOOK LIKE ONE — his report, 2026-08-28: an album
    /// somebody sends has "no download loading".
    ///
    /// A single photo at least has a blurhash to sit behind, so something is on screen while the
    /// bytes come. An album tile often has neither an inline thumb nor a hash, so it was a flat grey
    /// square with nothing to say whether it was loading, stuck, or broken — and the ring that DOES
    /// exist on a tile is the UPLOAD ring, which only ever appears on your own outgoing album.
    ///
    /// Opt-in, because the same view draws 34pt reply-quote thumbnails, where a spinner would be
    /// bigger than the picture.
    var showsLoadingIndicator = false
    /// Opt-in: a picture that ARRIVES after `configure` returned (a disk read finishing, a download
    /// landing, a just-sent picture decoded in the background) cross-fades in over 0.2 s instead of
    /// appearing in one frame. A memory hit is set synchronously in `configure` and never fades, so
    /// a cell scrolling in with its picture already cached draws it on its first frame as before.
    /// Off by default: only the views that asked for it (the music covers) change.
    var fadesArrival = false
    private var spinner: UIActivityIndicatorView?

    /// Sets a picture that came back asynchronously; see `fadesArrival`.
    private func land(_ img: UIImage?) {
        guard fadesArrival, window != nil, image !== img, !UIAccessibility.isReduceMotionEnabled else {
            image = img
            return
        }
        UIView.transition(with: self, duration: 0.2,
                          options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.image = img
        }
    }
    /// The url whose REAL bytes are on screen — as opposed to `currentUrl`, which is only what was
    /// last asked for. A fetch that fails leaves the placeholder showing and this nil, so the next
    /// configure tries again instead of treating the blur as a finished picture.
    private var loadedUrl: String?
    /// The url currently being fetched. Without it a reconfigure mid-download looks identical to a
    /// fresh one. See `configure`.
    private var inFlight: String?
    /// The pixel box `loadedUrl`'s picture was decoded for (zero for a full-size one).
    private var loadedPixels: CGSize = .zero

    /// What this view draws, in pixels: its bounds at the screen's scale. Zero before the caller
    /// has given it a frame, which takes the full-size path as before.
    private var drawPixels: CGSize {
        var scale = window?.screen.scale ?? traitCollection.displayScale
        if scale < 2 { scale = 3 }   // not on a screen yet: never decode too small for a phone
        return CGSize(width: bounds.width * scale, height: bounds.height * scale)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentMode = .scaleAspectFill
        clipsToBounds = true
        backgroundColor = UIColor.systemGray5.withAlphaComponent(0.5)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// `placeholder` is what to draw while the real bytes are still coming: the inline thumbnail
    /// that travelled inside the message, or the blurhash behind it. Either beats a grey box, and
    /// the inline thumb beats the hash because it is an actual (tiny) photo rather than a sketch of
    /// one — and it is already in hand, before anything has been asked of the network.
    func configure(url: String?, enc: EncMeta?, cid: String,
                   cornerRadius: CGFloat = 0, placeholder: UIImage? = nil) {
        layer.cornerRadius = cornerRadius
        layer.cornerCurve = .continuous
        localKey = nil   // a url row: the last optimistic copy is not shown any more (see `showLocalBytes`)
        // No url: forget the last one entirely (2026-10-04 audit). Leaving `loadedUrl` / `inFlight`
        // set meant a later configure with that same url returned early on the placeholder for good.
        guard let url, !url.isEmpty else {
            token += 1; currentUrl = nil; loadedUrl = nil; loadedPixels = .zero; inFlight = nil; unwatch(); setLoading(false)
            image = placeholder; return
        }
        // ⛔ "ALREADY DRAWN" MUST MEAN THE REAL BYTES, NOT ANY IMAGE. The placeholder — an inline
        // thumb or a decoded blurhash — is not nil, so a fetch that failed once left `image` holding
        // the blur, and every later configure with the same url returned here immediately. The photo
        // stayed blurred for good: reopening the chat did not help, because the url had not changed,
        // and only a cell recycling through `prepareForReuse` ever cleared it.
        //
        // `loadedUrl` records what actually LANDED, so a failure is retried the next time the row is
        // configured, and a success still costs nothing.
        // ⛔ THREE STATES, NOT TWO — the same fault as the gif view next door, and I introduced both
        // in the same change. `loadedUrl` alone means a reconfigure DURING a download does not match
        // it, so every one of them (a tick landing, a reaction, a scroll — this row reconfigures
        // constantly) reset the picture to the placeholder and started ANOTHER fetch.
        //
        // `inFlight` is the missing state: a reconfigure while the bytes are coming does nothing, a
        // reconfigure after a failure retries, and a reconfigure after success returns above.
        // The pixel box this view draws (see `DiskImageCache.fillImage`). A picture already shown
        // for this url is kept unless the box grew past what it was decoded for.
        let px = drawPixels
        if url == loadedUrl, px.width <= loadedPixels.width + 1, px.height <= loadedPixels.height + 1 { return }
        guard inFlight != url else { return }
        // ⛔ THE TOKEN MOVES ONLY WHEN A NEW LOAD REALLY STARTS — owner, 2026-09-30: "a received
        // photo stays blurred after it has loaded; tapping it opens it sharp". It was bumped at the
        // top, before the guard above, so a reconfigure DURING a download (a tick, a reaction)
        // returned there having already made the running watcher's token stale. The job finished,
        // the cache held the sharp picture (hence the viewer), and the watcher dropped the news;
        // `inFlight` then stayed set and every later configure returned above with the blur up.
        token += 1
        let mine = token
        currentUrl = url
        inFlight = nil

        // Synchronous memory hit → the first frame already has the picture, no skeleton flash.
        // A memory hit is a finished load, so it is recorded as one - owner audit 2026-10-06 chat #83.
        // It returned without setting `loadedUrl`, so A, then B (hit), then A again on one view
        // matched the stale `loadedUrl` and kept B's picture; a spinner or watcher left by an
        // earlier in-flight url also stayed on.
        // The display-size copy first. The full one (a download that just landed, or the viewer's)
        // is still a finished picture, so it shows at once rather than a placeholder, and the small
        // copy replaces it a moment later.
        if let small = DiskImageCache.shared.memoryFillImage(url, pixels: px) {
            unwatch(); setLoading(false)
            image = small; loadedUrl = url; loadedPixels = px; return
        }
        if let full = DiskImageCache.shared.memoryImage(url) {
            unwatch(); setLoading(false)
            image = full; loadedUrl = url; loadedPixels = px
            // Swap in the display-size copy off the main thread; same picture, a fraction of the bytes.
            guard px.width >= 1, px.height >= 1 else { return }
            Task { @MainActor [weak self] in
                let small = await DiskImageCache.shared.fillImage(for: url, pixels: px)
                guard let self, self.token == mine, self.loadedUrl == url, let small else { return }
                self.image = small
            }
            return
        }
        // A sharper copy for a box that grew: keep the current picture up while it is made.
        let keepShown = url == loadedUrl && image != nil
        // ⛔ NO SYNCHRONOUS DISK READ HERE — owner, 2026-10-03: "scroll up and down chats feels lag".
        // `smallImageSync` stood on this line. It reads the file, decodes it and scales it down to
        // 2048px, all on the main thread, and this view draws full chat photos and every album
        // tile, not thumbnails. A nine-photo album scrolling in did that nine times inside one
        // frame. `smallImageSync`'s own comment forbids it for full-size photos. A disk hit now
        // takes the Task below, which decodes off the main thread, behind the placeholder.
        if !keepShown {
            layer.removeAnimation(forKey: kCATransition)   // a fade still running for the last url
            image = placeholder
        }
        inFlight = url

        Task { @MainActor [weak self] in
            guard let self else { return }
            if let cached = await DiskImageCache.shared.fillImage(for: url, pixels: px) {
                guard self.token == mine else { return }
                self.showArrived(cached, for: url)
                self.loadedUrl = url
                self.loadedPixels = px
                if self.inFlight == url { self.inFlight = nil }
                return
            }
            guard self.token == mine else { return }
            // ⛔ THE SHARED JOB, WATCHED — 2026-09-26 media pass (see MediaDownloads). This view used
            // to download the photo itself and, if the cell had been reused by the time the bytes
            // came, threw them away uncached: scrolling past a loading photo and back started it
            // again from zero. The job's finisher decrypts and stores whether anyone is still
            // looking, off the main thread (the decode note that lived here is in `photoFinisher`),
            // and this view just picks the picture up from the cache when the job says done.
            self.watch(url, token: mine)
            MediaFetch.requestPhoto(url: url, enc: enc, cid: cid, gated: self.gated)
        }
    }


    /// Chat photo bubbles set this, and so does an album's own photo tiles (`AlbumTileView.configure`):
    /// Settings › Storage and Data and the automatic size ceiling may hold the download until a
    /// tap, same as a single photo. Reply thumbnails and link previews leave it off — they are
    /// small and part of reading the message.
    var gated = false
    private var watching: (url: String, id: UUID)?

    private func watch(_ url: String, token mine: Int) {
        unwatch()
        let id = MediaDownloads.shared.observe(url) { [weak self] state in
            guard let self, self.token == mine else { return }
            switch state {
            case .downloading:
                self.inFlight = url
                self.setLoading(true)
            case .none:
                break   // the first callback, before the request below has made the job
            case .done:
                self.setLoading(false)
                self.unwatch()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let px = self.drawPixels
                    let img = await DiskImageCache.shared.fillImage(for: url, pixels: px)
                    guard self.token == mine else { return }
                    // Cleared even when the read comes back empty, so the next configure asks
                    // again instead of waiting on a load that is over.
                    if self.inFlight == url { self.inFlight = nil }
                    guard let img else { return }
                    self.showArrived(img, for: url)
                    self.loadedUrl = url
                    self.loadedPixels = px
                }
            case .waitingTap, .failed:
                // Not in flight any more: a later configure (or the bubble's tap) may ask again.
                self.setLoading(false)
                if self.inFlight == url { self.inFlight = nil }
            }
        }
        watching = (url, id)
    }

    private func unwatch() {
        if let w = watching { MediaDownloads.shared.stopObserving(w.url, w.id) }
        watching = nil
    }

    /// A picture that came back from the disk or the network, put on screen. When it replaces the
    /// placeholder (the inline thumb, the blurhash, the grey fill) it cross-fades in, the way the
    /// reference app fades a photo in over its blurred preview. A sharper copy of a picture already
    /// shown (`loadedUrl` is this url) swaps straight in, as do the memory hits in `configure`,
    /// which never reach here, so a cached photo is still on the first frame with no fade.
    /// Reduce Motion: no fade.
    private func showArrived(_ img: UIImage, for url: String) {
        guard loadedUrl != url, window != nil, !UIAccessibility.isReduceMotionEnabled else {
            image = img
            return
        }
        UIView.transition(with: self, duration: 0.2,
                          options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.image = img
        }
    }

    /// The optimistic local copy on show, by its bytes. See `showLocalBytes`.
    private var localKey: NSData?

    /// Just-sent photos, decoded at bubble size, shared by every row view (a recycled or second
    /// cell for the same message finds it here). Keyed by the bytes themselves: NSData compares
    /// them for equality, so two photos can never share an entry.
    private static let localImages: NSCache<NSData, UIImage> = {
        let c = NSCache<NSData, UIImage>()
        c.countLimit = 40
        c.totalCostLimit = 40 * 1024 * 1024
        return c
    }()
    /// Big enough for any bubble on any iPhone (about 300pt at 3x), far below a send-size photo.
    private static let localMaxPixel = 1024

    /// Shows a just-sent photo's own bytes, before the upload lands. Returns false when the bytes
    /// are not an image, so the caller falls back to the url, as it did with `UIImage(data:)`.
    ///
    /// ⚠️ DECODED ONCE, NOT ON EVERY CONFIGURE - owner audit 2026-10-06 chat #82.
    ///
    /// ⛔ AND NOT ON THE MAIN THREAD (perf audit 2026-11-11 L6). The send-size JPEG was decoded
    /// full size, on main, in the configure that runs during the send flight, once per view. Now
    /// the header is checked here (cheap), and the picture is made at bubble size in the background
    /// into a cache every row shares. The flight copy covers the bubble while that runs.
    @discardableResult
    func showLocalBytes(_ data: Data) -> Bool {
        let key = data as NSData
        if let localKey, localKey == key, image != nil { return true }
        if let hit = Self.localImages.object(forKey: key) {
            reset()
            localKey = key
            image = hit
            return true
        }
        guard let src = CGImageSourceCreateWithData(key as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(src) != nil, CGImageSourceGetCount(src) > 0 else { return false }
        reset()
        localKey = key
        let mine = token
        let cache = Self.localImages, maxPixel = Self.localMaxPixel
        Self.decodeQueue.async { [weak self] in
            let opts = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            ] as CFDictionary
            let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts).map { UIImage(cgImage: $0) }
            if let img, let cg = img.cgImage {
                cache.setObject(img, forKey: key, cost: cg.bytesPerRow * cg.height)
            }
            DispatchQueue.main.async {
                guard let self, self.token == mine, self.localKey == key else { return }
                self.land(img)
            }
        }
        return true
    }

    func reset() {
        token += 1
        localKey = nil
        unwatch()
        currentUrl = nil
        loadedUrl = nil
        loadedPixels = .zero
        inFlight = nil
        layer.removeAnimation(forKey: kCATransition)   // a recycled cell never finishes the last photo's fade
        image = nil
        setLoading(false)
    }

    /// Shown only while the bytes are actually in flight, and never for a picture that is already
    /// on screen — a memory or synchronous-disk hit returns before this is ever switched on.
    private func setLoading(_ on: Bool) {
        guard showsLoadingIndicator else { return }
        guard on else { spinner?.stopAnimating(); spinner?.isHidden = true; return }
        let v = spinner ?? {
            let v = UIActivityIndicatorView(style: .medium)
            v.hidesWhenStopped = true
            v.color = .white
            // Legible on a pale photo as well as a dark one, without a scrim over the picture.
            v.layer.shadowColor = UIColor.black.cgColor
            v.layer.shadowOpacity = 0.45
            v.layer.shadowRadius = 3
            v.layer.shadowOffset = .zero
            addSubview(v)
            spinner = v
            return v
        }()
        v.isHidden = false
        // A round shadow under the round spinner, given as a path: one with no path is worked out
        // from the spokes in an offscreen pass every frame it spins (perf audit 2026-11-11 L9).
        v.layer.shadowPath = UIBezierPath(ovalIn: v.bounds.insetBy(dx: 3, dy: 3)).cgPath
        v.startAnimating()
        bringSubviewToFront(v)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        spinner?.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }
}

/// A circular avatar with the same silhouette fallback the SwiftUI `AvatarView` draws, so a group
/// cluster's face does not change appearance when its row changes render path.
///
/// ⛔ THE COLOURED LETTER IS GONE — owner, 2026-09-16, "make one type". The gradient layer and its
/// label went with it; the fill and the glyph both come from `AvatarPalette` so this view cannot
/// drift from the other eight places that draw the same fallback.
final class RowAvatarView: UIView {
    private let imageView = UIImageView()
    private let glyph = UIImageView()
    private var glyphSize: CGFloat = 0
    private var token = 0
    private var currentUrl: String?
    /// The url currently being fetched. Without it a reconfigure mid-fetch (a cell reconfigures
    /// constantly — a tick landing, a reaction, a scroll) looks identical to a fresh one and
    /// restarts the load. Same pattern as `RowImageView.inFlight` next door.
    private var inFlight: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        backgroundColor = AvatarPalette.placeholderFillUI
        glyph.contentMode = .center
        addSubview(glyph)
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        addSubview(imageView)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(name: String, photoUrl: String?) {
        // `name` is still taken so the call sites and the accessibility label do not change; it no
        // longer decides anything about how the fallback looks, which is the whole point of the rule.
        accessibilityLabel = name

        guard let photoUrl, !photoUrl.isEmpty else {
            token += 1
            currentUrl = nil
            inFlight = nil
            imageView.image = nil
            imageView.isHidden = true
            showsPhoto(false)
            return
        }
        guard photoUrl != currentUrl || imageView.image == nil else { return }
        guard inFlight != photoUrl else { return }
        // After the guards, as in `RowImageView.configure`: bumped above them, a reconfigure during
        // the load made the running load's token stale and its photo was thrown away.
        token += 1
        let mine = token
        currentUrl = photoUrl

        // The synchronous seed, for the same reason the SwiftUI avatar takes it: memory starts empty
        // on every launch. Through `ProfilePhotoLoader` (2026-09-25), the one avatar pipeline: its own
        // memory, one shared download per url, and a network failure is no longer recorded as "no
        // photo" (this path used to note every failed load as missing, which then hid a real photo
        // on the profile header after a single dropped request).
        if let warm = ProfilePhotoLoader.shared.cachedAvatar(photoUrl) {
            imageView.image = warm
            imageView.isHidden = false
            imageView.alpha = 1
            showsPhoto(true)
            return
        }
        imageView.image = nil
        imageView.isHidden = true
        showsPhoto(false)
        inFlight = photoUrl
        Task { @MainActor [weak self] in
            let found = await ProfilePhotoLoader.shared.avatar(photoUrl)
            guard let self, self.token == mine else { return }
            // Cleared on a failure too, so a later reconfigure retries instead of finding this
            // url permanently marked in flight.
            if self.inFlight == photoUrl { self.inFlight = nil }
            guard let found else { return }
            self.imageView.image = found
            self.imageView.isHidden = false
            self.imageView.alpha = 0
            UIView.animate(withDuration: 0.25) {   // the same no-blink fade, the placeholder fading out
                self.imageView.alpha = 1
                self.showsPhoto(true)
            }
        }
    }

    /// ⛔ THE PHOTO OR THE PLACEHOLDER, NEVER BOTH (owner 2026-11-21 screenshot: the quoted News
    /// channel's logo in the quote card had GREY CORNERS). A logo with see-through corners let the
    /// grey fill (and the glyph) show inside the squircle, around its own rounder shape. The SwiftUI
    /// `AvatarView` draws one or the other; this view now does the same.
    private func showsPhoto(_ on: Bool) {
        backgroundColor = on ? .clear : AvatarPalette.placeholderFillUI
        glyph.alpha = on ? 0 : 1
    }

    /// A channel's photo is a squircle (owner 2026-10-29, `AvatarShape`), a mask, not a radius.
    var squircle = false {
        didSet { if squircle != oldValue { setNeedsLayout() } }
    }
    /// The symbol drawn when there is no photo; nil is the person silhouette. A group invite card
    /// sets the group glyph and a channel's the megaphone (2026-11-06), so an empty photo never
    /// reads as a person.
    var placeholderSymbol: String? {
        didSet { if placeholderSymbol != oldValue { glyphSize = 0; setNeedsLayout() } }
    }
    private var maskedSide: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        if squircle {
            layer.cornerRadius = 0
            if maskedSide != bounds.height || layer.mask == nil {
                maskedSide = bounds.height
                let mask = CAShapeLayer()
                mask.path = AvatarShape.cgPath(in: bounds)
                layer.mask = mask
            }
        } else {
            layer.mask = nil
            maskedSide = 0
            layer.cornerRadius = bounds.height / 2
        }
        glyph.frame = bounds
        // ⚠️ RE-RENDERED ONLY WHEN THE SIZE ACTUALLY CHANGES, and tracked with its own number rather
        // than read back off the image: a symbol's rendered height is its GLYPH's, not the view's, so
        // comparing the two would re-render on every layout pass of every cell in the chat.
        if glyphSize != bounds.height {
            glyphSize = bounds.height
            if let symbol = placeholderSymbol {
                glyph.image = UIImage(systemName: symbol)?
                    .withConfiguration(UIImage.SymbolConfiguration(pointSize: bounds.height * 0.35, weight: .medium))
                    .withTintColor(.white, renderingMode: .alwaysOriginal)
            } else {
                glyph.image = AvatarPalette.placeholderCanvas(size: bounds.height)
            }
        }
        imageView.frame = bounds
    }
}
