import UIKit
import ImageIO

// ⛔ A STICKER IN THE CHAT LIST — owner 2026-10-17. Drawn on a plain CALayer, no SwiftUI: a SwiftUI
// repeatForever animation near the text field deadlocked on iOS 26 (BUILD 959), so every moving
// sticker here is Core Animation / ImageIO only.
//
//   • the first frame is decoded off the main thread and shown at once (downsampled to the box);
//   • an animated one plays through `CGAnimateImageDataWithBlock`, which decodes one frame at a time
//     instead of holding them all, and ONLY while the row is on screen (`setOnScreen`, driven by the
//     list's willDisplay / didEndDisplaying) and in a window;
//   • built-in art comes from this phone's pack; if the pack lacks the file, the public copy on
//     fariin.com (cached on disk like any picture);
//   • a sticker I made is a sealed PNG: decrypted like a photo, kept in `DiskImageCache` as PNG so
//     the alpha survives, and the same bytes serve "Save to Favorites".
//   • ⛔ an animated .tgs (owner 2026-10-21) is not a picture: `TGSEngine` draws it with rlottie off
//     the main thread into a `TGSPlayer` layer (owner 2026-10-23 lag report: at most 384 px, the
//     file's own frame rate, the reference app's chat sticker), on the same terms (on screen, in a
//     window, not hidden).
//   • ⛔ a VIDEO sticker (2026-12-01, vsticker SPEC 7.4) is drawn the same way first: its `imageUrl`
//     is a still poster, loaded and cached by this view exactly like any sticker. Over it sits one
//     `VideoStickerView` (role .chat) that plays the MP4 once `VideoStickerEngine` allows (on screen,
//     at most 4 bubbles, none in Low Power / hot / background). The poster stays underneath until
//     the first frame is up, so there is never a blank beat. Both are rounded 22% (SPEC D2).
final class RowStickerView: UIView {
    private let art = CALayer()
    private var key: String?            // what is on screen (or loading)
    private var bytes: Data?            // the loaded file, for the animator
    private var animated = false
    private var onScreen = true
    private var playing = false
    private var generation = 0          // bumped on every change; a stale load or animator stops
    /// A .tgs sticker (owner 2026-10-21, engine 2026-10-23): the layer the engine draws into.
    private var isTGS = false
    private let player = TGSPlayer()
    /// Owner 2026-10-18: a sticker still downloading or decoding was an empty gap in the chat. The
    /// shimmer holds its place until the first frame is up; a sticker already seen never shows it.
    private let skeleton = SkeletonShimmerView()
    /// A video sticker's player over the poster (2026-12-01). Made on the first video sticker this
    /// row shows and kept for reuse; hidden and cleared for every other sticker.
    private var video: VideoStickerView?
    /// The video sticker on show (the row model's trimmed message), and its chat.
    private var videoMessage: Message?
    private var videoCid = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        art.contentsGravity = .resizeAspect
        art.masksToBounds = false
        layer.addSublayer(art)
        layer.addSublayer(player)
        addSubview(skeleton)
        // The first real frame replaces the placeholder, and is kept as this sticker's first frame
        // so the next row showing it starts with a picture instead of a blank beat.
        player.onFirstFrame = { [weak self] in
            guard let self else { return }
            if let k = self.key, let c = self.player.contents, CFGetTypeID(c as CFTypeRef) == CGImage.typeID {
                Self.firstCache.setObject(c as! CGImage, forKey: k as NSString)
            }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            self.art.contents = nil
            CATransaction.commit()
            // Owner 2026-10-23 (build 1014): the shimmer sat on top of a sticker already playing.
            // The engine's first frame is the moment the picture is real, so it always clears it.
            self.skeleton.fadeOut()
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        art.frame = bounds
        art.contentsScale = window?.screen.scale ?? UIScreen.main.scale
        player.frame = bounds
        CATransaction.commit()
        skeleton.frame = bounds.insetBy(dx: 4, dy: 4)
        skeleton.layer.cornerRadius = min(16, skeleton.bounds.width * 0.18)
        video?.frame = bounds
        applyVideoMask()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updatePlayback()
    }

    /// `video`: the row model's trimmed message when this is a VIDEO sticker (2026-12-01), else nil.
    func configure(_ s: Sticker, url: String?, enc: EncMeta?, cid: String, mid: String = "", localData: Data?,
                   video m: Message? = nil) {
        configureArt(s, url: url, enc: enc, cid: cid, mid: mid, localData: localData)
        setVideo(m, cid: cid)
    }

    private func configureArt(_ s: Sticker, url: String?, enc: EncMeta?, cid: String, mid: String, localData: Data?) {
        let k = "\(s.id)|\(url ?? "")"
        guard k != key else { updatePlayback(); return }
        // The same .tgs sticker, now uploaded: keep the playing view (see the note just below).
        if let old = key, old.hasPrefix("\(s.id)|"), isTGS {
            key = k
            updatePlayback()
            return
        }
        // ⛔ THE SAME STICKER, NOW UPLOADED (owner 2026-10-18, build 969: "after the upload it flashes").
        // A sent sticker is drawn from its local PNG with no link, then the server copy arrives WITH
        // the link: a new key, so the row reset to the shimmer and loaded the same picture again. Same
        // sticker and the picture already up: keep it, file it under the new key too, and move on.
        if let old = key, old.hasPrefix("\(s.id)|"), let have = bytes, let shown = art.contents {
            key = k
            Self.bytesCache.setObject(have as NSData, forKey: k as NSString, cost: have.count)
            if CFGetTypeID(shown as CFTypeRef) == CGImage.typeID {
                Self.firstCache.setObject(shown as! CGImage, forKey: k as NSString)
            }
            updatePlayback()
            return
        }
        reset()
        key = k
        animated = s.animated
        let gen = generation
        let px = max(bounds.width, bounds.height, MessageRowLayout.stickerSide) * (UIScreen.main.scale)

        // ⛔ NO BLANK BEAT ON A ROW ALREADY SEEN — owner 2026-10-17: opening a chat, every sticker
        // vanished for a moment and came back. Each new cell started empty and waited on a load +
        // decode. The first frame and the bytes are kept in memory, so a known sticker is on the
        // very first frame; only one never shown before still loads.
        // Then by the sticker alone ("id|", what the local pending copy was filed under), so a new row
        // for the same sent sticker also starts with its picture instead of the shimmer.
        let bare = "\(s.id)|" as NSString
        // A .tgs already decoded (owner 2026-10-21): on the first frame too.
        let tgsKey = "row:\(s.id)"
        if let data = (Self.bytesCache.object(forKey: k as NSString) ?? Self.bytesCache.object(forKey: bare)).map({ $0 as Data }),
           TGSSticker.isTGS(data) {
            bytes = data
            showTGS(data, key: tgsKey, rowKey: k, bare: bare)
            return
        }
        if let first = Self.firstCache.object(forKey: k as NSString) ?? Self.firstCache.object(forKey: bare),
           let data = Self.bytesCache.object(forKey: k as NSString) ?? Self.bytesCache.object(forKey: bare) {
            bytes = data as Data
            CATransaction.begin(); CATransaction.setDisableActions(true)
            art.contents = first
            CATransaction.commit()
            updatePlayback()
            return
        }

        // Owner 2026-10-18: a sticker just sent wore a grey box for a beat. Its art is on the phone and
        // loads in a moment, but the shimmer went up at once and faded over it. Only a load that is
        // still running after a short wait shows the shimmer; a fast one never does.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            // Not once the engine has the sticker (`isTGS`): its first frame is on the way and clears
            // the shimmer itself. The 0.35 s check fired after `showTGS` but before that first frame
            // and put the shimmer back over the playing sticker, with nothing left to take it away.
            guard let self, self.generation == gen, self.art.contents == nil, !self.player.hasFrame,
                  !self.isTGS, self.videoMessage == nil else { return }
            self.skeleton.setActive(true)
        }
        Task { @MainActor [weak self] in
            guard let data = await Self.load(s, url: url, enc: enc, cid: cid, mid: mid, localData: localData) else {
                // Nothing came: no shimmer forever over an empty box. A video sticker's player still
                // gets its turn: it has its own mini and poster path, and may find the MP4.
                if let self, self.generation == gen {
                    self.skeleton.setActive(false)
                    self.showVideo()
                }
                return
            }
            if TGSSticker.isTGS(data) {
                // Parsed and drawn by the engine, off the main thread.
                Self.bytesCache.setObject(data as NSData, forKey: k as NSString, cost: data.count)
                guard let self, self.generation == gen else { return }
                self.bytes = data
                self.showTGS(data, key: tgsKey, rowKey: k, bare: bare)
                return
            }
            let first = await Task.detached(priority: .userInitiated) { Self.firstFrame(data, maxPixel: px) }.value
            if let first { Self.firstCache.setObject(first, forKey: k as NSString) }
            Self.bytesCache.setObject(data as NSData, forKey: k as NSString, cost: data.count)
            guard let self, self.generation == gen else { return }
            self.bytes = data
            CATransaction.begin(); CATransaction.setDisableActions(true)
            self.art.contents = first
            CATransaction.commit()
            self.skeleton.fadeOut()
            self.updatePlayback()
            self.showVideo()   // a video sticker: the player goes up over the poster just drawn
        }
    }

    // MARK: - Video stickers (2026-12-01)

    /// Called after every `configureArt`: puts up, keeps, or takes down the player. While the poster is
    /// still loading the player waits (it would fetch the same poster a second time); the load's end
    /// calls `showVideo`.
    private func setVideo(_ m: Message?, cid: String) {
        guard let m, m.stickerWire?.isVideo == true else {
            if videoMessage != nil || video?.isHidden == false {
                video?.clear()
                video?.isHidden = true
            }
            videoMessage = nil
            applyVideoMask()
            return
        }
        videoMessage = m
        videoCid = cid
        applyVideoMask()
        // Owner 2026-12-04 ("video sticker skeleton takes long"): the player waited for the
        // bubble's poster, under a grey box. It starts now: it shows the tiny preview at once and
        // loads its own still, and the grey box stays off a video sticker.
        showVideo()
        skeleton.setActive(false)
    }

    /// The player over the poster, handed the poster on screen so it starts with the same picture.
    /// Same message and fields as before: the player keeps playing (`show` returns at once).
    private func showVideo() {
        guard let m = videoMessage else { return }
        let v: VideoStickerView
        if let have = video {
            v = have
        } else {
            v = VideoStickerView(role: .chat)
            insertSubview(v, belowSubview: skeleton)
            video = v
        }
        v.frame = bounds
        v.isHidden = false
        v.show(message: m, cid: videoCid, still: currentStill)
    }

    /// The poster as drawn now, if any.
    private var currentStill: UIImage? {
        guard let c = art.contents, CFGetTypeID(c as CFTypeRef) == CGImage.typeID else { return nil }
        return UIImage(cgImage: c as! CGImage)
    }

    /// A video sticker is an opaque square: its poster wears the same 22% continuous corners as the
    /// player, so the swap from poster to moving picture shows no corner change. Others: as before.
    private func applyVideoMask() {
        let on = videoMessage != nil
        CATransaction.begin(); CATransaction.setDisableActions(true)
        art.cornerCurve = .continuous
        art.cornerRadius = on ? min(bounds.width, bounds.height) * VideoStickerSpec.cornerFraction : 0
        art.masksToBounds = on
        CATransaction.commit()
    }

    /// Hands a .tgs to the engine and lets `updatePlayback` start it. The first frame seen before
    /// (if any) holds the place until the engine's first one is up.
    private func showTGS(_ data: Data, key tgsKey: String, rowKey: String, bare: NSString) {
        isTGS = true
        if let first = Self.firstCache.object(forKey: rowKey as NSString) ?? Self.firstCache.object(forKey: bare) {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            art.contents = first
            CATransaction.commit()
        }
        player.set(key: tgsKey, source: .bytes(data), pixelBox: Self.tgsPixels, step: 1)
        skeleton.fadeOut()
        updatePlayback()
    }

    /// The reference app's chat box: 384 px on the longest side, whatever the screen.
    static let tgsPixels = 384

    /// First frames and bytes of stickers already shown (see `configure`). Bounded: ~30MB of bytes.
    private static let firstCache: NSCache<NSString, CGImage> = { let c = NSCache<NSString, CGImage>(); c.countLimit = 120; return c }()
    private static let bytesCache: NSCache<NSString, NSData> = {
        let c = NSCache<NSString, NSData>(); c.totalCostLimit = 30 * 1024 * 1024; return c
    }()

    /// The list says whether this row is on screen; animation runs only while it is.
    func setOnScreen(_ on: Bool) {
        onScreen = on
        updatePlayback()
    }

    func reset() {
        generation += 1
        key = nil; bytes = nil; animated = false; playing = false
        CATransaction.begin(); CATransaction.setDisableActions(true)
        art.contents = nil
        CATransaction.commit()
        isTGS = false
        player.clear()
        skeleton.setActive(false)
        // A video sticker's player goes too; `configure` puts it back for a video sticker.
        if videoMessage != nil || video?.isHidden == false {
            video?.clear()
            video?.isHidden = true
        }
        videoMessage = nil
        applyVideoMask()
    }

    /// The decrypted bytes behind this row, if it has them (Save to Favorites of a received one).
    var loadedBytes: Data? { bytes }

    /// ⛔ THE LONG-PRESS MENU KEEPS IT MOVING — owner 2026-10-21 ("long-press an animated sticker, it
    /// stops"). The menu lifts a SNAPSHOT of the bubble, which is a still. For an animated sticker
    /// this hands back a second, live player of the same art, started where this one is, to lay over
    /// the snapshot. Nil for a still sticker.
    func liveCopy() -> UIView? {
        // A video sticker (2026-12-01): a preview player of the same message, which always plays,
        // starting on the poster on screen now.
        if let m = videoMessage {
            let v = VideoStickerView(role: .preview)
            v.frame = bounds
            v.show(message: m, cid: videoCid, still: currentStill)
            return v
        }
        if isTGS, let data = bytes {
            let v = UIView(frame: bounds)
            v.isUserInteractionEnabled = false
            let copy = TGSPlayer()
            copy.frame = v.bounds
            copy.contents = player.contents   // the frame on screen now, until the copy's own arrives
            copy.set(key: player.key, source: .bytes(data), pixelBox: Self.tgsPixels, step: 1)
            v.layer.addSublayer(copy)
            copy.play()
            return v
        }
        guard animated, let data = bytes else { return nil }
        let v = UIView(frame: bounds)
        v.isUserInteractionEnabled = false
        let layer = CALayer()
        layer.frame = v.bounds
        layer.contentsGravity = .resizeAspect
        layer.contentsScale = art.contentsScale
        layer.contents = art.contents
        v.layer.addSublayer(layer)
        // Runs while the copy exists; once the menu closes and lets it go, it stops itself.
        CGAnimateImageDataWithBlock(data as CFData, nil) { [weak v, weak layer] _, image, stop in
            guard v != nil, let layer else { stop.pointee = true; return }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layer.contents = image
            CATransaction.commit()
        }
        return v
    }

    private func updatePlayback() {
        if isTGS {
            if onScreen && window != nil && !isHidden { player.play() } else { player.pause() }
            return
        }
        let want = animated && onScreen && window != nil && bytes != nil && !isHidden
        if want == playing { return }
        playing = want
        generation += want ? 0 : 1      // stopping: the running animator sees a new generation
        guard want, let data = bytes else { return }
        let gen = generation
        // Called on the main queue, one frame at a time. `stop` ends it for good; a later start makes
        // a fresh animator.
        let status = CGAnimateImageDataWithBlock(data as CFData, nil) { [weak self] _, image, stop in
            guard let self, self.generation == gen, self.playing else { stop.pointee = true; return }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            self.art.contents = image
            CATransaction.commit()
        }
        if status != noErr { playing = false }
    }

    // MARK: - Bytes

    /// Off the main actor: the file read, the download and the decrypt.
    nonisolated private static func load(_ s: Sticker, url: String?, enc: EncMeta?, cid: String, mid: String, localData: Data?) async -> Data? {
        if let localData { return localData }
        switch s.source {
        case .bundled:
            if let f = await MainActor.run(body: { StickerStore.shared.fileURL(for: s) }),
               let d = try? Data(contentsOf: f) { return d }
            // The pack does not have it (a newer pack than this build): the public copy.
            let u = url ?? StickerSend.publicURL(s)
            if let cached = await DiskImageCache.shared.rawData(for: u) { return cached }
            guard let remote = URL(string: u), remote.scheme == "https",
                  let (d, _) = try? await MediaSession.shared.data(from: remote),
                  // An animated .tgs is gzip JSON, which no image decoder reads (audit 06 F11):
                  // accepted as itself, or a newer pack's animated sticker stayed blank for good.
                  TGSSticker.isTGS(d)
                    || CGImageSourceCreateWithData(d as CFData, nil).map({ CGImageSourceGetCount($0) > 0 }) == true
            else { return nil }
            DiskImageCache.shared.storeBytes(d, for: u)
            return d
        case .mine:
            // My own, still on this phone (sent by me, or saved) — no download.
            if let f = await MainActor.run(body: { StickerStore.shared.fileURL(for: s) }),
               let d = try? Data(contentsOf: f) { return d }
            guard let u = url, !u.isEmpty else { return nil }
            if let cached = await DiskImageCache.shared.rawData(for: u) { return cached }
            // ⛔ A STICKER SEEN ONCE IS ON SCREEN AT ONCE (owner 2026-11-19: a friend's sticker sat
            // as a grey box for seconds). Every send of it carries its own sealed copy at its own
            // link, so the per-link cache missed each new message and the download ran again. The
            // sticker's own id is the second key: the same sticker in any later message is local.
            let byId = "sticker-mine:" + s.stickerId
            if !s.stickerId.isEmpty, let cached = await DiskImageCache.shared.rawData(for: byId) {
                DiskImageCache.shared.storeBytes(cached, for: u)
                return cached
            }
            // L-21: a group or channel sticker on R2 ("r2:") goes through a signed link first;
            // `via` this message when the file sits under another chat (a forward).
            guard let enc,
                  let cipher = try? await MediaSession.fieldData(u, via: (cid: cid, mid: mid)),
                  let png = await Crypto.shared.decryptBytes(cid, cipher: cipher, meta: enc),
                  let ui = UIImage(data: png)
            else { return nil }
            DiskImageCache.shared.store(ui, data: png, for: u)
            if !s.stickerId.isEmpty { DiskImageCache.shared.storeBytes(png, for: byId) }
            return png
        }
    }

    /// Frame 0, downsampled to the box, decoded now (not lazily at draw time on the main thread).
    nonisolated private static func firstFrame(_ data: Data, maxPixel: CGFloat) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixel),
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}
