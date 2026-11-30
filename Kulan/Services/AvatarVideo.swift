import Foundation
import SwiftUI
import UIKit
import AVFoundation
import FirebaseAuth
import FirebaseStorage
import FirebaseFunctions

/// FARIIN PLUS `animatedAvatar`: A SHORT VIDEO AS THE PROFILE PICTURE (owner 2026-11-19).
///
/// The person picks a video in Edit Profile > Edit Photo > Add a Photo > Choose Video. The app makes
/// a square clip of at most 10 seconds, no sound, 480 x 480 H.264 mp4 (`AvatarVideoMaker`), and its
/// first frame. The FRAME becomes the ordinary profile photo through the normal photo path, so every
/// list, every old app and every person who never sees the video still sees that picture.
///
/// The clip goes to the account's own transfer/<uid>/avatar-<ms>/video.mp4 and the server callable
/// `plusAvatarVideo` (functions-admin) checks it, moves it to profiles/<uid>-video.mp4 and writes
/// users/{uid}.avatarVideo = { v, on }. Only the server writes either (firestore.rules lists the
/// field server-only; no client may write that file), and only for an account allowed to see Plus
/// with the feature on. The profiles read rule decides who may fetch the file: the people who may
/// see the photo.
///
/// WHERE IT PLAYS: the profile page header and the chat header, muted and looping, over the still.
/// And since 2026-11-20 (owner) the chat-list rows too, through `ListAvatarVideos`, which keeps that
/// cheap: at most 4 players, on-screen rows only, nothing new while scrolling, the still in Low
/// Power Mode and with Reduce Motion. Viewers may be anyone; they see a moving picture and nothing
/// of Plus.
///
/// PLUS ENDING: the server turns `on` off, the still stays, nothing is deleted. The app plays only
/// while `on` is true, so it needs no Plus answer of its own about anybody.
struct AvatarVideo: Equatable, Hashable {
    /// When it was set (ms). Names the cached copy, so a new video is fetched once.
    let v: Int64
    let on: Bool

    init?(_ raw: Any?) {
        guard let d = raw as? [String: Any], let n = d["v"] as? NSNumber, n.int64Value > 0 else { return nil }
        v = n.int64Value
        on = (d["on"] as? Bool) ?? false
    }

    init(v: Int64, on: Bool) {
        self.v = v
        self.on = on
    }

    static func storagePath(_ uid: String) -> String { "profiles/\(uid)-video.mp4" }

    /// The server's own ceiling (functions-admin lib/plus.js AV_MAX_BYTES).
    static let maxBytes = 3 * 1024 * 1024
    static let maxSeconds: Double = 10
}

// MARK: - Who has one

/// uid -> their avatarVideo, filled from every users document the app reads (`ProfileStore.indexed`)
/// and from my own live profile listener. A big view asks `playable(uid)` while it draws; a person
/// never read yet is fetched once (at most every 10 minutes).
@MainActor @Observable
final class AvatarVideoIndex {
    static let shared = AvatarVideoIndex()

    private(set) var videos: [String: AvatarVideo] = [:]
    @ObservationIgnored private var known: Set<String> = []
    @ObservationIgnored private var askedAt: [String: Date] = [:]

    /// From any thread: the raw `avatarVideo` value of a users document (nil when it has none).
    nonisolated static func record(uid: String, raw: Any?) {
        record(uid: uid, video: AvatarVideo(raw))
    }

    /// From any thread: a profile's already decoded value.
    nonisolated static func record(uid: String, video: AvatarVideo?) {
        guard !uid.isEmpty else { return }
        Task { @MainActor in shared.set(uid, video) }
    }

    func set(_ uid: String, _ video: AvatarVideo?) {
        known.insert(uid)
        if videos[uid] != video { videos[uid] = video }
    }

    /// The video that should play for `uid` now, or nil (none, or turned off).
    func playable(_ uid: String) -> AvatarVideo? {
        // The Plus feature previews' sample people have no clip and are never asked about.
        guard !uid.isEmpty, !uid.contains("/"), !PlusPreviewPeople.isSample(uid) else { return nil }
        if !known.contains(uid) { want(uid) }
        guard let v = videos[uid], v.on else { return nil }
        return v
    }

    /// Mine, on or off: Edit Profile needs to know there is one to take down.
    func mine() -> AvatarVideo? {
        guard let uid = Auth.auth().currentUser?.uid else { return nil }
        return videos[uid]
    }

    private func want(_ uid: String) {
        if let t = askedAt[uid], Date().timeIntervalSince(t) < 600 { return }
        askedAt[uid] = Date()
        Task { _ = await ProfileStore.shared.fetch(uid) }   // `indexed` records the answer
    }

    /// Sign-out.
    func clear() {
        videos = [:]
        known = []
        askedAt = [:]
        AvatarVideoCache.wipe()
    }
}

// MARK: - Files on this phone

/// The clips, fetched through the Storage rules with the signed-in SDK (no public link exists) and
/// kept in Caches/avatar-videos as <uid>-<v>.mp4. A newer one replaces the older.
actor AvatarVideoCache {
    static let shared = AvatarVideoCache()

    private var inFlight: [String: Task<URL?, Never>] = [:]
    private var failedAt: [String: Date] = [:]

    static var folder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("avatar-videos", isDirectory: true)
    }

    static func fileURL(uid: String, v: Int64) -> URL {
        folder.appendingPathComponent("\(uid)-\(v).mp4")
    }

    /// Drops every older clip of this person.
    private static func dropOlder(uid: String, keeping name: String) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return }
        for n in names where n.hasPrefix(uid + "-") && n != name {
            try? fm.removeItem(at: folder.appendingPathComponent(n))
        }
    }

    /// The local file of this clip, fetching it when needed. nil when it cannot be read (not allowed,
    /// offline, gone); a failure is not asked again for 30 seconds.
    func file(uid: String, v: Int64) async -> URL? {
        let url = Self.fileURL(uid: uid, v: v)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let key = url.lastPathComponent
        if let t = failedAt[key], Date().timeIntervalSince(t) < 30 { return nil }
        if let running = inFlight[key] { return await running.value }
        let task = Task<URL?, Never> {
            let ref = Storage.storage().reference().child(AvatarVideo.storagePath(uid))
            guard let data = try? await ref.data(maxSize: Int64(AvatarVideo.maxBytes + 512 * 1024)),
                  !data.isEmpty else { return nil }
            try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            Self.dropOlder(uid: uid, keeping: key)
            do { try data.write(to: url, options: .atomic) } catch { return nil }
            return url
        }
        inFlight[key] = task
        let out = await task.value
        inFlight[key] = nil
        if out == nil { failedAt[key] = Date() } else { failedAt[key] = nil }
        return out
    }

    /// My own new clip, already on this phone: copied in so it plays without a download.
    static func seed(uid: String, v: Int64, from local: URL) {
        let url = fileURL(uid: uid, v: v)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        dropOlder(uid: uid, keeping: url.lastPathComponent)
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.copyItem(at: local, to: url)
    }

    static func wipe() {
        try? FileManager.default.removeItem(at: folder)
    }
}

// MARK: - Playing

/// A muted, looping clip that fades in over the still once its first frame is ready, and is fully
/// transparent until then (and whenever there is nothing to play), so the photo under it always
/// shows. Pauses off screen and in the background.
final class AvatarVideoPlayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    private var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var readyObservation: NSKeyValueObservation?
    private var loadTask: Task<Void, Never>?
    private var loadedKey: String?
    private var observers: [NSObjectProtocol] = []

    /// POSTER MODE: fraction of the height where the clip starts to blur; nil = shown whole and sharp.
    ///
    /// The poster's photo blur is a Metal shader, and a UIKit view cannot be drawn through one
    /// (SwiftUI paints its yellow "cannot render" box with the red no-entry sign there instead). So the
    /// clip blurs ITSELF here, with a UIKit blur on top of the player layer, which does work over
    /// video. The clip then covers the whole poster, sharp above this point and blurred below it: the
    /// same moving picture all the way down. It used to fade out onto the blurred still instead, and
    /// the still is a different moment of the clip, so its shapes showed under the name (owner
    /// 2026-11-20).
    ///
    /// The blur's strength ramps in through a gradient mask, from nothing here to full half way to
    /// the bottom: a cross-fade between the sharp and the blurred clip, which reads as a blur that
    /// grows.
    var blurStart: CGFloat? {
        didSet {
            guard blurStart != oldValue else { return }
            setNeedsLayout()
        }
    }
    private var blurView: UIVisualEffectView?
    private var blurMaskView: GradientMaskView?

    /// Play nothing (the still stays) under Reduce Motion or Low Power Mode, and follow either switch
    /// while on screen. The poster sets it; the small circles keep their old behaviour.
    var stillWhenReducedMotion = false {
        didSet {
            guard stillWhenReducedMotion != oldValue else { return }
            applyMotionSettings()
        }
    }

    /// Told `true` once a frame of the clip covers the view and `false` once it no longer does, so
    /// the owner can hide the still under it (it must never show through). Always called on a later
    /// main-queue turn, never inside a SwiftUI update.
    var onShowingChange: ((Bool) -> Void)?
    private var showingFrame = false

    /// What was last asked for, so a clip held back for Reduce Motion can start once it is off.
    private enum Request {
        case remote(uid: String?, video: AvatarVideo?)
        case local(URL?)
    }
    private var lastRequest: Request?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        clipsToBounds = true
        alpha = 0
        playerLayer.videoGravity = .resizeAspectFill
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            self?.player?.pause()
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            guard let self, self.window != nil else { return }
            self.player?.play()
        })
        // Posted on any thread; `.main` brings it here.
        observers.append(center.addObserver(forName: .NSProcessInfoPowerStateDidChange,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyMotionSettings() }
        })
        observers.append(center.addObserver(forName: UIAccessibility.reduceMotionStatusDidChangeNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyMotionSettings() }
        })
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    private var motionHeldBack: Bool {
        stillWhenReducedMotion
            && (ProcessInfo.processInfo.isLowPowerModeEnabled || UIAccessibility.isReduceMotionEnabled)
    }

    /// Stop for Reduce Motion / Low Power, or start again what was asked for once both are off.
    private func applyMotionSettings() {
        if motionHeldBack {
            stop(keepRequest: true)
            return
        }
        switch lastRequest {
        case .remote(let uid, let video)?: show(uid: uid, video: video)
        case .local(let file)?: show(file: file)
        case nil: break
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let start = blurStart else {
            if let b = blurView {
                b.removeFromSuperview()
                blurView = nil
                blurMaskView = nil
            }
            return
        }
        let blur: UIVisualEffectView
        let mask: GradientMaskView
        if let b = blurView, let m = blurMaskView {
            blur = b
            mask = m
        } else {
            // A system material, not a bare radius: it follows light and dark, and the page-colour
            // veil the poster lays over the bottom takes it the rest of the way to the page.
            blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
            blur.isUserInteractionEnabled = false
            mask = GradientMaskView(frame: .zero)
            // The view `mask`, never `layer.mask`: a layer mask on an effect view breaks its blur.
            blur.mask = mask
            addSubview(blur)
            blurView = blur
            blurMaskView = mask
        }
        let s = max(0, min(1, start))
        let full = min(1, s + max(0.05, (1 - s) * 0.5))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        blur.frame = bounds
        mask.frame = blur.bounds
        mask.gradient.colors = [UIColor.clear.cgColor, UIColor.clear.cgColor,
                                UIColor.black.cgColor, UIColor.black.cgColor]
        mask.gradient.locations = [0, NSNumber(value: Double(s)), NSNumber(value: Double(full)), 1]
        CATransaction.commit()
    }

    /// Someone's video, fetched when needed. nil (or `on == false`) shows nothing, so the still stays.
    func show(uid: String?, video: AvatarVideo?) {
        lastRequest = .remote(uid: uid, video: video)
        guard let uid, !uid.isEmpty, let video, video.on else { stop(); return }
        guard !motionHeldBack else { stop(keepRequest: true); return }
        let key = "\(uid)-\(video.v)"
        guard key != loadedKey else { return }
        stop(keepRequest: true)
        loadedKey = key
        loadTask = Task { @MainActor [weak self] in
            let url = await AvatarVideoCache.shared.file(uid: uid, v: video.v)
            guard !Task.isCancelled, let self, self.loadedKey == key else { return }
            guard let url else { self.loadedKey = nil; return }   // asked again on the next update
            self.start(url)
        }
    }

    /// A clip already on this phone (Edit Profile, before Save).
    func show(file: URL?) {
        lastRequest = .local(file)
        guard let file else { stop(); return }
        guard !motionHeldBack else { stop(keepRequest: true); return }
        let key = "file:" + file.path
        guard key != loadedKey else { return }
        stop(keepRequest: true)
        loadedKey = key
        start(file)
    }

    private func start(_ url: URL) {
        let item = AVPlayerItem(url: url)
        let p = AVQueuePlayer()
        p.isMuted = true
        p.preventsDisplaySleepDuringVideoPlayback = false
        p.allowsExternalPlayback = false
        looper = AVPlayerLooper(player: p, templateItem: item)
        player = p
        playerLayer.player = p
        readyObservation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async {
                guard let self, self.player === p else { return }
                if self.blurStart != nil {
                    // Poster: at once, no fade. Fading a parent of a UIKit blur draws the blur wrong
                    // while it fades, and the still under it is this clip's first frame anyway.
                    self.alpha = 1
                    self.setShowing(true)
                } else {
                    UIView.animate(withDuration: 0.25, animations: { self.alpha = 1 }, completion: { _ in
                        guard self.player === p else { return }
                        self.setShowing(true)
                    })
                }
            }
        }
        if window != nil { p.play() }
    }

    func stop() { stop(keepRequest: false) }

    private func stop(keepRequest: Bool) {
        if !keepRequest { lastRequest = nil }
        loadTask?.cancel()
        loadTask = nil
        loadedKey = nil
        readyObservation = nil
        looper?.disableLooping()
        looper = nil
        player?.pause()
        player = nil
        playerLayer.player = nil
        alpha = 0
        setShowing(false)
    }

    private func setShowing(_ on: Bool) {
        guard on != showingFrame else { return }
        showingFrame = on
        guard let report = onShowingChange else { return }
        DispatchQueue.main.async { report(on) }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { player?.pause() } else { player?.play() }
    }
}

/// A plain view whose layer is a gradient, used as an effect view's `mask`.
final class GradientMaskView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    var gradient: CAGradientLayer { layer as! CAGradientLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        gradient.startPoint = CGPoint(x: 0.5, y: 0)
        gradient.endPoint = CGPoint(x: 0.5, y: 1)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// SwiftUI: the clip over a still, clipped by whoever places it. Draws nothing until it has a frame.
struct AvatarVideoLayer: UIViewRepresentable {
    var uid: String? = nil
    var video: AvatarVideo? = nil
    /// A local clip instead (Edit Profile preview). Wins over `uid`/`video`.
    var file: URL? = nil
    /// See `AvatarVideoPlayerView.blurStart`.
    var blurStart: CGFloat? = nil
    /// See `AvatarVideoPlayerView.stillWhenReducedMotion`.
    var stillWhenReducedMotion = false
    /// See `AvatarVideoPlayerView.onShowingChange`.
    var onShowingChange: ((Bool) -> Void)? = nil

    func makeUIView(context: Context) -> AvatarVideoPlayerView { AvatarVideoPlayerView(frame: .zero) }

    func updateUIView(_ view: AvatarVideoPlayerView, context: Context) {
        view.onShowingChange = onShowingChange
        view.blurStart = blurStart
        view.stillWhenReducedMotion = stillWhenReducedMotion
        if let file { view.show(file: file) } else { view.show(uid: uid, video: video) }
    }

    static func dismantleUIView(_ view: AvatarVideoPlayerView, coordinator: ()) { view.stop() }
}

// MARK: - Small pictures in lists

/// The chat list's round photos that may move (owner 2026-11-20: a video picture showed a still in
/// the list). One coordinator decides, for every list clip at once, which may hold a player:
///
/// - only views in a window, not hidden, and on screen; a cell leaving the screen or being reused
///   lets its player go (`release(inside:)` from the cell, `didMoveToWindow` for the rest);
/// - at most `maxPlaying`, the most visible first, then the highest on screen;
/// - SCROLLING: the players already running keep running while the list moves at an ordinary pace
///   (a 480 x 480 H.264 clip decodes on the hardware decoder, which costs the main thread nothing),
///   but no NEW player is made until the list is nearly still, because making one (item, looper,
///   layer) is the part that runs on the main thread. A fast flick pauses them all: the rows are a
///   blur and pausing keeps the frame, so nothing flashes;
/// - in the background they pause; in Low Power Mode or with Reduce Motion every player goes and the
///   still shows (and no clip is downloaded for the list).
///
/// The file comes from `AvatarVideoCache`, the same one the chat header and profile use, so a person
/// is fetched once whichever screen asks first.
@MainActor
final class ListAvatarVideos {
    static let shared = ListAvatarVideos()

    static let maxPlaying = 4
    /// Points per second. Above `fastSpeed` everything pauses; below `startSpeed` new players may start.
    static let fastSpeed: CGFloat = 1200
    static let startSpeed: CGFloat = 250

    private enum Motion { case still, moving, fast }

    private let views = NSHashTable<ListAvatarVideoView>.weakObjects()
    private var motion: Motion = .still
    /// The list holding these views is flung fast now (read by the chat list's channel prewarm).
    var isMovingFast: Bool { motion == .fast }
    private var lastOffset: CGFloat = 0
    private var lastTime: CFTimeInterval = 0
    private var lastRefresh: CFTimeInterval = 0
    private var refreshQueued = false
    private var inBackground = false
    private var observers: [NSObjectProtocol] = []

    private init() {
        inBackground = UIApplication.shared.applicationState == .background
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                ListAvatarVideos.shared.inBackground = true
                ListAvatarVideos.shared.refresh()
            }
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                ListAvatarVideos.shared.inBackground = false
                ListAvatarVideos.shared.setNeedsRefresh()
            }
        })
        // Posted on any thread; `.main` brings it here.
        observers.append(center.addObserver(forName: .NSProcessInfoPowerStateDidChange,
                                            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ListAvatarVideos.shared.setNeedsRefresh() }
        })
        observers.append(center.addObserver(forName: UIAccessibility.reduceMotionStatusDidChangeNotification,
                                            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ListAvatarVideos.shared.setNeedsRefresh() }
        })
    }

    func register(_ view: ListAvatarVideoView) {
        views.add(view)
        setNeedsRefresh()
    }

    func unregister(_ view: ListAvatarVideoView) {
        views.remove(view)
        setNeedsRefresh()
    }

    /// A cell going off screen or being reused: its clip lets the player go at once.
    func release(inside container: UIView) {
        for v in views.allObjects where v.isDescendant(of: container) { v.release() }
        setNeedsRefresh()
    }

    /// Every scroll step of a list holding these views.
    func noteScroll(_ scrollView: UIScrollView) {
        let now = CACurrentMediaTime()
        let y = scrollView.contentOffset.y
        let dt = now - lastTime
        let speed: CGFloat = (dt > 0 && dt < 0.5) ? abs(y - lastOffset) / CGFloat(dt) : 0
        lastOffset = y
        lastTime = now
        let next: Motion
        switch motion {
        // Hysteresis, so one uneven frame does not flip players on and off.
        case .fast: next = speed > Self.fastSpeed / 2 ? .fast : (speed < Self.startSpeed ? .still : .moving)
        default: next = speed > Self.fastSpeed ? .fast : (speed < Self.startSpeed ? .still : .moving)
        }
        if next != motion {
            motion = next
            refresh()
        } else if now - lastRefresh > 0.25 {
            refresh()   // rows came on screen or left it
        }
    }

    /// The list stopped (drag ended with no flick, deceleration ended, scroll-to-top).
    func noteScrollEnded() {
        motion = .still
        lastTime = 0
        refresh()
    }

    func setNeedsRefresh() {
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async {
            MainActor.assumeIsolated { ListAvatarVideos.shared.refresh() }
        }
    }

    private func refresh() {
        refreshQueued = false
        lastRefresh = CACurrentMediaTime()
        let all = views.allObjects
        if ProcessInfo.processInfo.isLowPowerModeEnabled || UIAccessibility.isReduceMotionEnabled {
            for v in all { v.release() }
            return
        }
        if inBackground {
            for v in all { v.pause() }
            return
        }
        var ranked: [(view: ListAvatarVideoView, shown: CGFloat, top: CGFloat)] = []
        for v in all {
            guard v.hasClip, let place = v.onScreen() else { v.release(); continue }
            ranked.append((v, place.fraction, place.top))
        }
        ranked.sort { $0.shown != $1.shown ? $0.shown > $1.shown : $0.top < $1.top }
        for (i, e) in ranked.enumerated() {
            if i >= Self.maxPlaying {
                e.view.release()
            } else {
                switch motion {
                case .fast: e.view.pause()
                case .moving: e.view.resume()
                case .still: e.view.activate()
                }
            }
        }
    }
}

/// One list row's clip: transparent until its first frame is ready, then fades in over the still
/// (which is that same first frame). Holds a player only while `ListAvatarVideos` lets it.
final class ListAvatarVideoView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    private var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    private var uid: String?
    private var video: AvatarVideo?
    private var fileURL: URL?
    private var loading: Task<Void, Never>?
    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var readyObservation: NSKeyValueObservation?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        clipsToBounds = true
        alpha = 0
        playerLayer.videoGravity = .resizeAspectFill
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = min(bounds.width, bounds.height) / 2
    }

    var hasClip: Bool { uid != nil && video?.on == true }

    /// Whose clip this is; nil shows nothing. The same clip again changes nothing.
    func show(uid: String?, video: AvatarVideo?) {
        guard uid != self.uid || video != self.video else { return }
        release()
        loading?.cancel()
        loading = nil
        fileURL = nil
        self.uid = uid
        self.video = video
        ListAvatarVideos.shared.setNeedsRefresh()
    }

    /// Where it is: the share of it on screen and its top, or nil when it cannot be seen at all.
    func onScreen() -> (fraction: CGFloat, top: CGFloat)? {
        guard let window, bounds.width > 0, bounds.height > 0 else { return nil }
        var v: UIView? = self
        while let cur = v {
            if cur.isHidden || (cur !== self && cur.alpha < 0.01) { return nil }
            v = cur.superview
        }
        let r = convert(bounds, to: window)
        let seen = r.intersection(window.bounds)
        guard !seen.isNull, seen.width > 0, seen.height > 0 else { return nil }
        return ((seen.width * seen.height) / (r.width * r.height), r.minY)
    }

    /// Plays, making the player (and fetching the file) when needed.
    func activate() {
        if let p = player {
            if p.rate == 0 { p.play() }
            return
        }
        if let url = fileURL {
            start(url)
            return
        }
        guard loading == nil, let uid, let video, video.on else { return }
        let v = video.v
        loading = Task { @MainActor [weak self] in
            let url = await AvatarVideoCache.shared.file(uid: uid, v: v)
            guard !Task.isCancelled, let self, self.uid == uid, self.video?.v == v else { return }
            self.loading = nil
            self.fileURL = url
            if url != nil { ListAvatarVideos.shared.setNeedsRefresh() }
        }
    }

    /// Plays a player it already has; makes nothing new.
    func resume() {
        if let p = player, p.rate == 0 { p.play() }
    }

    /// Holds the frame it shows.
    func pause() {
        player?.pause()
    }

    /// Lets the player go; the still under it shows. The file stays known for next time.
    func release() {
        guard player != nil || alpha > 0 else { return }
        readyObservation = nil
        looper?.disableLooping()
        looper = nil
        player?.pause()
        player = nil
        playerLayer.player = nil
        alpha = 0
    }

    private func start(_ url: URL) {
        let item = AVPlayerItem(url: url)
        let p = AVQueuePlayer()
        p.isMuted = true
        p.preventsDisplaySleepDuringVideoPlayback = false
        p.allowsExternalPlayback = false
        looper = AVPlayerLooper(player: p, templateItem: item)
        player = p
        playerLayer.player = p
        readyObservation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async {
                guard let self, self.player === p else { return }
                UIView.animate(withDuration: 0.25) { self.alpha = 1 }
            }
        }
        p.play()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            release()
            ListAvatarVideos.shared.unregister(self)
        } else {
            ListAvatarVideos.shared.register(self)
        }
    }
}

/// SwiftUI: a list row's clip over its still, round. Draws nothing until it has a frame.
struct ListAvatarVideoLayer: UIViewRepresentable {
    let uid: String
    let video: AvatarVideo

    func makeUIView(context: Context) -> ListAvatarVideoView { ListAvatarVideoView(frame: .zero) }

    func updateUIView(_ view: ListAvatarVideoView, context: Context) {
        view.show(uid: uid, video: video)
    }

    static func dismantleUIView(_ view: ListAvatarVideoView, coordinator: ()) {
        view.show(uid: nil, video: nil)
    }
}

// MARK: - Making the clip

/// Square, at most 10 seconds, no sound, 480 x 480 H.264 mp4, plus its first frame as the still.
/// The square and the time window are the ones chosen in `AvatarVideoEditor`; without them it is the
/// centred square from the start. The phone makes the finished clip: the server stores the bytes as
/// they come and never crops or trims.
enum AvatarVideoMaker {
    struct Clip {
        let file: URL
        let still: UIImage
    }

    enum MakeError: Error { case unreadable, tooShort, tooLarge }

    static let side: CGFloat = 480

    static func duration(of url: URL) async -> Double {
        (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
    }

    /// `range` is in the source's own seconds (cut to 10 s). `crop` is the chosen square as fractions
    /// of the picture as it is SHOWN (rotation applied): x, y, width, height all 0...1.
    static func make(from source: URL, range chosen: CMTimeRange? = nil, crop: CGRect? = nil) async throws -> Clip {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw MakeError.unreadable }
        let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
        let total = try await asset.load(.duration).seconds
        guard total.isFinite, total > 0 else { throw MakeError.unreadable }
        let start = chosen.map { $0.start.seconds } ?? 0
        let wanted = chosen.map { $0.duration.seconds } ?? AvatarVideo.maxSeconds
        // The editor's times are rounded to 1/600 s on the way here, and a file's length need not be a
        // whole number of those. So the start never lands closer than 0.5 s to the end, and the
        // shortest window is allowed a couple of milliseconds of that rounding.
        let begin = max(0, min(start.isFinite ? start : 0, total - min(0.5, total)))
        let length = min(AvatarVideo.maxSeconds, total - begin, wanted.isFinite ? wanted : AvatarVideo.maxSeconds)
        guard length >= 0.5 - 0.002 else { throw MakeError.tooShort }
        let range = CMTimeRange(start: CMTime(seconds: begin, preferredTimescale: 600),
                                duration: CMTime(seconds: length, preferredTimescale: 600))

        // The picture only: no sound track is carried over.
        let comp = AVMutableComposition()
        guard let videoTrack = comp.addMutableTrack(withMediaType: .video,
                                                    preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw MakeError.unreadable }
        try videoTrack.insertTimeRange(range, of: track, at: .zero)

        // The picture as it is shown (rotation applied), the chosen square (or the centred one),
        // scaled to 480.
        let shown = CGRect(origin: .zero, size: natural).applying(transform)
        let w = abs(shown.width), h = abs(shown.height)
        let fullSquare = min(w, h)
        guard fullSquare > 0 else { throw MakeError.unreadable }
        var square = fullSquare
        var cropX = (w - fullSquare) / 2
        var cropY = (h - fullSquare) / 2
        if let crop, crop.width > 0, crop.height > 0 {
            // One side for both axes (the editor's circle is round), never past the picture.
            square = max(16, min(fullSquare, crop.width * w, crop.height * h))
            cropX = max(0, min(w - square, crop.minX * w))
            cropY = max(0, min(h - square, crop.minY * h))
        }
        let scale = side / square
        let place = transform
            .concatenating(CGAffineTransform(translationX: -shown.minX - cropX, y: -shown.minY - cropY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
        layer.setTransform(place, at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: range.duration)
        instruction.layerInstructions = [layer]
        let composition = AVMutableVideoComposition()
        composition.renderSize = CGSize(width: side, height: side)
        composition.frameDuration = CMTime(value: 1, timescale: 30)
        composition.instructions = [instruction]

        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("avatar-\(UUID().uuidString).mp4")
        guard let export = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetMediumQuality)
        else { throw MakeError.unreadable }
        export.videoComposition = composition
        export.shouldOptimizeForNetworkUse = true
        export.fileLengthLimit = Int64(AvatarVideo.maxBytes - 64 * 1024)
        try await export.export(to: out, as: .mp4)

        let size = (try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size > 0, size <= AvatarVideo.maxBytes else {
            try? FileManager.default.removeItem(at: out)
            throw MakeError.tooLarge
        }

        let frames = AVAssetImageGenerator(asset: AVURLAsset(url: out))
        frames.appliesPreferredTrackTransform = true
        frames.requestedTimeToleranceBefore = .zero
        frames.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
        let (cg, _) = try await frames.image(at: .zero)
        return Clip(file: out, still: UIImage(cgImage: cg))
    }
}

/// A picked video waiting for the avatar editor.
struct TrimItem: Identifiable {
    let id = UUID()
    let url: URL
}

// MARK: - Setting and removing

enum AvatarVideoService {
    private static var functions: Functions { Functions.functions(region: "me-central1") }

    /// Uploads the clip to my own transfer folder and asks the server to take it. Returns `v`.
    static func publish(_ file: URL) async throws -> Int64 {
        guard let uid = Auth.auth().currentUser?.uid else { throw CocoaError(.userCancelled) }
        let ms = Int64(Date().timeIntervalSince1970 * 1000)
        let path = "transfer/\(uid)/avatar-\(ms)/video.mp4"
        let data = try Data(contentsOf: file)
        let md = StorageMetadata()
        md.contentType = "video/mp4"
        _ = try await Storage.storage().reference().child(path).putDataAsync(data, metadata: md)
        let r = try await functions.httpsCallable("plusAvatarVideo").call(["path": path])
        let v = ((r.data as? [String: Any])?["v"] as? NSNumber)?.int64Value ?? ms
        AvatarVideoCache.seed(uid: uid, v: v, from: file)
        await MainActor.run { AvatarVideoIndex.shared.set(uid, AvatarVideo(v: v, on: true)) }
        return v
    }

    /// Takes my video down (no Plus needed). The still photo is left as it is.
    static func remove() async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        _ = try await functions.httpsCallable("plusAvatarVideo").call(["remove": true])
        await MainActor.run { AvatarVideoIndex.shared.set(uid, nil) }
    }

    /// Behind a closed Edit Profile: a failure is said through `ProfileStore.photoError`.
    static func publishInBackground(_ file: URL) {
        Task {
            do { _ = try await publish(file) }
            catch {
                debugLog("avatar video publish failed:", error)
                await MainActor.run { ProfileStore.shared.photoError = "Your video could not be set. Try again." }
            }
            try? FileManager.default.removeItem(at: file)
        }
    }

    static func removeInBackground() {
        Task {
            do { try await remove() } catch { debugLog("avatar video remove failed:", error) }
        }
    }
}
