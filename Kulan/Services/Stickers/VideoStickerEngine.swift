import UIKit
import ImageIO
import AVFoundation

// ⛔ WHO PLAYS, WHEN — the video sticker engine, owner 2026-12-01 ("the sticker plays in my keyboard,
// no lag, don't make mistakes"; vsticker SPEC D10, D11, 7.1 budget table, R34).
//
// Every video sticker on screen is a `VideoStickerView` (keyboard tile, Popular / search tile, chat
// bubble, long-press preview). The view always shows a still first (the 24 px mini, then the thumb or
// poster, which is frame 0 of the same file) and asks this engine for a player. The engine decides,
// a few times a second and on every change, which views may PLAY:
//   • only views on screen (at least half visible for a tile, any part for a bubble);
//   • at most `budget(role)` per role, the ones nearest the middle of the screen (tiles) or the
//     bottom (bubbles) first; a long-press preview always plays;
//   • none while the app is in the background, none in a `.critical` thermal state, none when the
//     system setting "Auto-Play Video Previews" is off (the preview still plays);
//   • fewer in Low Power Mode, a hot phone, or an older phone (the table below);
//   • frames HELD (not stopped) while a list is flung fast, released again when it slows.
// Players are pooled (`StickerStreamPlayer`), so a scroll never allocates a decoder per tile, and
// nothing on the main thread reads a file or decodes a picture.
//
// Budget (stream engine, SPEC 7.1 fallback row; the strip engine is step 2b behind `strips`):
//   | situation              | tiles | bubbles |
//   | normal                 |   8   |    4    |
//   | Low Power Mode         |   3   |    2    |
//   | thermal .serious       |   2   |    1    |
//   | thermal .critical      |   0   |    0    |
//   | <= 2 cores or < 4 GB   |   4   |    2    |
//   | Auto-Play Video off    |   0   |    0    |
//   | background             |   0   |    0    |

enum VideoStickerRole {
    case grid      // keyboard, Popular, search tiles
    case chat      // a sticker bubble in a chat
    case preview   // the long-press card: always plays, never counted
}

@MainActor
final class VideoStickerEngine {
    static let shared = VideoStickerEngine()

    /// Settings > Chats > Stickers > "Loop stickers" (on by default). Off: a sticker plays once, then
    /// shows its first frame.
    static var loopEnabled: Bool {
        get { UserDefaults.standard.object(forKey: loopKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: loopKey)
            shared.restartAll()
        }
    }
    private static let loopKey = "stickers.loop.v1"

    private let views = NSHashTable<VideoStickerView>.weakObjects()
    private var idle: [StickerStreamPlayer] = []
    private static let maxIdle = 6
    private var refreshQueued = false
    private var ticker: Timer?
    private var inBackground = false
    private var observers: [NSObjectProtocol] = []

    private enum Motion { case still, moving, fast }
    private var motion: Motion = .still
    private var lastOffset: CGFloat = 0
    private var lastTime: CFTimeInterval = 0
    private var lastScroller: ObjectIdentifier?
    /// Points per second (SPEC 7.1: hold above 1500, resume below 300).
    private static let fastSpeed: CGFloat = 1500
    private static let slowSpeed: CGFloat = 300

    private static let weakDevice: Bool = {
        ProcessInfo.processInfo.activeProcessorCount <= 2
            || ProcessInfo.processInfo.physicalMemory < 4 * 1024 * 1024 * 1024
    }()

    private init() {
        inBackground = UIApplication.shared.applicationState == .background
        let c = NotificationCenter.default
        func on(_ name: Notification.Name, _ body: @escaping @MainActor () -> Void) {
            observers.append(c.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { body() }
            })
        }
        on(UIApplication.didEnterBackgroundNotification) { [weak self] in
            self?.inBackground = true
            self?.refresh()
        }
        on(UIApplication.willEnterForegroundNotification) { [weak self] in
            self?.inBackground = false
            // The decoders may be gone after the background (SPEC test 12): every player starts again.
            self?.restartAll()
        }
        on(.NSProcessInfoPowerStateDidChange) { [weak self] in self?.setNeedsRefresh() }
        on(ProcessInfo.thermalStateDidChangeNotification) { [weak self] in self?.setNeedsRefresh() }
        on(UIAccessibility.videoAutoplayStatusDidChangeNotification) { [weak self] in self?.setNeedsRefresh() }
        on(UIApplication.didReceiveMemoryWarningNotification) { [weak self] in
            self?.idle.removeAll()
            StickerClipStore.shared.removeAll()
        }
    }

    // MARK: Budget

    func budget(for role: VideoStickerRole) -> Int {
        if role == .preview { return 1 }
        if inBackground { return 0 }
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .critical { return 0 }
        if !UIAccessibility.isVideoAutoplayEnabled { return 0 }
        var grid = 8, chat = 4
        if Self.weakDevice { grid = 4; chat = 2 }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { grid = min(grid, 3); chat = min(chat, 2) }
        if thermal == .serious { grid = min(grid, 2); chat = min(chat, 1) }
        return role == .grid ? grid : chat
    }

    // MARK: Views

    func register(_ v: VideoStickerView) {
        views.add(v)
        startTicker()
        setNeedsRefresh()
    }

    func unregister(_ v: VideoStickerView) {
        views.remove(v)
        v.detachPlayer()
        if views.count == 0 { stopTicker() }
        setNeedsRefresh()
    }

    func setNeedsRefresh() {
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async {
            MainActor.assumeIsolated { VideoStickerEngine.shared.refresh() }
        }
    }

    /// Every scroll step of a list holding video stickers (keyboard grid, Popular, search, a chat).
    /// Optional: without it the engine still follows the views 4 times a second.
    func noteScroll(_ scrollView: UIScrollView) {
        // Only a finger's scroll or its coast counts. A jump the list makes itself (the shelf strip,
        // the search field's inset, a reload) has no end event, and a "fast" read from it would hold
        // every sticker still until the next touch (perf check 2026-12-01).
        guard scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating else {
            lastTime = 0
            return
        }
        let now = CACurrentMediaTime()
        let y = scrollView.contentOffset.y + scrollView.contentOffset.x
        // A different list than the last one: its offset says nothing about this one's speed.
        let id = ObjectIdentifier(scrollView)
        if id != lastScroller { lastScroller = id; lastTime = 0 }
        let dt = now - lastTime
        let speed: CGFloat = (dt > 0 && dt < 0.5) ? abs(y - lastOffset) / CGFloat(dt) : 0
        lastOffset = y
        lastTime = now
        let next: Motion
        switch motion {
        case .fast: next = speed > Self.slowSpeed ? .fast : .still
        default: next = speed > Self.fastSpeed ? .fast : (speed > Self.slowSpeed ? .moving : .still)
        }
        if next != motion {
            motion = next
            refresh()
        }
    }

    /// The list stopped (drag ended without a flick, deceleration ended).
    func noteScrollEnded() {
        motion = .still
        lastTime = 0
        refresh()
    }

    // MARK: Players (pool)

    func takePlayer() -> StickerStreamPlayer {
        idle.popLast() ?? StickerStreamPlayer()
    }

    func giveBack(_ p: StickerStreamPlayer) {
        p.layer.removeFromSuperlayer()
        // Back in the pool only once its picture is cleared on the feed queue: handed out before
        // that, a scrolled-in tile could show the previous sticker's last frame for a beat.
        p.stop {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let e = VideoStickerEngine.shared
                    if e.idle.count < Self.maxIdle { e.idle.append(p) }
                }
            }
        }
    }

    // MARK: The decision

    private func refresh() {
        refreshQueued = false
        // A fling stopped without an end event (a list jumped mid-coast): no scroll step for a
        // moment means it is not moving, so held stickers play again.
        if motion != .still, CACurrentMediaTime() - lastTime > 0.35 {
            motion = .still
            lastTime = 0
        }
        var grid: [(VideoStickerView, CGFloat)] = []
        var chat: [(VideoStickerView, CGFloat)] = []
        var anyVideo = false
        for v in views.allObjects {
            if v.wantsToPlay { anyVideo = true }
            guard v.wantsToPlay, let place = v.placeOnScreen() else { v.detachPlayer(); continue }
            switch v.role {
            case .preview: v.allowPlay(hold: false)
            case .grid:
                if place.fraction >= 0.5 { grid.append((v, place.distance)) } else { v.detachPlayer() }
            case .chat:
                if place.fraction > 0 { chat.append((v, place.distance)) } else { v.detachPlayer() }
            }
        }
        let hold = motion == .fast
        for (list, role) in [(grid, VideoStickerRole.grid), (chat, VideoStickerRole.chat)] {
            let n = budget(for: role)
            let ranked = list.sorted { $0.1 < $1.1 }
            for (i, e) in ranked.enumerated() {
                if i < n { e.0.allowPlay(hold: hold) } else { e.0.detachPlayer() }
            }
        }
        // The 4-a-second look runs only while some view on a window holds a video sticker (a chat
        // or a keyboard of still stickers wakes nothing). `show` asks for a refresh, which starts it.
        if anyVideo { startTicker() } else { stopTicker() }
    }

    /// Loop setting changed, back from the background, a decoder failed: every playing view starts
    /// its clip again (the poster shows meanwhile).
    func restartAll() {
        for v in views.allObjects { v.detachPlayer() }
        setNeedsRefresh()
    }

    private func startTicker() {
        guard ticker == nil else { return }
        let t = Timer(timeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated { VideoStickerEngine.shared.refresh() }
        }
        RunLoop.main.add(t, forMode: .common)   // runs while a list scrolls
        ticker = t
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }
}

// MARK: - The view

/// A video sticker on screen: mini -> still -> moving picture, rounded 22% (SPEC D2). Cheap to
/// configure on a scroll (no file read, no decode on the main thread). Plays only when the engine says.
///
/// Use: `let v = VideoStickerView(role: .grid)`; `v.show(sticker:)` (keyboard / Popular / search) or
/// `v.show(message:cid:)` (bubble); `v.clear()` in prepareForReuse. A still sticker given to it is
/// drawn as its still and never asks for a player.
final class VideoStickerView: UIView {
    let role: VideoStickerRole

    private let miniView = UIImageView()
    private let stillView = UIImageView()
    private let videoHost = UIView()
    private var player: StickerStreamPlayer?
    private var clip: StickerClip?

    private enum Source: Equatable {
        case sticker(Sticker)
        case message(id: String, cid: String)
    }
    private var source: Source?
    private var message: Message?
    private var isVideo = false
    private var loadTask: Task<Void, Never>?
    private var stillTask: Task<Void, Never>?
    private var clipURL: URL?
    private var resolving = false
    private var generation = 0

    init(role: VideoStickerRole) {
        self.role = role
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        layer.cornerCurve = .continuous
        clipsToBounds = true
        for v in [miniView, stillView] {
            v.contentMode = .scaleAspectFill
            v.clipsToBounds = true
            addSubview(v)
        }
        miniView.layer.minificationFilter = .linear
        miniView.layer.magnificationFilter = .linear   // a soft blow-up of the 24 px picture
        videoHost.isUserInteractionEnabled = false
        videoHost.backgroundColor = .clear
        addSubview(videoHost)
        isAccessibilityElement = true
        accessibilityTraits = .image
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(bounds.width, bounds.height)
        layer.cornerRadius = isVideo ? side * VideoStickerSpec.cornerFraction : 0
        miniView.frame = bounds
        stillView.frame = bounds
        videoHost.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        player?.layer.frame = videoHost.bounds
        CATransaction.commit()
    }

    // MARK: Configure

    /// A sticker from my stickers, Popular or search.
    func show(sticker s: Sticker) {
        if case .sticker(let cur)? = source, cur.id == s.id { return }
        reset()
        source = .sticker(s)
        isVideo = s.isVideo
        accessibilityLabel = Self.voiceLabel(emoji: s.emoji, moving: s.isVideo)
        miniView.image = StickerMediaCache.shared.mini(s.mini)
        let px = pixelSide
        let gen = generation
        stillTask = Task { @MainActor [weak self] in
            let img = await StickerMediaCache.shared.still(for: s, small: px <= 200, pixels: px)
            guard let self, self.generation == gen, let img else { return }
            self.stillView.image = img
            self.miniView.image = nil
        }
        setNeedsLayout()
        VideoStickerEngine.shared.setNeedsRefresh()
    }

    /// A sticker message (chat bubble). `still` = the picture the bubble already has (its poster), if any.
    func show(message m: Message, cid: String, still: UIImage? = nil) {
        if case .message(let id, let c)? = source, id == m.id, c == cid, message?.stickerWire == m.stickerWire {
            if let still, stillView.image == nil { stillView.image = still }
            return
        }
        reset()
        source = .message(id: m.id, cid: cid)
        message = m
        isVideo = m.stickerWire?.isVideo == true
        accessibilityLabel = Self.voiceLabel(emoji: m.stickerEmoji ?? "", moving: isVideo)
        if let still {
            stillView.image = still
        } else {
            miniView.image = StickerMediaCache.shared.mini(m.stickerWire?.mini)
            if let s = m.sticker {
                let px = pixelSide
                let gen = generation
                stillTask = Task { @MainActor [weak self] in
                    let img = await Self.messageStill(m, sticker: s, cid: cid, pixels: px)
                    guard let self, self.generation == gen, let img else { return }
                    self.stillView.image = img
                    self.miniView.image = nil
                }
            }
        }
        setNeedsLayout()
        VideoStickerEngine.shared.setNeedsRefresh()
    }

    /// The bubble's poster arrived later (its own loader): shown under the video.
    func setStill(_ image: UIImage?) {
        stillView.image = image
        if image != nil { miniView.image = nil }
    }

    /// prepareForReuse / the row went away.
    func clear() {
        reset()
        accessibilityLabel = nil
    }

    private func reset() {
        generation += 1
        loadTask?.cancel(); loadTask = nil
        stillTask?.cancel(); stillTask = nil
        detachPlayer()
        source = nil
        message = nil
        clip = nil
        clipURL = nil
        resolving = false
        isVideo = false
        miniView.image = nil
        stillView.image = nil
    }

    private var pixelSide: CGFloat {
        let side = max(bounds.width, bounds.height, role == .chat ? 160 : 70)
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 2
        return side * min(scale, 2)
    }

    static func voiceLabel(emoji: String, moving: Bool) -> String {
        var parts = ["Sticker"]
        if !emoji.isEmpty { parts.append(emoji) }
        if moving { parts.append("moving") }
        return parts.joined(separator: ", ")
    }

    // MARK: Engine side

    var wantsToPlay: Bool { isVideo && source != nil && window != nil }

    /// Share of it on screen (inside every clipping parent) and its distance to the point its role
    /// cares about (middle of the window for tiles, bottom for bubbles). nil = not visible at all.
    func placeOnScreen() -> (fraction: CGFloat, distance: CGFloat)? {
        guard let window, bounds.width > 0, bounds.height > 0, !isHidden else { return nil }
        var visible = convert(bounds, to: window)
        let full = visible
        var v: UIView? = superview
        while let cur = v {
            if cur.isHidden || cur.alpha < 0.01 { return nil }
            if cur.clipsToBounds { visible = visible.intersection(cur.convert(cur.bounds, to: window)) }
            if visible.isNull || visible.isEmpty { return nil }
            v = cur.superview
        }
        visible = visible.intersection(window.bounds)
        guard !visible.isNull, !visible.isEmpty else { return nil }
        let fraction = (visible.width * visible.height) / max(1, full.width * full.height)
        let distance: CGFloat
        switch role {
        case .chat: distance = abs(window.bounds.maxY - full.maxY)
        default:
            let dx = full.midX - window.bounds.midX, dy = full.midY - window.bounds.midY
            distance = (dx * dx + dy * dy).squareRoot()
        }
        return (fraction, distance)
    }

    /// The engine lets it play (`hold`: keep the current frame, a fast fling is on).
    func allowPlay(hold: Bool) {
        if let player {
            if hold { player.pause() } else { player.resume() }
            return
        }
        guard !hold else { return }
        if let clip {
            attach(clip)
            return
        }
        resolveClip()
    }

    /// The engine takes the player back (off screen, over budget, background).
    func detachPlayer() {
        guard let p = player else { return }
        player = nil
        VideoStickerEngine.shared.giveBack(p)
    }

    private func attach(_ clip: StickerClip) {
        let p = VideoStickerEngine.shared.takePlayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        p.layer.frame = videoHost.bounds
        videoHost.layer.addSublayer(p.layer)
        CATransaction.commit()
        player = p
        p.play(clip, loops: VideoStickerEngine.loopEnabled || role == .preview)
    }

    /// Finds the MP4 (cache, download, decrypt: StickerMediaCache) and its samples (StickerClipStore),
    /// off the main thread, once. Then asks the engine again.
    private func resolveClip() {
        guard !resolving, let source else { return }
        resolving = true
        let gen = generation
        let msg = message
        loadTask = Task { @MainActor [weak self] in
            let url: URL?
            switch source {
            case .sticker(let s): url = await StickerMediaCache.shared.videoFile(for: s)
            case .message(_, let cid):
                if let msg { url = await StickerMediaCache.shared.videoFile(for: msg, cid: cid) } else { url = nil }
            }
            guard let url else {
                // A still for now (offline, broken). The cache lets a failed fetch be tried again
                // after 60 s; then this tile asks again by itself instead of staying a still until
                // the row is rebuilt (deep check L2).
                try? await Task.sleep(nanoseconds: 61_000_000_000)
                guard let self, !Task.isCancelled, self.generation == gen else { return }
                self.resolving = false
                VideoStickerEngine.shared.setNeedsRefresh()
                return
            }
            let clip = await StickerClipStore.shared.clip(url)
            guard let self, self.generation == gen, let clip else { return }
            self.clipURL = url
            self.clip = clip
            VideoStickerEngine.shared.setNeedsRefresh()
        }
    }

    /// The still of a sticker message: my own file, the public poster, or the sealed poster opened
    /// with the message's key (the same bytes the bubble's own loader caches).
    private static func messageStill(_ m: Message, sticker s: Sticker, cid: String, pixels: CGFloat) async -> UIImage? {
        if s.isPublic || (s.source == .mine && m.authorId == ChatService.uid),
           let img = await StickerMediaCache.shared.still(for: s, small: false, pixels: pixels) {
            return img
        }
        var bytes = await StickerSend.minePNG(m, cid: cid)
        if bytes == nil { bytes = await publicBytes(m) }
        guard let data = bytes else { return nil }
        return await Task.detached(priority: .utility) { () -> UIImage? in
            guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(32, min(pixels, 1024)),
            ]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary).map { UIImage(cgImage: $0) }
        }.value
    }

    private static func publicBytes(_ m: Message) async -> Data? {
        guard let u = m.imageUrl, u.hasPrefix("https://") else { return nil }
        if let d = await DiskImageCache.shared.rawData(for: u) { return d }
        guard let d = try? await MediaSession.fieldData(u), d.count <= 512 * 1024 else { return nil }
        DiskImageCache.shared.storeBytes(d, for: u)
        return d
    }

    // MARK: Lifecycle

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            VideoStickerEngine.shared.unregister(self)
        } else {
            VideoStickerEngine.shared.register(self)
        }
    }
}
